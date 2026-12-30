#!/usr/bin/env python3
import base64, hashlib, json, pathlib, re, sys, unicodedata

ROOT = pathlib.Path(__file__).resolve().parent
RAW = (ROOT / "host-status-contract.json").read_bytes()
CONTRACT = json.loads(RAW)
MAX_FRAME = 1024
SAFE = 9_007_199_254_740_991
UUID = re.compile(r"(?!00000000-0000-0000-0000-000000000000\Z)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z")
TOKEN = re.compile(r"[A-Za-z0-9_-]{8,256}\Z")

def fail(message): raise AssertionError(message)
def exact(value, fields): return isinstance(value, dict) and set(value) == set(fields)
def uuid(value): return isinstance(value, str) and UUID.fullmatch(value) is not None
def token(value): return isinstance(value, str) and TOKEN.fullmatch(value) is not None
def canonical(value):
    def normalized(item):
        if isinstance(item, str): return unicodedata.normalize("NFC", item)
        if isinstance(item, list): return [normalized(child) for child in item]
        if isinstance(item, dict):
            result = {}
            for key, child in item.items():
                normalized_key = unicodedata.normalize("NFC", key)
                if normalized_key in result: fail("NFC key collision")
                result[normalized_key] = normalized(child)
            return result
        if item is None or isinstance(item, bool): return item
        if isinstance(item, int) and abs(item) <= SAFE: return item
        fail("noncanonical number")
    return json.dumps(normalized(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()
def strict_loads(raw):
    if len(raw) > MAX_FRAME: fail("frame bound")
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
def valid_snapshot(value):
    if not exact(value, {"pairing", "availability", "status_revision"}): return False
    if value["pairing"] not in ("unpaired", "paired", "revoked") or value["availability"] not in ("online", "offline") or not token(value["status_revision"]): return False
    return value["pairing"] == "paired" or value["availability"] == "offline"
def valid_host_status(value):
    if not exact(value, {"profile", "message_id", "direction", "type", "payload"}) \
        or value["profile"] != "atum.host-status/1" or not uuid(value["message_id"]): return False
    if value["type"] == "host.status.query":
        return value["direction"] == "web_to_native" and exact(value["payload"], set())
    if value["type"] == "host.status.changed":
        return value["direction"] == "native_to_web" and valid_snapshot(value["payload"])
    if value["type"] == "host.status":
        payload = value["payload"]
        if not exact(payload, {"request_id", "pairing", "availability", "status_revision"}) or not uuid(payload["request_id"]): return False
        return valid_snapshot({key: payload[key] for key in ("pairing", "availability", "status_revision")}) and value["direction"] == "native_to_web"
    return False
def valid_app_iframe(value):
    if not exact(value, {"profile", "message_id", "direction", "type", "payload"}) or value["profile"] != "atum.app-iframe/1" or not uuid(value["message_id"]): return False
    if value["type"] == "app.ready": return value["direction"] == "app_to_host" and exact(value["payload"], {"height"}) and type(value["payload"]["height"]) is int and 0 <= value["payload"]["height"] <= 10000
    if value["type"] == "host.appearance": return value["direction"] == "host_to_app" and exact(value["payload"], {"theme", "locale"}) and value["payload"]["theme"] in ("light", "dark") and value["payload"]["locale"] in ("vi", "en")
    return False
def parse_app_iframe(raw):
    value = strict_loads(raw)
    if not valid_app_iframe(value): fail("app iframe schema")
    return value
def release_at_least(current, frozen):
    try:
        left, right = tuple(map(int, current.split("."))), tuple(map(int, frozen.split(".")))
        return len(left) == len(right) == 3 and min(left + right) >= 0 and left >= right
    except (AttributeError, ValueError): return False
def vector(name): return next(item for item in CONTRACT["positive_vectors"] if item["name"] == name)
def mutate(fixture):
    prefix = fixture["mutation"].split("_")[0]
    source = "status_query_web_to_native" if prefix == "query" else "revoked_status_changed_native_to_web" if prefix == "changed" else "paired_offline_status_native_to_web"
    value = json.loads(json.dumps(vector(source)["value"], ensure_ascii=False))
    mutation = fixture["mutation"]
    if mutation in ("query_add_payload", "status_add_payload", "changed_add_payload"): value["payload"][fixture["field"]] = fixture["value"]
    elif mutation in ("query_set_envelope", "status_set_envelope", "changed_set_envelope"): value[fixture["field"]] = fixture["value"]
    elif mutation == "status_set_payload": value["payload"][fixture["field"]] = fixture["value"]
    elif mutation == "revision_length": value["payload"]["status_revision"] = "r" * fixture["count"]
    elif mutation in ("status_pairing_availability", "changed_pairing_availability"):
        value["payload"]["pairing"], value["payload"]["availability"] = fixture["pairing"], fixture["availability"]
    else: fail("unknown mutation")
    return value
def raw_fixture(fixture):
    if "raw_utf8" in fixture: return fixture["raw_utf8"].encode()
    if "raw_base64" in fixture: return base64.b64decode(fixture["raw_base64"], validate=True)
    return None

def validate():
    pin = (ROOT / "PINNED-SHA256").read_text().strip()
    predecessor = (ROOT / "../v9/PINNED-SHA256").read_text().strip()
    host_fs = (ROOT / "../v3/PINNED-SHA256").read_text().strip()
    package = json.loads((ROOT / "../../../packages/protocol/package.json").read_text())
    actual = hashlib.sha256(RAW).hexdigest()
    if actual != pin: fail("hash")
    reuse = CONTRACT["reuses"]["host_fs_vocabulary"]
    if CONTRACT["predecessor"] != {"version":"v9", "sha256":predecessor} or reuse["version"] != "v3" or reuse["profile"] != "atum.audience-one.host-fs/1" or reuse["sha256"] != host_fs or reuse["rules"] != ["canonical_json","uuid","opaque_token","app_iframe_boundary"]: fail("cross pins")
    if (CONTRACT["profile"], CONTRACT["stage"], CONTRACT["protocol_release"]) != ("atum.audience-one.host-status/1", "S1g", "0.7.10") or not release_at_least(package["version"], CONTRACT["protocol_release"]): fail("metadata")
    wire = CONTRACT["wire"]
    if wire["profile"] != "atum.host-status/1" or wire["maximum_frame_bytes"] != MAX_FRAME or wire["transport"] != {"request_prefix":"atum.host-status.request:","response_prefix":"atum.host-status.response:","fences":["trusted_main_frame","same_origin","dedicated_content_world","per_launch_nonce"]} or wire["envelope_fields"] != ["profile","message_id","direction","type","payload"] or wire["forbidden_authority_fields"] != ["path","handle","display_name","installation_id","timestamp","free_text"] or wire["app_iframe_host_status_types_allowed"] != []: fail("wire")
    if [item["type"] for item in wire["message_types"]] != ["host.status.query", "host.status", "host.status.changed"]: fail("types")
    if len(CONTRACT["positive_vectors"]) != 4 or len(CONTRACT["negative_vectors"]) != 32: fail("counts")
    for item in CONTRACT["positive_vectors"]:
        if not valid_host_status(item["value"]): fail(item["name"])
        frame = canonical(item["value"])
        if len(frame) > MAX_FRAME or not valid_host_status(strict_loads(frame)): fail("round trip")
        print("PASS", item["name"])
    for item in CONTRACT["negative_vectors"]:
        if item["channel"] == "app_iframe":
            try:
                parse_app_iframe(canonical(vector(item["source_vector"])["value"])); rejected = False
            except Exception: rejected = True
        else:
            raw = raw_fixture(item)
            if raw is not None:
                try: rejected = not valid_host_status(strict_loads(raw))
                except Exception: rejected = True
            else: rejected = not valid_host_status(mutate(item))
        if not rejected: fail(item["name"] + " accepted")
        print("PASS rejects", item["name"])
    print(f"HOST_STATUS_CONTRACT_PY_OK positive=4 negative=32 sha256={actual}")

if "--app-iframe-stdin" in sys.argv:
    incoming = sys.stdin.buffer.read()
    parse_app_iframe(incoming)
    print("PASS app message", hashlib.sha256(incoming).hexdigest())
elif "--message-stdin" in sys.argv:
    incoming = sys.stdin.buffer.read()
    if not valid_host_status(strict_loads(incoming)): fail("message schema")
    print("PASS message", hashlib.sha256(incoming).hexdigest())
elif "--emit-vector" in sys.argv:
    emitted = canonical(vector(sys.argv[sys.argv.index("--emit-vector") + 1])["value"])
    if len(emitted) > MAX_FRAME: fail("frame bound")
    sys.stdout.buffer.write(emitted)
else: validate()
