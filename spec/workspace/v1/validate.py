#!/usr/bin/env python3
import base64
import hashlib
import json
import pathlib
import re
import sys
import unicodedata
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parent
CONTRACT_BYTES = (ROOT / "workspace-contract.json").read_bytes()
CONTRACT = json.loads(CONTRACT_BYTES)
MAX_FRAME = 16_384
SAFE_INTEGER = 9_007_199_254_740_991
UUID = re.compile(r"(?!00000000-0000-0000-0000-000000000000\Z)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z")
TOKEN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{7,127}\Z")
CODE = re.compile(r"[A-Z][A-Z0-9_]{2,63}\Z")
MIME = re.compile(r"[a-z0-9][a-z0-9!#$&^_.+-]{0,63}/[a-z0-9][a-z0-9!#$&^_.+-]{0,127}\Z")
VERSION = re.compile(r"(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\.(0|[1-9][0-9]{0,5})\Z")
EXPECTED_DIRECTIONS = ["renderer_to_main", "main_to_renderer", "app_to_host", "host_to_app", "adapter_to_host"]
EXPECTED_TYPES = ["workspace.tab.snapshot", "workspace.command", "workspace.intent", "workspace.intent.result", "workspace.task.event", "workspace.error", "tool.adapter.manifest"]
EXPECTED_FORBIDDEN = ["app_id", "source_app_id", "turn_id", "source_turn_id", "conversation_id", "workspace_id", "membership_id", "grant_id", "actor", "actor_id", "owner_id", "provenance", "browser_target_id", "target_id", "cdp_endpoint", "session_id", "credential", "cookie", "filesystem_path", "path"]


def fail(message):
    raise AssertionError(message)


def exact(value, fields):
    return isinstance(value, dict) and set(value) == set(fields) and len(value) == len(fields)


def uuid(value):
    return isinstance(value, str) and UUID.fullmatch(value) is not None


def token(value):
    return isinstance(value, str) and TOKEN.fullmatch(value) is not None


def clean_text(value, maximum=256):
    return isinstance(value, str) and 0 < len(value) <= maximum and value == unicodedata.normalize("NFC", value) \
        and value.strip() != "" and not any(unicodedata.category(char) in ("Cc", "Cf") for char in value)


def normalized(value):
    if isinstance(value, str):
        result = unicodedata.normalize("NFC", value)
        if any(unicodedata.category(char) == "Cs" for char in result):
            fail("surrogate code point")
        return result
    if value is None or isinstance(value, bool):
        return value
    if type(value) is int and abs(value) <= SAFE_INTEGER:
        return value
    if isinstance(value, list):
        return [normalized(item) for item in value]
    if isinstance(value, dict):
        result = {}
        for raw_key, child in value.items():
            key = unicodedata.normalize("NFC", raw_key)
            if key in result:
                fail("NFC key collision")
            result[key] = normalized(child)
        return result
    fail("unsupported JSON value")


