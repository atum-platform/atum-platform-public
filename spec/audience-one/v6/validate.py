#!/usr/bin/env python3
import datetime, hashlib, json, pathlib, re, sys, unicodedata

ROOT = pathlib.Path(__file__).resolve().parent
BYTES = (ROOT / "turn-memory-contract.json").read_bytes()
CONTRACT = json.loads(BYTES)
SAFE = 9_007_199_254_740_991
UUID = re.compile(r"(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[1-8][0-9A-Fa-f]{3}-[89ABab][0-9A-Fa-f]{3}-[0-9A-Fa-f]{12}|00000000-0000-0000-0000-000000000000|ffffffff-ffff-ffff-ffff-ffffffffffff)\Z")
SUBJECT = re.compile(r"ps_[A-Za-z0-9_-]{8,128}\Z")
RFC3339 = re.compile(r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z")

def fail(message): raise AssertionError(message)
def canonical(value):
    def nfc(item):
        if isinstance(item, str): return unicodedata.normalize("NFC", item)
        if isinstance(item, list): return [nfc(child) for child in item]
        if isinstance(item, dict):
            result = {}
            for key, child in item.items():
                normalized = unicodedata.normalize("NFC", key)
                if normalized in result: fail("keys collide after NFC")
                result[normalized] = nfc(child)
            return result
        if isinstance(item, bool) or item is None: return item
        if isinstance(item, int) and abs(item) <= SAFE: return item
        fail("non-canonical JSON value")
    return json.dumps(nfc(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
def strict_loads(raw):
    if raw.startswith(b"\xef\xbb\xbf"): fail("BOM")
    def pairs(values):
        result = {}
        for key, value in values:
            if key in result: fail("duplicate key")
            result[key] = value
        return result
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=pairs)
    if canonical(value) != raw: fail("not canonical")
    return value
def exact(value, fields): return isinstance(value, dict) and set(value) == set(fields)
def uuid(value): return isinstance(value, str) and UUID.fullmatch(value) is not None
def integer(value, minimum=0): return isinstance(value, int) and not isinstance(value, bool) and minimum <= value <= SAFE
def timestamp(value):
    if not isinstance(value, str) or RFC3339.fullmatch(value) is None: return False
    try: datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError: return False
    return True

def valid_entry(value):
    if not exact(value, {"entry_id","content","category","sensitivity","source","grant_version"}): return False
    if not uuid(value["entry_id"]) or not isinstance(value["content"], str) or not 1 <= len(value["content"]) <= 2000: return False
    if value["category"] not in {"life_event","relationship","concern","health"}: return False
    if value["sensitivity"] not in {"normal","sensitive"}: return False
    if value["category"] in {"health","concern"} and value["sensitivity"] != "sensitive": return False
    source = value["source"]
    return exact(source,{"specialist","kind","date"}) and isinstance(source["specialist"],str) and 1 <= len(source["specialist"]) <= 63 and source["kind"] in {"inferred","user_stated"} and isinstance(source["date"],str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}",source["date"]) is not None and integer(value["grant_version"],1)
def valid_memory(value):
    if not exact(value,{"state","context_id","entries"}) or not uuid(value["context_id"]) or not isinstance(value["entries"],list): return False
    if value["state"] == "not_supplied": return len(value["entries"]) == 0
    if value["state"] != "supplied" or not 1 <= len(value["entries"]) <= 8 or not all(valid_entry(item) for item in value["entries"]): return False
    ids = [item["entry_id"] for item in value["entries"]]
    return len(set(ids)) == len(ids) and len(canonical(value["entries"])) <= 16384
def valid_turn(value):
    if not exact(value,{"profile","turn_id","conversation_id","subject","message","context"}) or value["profile"] != "atum.turn-memory/1" or not uuid(value["turn_id"]) or not uuid(value["conversation_id"]): return False
    subject = value["subject"]
    if not exact(subject,{"subject_id","installation_id","locale","display_name"}) or not isinstance(subject["subject_id"],str) or SUBJECT.fullmatch(subject["subject_id"]) is None or not uuid(subject["installation_id"]): return False
    if not isinstance(subject["locale"],str) or not 2 <= len(subject["locale"]) <= 35 or not isinstance(subject["display_name"],str) or not 1 <= len(subject["display_name"]) <= 200: return False
    message = value["message"]
    if not exact(message,{"text","attachments"}) or not isinstance(message["text"],str) or not 1 <= len(message["text"]) <= 20000 or message["attachments"] != []: return False
    context = value["context"]
    if not exact(context,{"channel","client","capabilities","memory","handoff"}) or context["channel"] != "atum" or context["client"] not in {"web","desktop","mobile"} or context["handoff"] is not None: return False
    capabilities = context["capabilities"]
    return exact(capabilities,{"version","enabled"}) and capabilities["version"] == 1 and isinstance(capabilities["enabled"],list) and len(capabilities["enabled"]) <= 32 and valid_memory(context["memory"])
def valid_host(value):
    fields = {"turn_id","app_id","outcome","attempted","selected_entry_ids","grant_versions","recorded_at"}
    if not exact(value,fields) or not uuid(value["turn_id"]) or not uuid(value["app_id"]) or value["outcome"] not in {"supplied","granted_empty","not_authorized","revoked","changed_during_turn"} or not isinstance(value["attempted"],bool) or not timestamp(value["recorded_at"]): return False
    ids, versions = value["selected_entry_ids"], value["grant_versions"]
    if not isinstance(ids,list) or not isinstance(versions,list) or len(ids) != len(versions) or len(ids) > 8 or len(set(ids)) != len(ids) or not all(uuid(item) for item in ids) or not all(integer(item,1) for item in versions): return False
    return (value["outcome"] in {"supplied","changed_during_turn"}) == (len(ids) > 0)
def valid(channel,value): return valid_turn(value) if channel == "turn_request" else channel == "host_decision" and valid_host(value)
def vector(name): return next(item for item in CONTRACT["positive_vectors"] if item["name"] == name)
def mutated(fixture):
    original = vector(fixture["base"]); value = json.loads(json.dumps(original["value"])); memory = value.get("context",{}).get("memory"); entries = memory.get("entries") if memory else None; mutation = fixture["mutation"]
    if mutation == "subject_id": value["subject"]["subject_id"] = fixture["value"]
    elif mutation == "category": entries[0]["category"] = fixture["value"]
    elif mutation == "sensitivity": entries[0]["sensitivity"] = fixture["value"]
    elif mutation == "memory_add": memory[fixture["field"]] = fixture["value"]
    elif mutation == "copy_entry": memory["entries"] = [json.loads(json.dumps(vector("turn_supplied_health")["value"]["context"]["memory"]["entries"][0]))]
    elif mutation == "entries_empty": memory["entries"] = []
    elif mutation == "entries_repeat": memory["entries"] = [entries[0]] * fixture["count"]
    elif mutation in {"entries_distinct","large_entries"}:
        count = fixture.get("count",8); memory["entries"] = []
        for index in range(count):
            item = dict(entries[0]); item["entry_id"] = f"00000000-0000-4000-8000-{index:012d}"
            if mutation == "large_entries": item["content"] = "x" * 2000
            memory["entries"].append(item)
    elif mutation == "profile": value["profile"] = fixture["value"]
    elif mutation == "grant_versions_empty": value["grant_versions"] = []
    elif mutation == "recorded_at": value["recorded_at"] = fixture["value"]
    elif mutation == "context_add": value["context"][fixture["field"]] = {"outcome":"revoked"}
    elif mutation == "raw_fractional": return original["channel"],value,canonical(value).replace(b'"grant_version":3',b'"grant_version":3.0')
    else: fail(f"unknown mutation {mutation}")
    return original["channel"],value,None

def verify():
    actual = hashlib.sha256(BYTES).hexdigest(); pin = (ROOT / "PINNED-SHA256").read_text().strip()
    if actual != pin: fail("pin")
    if len(CONTRACT["positive_vectors"]) != 4 or len(CONTRACT["privacy_vectors"]) != 6 or len(CONTRACT["negative_vectors"]) != 16: fail("counts")
    for item in CONTRACT["positive_vectors"]:
        if not valid(item["channel"],item["value"]): fail(item["name"])
        print("PASS",item["name"])
    privacy = [canonical(item["value"]) for item in CONTRACT["privacy_vectors"]]
    if len(set(privacy)) != 1 or not all(valid_memory(item["value"]) for item in CONTRACT["privacy_vectors"]): fail("privacy")
    print(f"PASS privacy_equivalence causes=6 bytes={len(privacy[0])}")
    for fixture in CONTRACT["negative_vectors"]:
        channel,value,raw = mutated(fixture)
        if raw is not None:
            try: strict_loads(raw); rejected = False
            except Exception: rejected = True
        else: rejected = not valid(channel,value)
        if not rejected: fail(fixture["name"] + " accepted")
        print("PASS rejects",fixture["name"])
    print(f"TURN_MEMORY_CONTRACT_PY_OK positive=4 privacy=6 negative=16 sha256={actual}")

if "--message-stdin" in sys.argv:
    raw=sys.stdin.buffer.read(); value=strict_loads(raw); channel="turn_request" if value.get("profile") == "atum.turn-memory/1" else "host_decision"
    if not valid(channel,value): fail("message schema")
    print("PASS message",hashlib.sha256(raw).hexdigest())
elif "--emit-vector" in sys.argv:
    print(canonical(vector(sys.argv[sys.argv.index("--emit-vector")+1])["value"]).decode(),end="")
else: verify()
