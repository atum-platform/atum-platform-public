"""Friends host wire validation. Postgres owns binding, caps and effects."""
import hashlib
import json
import re


VERSION = "atum.audience-turn/1"
SOURCE_JSON_BYTES = 6144
RECEIPT_JSON_BYTES = 8192
GUEST_REQUEST_BYTES = 16384
MAX_GENERATION = 9007199254740991
_BINDING_ID = re.compile(r"[a-zA-Z0-9-]{1,36}")
_COMPLETION_KEYS = "room event sender assistant proof audience_version grant receipt"
_WIRE_UUID = "00000000-0000-4000-8000-000000000000"
_UUID = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
_DIGEST = re.compile(r"[0-9a-f]{64}")
_CONTROL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f\ud800-\udfff]")

AUDIENCE_ERROR_STATUS = {
    "audience_binding_invalid": 503,
    "audience_source_required": 503,
    "audience_source_too_large": 503,
    "audience_id_invalid": 503,
    "audience_receipt_invalid": 503,
    "audience_version_required": 503,
    "audience_model_unavailable": 503,
    "audience_revoked": 403,
    "audience_denied": 403,
    "audience_phase_refused": 403,
    "audience_stale": 409,
    "audience_turn_running": 409,
    "audience_receipt_required": 409,
    "audience_cap": 429,
}


def audience_error_code(exc):
    """Extract only fixed allowlisted audience refusal codes; never echo arbitrary exception text."""
    diag = getattr(exc, "diag", None)
    primary = getattr(diag, "message_primary", None)
    if isinstance(primary, str) and primary in AUDIENCE_ERROR_STATUS:
        return primary
    text = str(exc)
    first_line = text.splitlines()[0].strip() if text else ""
    if first_line in AUDIENCE_ERROR_STATUS:
        return first_line
    return None


def _text(value, limit):
    return isinstance(value, str) and 0 < len(value) <= limit and bool(value.strip()) and not _CONTROL.search(value)


def _match(pattern, value):
    return isinstance(value, str) and bool(pattern.fullmatch(value))


def _object(value, keys):
    return isinstance(value, dict) and value.keys() == set(keys.split())


def _wire(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def check_host_wire(body):
    # A reservation preflights the largest completion for its source. These fields
    # have fixed bounds even if a different enrolled host attempts a later claim.
    if (any(not _match(_BINDING_ID, body[key]) for key in ("owner", "agent", "computer", "incarnation"))
        or type(body["generation"]) is not int or not 0 <= body["generation"] <= MAX_GENERATION):
        raise ValueError("audience_binding_invalid")
    if body["phase"] == "completed":
        payload = body["payload"]
        if not _object(payload, _COMPLETION_KEYS) or not _object(payload["grant"], "mode turn"):
            raise ValueError("audience_receipt_invalid")


def verified_input_digest(proof, room, event, sender, assistant):
    """Bind only the fetched original event, as read by authenticated host custody."""
    if not _object(proof, "source private sender members invited"):
        raise ValueError("audience_source_required")
    if proof["private"] is not True or proof["sender"] != sender:
        raise ValueError("audience_source_required")
    for key in ("members", "invited"):
        addresses = proof[key]
        if (not isinstance(addresses, list) or len(addresses) > 2
            or any(address not in (sender, assistant) for address in addresses)
            or len(set(addresses)) != len(addresses)):
            raise ValueError("audience_source_required")
    source = proof["source"]
    if not _object(source, "room_id event_id sender type msgtype body"):
        raise ValueError("audience_source_required")
    if (source["room_id"], source["event_id"], source["sender"], source["type"], source["msgtype"]) != (
        room, event, sender, "m.room.message", "m.text"
    ) or not _text(source["body"], 4000):
        raise ValueError("audience_source_required")
    if len(_wire(source["body"])) > SOURCE_JSON_BYTES:
        raise ValueError("audience_source_too_large")
    # The future proof can add either member as an invite. Budget for both lists,
    # the longest bound IDs/generation, and the exact source as compact UTF-8 JSON.
    frame = dict.fromkeys(("owner", "agent", "computer", "incarnation"), _WIRE_UUID)
    frame.update(generation=MAX_GENERATION, phase="completed", payload={
        "room": room, "event": event, "sender": sender, "assistant": assistant,
        "audience_version": VERSION, "grant": {"mode": "audience", "turn": _WIRE_UUID}, "receipt": {},
        "proof": dict(proof, members=[sender, assistant], invited=[sender, assistant]),
    })
    if len(_wire(frame)) - 2 + RECEIPT_JSON_BYTES > GUEST_REQUEST_BYTES:
        raise ValueError("audience_source_too_large")
    return hashlib.sha256(_wire([room, event, sender, assistant, source["body"]])).hexdigest()


def turn_id(value):
    if not _match(_UUID, value):
        raise ValueError("audience_id_invalid")
    return value


def receipt_json(receipt, turn, digest):
    if not _object(receipt, "version turn input_digest scope_fence answer intents"):
        raise ValueError("audience_receipt_invalid")
    fence, intents = receipt["scope_fence"], receipt["intents"]
    if (receipt["version"] != VERSION or receipt["turn"] != turn or receipt["input_digest"] != digest
        or not _match(_DIGEST, digest) or type(fence) is not int or not 0 <= fence <= MAX_GENERATION
        or not _text(receipt["answer"], 2000) or not isinstance(intents, list) or len(intents) > 2):
        raise ValueError("audience_receipt_invalid")
    seen = set()
    for intent in intents:
        kind = intent.get("kind") if isinstance(intent, dict) else None
        valid = (
            (kind == "share" and _object(intent, "kind ref")
             and _match(re.compile(r"s[1-8]"), intent["ref"]) and len(intents) == 1)
            or (kind == "relay" and _object(intent, "kind question") and _text(intent["question"], 300))
            or (kind == "message" and _object(intent, "kind text") and _text(intent["text"], 500))
        )
        if not valid or kind in seen:
            raise ValueError("audience_receipt_invalid")
        seen.add(kind)
    encoded = _wire(receipt)
    if len(_wire(intents)) > 2048 or len(encoded) > RECEIPT_JSON_BYTES:
        raise ValueError("audience_receipt_invalid")
    return encoded.decode("utf-8")