def canonical_json(value):
    return json.dumps(normalized(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")


def strict_loads(raw):
    if len(raw) > MAX_FRAME:
        fail("frame bound")
    if raw.startswith(b"\xef\xbb\xbf"):
        fail("BOM")

    def pairs(items):
        result = {}
        for key, value in items:
            if key in result:
                fail("duplicate key")
            result[key] = value
        return result

    def integer(text):
        value = int(text)
        return value if abs(value) <= SAFE_INTEGER else fail("integer")

    try:
        value = json.loads(raw.decode("utf-8", "strict"), object_pairs_hook=pairs, parse_int=integer,
                           parse_float=lambda _: fail("fractional"), parse_constant=lambda _: fail("constant"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        fail("JSON")
    if canonical_json(value) != raw:
        fail("canonical JSON")
    return value


def contains_forbidden_authority(value):
    if isinstance(value, list):
        return any(contains_forbidden_authority(item) for item in value)
    if not isinstance(value, dict):
        return False
    forbidden = CONTRACT["wire"]["forbidden_authority_fields"]
    return any(key in forbidden or contains_forbidden_authority(child) for key, child in value.items())


def ordinary_url(value):
    if not isinstance(value, str) or len(value) > 2048 or value != unicodedata.normalize("NFC", value):
        return False
    if value == "about:blank":
        return True
    if not value.startswith(("http://", "https://")):
        return False
    try:
        parsed = urllib.parse.urlsplit(value)
        _ = parsed.port
        authority = value.split("://", 1)[1].split("/", 1)[0].split("?", 1)[0].split("#", 1)[0]
        return parsed.scheme in ("http", "https") and bool(parsed.hostname) \
            and "@" not in authority and "%" not in authority and "\\" not in authority \
            and parsed.username is None and parsed.password is None
    except ValueError:
        return False


def public_dns_hostname(hostname):
    try:
        host = hostname.encode("idna").decode("ascii").lower().strip("[]").rstrip(".")
    except UnicodeError:
        return False
    if host == "localhost" or host.endswith(".localhost") or host.endswith(".local"):
        return False
    # App-authored v1 URLs use public DNS names. Requiring the final label to
    # start with a letter rejects numeric, octal, and 0x-prefixed IPv4 parts.
    if ":" in host or "." not in host or len(host) > 253:
        return False
    parts = host.split(".")
    label = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")
    return all(label.fullmatch(part) is not None for part in parts) and re.match(r"^[a-z]", parts[-1]) is not None


def app_https_url(value):
    if not isinstance(value, str) or len(value) > 2048 or value != unicodedata.normalize("NFC", value):
        return False
    if not value.startswith("https://"):
        return False
    try:
        parsed = urllib.parse.urlsplit(value)
        _ = parsed.port
        authority = value.split("://", 1)[1].split("/", 1)[0].split("?", 1)[0].split("#", 1)[0]
        return parsed.scheme == "https" and bool(parsed.hostname) and authority.isascii() \
            and "@" not in authority and "%" not in authority and "\\" not in authority \
            and parsed.username is None and parsed.password is None and public_dns_hostname(parsed.hostname)
    except ValueError:
        return False


def valid_error(value):
    return exact(value, ["correlation_id", "code", "stage", "retryable", "message_key"]) \
        and uuid(value["correlation_id"]) and isinstance(value["code"], str) and CODE.fullmatch(value["code"]) is not None \
        and value["stage"] in CONTRACT["contracts"]["error_stages"] and type(value["retryable"]) is bool \
        and clean_text(value["message_key"], 128) and TOKEN.fullmatch(value["message_key"]) is not None


def valid_resource(value):
    return exact(value, ["resource_ref_id", "kind", "title", "mime_type", "version", "origin_label"]) \
        and token(value["resource_ref_id"]) and value["kind"] in CONTRACT["contracts"]["resource_kinds"] \
        and clean_text(value["title"], 256) \
        and (value["mime_type"] is None or isinstance(value["mime_type"], str) and MIME.fullmatch(value["mime_type"]) is not None) \
        and (value["version"] is None or token(value["version"])) \
        and (value["origin_label"] is None or clean_text(value["origin_label"], 64))


def valid_tab(value):
    if not exact(value, ["tab_id", "kind", "title", "position", "resource", "task_id", "browser_url", "dirty", "status", "control"]):
        return False
    if not token(value["tab_id"]) or value["kind"] not in CONTRACT["contracts"]["tab_kinds"] or not clean_text(value["title"], 256) \
            or type(value["position"]) is not int or not 0 <= value["position"] <= 9999 \
            or not (value["resource"] is None or valid_resource(value["resource"])) \
            or not (value["task_id"] is None or token(value["task_id"])) \
            or not (value["browser_url"] is None or ordinary_url(value["browser_url"])) \
            or type(value["dirty"]) is not bool or value["status"] not in CONTRACT["contracts"]["tab_statuses"] \
            or value["control"] not in CONTRACT["contracts"]["control_states"]:
        return False
    if value["kind"] == "document":
        return value["resource"] is not None and value["browser_url"] is None and value["control"] == "none"
    if value["kind"] == "browser":
        return value["resource"] is None and value["browser_url"] is not None and not value["dirty"] and value["control"] != "none"
    return value["resource"] is None and value["browser_url"] is None and not value["dirty"] and value["control"] == "none"


def valid_command(value):
    if not exact(value, ["command_id", "action", "arguments"]) or not uuid(value["command_id"]) or not isinstance(value["arguments"], dict):
        return False
    arguments = value["arguments"]
    if value["action"] in ("open_launcher", "open_files", "reopen_closed"):
        return exact(arguments, [])
    if value["action"] == "open_browser":
        return exact(arguments, ["url"]) and (arguments["url"] is None or ordinary_url(arguments["url"]))
    if value["action"] in ("activate_tab", "close_tab"):
        return exact(arguments, ["tab_id"]) and token(arguments["tab_id"])
    if value["action"] == "reorder_tab":
        return exact(arguments, ["tab_id", "before_tab_id"]) and token(arguments["tab_id"]) \
            and (arguments["before_tab_id"] is None or token(arguments["before_tab_id"]))
    if value["action"] == "open_resource":
        return exact(arguments, ["resource_ref_id"]) and token(arguments["resource_ref_id"])
    return False


def valid_intent(value):
    if not exact(value, ["intent_id", "capability", "input_ref_id", "parameters"]) or not uuid(value["intent_id"]) \
            or value["capability"] not in CONTRACT["contracts"]["intent_capabilities"] \
            or not (value["input_ref_id"] is None or token(value["input_ref_id"])) or not isinstance(value["parameters"], dict):
        return False
    parameters = value["parameters"]
    if value["capability"] == "presentation.open_resource":
        return value["input_ref_id"] is not None and exact(parameters, ["focus"]) and type(parameters["focus"]) is bool
    if value["capability"] == "browser.open":
        return value["input_ref_id"] is None and exact(parameters, ["url", "focus"]) \
            and app_https_url(parameters["url"]) and type(parameters["focus"]) is bool
    return value["input_ref_id"] is not None and exact(parameters, ["adapter_id"]) \
        and (parameters["adapter_id"] is None or token(parameters["adapter_id"]))


def valid_intent_result(value):
    if not exact(value, ["intent_id", "disposition", "task_id", "error"]) or not uuid(value["intent_id"]) \
            or value["disposition"] not in CONTRACT["contracts"]["intent_dispositions"] \
            or not (value["task_id"] is None or token(value["task_id"])) \
            or not (value["error"] is None or valid_error(value["error"])):
        return False
    if value["disposition"] == "denied":
        return value["task_id"] is None and value["error"] is not None
    return value["task_id"] is not None and value["error"] is None


def valid_progress(value):
    return exact(value, ["completed", "total"]) and type(value["completed"]) is int and type(value["total"]) is int \
        and 1 <= value["total"] <= 1_000_000 and 0 <= value["completed"] <= value["total"]


def valid_task_event(value):
    if not exact(value, ["task_id", "intent_id", "state", "stage_code", "progress", "requires_attention", "error"]) \
            or not token(value["task_id"]) or not (value["intent_id"] is None or uuid(value["intent_id"])) \
            or value["state"] not in CONTRACT["contracts"]["task_states"] or not clean_text(value["stage_code"], 128) \
            or TOKEN.fullmatch(value["stage_code"]) is None or not (value["progress"] is None or valid_progress(value["progress"])) \
            or type(value["requires_attention"]) is not bool or not (value["error"] is None or valid_error(value["error"])):
        return False
    if value["requires_attention"] != (value["state"] == "WAITING_USER"):
        return False
    if value["state"] in ("FAILED", "POLICY_DENIED"):
        return value["error"] is not None
    return value["error"] is None


def unique_allowed_strings(value, allowed, validator, maximum):
    return isinstance(value, list) and 0 < len(value) <= maximum and len(value) == len(set(value)) \
        and all(isinstance(item, str) and validator(item) and item in allowed for item in value)


def valid_tool_manifest(value):
    if not exact(value, ["adapter_id", "api_version", "display_name", "resource_kinds", "mime_types", "operations", "supports_offline"]) \
            or not token(value["adapter_id"]) or not isinstance(value["api_version"], str) \
            or VERSION.fullmatch(value["api_version"]) is None or not clean_text(value["display_name"], 64) \
            or type(value["supports_offline"]) is not bool:
        return False
    return unique_allowed_strings(value["resource_kinds"], CONTRACT["contracts"]["tool_resource_kinds"], lambda item: clean_text(item, 32), 8) \
        and isinstance(value["mime_types"], list) and 0 < len(value["mime_types"]) <= 32 \
        and len(value["mime_types"]) == len(set(value["mime_types"])) \
        and all(isinstance(item, str) and MIME.fullmatch(item) is not None for item in value["mime_types"]) \
        and unique_allowed_strings(value["operations"], CONTRACT["contracts"]["tool_operations"], lambda item: clean_text(item, 32), 3) \
        and "open" in value["operations"]


def valid_frame(value):
    if not exact(value, ["profile", "message_id", "direction", "type", "payload"]) \
            or value["profile"] != "atum.workspace/1" or not uuid(value["message_id"]) \
            or contains_forbidden_authority(value):
        return False
    if value["type"] == "workspace.tab.snapshot":
        return value["direction"] == "main_to_renderer" and exact(value["payload"], ["tab"]) and valid_tab(value["payload"]["tab"])
    if value["type"] == "workspace.command":
        return value["direction"] == "renderer_to_main" and valid_command(value["payload"])
    if value["type"] == "workspace.intent":
        return value["direction"] == "app_to_host" and valid_intent(value["payload"])
    if value["type"] == "workspace.intent.result":
        return value["direction"] == "host_to_app" and valid_intent_result(value["payload"])
    if value["type"] == "workspace.task.event":
        return value["direction"] == "main_to_renderer" and valid_task_event(value["payload"])
    if value["type"] == "workspace.error":
        return value["direction"] == "main_to_renderer" and valid_error(value["payload"])
    if value["type"] == "tool.adapter.manifest":
        return value["direction"] == "adapter_to_host" and valid_tool_manifest(value["payload"])
    return False


def vector(name):
    for item in CONTRACT["positive_vectors"]:
        if item["name"] == name:
            return item
    fail("unknown vector " + name)


def mutated(item):
    value = json.loads(json.dumps(vector(item["source_vector"])["value"], ensure_ascii=False))
    targets = {
        "add_payload": value["payload"],
        "add_parameters": value["payload"].get("parameters"),
        "add_arguments": value["payload"].get("arguments"),
        "add_tab": value["payload"].get("tab"),
        "add_resource": value["payload"].get("tab", {}).get("resource"),
        "set_parameter": value["payload"].get("parameters"),
        "set_envelope": value,
        "set_tab": value["payload"].get("tab"),
        "set_payload": value["payload"],
        "set_progress": value["payload"].get("progress"),
    }
    target = targets.get(item["mutation"])
    if not isinstance(target, dict):
        fail("unknown mutation " + item["mutation"])
    target[item["field"]] = item["value"]
    return value


def raw_fixture(item):
    if "raw_utf8" in item:
        return item["raw_utf8"].encode("utf-8")
    if "raw_base64" in item:
        return base64.b64decode(item["raw_base64"], validate=True)
    if "raw_repeat" in item:
        return item["raw_repeat"]["ascii"].encode("ascii") * item["raw_repeat"]["count"]
    return None


def parse_frame(raw):
    value = strict_loads(raw)
    if not valid_frame(value):
        fail("workspace schema")
    return value


def validate():
    actual = hashlib.sha256(CONTRACT_BYTES).hexdigest()
    pin = (ROOT / "PINNED-SHA256").read_text().strip()
    if actual != pin:
        fail("fixture hash")
    if CONTRACT["profile"] != "atum.workspace.contract/1" or CONTRACT["stage"] != "L0":
        fail("metadata")
    wire = CONTRACT["wire"]
    if wire["profile"] != "atum.workspace/1" or wire["maximum_frame_bytes"] != MAX_FRAME \
            or wire["canonical_json"] != "utf8_nfc_sorted_keys_no_bom_no_duplicate_keys_safe_integers_only" \
            or wire["envelope_fields"] != ["profile", "message_id", "direction", "type", "payload"] \
            or wire["directions"] != EXPECTED_DIRECTIONS or wire["message_types"] != EXPECTED_TYPES \
            or wire["forbidden_authority_fields"] != EXPECTED_FORBIDDEN:
        fail("wire metadata")
    if len(CONTRACT["positive_vectors"]) != 14 or len(CONTRACT["negative_vectors"]) != 67:
        fail("vector count")
    for item in CONTRACT["positive_vectors"]:
        if not valid_frame(item["value"]):
            fail(item["name"] + " invalid")
        parse_frame(canonical_json(item["value"]))
        print("PASS", item["name"])
    for item in CONTRACT["negative_vectors"]:
        raw = raw_fixture(item)
        rejected = False
        if raw is not None:
            try:
                parse_frame(raw)
            except Exception:
                rejected = True
        else:
            candidate = mutated(item)
            rejected = not valid_frame(candidate)
        if not rejected:
            fail(item["name"] + " accepted")
        print("PASS rejects", item["name"])
    print(f"WORKSPACE_V1_PY_OK positive={len(CONTRACT['positive_vectors'])} negative={len(CONTRACT['negative_vectors'])} sha256={actual}")


if "--message-stdin" in sys.argv:
    incoming = sys.stdin.buffer.read()
    parse_frame(incoming)
    print("PASS message", hashlib.sha256(incoming).hexdigest())
elif "--emit-vector" in sys.argv:
    index = sys.argv.index("--emit-vector")
    sys.stdout.buffer.write(canonical_json(vector(sys.argv[index + 1])["value"]))
else:
    validate()
