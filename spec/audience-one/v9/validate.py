#!/usr/bin/env python3
import datetime, hashlib, json, pathlib, re, sys, unicodedata

ROOT = pathlib.Path(__file__).resolve().parent
RAW = (ROOT / "memory-origin-contract.json").read_bytes()
CONTRACT = json.loads(RAW)
SAFE = 9_007_199_254_740_991
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z", re.I)
RFC3339 = re.compile(r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z")

def fail(message): raise AssertionError(message)
def canonical(value):
    def normalized(item):
        if isinstance(item, str): return unicodedata.normalize("NFC", item)
        if isinstance(item, list): return [normalized(child) for child in item]
        if isinstance(item, dict): return {unicodedata.normalize("NFC", key): normalized(child) for key, child in item.items()}
        if item is None or isinstance(item, bool): return item
        if isinstance(item, int) and abs(item) <= SAFE: return item
        fail("noncanonical number")
    return json.dumps(normalized(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
def strict_loads(raw):
    if raw.startswith(b"\xef\xbb\xbf"): fail("BOM")
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result: fail("duplicate key")
            result[key] = value
        return result
    try:
        value = json.loads(raw.decode("utf-8", "strict"), object_pairs_hook=pairs,
                           parse_int=lambda text: int(text) if abs(int(text)) <= SAFE else fail("integer"),
                           parse_float=lambda _: fail("fractional"), parse_constant=lambda _: fail("constant"))
    except (UnicodeDecodeError, json.JSONDecodeError): fail("JSON")
    if canonical(value) != raw: fail("canonical")
    return value
def timestamp(value):
    if not isinstance(value, str) or RFC3339.fullmatch(value) is None: return False
    try: datetime.datetime.fromisoformat(value.replace("Z", "+00:00")); return True
    except ValueError: return False
def uuid(value): return isinstance(value, str) and UUID.fullmatch(value) is not None
def scalar(value, low, high): return isinstance(value, str) and low <= len(value) <= high
def safe_name(value): return scalar(value, 1, 80) and value.strip() != "" and all(unicodedata.category(char) not in ("Cc", "Cf", "Cs") for char in value)
def release_at_least(current, frozen):
    try:
        left, right = tuple(map(int, current.split("."))), tuple(map(int, frozen.split(".")))
        return len(left) == 3 and len(right) == 3 and min(left + right) >= 0 and left >= right
    except (AttributeError, ValueError): return False
def exact(value, fields): return isinstance(value, dict) and set(value) == set(fields)

def valid_owner(value):
    if not exact(value, {"content", "provenance"}) or not scalar(value["content"], 1, 2_000) or value["content"].strip() != value["content"]: return False
    provenance = value["provenance"]
    base = {"source", "source_id", "selected_at"}
    full = base | {"source_app_id", "recorded_at", "source_app_name"}
    if not isinstance(provenance, dict) or set(provenance) not in (base, full): return False
    if provenance["source"] != "owner_memory" or not uuid(provenance["source_id"]) or not timestamp(provenance["selected_at"]): return False
    if set(provenance) == full:
        return uuid(provenance["source_app_id"]) and provenance["source_app_id"] != "00000000-0000-0000-0000-000000000000" \
            and timestamp(provenance["recorded_at"]) and safe_name(provenance["source_app_name"])
    return True

def valid_approval_source(value):
    base = {"source_app_id", "recorded_at"}
    named = base | {"source_app_name"}
    return isinstance(value, dict) and set(value) in (base, named) and uuid(value["source_app_id"]) \
        and value["source_app_id"] != "00000000-0000-0000-0000-000000000000" \
        and timestamp(value["recorded_at"]) and (set(value) == base or safe_name(value["source_app_name"]))
def valid_approval(value):
    fields = {"profile", "version", "job_id", "summary", "command", "context_sources", "locale"}
    if not exact(value, fields) or value["profile"] != "atum.approval-surface/2" or type(value["version"]) is not int or value["version"] != 1: return False
    if not scalar(value["job_id"], 1, 256) or not scalar(value["summary"], 0, 500): return False
    if not isinstance(value["command"], str) or not 1 <= len(value["command"].encode()) <= 65_536: return False
    if value["locale"] not in ("vi-VN", "en-US") or not isinstance(value["context_sources"], list) or len(value["context_sources"]) > 16: return False
    return all(valid_approval_source(source) for source in value["context_sources"])
def valid(schema, value): return valid_owner(value) if schema == "owner_memory_selection" else valid_approval(value) if schema == "local_approval_request" else False
def vector(name): return next(item for item in CONTRACT["positive_vectors"] if item["name"] == name)
def mutate(fixture):
    name = "owner_memory_named_origin" if fixture["schema"] == "owner_memory_selection" else "approval_named_origin"
    value = json.loads(json.dumps(vector(name)["value"], ensure_ascii=False))
    mutation = fixture["mutation"]
    if mutation == "fractional_version": return "raw", canonical(value).replace(b'"version":1', b'"version":1.0')
    if fixture["schema"] == "owner_memory_selection":
        provenance = value["provenance"]
        if mutation == "delete_origin": del provenance[fixture["field"]]
        elif mutation == "add_source_date": provenance["source_date"] = "2026-08-09"
        elif mutation == "set_origin": provenance[fixture["field"]] = fixture["value"]
        elif mutation == "name_scalars": provenance["source_app_name"] = "🌙" * fixture["count"]
    else:
        source = value["context_sources"][0]
        if mutation == "set_approval_name": source["source_app_name"] = fixture["value"]
        elif mutation == "approval_name_scalars": source["source_app_name"] = "🌙" * fixture["count"]
        elif mutation == "set_approval_id": source["source_app_id"] = fixture["value"]
        elif mutation == "add_approval_source_date": source["source_date"] = "2026-08-09"
        elif mutation == "set_profile": value["profile"] = fixture["value"]
    return fixture["schema"], value
def valid_copy(copy):
    expected = {
        "approval.origin_owner": [],
        "approval.origin_named": ["app", "recorded_at"],
        "approval.origin_unknown": ["recorded_at"],
        "approval.origin_scope_note": [],
    }
    if not isinstance(copy, list) or len(copy) != 4 or {item.get("key") for item in copy} != set(expected): return False
    for item in copy:
        if not exact(item, {"key", "vi", "en", "parameters"}) or not scalar(item["vi"], 1, 500) or not scalar(item["en"], 1, 500): return False
        parameters = expected[item["key"]]
        if item["parameters"] != parameters: return False
        if sorted(re.findall(r"{([^{}]+)}", item["vi"])) != sorted(parameters): return False
        if sorted(re.findall(r"{([^{}]+)}", item["en"])) != sorted(parameters): return False
    return True

def validate():
    digest = hashlib.sha256(RAW).hexdigest()
    if digest != (ROOT / "PINNED-SHA256").read_text().strip(): fail("pin")
    if CONTRACT["predecessor"]["sha256"] != (ROOT / "../v8/PINNED-SHA256").read_text().strip(): fail("predecessor")
    if CONTRACT["reuses"]["device_claim"]["sha256"] != (ROOT / "../v2/PINNED-SHA256").read_text().strip(): fail("device pin")
    if CONTRACT["reuses"]["approval_surface"]["sha256"] != (ROOT / "../v5/PINNED-SHA256").read_text().strip(): fail("approval pin")
    package = json.loads((ROOT / "../../../packages/protocol/package.json").read_text())
    if (CONTRACT["profile"], CONTRACT["stage"], CONTRACT["protocol_release"]) != ("atum.audience-one.memory-origin/1", "S1f", "0.7.9") \
        or not release_at_least(package["version"], CONTRACT["protocol_release"]) \
        or CONTRACT["wire"]["profiles"] != ["atum.audience-one/1", "atum.approval-surface/2"] \
        or CONTRACT["supersedes"]["approval_surface"]["profile"] != "atum.approval-surface/1": fail("metadata")
    if len(CONTRACT["positive_vectors"]) != 4 or len(CONTRACT["negative_vectors"]) != 18 or not valid_copy(CONTRACT["copy"]): fail("counts or copy")
    for item in CONTRACT["positive_vectors"]:
        if not valid(item["schema"], item["value"]): fail(item["name"])
        print("PASS", item["name"])
    for item in CONTRACT["negative_vectors"]:
        kind, value = mutate(item)
        if kind == "raw":
            try: strict_loads(value); rejected = False
            except Exception: rejected = True
        else: rejected = not valid(kind, value)
        if not rejected: fail(item["name"] + " accepted")
        print("PASS rejects", item["name"])
    print("PASS copy vi=4 en=4 shared=4")
    print(f"MEMORY_ORIGIN_CONTRACT_PY_OK positive=4 negative=18 sha256={digest}")

if "--message-stdin" in sys.argv:
    frame = sys.stdin.buffer.read(); value = strict_loads(frame); schema = "owner_memory_selection" if "content" in value else "local_approval_request"
    if not valid(schema, value): fail("message schema")
    print("PASS message", hashlib.sha256(frame).hexdigest())
elif "--emit-vector" in sys.argv:
    sys.stdout.buffer.write(canonical(vector(sys.argv[sys.argv.index("--emit-vector") + 1])["value"]))
else: validate()
