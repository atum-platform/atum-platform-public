#!/usr/bin/env python3
import datetime, hashlib, json, pathlib, re, sys, unicodedata

ROOT = pathlib.Path(__file__).resolve().parent
BYTES = (ROOT / "approval-surface-contract.json").read_bytes()
C = json.loads(BYTES)
SAFE = 9_007_199_254_740_991
UUID = re.compile(r"(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)\Z")
RFC3339 = re.compile(r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z")
def fail(message): raise AssertionError(message)
def canonical(value):
    def normalize(item):
        if isinstance(item, str): return unicodedata.normalize("NFC", item)
        if isinstance(item, list): return [normalize(value) for value in item]
        if isinstance(item, dict): return {unicodedata.normalize("NFC", key):normalize(value) for key,value in item.items()}
        if isinstance(item, bool) or item is None: return item
        if isinstance(item, int) and abs(item) <= SAFE: return item
        fail("non-canonical JSON number")
    return json.dumps(normalize(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
def strict_loads(raw):
    if raw.startswith(b"\xef\xbb\xbf"): fail("BOM")
    def pairs(values):
        result = {}
        for key,value in values:
            if key in result: fail("duplicate key")
            result[key] = value
        return result
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=pairs)
    if canonical(value) != raw: fail("canonical")
    return value
def timestamp(value):
    if not isinstance(value,str) or RFC3339.fullmatch(value) is None: return False
    try: datetime.datetime.fromisoformat(value.replace("Z","+00:00"))
    except ValueError: return False
    return True
def digest(value): return hashlib.sha256(value.encode()).hexdigest()
def primary(value):
    effect = value.get("effect") if isinstance(value,dict) else None
    if isinstance(effect,dict) and len(effect.get("items",[])) + len(effect.get("paths",[])) > 0: return "computed_effect"
    if isinstance(value,dict) and value.get("command"): return "command"
    return "unverifiable"
def valid_request(value):
    if not isinstance(value,dict) or set(value) != {"profile","version","job_id","summary","command","context_sources","locale"}: return False
    if value["profile"] != "atum.approval-surface/1" or not isinstance(value["version"],int) or isinstance(value["version"],bool) or value["version"] != 1: return False
    if not isinstance(value["job_id"],str) or not 1 <= len(value["job_id"]) <= 256 or not isinstance(value["summary"],str) or len(value["summary"]) > 500: return False
    if value["locale"] not in ("vi-VN","en-US") or not isinstance(value["command"],str) or not 1 <= len(value["command"].encode()) <= 65536 or not isinstance(value["context_sources"],list) or len(value["context_sources"]) > 16: return False
    for source in value["context_sources"]:
        if not isinstance(source,dict) or set(source) != {"source_app_id","recorded_at"} or not isinstance(source["source_app_id"],str) or UUID.fullmatch(source["source_app_id"]) is None or not timestamp(source["recorded_at"]): return False
    return True
def valid(channel,value):
    if not isinstance(value,dict): return False
    if channel == "local_approval_request": return valid_request(value)
    if channel == "local_approval_response": return set(value) == {"decision","command_sha256"} and value["decision"] in ("approve_once","deny") and isinstance(value["command_sha256"],str) and re.fullmatch(r"[0-9a-f]{64}",value["command_sha256"]) is not None
    if channel == "grant_approval": return set(value) == {"primary","command","effect","signed_by"} and value["signed_by"] == "v4.grant_request" and value["primary"] == primary(value)
    if channel == "proposal_approval": return set(value) == {"primary","approval_available","reason_key"} and value["primary"] == "unverifiable" and value["approval_available"] is False
    return False
def valid_copy(copy):
    if not isinstance(copy,list) or len(copy) < 10: return False
    seen = set()
    for entry in copy:
        if not isinstance(entry,dict) or set(entry) != {"key","vi","en","surface","announcement","parameters"} or not isinstance(entry["vi"],str) or not entry["vi"] or not isinstance(entry["en"],str) or not entry["en"] or entry["surface"] != "shared" or entry["key"] in seen: return False
        seen.add(entry["key"])
    return True
def vector(name): return next(value for value in C["positive_vectors"] if value["name"] == name)
def mutated(fixture):
    base = json.loads(json.dumps(vector("local_approval_unicode")["value"])); mutation = fixture["mutation"]
    if mutation == "response_digest_mismatch": return "digest", (base,{"decision":"approve_once","command_sha256":"0"*64})
    if mutation == "primary_mislabelled":
        grant = json.loads(json.dumps(vector("grant_approval_evidence")["value"])); grant["primary"] = "command"; return "grant_approval",grant
    if mutation == "fractional_version": return "raw", canonical(base).replace(b'"version":1',b'"version":1.0')
    if mutation == "command_bytes": base["command"] = "x" * fixture["count"]
    elif mutation == "context_add": base["context_sources"][0][fixture["field"]] = "2026-08-08"
    elif mutation == "bad_source_app_id": base["context_sources"][0]["source_app_id"] = "Moon"
    elif mutation == "invalid_timestamp": base["context_sources"][0]["recorded_at"] = "2026-08-09TNOPE"
    elif mutation == "add": base[fixture["field"]] = "/Users/minh/private.txt" if fixture["field"] == "path" else "h_RmlsZUhhbmRsZTAx" if fixture["field"] == "handle" else "selection-01"
    elif mutation == "empty_copy_en":
        copy = json.loads(json.dumps(C["copy"])); copy[0]["en"] = ""; return "copy",copy
    return "local_approval_request",base
def main():
    actual = hashlib.sha256(BYTES).hexdigest()
    if actual != (ROOT / "PINNED-SHA256").read_text().strip(): fail("hash")
    if C["derives_from"]["sha256"] != (ROOT / "../v4/PINNED-SHA256").read_text().strip(): fail("cross-pin")
    if len(C["positive_vectors"]) != 4 or len(C["negative_vectors"]) != 11: fail("counts")
    if not valid_copy(C["copy"]): fail("copy")
    for item in C["positive_vectors"]:
        if not valid(item["channel"],item["value"]): fail(item["name"])
        print("PASS",item["name"])
    for item in C["negative_vectors"]:
        kind,value = mutated(item)
        if kind == "copy": rejected = not valid_copy(value)
        elif kind == "digest": rejected = digest(value[0]["command"]) != value[1]["command_sha256"]
        elif kind == "raw":
            try: strict_loads(value); rejected = False
            except Exception: rejected = True
        else: rejected = not valid(kind,value)
        if not rejected: fail(item["name"])
        print("PASS rejects",item["name"])
    vi = sum(isinstance(item.get("vi"),str) and bool(item["vi"]) for item in C["copy"])
    en = sum(isinstance(item.get("en"),str) and bool(item["en"]) for item in C["copy"])
    shared = sum(item.get("surface") == "shared" for item in C["copy"])
    print(f"PASS copy vi={vi} en={en} shared={shared}")
    print(f"APPROVAL_SURFACE_CONTRACT_PY_OK positive=4 negative=11 sha256={actual}")
if "--message-stdin" in sys.argv:
    raw = sys.stdin.buffer.read(); value = strict_loads(raw); channel = "local_approval_request" if "profile" in value else "local_approval_response"
    if not valid(channel,value): fail("schema")
    print("PASS message",hashlib.sha256(raw).hexdigest())
elif "--emit-vector" in sys.argv: sys.stdout.buffer.write(canonical(vector(sys.argv[sys.argv.index("--emit-vector")+1])["value"]))
elif "--emit-command-sha256" in sys.argv: print("PASS command_sha256",digest(vector(sys.argv[sys.argv.index("--emit-command-sha256")+1])["value"]["command"]))
else: main()
