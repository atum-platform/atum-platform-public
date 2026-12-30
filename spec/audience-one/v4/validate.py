#!/usr/bin/env python3
import base64, datetime, hashlib, json, pathlib, re, sys, unicodedata

ROOT = pathlib.Path(__file__).resolve().parent
BYTES = (ROOT / "agent-session-contract.json").read_bytes()
CONTRACT = json.loads(BYTES)
DOMAIN = b"atum.agent-grant.v1\0"
SAFE = 9_007_199_254_740_991
UUID = re.compile(r"(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)\Z")
MACHINE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]*\Z")
RFC3339 = re.compile(r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z")

def fail(message): raise AssertionError(message)
def canonical(value):
    def nfc(v):
        if isinstance(v, str): return unicodedata.normalize("NFC", v)
        if isinstance(v, list): return [nfc(x) for x in v]
        if isinstance(v, dict):
            result = {}
            for key, nested in v.items():
                if not isinstance(key, str): fail("non-string JSON key")
                normalized = unicodedata.normalize("NFC", key)
                if normalized in result: fail("keys collide after NFC")
                result[normalized] = nfc(nested)
            return result
        if isinstance(v, bool) or v is None: return v
        if isinstance(v, int) and abs(v) <= SAFE: return v
        fail("non-canonical JSON value")
    return json.dumps(nfc(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()

def strict_loads(raw):
    if raw.startswith(b"\xef\xbb\xbf"): fail("forbidden frame")
    def pairs(values):
        result = {}
        for key, value in values:
            if key in result: fail("duplicate JSON key")
            result[key] = value
        return result
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=pairs)
    if canonical(value) != raw: fail("not canonical")
    return value

def exact(value, allowed, required=None):
    return isinstance(value, dict) and set(value) <= set(allowed) and set(required if required is not None else allowed) <= set(value)
def integer(value, minimum=None, maximum=None):
    return isinstance(value, int) and not isinstance(value, bool) and abs(value) <= SAFE and (minimum is None or value >= minimum) and (maximum is None or value <= maximum)
def boolean(value): return isinstance(value, bool)
def scalar_text(value, minimum, maximum): return isinstance(value, str) and minimum <= len(value) <= maximum
def bytes_text(value, minimum, maximum): return isinstance(value, str) and minimum <= len(value.encode()) <= maximum
def machine(value):
    return isinstance(value, str) and 1 <= len(value.strip()) <= 200 and MACHINE.fullmatch(value.strip()) is not None
def uuid(value): return isinstance(value, str) and UUID.fullmatch(value) is not None
def timestamp(value):
    if not isinstance(value, str) or RFC3339.fullmatch(value) is None: return False
    try: datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError: return False
    return True
def sha256(value): return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None
def authority(value):
    return value.get("profile") == "atum.agent-session/1" and machine(value.get("boot_id")) and scalar_text(value.get("session_lease_token"), 16, 512) and integer(value.get("session_lease_fence"), 1)

def valid_effect(raw, measured):
    if not exact(raw, {"statement", "items", "paths"}, set()) or not boolean(measured): return False
    if "statement" in raw and not scalar_text(raw["statement"], 0, 500): return False
    items, paths = raw.get("items", []), raw.get("paths", [])
    if not isinstance(items, list) or len(items) > 12 or not isinstance(paths, list) or len(paths) > 32: return False
    if not all(exact(item, {"label", "value"}) and scalar_text(item["label"], 1, 40) and scalar_text(item["value"], 1, 120) for item in items): return False
    if not all(scalar_text(path, 1, 1024) for path in paths): return False
    return not measured or len(items) + len(paths) > 0

def valid_receipt_effect(raw):
    if not isinstance(raw, dict): return False
    stack, seen = [(raw, 0)], set()
    while stack:
        value, depth = stack.pop()
        if value is None or isinstance(value, (str, bool)): continue
        if isinstance(value, int) and not isinstance(value, bool):
            if abs(value) > SAFE: return False
            continue
        if not isinstance(value, (list, dict)) or depth > 32: return False
        identity = id(value)
        if identity in seen: return False
        seen.add(identity)
        stack.extend((child, depth + 1) for child in (value if isinstance(value, list) else value.values()))
    try: return len(canonical(raw)) <= 8192
    except Exception: return False

def valid_resource(raw):
    if not exact(raw, {"kind","resource_id","type","title","status","presentation"}, {"kind","resource_id","type","title","status"}): return False
    if raw["kind"] not in {"artifact","document","image","file"} or not machine(raw["resource_id"]): return False
    if not scalar_text(raw["type"].strip() if isinstance(raw["type"], str) else None, 1, 100): return False
    title = raw["title"].strip() if isinstance(raw["title"], str) else None
    if not scalar_text(title, 1, 500) or any(unicodedata.category(ch) in {"Cc","Cf","Zl","Zp","Cs","Co"} for ch in title): return False
    return raw["status"] == "ready" and ("presentation" not in raw or exact(raw["presentation"], {"intent"}) and raw["presentation"]["intent"] == "open")

RECEIPT_ALLOWED = {"receipt_key","sequence","request_id","operation","outcome","detail","effect","resource_refs","grant_id","started_at","completed_at"}
RECEIPT_REQUIRED = {"receipt_key","sequence","operation","outcome","effect","resource_refs","started_at","completed_at"}
def valid_receipt(raw):
    if not exact(raw, RECEIPT_ALLOWED, RECEIPT_REQUIRED) or not machine(raw["receipt_key"]) or not integer(raw["sequence"], 1, 20_000): return False
    if "request_id" in raw and not uuid(raw["request_id"]): return False
    if not scalar_text(raw["operation"], 1, 160) or raw["outcome"] not in {"succeeded","partial","failed","skipped"}: return False
    if "detail" in raw and not scalar_text(raw["detail"], 0, 500): return False
    if not valid_receipt_effect(raw["effect"]) or not isinstance(raw["resource_refs"], list) or len(raw["resource_refs"]) > 16 or not all(valid_resource(x) for x in raw["resource_refs"]): return False
    if "grant_id" in raw and not uuid(raw["grant_id"]): return False
    return timestamp(raw["started_at"]) and timestamp(raw["completed_at"])
def valid_receipts(receipts, minimum):
    if not isinstance(receipts, list) or not minimum <= len(receipts) <= 32 or not all(valid_receipt(x) for x in receipts): return False
    keys = [x["receipt_key"] for x in receipts]; seq = [x["sequence"] for x in receipts]
    return len(set(keys)) == len(keys) and all(seq[i] == seq[i-1] + 1 for i in range(1, len(seq)))

def valid_grant_request(value):
    allowed = {"protocol","grant_id","session_id","request_id","session_lease_fence","subject","command","command_medium","effect","effect_measured","reversible","cancellable","claimed_domain","approved_at","expires_at","request_fingerprint"}
    if not exact(value, allowed, allowed - {"claimed_domain"}) or not integer(value["protocol"], 0, 0): return False
    if not all(uuid(value[key]) for key in ("grant_id","session_id","request_id")) or not integer(value["session_lease_fence"], 1): return False
    if not exact(value["subject"], {"installation_id"}) or not uuid(value["subject"]["installation_id"]): return False
    if not bytes_text(value["command"], 1, 65536) or not scalar_text(value["command_medium"], 1, 40): return False
    if not boolean(value["effect_measured"]) or not valid_effect(value["effect"], value["effect_measured"]): return False
    if not boolean(value["reversible"]) or not boolean(value["cancellable"]): return False
    if "claimed_domain" in value and not scalar_text(value["claimed_domain"], 1, 40): return False
    return timestamp(value["approved_at"]) and timestamp(value["expires_at"]) and sha256(value["request_fingerprint"])

def valid_grant(raw):
    base = {"grant_id","state","expires_at","grant_request"}
    signed = base | {"grant_request_canonical","grant_request_key_id","grant_request_signature"}
    if not exact(raw, signed, signed) and not exact(raw, base, {"grant_id","state","expires_at"}): return False
    if not uuid(raw["grant_id"]) or raw["state"] not in {"proposed","approved","declined","expired","cancelled","revoked","consumed"} or not timestamp(raw["expires_at"]): return False
    if "grant_request" in raw and not valid_grant_request(raw["grant_request"]): return False
    if set(raw) == signed:
        return bytes_text(raw["grant_request_canonical"], 1, 131072) and scalar_text(raw["grant_request_key_id"], 1, 128) and re.fullmatch(r"[!-~]+", raw["grant_request_key_id"]) is not None and re.fullmatch(r"[A-Za-z0-9_-]{86}", raw["grant_request_signature"]) is not None and canonical(raw["grant_request"]).decode() == raw["grant_request_canonical"]
    return True

AUTH = {"profile","boot_id","session_lease_token","session_lease_fence"}
def validate(schema, value):
    if not isinstance(value, dict): return False
    if schema == "propose":
        allowed = AUTH | {"proposal_key","request_id","label","command","command_medium","effect","effect_measured","claimed_domain","reversible","cancellable","requested_expires_in_seconds"}
        required = AUTH | {"proposal_key","label","command","command_medium","effect","effect_measured","reversible","cancellable"}
        if not exact(value, allowed, required) or not authority(value) or not machine(value["proposal_key"]): return False
        if "request_id" in value and not uuid(value["request_id"]): return False
        if not scalar_text(value["label"], 1, 160) or not bytes_text(value["command"], 1, 65536) or not scalar_text(value["command_medium"], 1, 40): return False
        if not boolean(value["effect_measured"]) or not valid_effect(value["effect"], value["effect_measured"]): return False
        if "claimed_domain" in value and not scalar_text(value["claimed_domain"], 1, 40): return False
        if not boolean(value["reversible"]) or not boolean(value["cancellable"]): return False
        return "requested_expires_in_seconds" not in value or integer(value["requested_expires_in_seconds"], 1, 600)
    if schema == "propose_response":
        return exact(value, {"profile","grant_id","state","expires_at","replayed"}) and value["profile"] == "atum.agent-session/1" and uuid(value["grant_id"]) and value["state"] == "proposed" and timestamp(value["expires_at"]) and boolean(value["replayed"])
    if schema == "report":
        return exact(value, AUTH | {"sent_at","receipts"}) and authority(value) and timestamp(value["sent_at"]) and valid_receipts(value["receipts"], 1)
    if schema == "settle":
        allowed = AUTH | {"outcome","message","sent_at","receipts"}; required = AUTH | {"outcome","message","sent_at"}
        return exact(value, allowed, required) and authority(value) and value["outcome"] in {"completed","failed","interrupted"} and scalar_text(value["message"], 0, 500) and timestamp(value["sent_at"]) and ("receipts" not in value or valid_receipts(value["receipts"], 0))
    if schema == "ack":
        fields = {"profile","status","session_id","session_state","accepted_through_sequence","replayed","lease_expires_at","hard_expires_at","next_heartbeat_seconds","grants"}
        return exact(value, fields) and value["profile"] == "atum.agent-session/1" and value["status"] == "ok" and uuid(value["session_id"]) and value["session_state"] in {"running","waiting_approval","completed","interrupted","expired","revoked","failed"} and integer(value["accepted_through_sequence"], 0, 20_000) and boolean(value["replayed"]) and timestamp(value["lease_expires_at"]) and timestamp(value["hard_expires_at"]) and integer(value["next_heartbeat_seconds"], 1, 300) and isinstance(value["grants"], list) and len(value["grants"]) <= 64 and all(valid_grant(x) for x in value["grants"])
    if schema in ("refusal", "report_refusal"):
        allowed = {"profile","status","session_id","session_state","terminal_reason","accepted_through_sequence","retry_after_seconds"}; required = {"profile","status","session_id","session_state"}
        if not exact(value, allowed, required) or value["profile"] != "atum.agent-session/1" or value["status"] not in {"session_terminated","session_not_live","receipt_budget_exhausted","grant_expired","rate_limited"} or not uuid(value["session_id"]) or value["session_state"] not in {"running","waiting_approval","completed","interrupted","expired","revoked","failed"}: return False
        if "terminal_reason" in value and not scalar_text(value["terminal_reason"], 1, 100): return False
        if "accepted_through_sequence" in value and not integer(value["accepted_through_sequence"], 0, 20_000): return False
        if "retry_after_seconds" in value and not integer(value["retry_after_seconds"], 1, 86400): return False
        return schema != "report_refusal" or "accepted_through_sequence" in value
    if schema == "grant_request": return valid_grant_request(value)
    if schema == "signed_grant":
        fields = {"grant_request","grant_request_canonical","grant_request_key_id","grant_request_signature"}
        return exact(value, fields) and valid_grant({"grant_id":value.get("grant_request",{}).get("grant_id"),"state":"approved","expires_at":value.get("grant_request",{}).get("expires_at"),**value})
    return False

def positive(name): return next(v for v in CONTRACT["positive_vectors"] if v["name"] == name)
def base(schema):
    names = {"propose":"propose_shell_web_to_server","report":"report_batch_device_to_server","ack":"ack_ok_replayed","report_refusal":"refusal_receipt_budget_exhausted_carries_sequence","grant_request":"grant_request_signed_payload"}
    return json.loads(json.dumps(positive(names[schema])["value"]))
def mutated(v):
    if v["schema"] == "signed_grant":
        request = base("grant_request"); value = {"grant_request":request,"grant_request_canonical":canonical(request).decode(),"grant_request_key_id":"key","grant_request_signature":"A"*86}
        value["grant_request_signature" if v["mutation"] == "signature_length" else "grant_request_canonical"] = "A" * v["count"]
        return value
    if v["mutation"] == "canonical_binding":
        value = json.loads(json.dumps(positive("ack_ok_with_signed_grant")["value"])); value["grants"][0]["grant_request"]["command"] = "printf 'tampered'"; return value
    value = base(v["schema"]); mutation = v["mutation"]
    if mutation == "add": value[v["field"]] = "not-a-uuid" if v["field"].endswith("_id") else "forbidden"
    elif mutation == "receipt_add": value["receipts"][0][v["field"]] = "forbidden"
    elif mutation == "remove": value.pop(v["field"], None)
    elif mutation == "empty_effect": value["effect"] = {"items":[],"paths":[]}
    elif mutation == "command_bytes": value["command"] = "x" * v["count"]
    elif mutation in ("items","paths"): value["effect"][mutation] = [{"label":"x","value":"x"}] * v["count"] if mutation == "items" else ["x"] * v["count"]
    elif mutation in ("statement","label","command_medium"): (value["effect"] if mutation == "statement" else value)[mutation] = "x" * v["count"]
    elif mutation == "receipts": value["receipts"] = [dict(value["receipts"][0], receipt_key=f"r-{i}", sequence=i+1) for i in range(v["count"])]
    elif mutation == "sequence_gap": value["receipts"].append(dict(value["receipts"][0], receipt_key="gap", sequence=3))
    elif mutation == "duplicate_receipt_key": value["receipts"].append(dict(value["receipts"][0], sequence=2))
    elif mutation == "sequence_zero": value["receipts"][0]["sequence"] = 0
    elif mutation == "partial_signature": value["grants"] = [{"grant_id":"6de16989-10d8-4d16-94bf-421f2e640553","state":"approved","expires_at":"2026-08-09T10:10:00Z","grant_request_key_id":"key"}]
    elif mutation == "invalid_uuid": value[v["field"]] = "not-a-uuid"
    elif mutation == "invalid_timestamp": value[v["field"]] = "2026-08-09TNOPE"
    elif mutation == "wrong_boolean": value[v["field"]] = "false"
    return value

def main():
    actual = hashlib.sha256(BYTES).hexdigest(); pinned = (ROOT / "PINNED-SHA256").read_text().strip()
    if actual != pinned: fail("contract hash mismatch")
    v3 = json.loads((ROOT / "../v3/host-fs-contract.json").read_bytes())["canonical_json"]
    if CONTRACT["canonical_json"] != v3: fail("canonical_json must equal v3 verbatim")
    if len(CONTRACT["positive_vectors"]) != 16 or len(CONTRACT["signing_vectors"]) != 4 or len(CONTRACT["negative_vectors"]) != 38: fail("counts")
    for v in CONTRACT["positive_vectors"]:
        if not validate(v["schema"], v["value"]): fail(v["name"])
        print("PASS", v["name"])
    for v in CONTRACT["signing_vectors"]:
        digest = hashlib.sha256(DOMAIN + v["canonical"].encode()).hexdigest()
        if digest != v["signing_input_sha256"]: fail(v["name"])
        print("PASS signing_input", digest)
    for v in CONTRACT["negative_vectors"]:
        if v["schema"] == "raw":
            raw = base64.b64decode(v["raw_base64"]) if "raw_base64" in v else v["raw_utf8"].encode()
            try: strict_loads(raw); rejected = False
            except Exception: rejected = True
        else: rejected = not validate(v["schema"], mutated(v))
        if not rejected: fail(v["name"] + " accepted")
        print("PASS rejects", v["name"])
    print(f"AGENT_SESSION_CONTRACT_PY_OK positive=16 signing=4 negative=38 sha256={actual}")

if "--message-stdin" in sys.argv:
    raw = sys.stdin.buffer.read(); value = strict_loads(raw)
    schema = "grant_request" if value.get("protocol") == 0 else "settle" if "outcome" in value and "sent_at" in value else "report" if "receipts" in value else "ack" if value.get("status") == "ok" else "report_refusal" if "status" in value and "accepted_through_sequence" in value else "refusal" if "status" in value else "propose_response" if value.get("state") == "proposed" and "grant_id" in value else "propose"
    if not validate(schema, value): fail("message schema")
    print("PASS message", hashlib.sha256(raw).hexdigest())
elif "--emit-vector" in sys.argv:
    name = sys.argv[sys.argv.index("--emit-vector") + 1]; sys.stdout.buffer.write(canonical(positive(name)["value"]))
elif "--emit-signing-input" in sys.argv:
    name = sys.argv[sys.argv.index("--emit-signing-input") + 1]; v = next(x for x in CONTRACT["signing_vectors"] if x["name"] == name); print("PASS signing_input", hashlib.sha256(DOMAIN + v["canonical"].encode()).hexdigest())
else: main()
