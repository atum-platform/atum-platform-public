#!/usr/bin/env python3
import datetime, hashlib, json, pathlib, re, subprocess, sys, unicodedata

ROOT = pathlib.Path(__file__).resolve().parent
BYTES = (ROOT / "agent-session-attach-contract.json").read_bytes()
C = json.loads(BYTES)
SAFE = 9_007_199_254_740_991
PGINT = 2_147_483_647
UUID = re.compile(r"(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)\Z")
MACHINE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]*\Z")
LEASE_TOKEN = re.compile(r"[!-~]{16,512}\Z", re.ASCII)
RFC3339 = re.compile(r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z")
STATES = {"running","waiting_approval","completed","interrupted","expired","revoked","failed"}
REFUSALS = {"session_terminated","session_not_live","receipt_budget_exhausted","grant_expired","rate_limited"}
ERRORS = {"invalid_request","unauthorized","revoked","not_found","policy_denied","action_expired","pairing_expired","pairing_consumed","idempotency_conflict","lease_conflict","reconciliation_required","rate_limited","update_required","provider_unavailable","session_terminated","session_not_live","sequence_conflict","receipt_budget_exhausted","request_not_in_session","grant_unsigned"}

def fail(message): raise AssertionError(message)
def canonical(value):
    def normalize(item):
        if isinstance(item,str): return unicodedata.normalize("NFC",item)
        if isinstance(item,list): return [normalize(v) for v in item]
        if isinstance(item,dict):
            out = {}
            for key,nested in item.items():
                normalized = unicodedata.normalize("NFC",key)
                if normalized in out: fail("NFC key collision")
                out[normalized] = normalize(nested)
            return out
        if isinstance(item,bool) or item is None: return item
        if isinstance(item,int) and abs(item) <= SAFE: return item
        fail("non-canonical JSON")
    return json.dumps(normalize(value),ensure_ascii=False,sort_keys=True,separators=(",",":")).encode()
def strict_loads(raw):
    if raw.startswith(b"\xef\xbb\xbf"): fail("BOM")
    def pairs(values):
        out = {}
        for key,value in values:
            if key in out: fail("duplicate key")
            out[key] = value
        return out
    value = json.loads(raw.decode("utf-8"),object_pairs_hook=pairs)
    if canonical(value) != raw: fail("not canonical")
    return value
def exact(value,allowed,required=None): return isinstance(value,dict) and set(value) <= set(allowed) and set(required if required is not None else allowed) <= set(value)
def integer(value,minimum,maximum): return isinstance(value,int) and not isinstance(value,bool) and minimum <= value <= maximum
def machine(value): return isinstance(value,str) and value == value.strip() and 1 <= len(value) <= 200 and MACHINE.fullmatch(value) is not None
def client(value): return scalar(value,1,100) and value == value.strip() and re.search(r"\s",value) is None
def uuid(value): return isinstance(value,str) and UUID.fullmatch(value) is not None
def timestamp(value):
    if not isinstance(value,str) or RFC3339.fullmatch(value) is None: return False
    try: datetime.datetime.fromisoformat(value.replace("Z","+00:00"))
    except ValueError: return False
    return True
def scalar(value,minimum,maximum): return isinstance(value,str) and all(not 0xD800 <= ord(item) <= 0xDFFF for item in value) and minimum <= len(value) <= maximum
def utf8(value,minimum,maximum): return isinstance(value,str) and minimum <= len(value.encode()) <= maximum
def lease_token(value): return isinstance(value,str) and LEASE_TOKEN.fullmatch(value) is not None
def sequence_list(value): return isinstance(value,list) and len(value) <= 20 and all(integer(v,1,PGINT) for v in value) and all(value[i] > value[i-1] for i in range(1,len(value)))

def valid_grant(grant):
    wrapper = {"profile":"atum.agent-session/1","status":"ok","session_id":"23ecef00-3d3b-41ef-9e44-802dca41dc14","session_state":"running","accepted_through_sequence":0,"replayed":False,"lease_expires_at":"2026-08-09T10:03:00Z","hard_expires_at":"2026-08-09T18:00:00Z","next_heartbeat_seconds":30,"grants":[grant]}
    result = subprocess.run([sys.executable,str(ROOT / "../v4/validate.py"),"--message-stdin"],input=canonical(wrapper),stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    return result.returncode == 0

def valid_request(value):
    allowed = {"request_id","sequence","state","conversation_id","message_id","requested_at","locale","delivery_count","text"}
    required = allowed if value.get("state") == "pending" else allowed - {"text"}
    if not exact(value,allowed,required) or value.get("state") not in {"pending","recalled"}: return False
    if value["state"] == "recalled" and "text" in value: return False
    if not uuid(value["request_id"]) or not integer(value["sequence"],1,PGINT) or not uuid(value["conversation_id"]) or not uuid(value["message_id"]): return False
    if not timestamp(value["requested_at"]) or not scalar(value["locale"],2,35) or not integer(value["delivery_count"],1,PGINT): return False
    return value["state"] == "recalled" or utf8(value["text"],1,16384)
def valid_requests(value): return isinstance(value,list) and len(value) <= 20 and all(valid_request(v) for v in value) and all(value[i]["sequence"] > value[i-1]["sequence"] for i in range(1,len(value)))
def valid_session(value):
    fields = {"session_id","session_state","session_lease_token","session_lease_fence","lease_expires_at","hard_expires_at","next_heartbeat_seconds","locale","origin_conversation_id","accepted_through_sequence","closed_through_request_sequence"}
    return exact(value,fields) and uuid(value["session_id"]) and value["session_state"] in STATES and lease_token(value["session_lease_token"]) and integer(value["session_lease_fence"],1,SAFE) and timestamp(value["lease_expires_at"]) and timestamp(value["hard_expires_at"]) and integer(value["next_heartbeat_seconds"],1,300) and scalar(value["locale"],2,35) and uuid(value["origin_conversation_id"]) and integer(value["accepted_through_sequence"],0,20000) and integer(value["closed_through_request_sequence"],0,PGINT)

def valid(schema,value):
    if not isinstance(value,dict): return False
    if schema == "claim": return exact(value,{"profile","boot_id","client_version","claim_key"}) and value["profile"] == "atum.agent-session-attach/1" and machine(value["boot_id"]) and client(value["client_version"]) and machine(value["claim_key"])
    if schema == "claim_result":
        if value.get("result") == "none": return exact(value,{"profile","result","next_poll_seconds"}) and value["profile"] == "atum.agent-session-attach/1" and integer(value["next_poll_seconds"],1,60)
        fields = {"profile","result","replayed","session","requests","grants"}
        return exact(value,fields) and value["profile"] == "atum.agent-session-attach/1" and value["result"] == "claimed" and isinstance(value["replayed"],bool) and valid_session(value["session"]) and valid_requests(value["requests"]) and isinstance(value["grants"],list) and len(value["grants"]) <= 64 and all(valid_grant(v) for v in value["grants"])
    if schema == "heartbeat":
        allowed = {"profile","boot_id","session_lease_token","session_lease_fence","sent_at","acknowledged_request_sequences","completed_request_sequences"}; required = allowed - {"acknowledged_request_sequences","completed_request_sequences"}
        return exact(value,allowed,required) and value["profile"] == "atum.agent-session-attach/1" and machine(value["boot_id"]) and lease_token(value["session_lease_token"]) and integer(value["session_lease_fence"],1,SAFE) and timestamp(value["sent_at"]) and all(field not in value or sequence_list(value[field]) for field in ("acknowledged_request_sequences","completed_request_sequences"))
    if schema == "heartbeat_ack":
        fields = {"profile","status","session_id","session_state","accepted_through_sequence","replayed","lease_expires_at","hard_expires_at","next_heartbeat_seconds","grants","requests","closed_through_request_sequence","open_request_count"}
        return exact(value,fields) and value["profile"] == "atum.agent-session-attach/1" and value["status"] == "ok" and uuid(value["session_id"]) and value["session_state"] in STATES and integer(value["accepted_through_sequence"],0,20000) and isinstance(value["replayed"],bool) and timestamp(value["lease_expires_at"]) and timestamp(value["hard_expires_at"]) and integer(value["next_heartbeat_seconds"],1,300) and isinstance(value["grants"],list) and len(value["grants"]) <= 64 and all(valid_grant(v) for v in value["grants"]) and valid_requests(value["requests"]) and integer(value["closed_through_request_sequence"],0,PGINT) and integer(value["open_request_count"],0,PGINT)
    if schema == "refusal":
        allowed = {"profile","status","session_id","session_state","terminal_reason","accepted_through_sequence","retry_after_seconds"}; required = {"profile","status","session_id","session_state"}
        return exact(value,allowed,required) and value["profile"] == "atum.agent-session-attach/1" and value["status"] in REFUSALS and uuid(value["session_id"]) and value["session_state"] in STATES and ("terminal_reason" not in value or scalar(value["terminal_reason"],1,100)) and ("accepted_through_sequence" not in value or integer(value["accepted_through_sequence"],0,20000)) and ("retry_after_seconds" not in value or integer(value["retry_after_seconds"],1,86400))
    if schema == "error": return exact(value,{"profile","code","retryable","retry_after_seconds"},{"profile","code","retryable"}) and value["profile"] == "atum.agent-session-attach/1" and value["code"] in ERRORS and isinstance(value["retryable"],bool) and ("retry_after_seconds" not in value or integer(value["retry_after_seconds"],1,86400))
    return False

def positive(name): return next(v for v in C["positive_vectors"] if v["name"] == name)
def base_for(vector):
    if vector["schema"] == "claim": name = "claim_process_start"
    elif vector["schema"] == "heartbeat": name = "heartbeat_acknowledge_and_complete"
    elif vector["schema"] == "heartbeat_ack": name = "heartbeat_ack_recalled_tombstone"
    elif vector["schema"] == "refusal": name = "attach_refusal_session_not_live"
    elif vector["schema"] == "error": name = "attach_error_unauthorized"
    elif vector.get("field") in {"next_poll_seconds","session_lease_token"}: name = "claim_result_none"
    else: name = "claim_result_pending_unicode"
    return json.loads(json.dumps(positive(name)["value"]))
def mutated(vector):
    value = base_for(vector); mutation = vector["mutation"]
    if mutation == "add": value[vector["field"]] = "forbidden"
    elif mutation == "set": value[vector["field"]] = vector["value"]
    elif mutation == "pending_remove_text": del value["requests"][0]["text"]
    elif mutation == "recalled_add_text": value["requests"][0]["text"] = "must not survive recall"
    elif mutation == "pending_text_bytes": value["requests"][0]["text"] = "x" * vector["count"]
    elif mutation == "pending_locale_scalars": value["requests"][0]["locale"] = "x" * vector["count"]
    elif mutation == "requests_descending": value["requests"] = [{**value["requests"][0],"sequence":2},{**value["requests"][0],"request_id":"ffffffff-ffff-ffff-ffff-ffffffffffff","sequence":1}]
    elif mutation == "requests_count": value["requests"] = [{**value["requests"][0],"sequence":i+1} for i in range(vector["count"])]
    elif mutation == "sequence_list": value[vector["field"]] = vector["value"]
    elif mutation == "sequence_count": value[vector["field"]] = list(range(1,vector["count"]+1))
    elif mutation == "session_token_ascii_bytes": value["session"]["session_lease_token"] = "x" * vector["count"]
    elif mutation == "session_token_set": value["session"]["session_lease_token"] = vector["value"]
    return value
def schema_for(value):
    if "result" in value: return "claim_result"
    if "code" in value: return "error"
    if value.get("status") == "ok": return "heartbeat_ack"
    if "status" in value: return "refusal"
    if "sent_at" in value: return "heartbeat"
    return "claim"

def main():
    actual = hashlib.sha256(BYTES).hexdigest()
    if actual != (ROOT / "PINNED-SHA256").read_text().strip(): fail("pin")
    if C["predecessor"]["sha256"] != (ROOT / "../v6/PINNED-SHA256").read_text().strip() or C["reuses"]["sha256"] != (ROOT / "../v4/PINNED-SHA256").read_text().strip(): fail("cross-pin")
    if C["profile"] != "atum.audience-one.agent-session-attach/1" or C["protocol_release"] != "0.7.7" or C["stage"] != "S1d": fail("metadata")
    package_version = json.loads((ROOT / "../../../packages/protocol/package.json").read_text())["version"]
    def semver(value):
        parts = value.split(".")
        if len(parts) != 3 or any(re.fullmatch(r"[0-9]+", part, re.ASCII) is None for part in parts): fail("version")
        return tuple(int(part) for part in parts)
    if semver(package_version) < semver(C["protocol_release"]): fail("package version")
    if len(C["positive_vectors"]) != 13 or len(C["negative_vectors"]) != 34: fail("counts")
    for vector in C["positive_vectors"]:
        if not valid(vector["schema"],vector["value"]): fail(vector["name"])
        print("PASS",vector["name"])
    for vector in C["negative_vectors"]:
        if valid(vector["schema"],mutated(vector)): fail(vector["name"])
        print("PASS rejects",vector["name"])
    print(f"AGENT_SESSION_ATTACH_CONTRACT_PY_OK positive=13 negative=34 sha256={actual}")

if "--message-stdin" in sys.argv:
    raw = sys.stdin.buffer.read(); value = strict_loads(raw)
    if not valid(schema_for(value),value): fail("message schema")
    print("PASS message",hashlib.sha256(raw).hexdigest())
elif "--emit-vector" in sys.argv: sys.stdout.buffer.write(canonical(positive(sys.argv[sys.argv.index("--emit-vector")+1])["value"]))
else: main()
