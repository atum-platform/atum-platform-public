#!/usr/bin/env python3
import base64, datetime, hashlib, json, os, pathlib, re, sys, unicodedata

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

ROOT = pathlib.Path(__file__).resolve().parent
RAW = (ROOT / "agent-grant-delivery-contract.json").read_bytes()
CONTRACT = json.loads(RAW)
DOMAIN = b"atum.agent-grant.v1\0"
SAFE = 9_007_199_254_740_991
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z")
RFC3339 = re.compile(r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z")

def fail(message): raise AssertionError(message)
def b64decode(value):
    if not isinstance(value, str) or re.fullmatch(r"[A-Za-z0-9_-]+", value) is None: fail("base64url")
    try: decoded = base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))
    except Exception: fail("base64url")
    if base64.urlsafe_b64encode(decoded).decode().rstrip("=") != value: fail("noncanonical base64url")
    return decoded
def canonical(value):
    def nfc(item):
        if isinstance(item, str): return unicodedata.normalize("NFC", item)
        if isinstance(item, list): return [nfc(child) for child in item]
        if isinstance(item, dict): return {unicodedata.normalize("NFC", key): nfc(child) for key, child in item.items()}
        if item is None or isinstance(item, bool) or isinstance(item, int) and abs(item) <= SAFE: return item
        fail("noncanonical JSON")
    return json.dumps(nfc(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
def strict_loads(raw, require_canonical=False):
    if raw.startswith(b"\xef\xbb\xbf"): fail("BOM")
    def pairs(items):
        value = {}
        for key, child in items:
            if key in value: fail("duplicate key")
            value[key] = child
        return value
    def integer(text):
        value = int(text)
        if abs(value) > SAFE: fail("integer")
        return value
    try:
        value = json.loads(raw.decode("utf-8", "strict"), object_pairs_hook=pairs,
                           parse_int=integer, parse_float=lambda _: fail("fractional"),
                           parse_constant=lambda _: fail("constant"))
    except (UnicodeDecodeError, json.JSONDecodeError): fail("JSON")
    if require_canonical and canonical(value) != raw: fail("outer canonical")
    return value
def exact(value, fields): return isinstance(value, dict) and set(value) == set(fields)
def timestamp(value):
    if not isinstance(value, str) or RFC3339.fullmatch(value) is None: return False
    try: datetime.datetime.fromisoformat(value.replace("Z", "+00:00")); return True
    except ValueError: return False
def text(value, low, high): return isinstance(value, str) and low <= len(value) <= high
def uuid(value): return isinstance(value, str) and UUID.fullmatch(value) is not None
def boolean(value): return isinstance(value, bool)
def valid_effect(value, measured):
    if not isinstance(value, dict) or not set(value) <= {"statement","items","paths"}: return False
    items, paths = value.get("items", []), value.get("paths", [])
    if not isinstance(items, list) or len(items) > 12 or not isinstance(paths, list) or len(paths) > 32: return False
    if not all(exact(item,{"label","value"}) and text(item["label"],1,40) and text(item["value"],1,120) for item in items): return False
    if not all(text(path,1,1024) for path in paths): return False
    return (not measured or len(items)+len(paths)>0) and ("statement" not in value or text(value["statement"],0,500))
def valid_request(value):
    fields = {"protocol","grant_id","session_id","request_id","session_lease_fence","subject","command","command_medium","effect","effect_measured","reversible","cancellable","approved_at","expires_at","request_fingerprint"}
    if not isinstance(value, dict) or set(value) not in (fields, fields | {"claimed_domain"}): return False
    if value["protocol"] != 0 or isinstance(value["protocol"], bool) or not all(uuid(value[key]) for key in ("grant_id","session_id","request_id")): return False
    if not isinstance(value["session_lease_fence"], int) or isinstance(value["session_lease_fence"], bool) or value["session_lease_fence"] < 1: return False
    if not exact(value["subject"], {"installation_id"}) or not uuid(value["subject"]["installation_id"]): return False
    if not isinstance(value["command"], str) or not 1 <= len(value["command"].encode()) <= 65536 or not text(value["command_medium"],1,40): return False
    if not boolean(value["effect_measured"]) or not valid_effect(value["effect"], value["effect_measured"]): return False
    if not boolean(value["reversible"]) or not boolean(value["cancellable"]): return False
    if "claimed_domain" in value and not text(value["claimed_domain"],1,40): return False
    return timestamp(value["approved_at"]) and timestamp(value["expires_at"]) and re.fullmatch(r"[0-9a-f]{64}", value["request_fingerprint"] or "") is not None

PUBLIC_KEY = Ed25519PublicKey.from_public_bytes(b64decode(
    os.environ.get("ATUM_GRANT_PUBLIC_KEY_BASE64URL", CONTRACT["public_key_base64url"])
))
DELIVERY_FIELDS = {"profile","grant_id","grant_request_canonical_base64url","grant_request_key_id","grant_request_signature"}
STATES = {"proposed","approved","declined","expired","cancelled","revoked","consumed"}
def parse_delivery(value):
    if not exact(value, DELIVERY_FIELDS) or value["profile"] != "atum.agent-grant-delivery/1" or not uuid(value["grant_id"]): fail("delivery envelope")
    if re.fullmatch(r"[!-~]{1,128}", value["grant_request_key_id"] or "") is None or re.fullmatch(r"[A-Za-z0-9_-]{86}", value["grant_request_signature"] or "") is None: fail("signature fields")
    payload = b64decode(value["grant_request_canonical_base64url"])
    if not 1 <= len(payload) <= 131072: fail("payload bound")
    try: PUBLIC_KEY.verify(b64decode(value["grant_request_signature"]), DOMAIN + payload)
    except Exception: fail("signature")
    request = strict_loads(payload)
    if not valid_request(request) or request["grant_id"] != value["grant_id"]: fail("grant request")
    return payload, request
def valid_response(value):
    return exact(value,{"profile","grant_id","state","expires_at","replayed"}) and value["profile"] == "atum.agent-session/1" and uuid(value["grant_id"]) and value["state"] in STATES and timestamp(value["expires_at"]) and boolean(value["replayed"])
def validate_value(schema, value):
    if schema == "delivery": return parse_delivery(value)
    if not valid_response(value): fail("proposal response")
def positive(name): return next(item for item in CONTRACT["positive_vectors"] if item["name"] == name)
def mutated(vector):
    value = json.loads(json.dumps(positive("delivery_nfd_postgresql_bytes" if vector["schema"] == "delivery" else "proposal_replay_approved")["value"]))
    if vector["mutation"] == "set": value[vector["field"]] = vector["value"]
    elif vector["mutation"] == "append": value[vector["field"]] += vector["value"]
    else:
        value["grant_request_canonical_base64url"] = vector["grant_request_canonical_base64url"]
        value["grant_request_signature"] = vector["grant_request_signature"]
    return value
def validate():
    digest = hashlib.sha256(RAW).hexdigest()
    if digest != (ROOT/"PINNED-SHA256").read_text().strip(): fail("pin")
    if CONTRACT["predecessor"]["sha256"] != (ROOT/"../v7/PINNED-SHA256").read_text().strip() or CONTRACT["reuses"]["sha256"] != (ROOT/"../v4/PINNED-SHA256").read_text().strip(): fail("cross pin")
    if (CONTRACT["profile"],CONTRACT["protocol_release"],CONTRACT["stage"],len(CONTRACT["positive_vectors"]),len(CONTRACT["negative_vectors"])) != ("atum.audience-one.agent-grant-delivery/1","0.7.8","S1e",3,11): fail("metadata")
    for vector in CONTRACT["positive_vectors"]:
        result = validate_value(vector["schema"], vector["value"])
        if vector["schema"] == "delivery" and (b"Cafe\xcc\x81" not in result[0] or unicodedata.normalize("NFC", result[0].decode()) == result[0].decode()): fail("NFD")
        print("PASS", vector["name"])
    for vector in CONTRACT["negative_vectors"]:
        try: validate_value(vector["schema"], mutated(vector)); fail(vector["name"] + " accepted")
        except AssertionError as error:
            if " accepted" in str(error): raise
        print("PASS rejects", vector["name"])
    print(f"AGENT_GRANT_DELIVERY_CONTRACT_PY_OK positive=3 negative=11 sha256={digest}")

if "--message-stdin" in sys.argv:
    frame = sys.stdin.buffer.read(); value = strict_loads(frame, True)
    validate_value("delivery" if value.get("profile") == "atum.agent-grant-delivery/1" else "propose_response", value)
    print("PASS message", hashlib.sha256(frame).hexdigest())
elif "--emit-vector" in sys.argv:
    item = positive(sys.argv[sys.argv.index("--emit-vector")+1]); sys.stdout.buffer.write(canonical(item["value"]))
elif "--decoded-sha" in sys.argv:
    item = positive(sys.argv[sys.argv.index("--decoded-sha")+1]); payload, _ = parse_delivery(item["value"]); print(hashlib.sha256(payload).hexdigest())
else: validate()
