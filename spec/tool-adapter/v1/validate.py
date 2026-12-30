#!/usr/bin/env python3
import base64
import hashlib
import json
import re
import sys
import unicodedata
from pathlib import Path

ROOT = Path(__file__).parent
BYTES = (ROOT / "tool-adapter-contract.json").read_bytes()
CONTRACT = json.loads(BYTES)
MAX = 16_384
UUID = re.compile(r"^(?!00000000-0000-0000-0000-000000000000$)[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
TOKEN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$")
MIME = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
DIGEST = re.compile(r"^[0-9a-f]{64}$")

def fail(message): raise ValueError(message)
def exact(value, fields): return isinstance(value, dict) and set(value) == set(fields)
def token(value): return isinstance(value, str) and TOKEN.fullmatch(value) is not None
def generation(value): return isinstance(value, int) and not isinstance(value, bool) and 1 <= value <= 1_000_000

def normalized(value):
    if isinstance(value, str):
        result = unicodedata.normalize("NFC", value)
        if any(0xD800 <= ord(ch) <= 0xDFFF for ch in result): fail("surrogate")
        return result
    if value is None or isinstance(value, bool): return value
    if isinstance(value, int):
        if abs(value) > 9_007_199_254_740_991: fail("number")
        return value
    if isinstance(value, float): fail("number")
    if isinstance(value, list): return [normalized(item) for item in value]
    if isinstance(value, dict):
        result = {}
        for raw_key, child in value.items():
            key = unicodedata.normalize("NFC", raw_key)
            if key in result: fail("key collision")
            result[key] = normalized(child)
        return result
    fail("JSON value")

def canonical(value):
    return json.dumps(normalized(value), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()

def strict_loads(raw):
    if len(raw) > MAX: fail("frame bound")
    if raw.startswith(b"\xef\xbb\xbf"): fail("BOM")
    try: text = raw.decode("utf-8")
    except UnicodeDecodeError: fail("UTF-8")
    def pairs(items):
        result = {}
        for key, value in items:
            if key in result: fail("duplicate key")
            result[key] = value
        return result
    try: value = json.loads(text, object_pairs_hook=pairs, parse_float=lambda _: fail("number"))
    except (json.JSONDecodeError, UnicodeDecodeError): fail("JSON")
    if canonical(value) != raw: fail("canonical JSON")
    return value

def contains_forbidden(value):
    if isinstance(value, list): return any(contains_forbidden(item) for item in value)
    if not isinstance(value, dict): return False
    forbidden = CONTRACT["wire"]["forbidden_authority_fields"]
    return any(key in forbidden or contains_forbidden(child) for key, child in value.items())

def valid_error(value):
    return exact(value, ["correlation_id", "code", "retryable", "stage", "message_key", "next_command"]) and UUID.fullmatch(value["correlation_id"]) is not None and value["code"] in CONTRACT["contracts"]["error_codes"] and isinstance(value["retryable"], bool) and value["stage"] in CONTRACT["contracts"]["error_stages"] and token(value["message_key"]) and value["next_command"] in CONTRACT["contracts"]["next_commands"]

def session_generation(value, fields):
    return exact(value, fields) and token(value["session_id"]) and generation(value["generation"])

def valid_payload(kind, direction, item):
    if not isinstance(item, dict): return False
    if kind == "tool.adapter.manifest":
        return direction == "adapter_to_host" and exact(item, ["adapter_id", "adapter_version", "formats", "commands", "supports_recovery"]) and token(item["adapter_id"]) and item["adapter_version"] == "1.0.0" and item["formats"] == [MIME] and item["commands"] == CONTRACT["contracts"]["commands"] and item["supports_recovery"] is True
    if kind == "tool.adapter.probe.request":
        return direction == "host_to_adapter" and exact(item, ["request_id", "adapter_id"]) and token(item["request_id"]) and token(item["adapter_id"])
    if kind == "tool.adapter.probe.result":
        shape = direction == "adapter_to_host" and exact(item, ["request_id", "adapter_id", "adapter_version", "availability", "error"]) and token(item["request_id"]) and token(item["adapter_id"])
        return shape and ((item["availability"] == "available" and item["adapter_version"] == "1.0.0" and item["error"] is None) or (item["availability"] == "unavailable" and item["adapter_version"] is None and valid_error(item["error"])))
    if kind == "tool.adapter.open.request":
        return direction == "host_to_adapter" and session_generation(item, ["request_id", "session_id", "generation", "resource_capability", "source_version", "mime_type", "mode"]) and token(item["request_id"]) and token(item["resource_capability"]) and token(item["source_version"]) and item["mime_type"] == MIME and item["mode"] in ["edit", "read_only"]
    if kind == "tool.adapter.open.result":
        shape = direction == "adapter_to_host" and session_generation(item, ["request_id", "session_id", "generation", "state", "revision", "error"]) and token(item["request_id"])
        return shape and ((item["state"] in ["ready_clean", "read_only"] and token(item["revision"]) and item["error"] is None) or (item["state"] == "failed" and item["revision"] is None and valid_error(item["error"])))
    if kind == "tool.adapter.command.request":
        args = item.get("arguments")
        return direction == "host_to_adapter" and session_generation(item, ["operation_id", "session_id", "generation", "expected_revision", "command", "arguments"]) and token(item["operation_id"]) and token(item["expected_revision"]) and item["command"] in CONTRACT["contracts"]["commands"] and exact(args, ["replacement_text"]) and isinstance(args["replacement_text"], str) and 1 <= len(args["replacement_text"]) <= 4096 and args["replacement_text"] == unicodedata.normalize("NFC", args["replacement_text"])
    if kind == "tool.adapter.command.result":
        shape = direction == "adapter_to_host" and session_generation(item, ["operation_id", "session_id", "generation", "disposition", "base_revision", "result_revision", "error"]) and token(item["operation_id"]) and token(item["base_revision"]) and item["disposition"] in ["applied", "rejected"]
        return shape and ((item["disposition"] == "applied" and token(item["result_revision"]) and item["result_revision"] != item["base_revision"] and item["error"] is None) or (item["disposition"] == "rejected" and item["result_revision"] is None and valid_error(item["error"])))
    if kind == "tool.adapter.save.request":
        return direction == "host_to_adapter" and session_generation(item, ["operation_id", "session_id", "generation", "expected_revision", "destination_capability"]) and token(item["operation_id"]) and token(item["expected_revision"]) and token(item["destination_capability"])
    if kind == "tool.adapter.save.result":
        shape = direction == "adapter_to_host" and session_generation(item, ["operation_id", "session_id", "generation", "phase", "state", "committed_revision", "error"]) and token(item["operation_id"])
        return shape and ((item["phase"] == "working_committed" and item["state"] == "ready_dirty" and token(item["committed_revision"]) and item["error"] is None) or (item["phase"] == "working_commit_failed" and item["state"] == "ready_dirty" and item["committed_revision"] is None and valid_error(item["error"]) and item["error"]["code"] in ["adapter_save_failed", "adapter_rollback_failed"]) or (item["phase"] == "destination_synced" and item["state"] == "ready_clean" and token(item["committed_revision"]) and item["error"] is None) or (item["phase"] == "destination_synced" and item["state"] == "ready_dirty" and token(item["committed_revision"]) and valid_error(item["error"]) and item["error"]["code"] == "adapter_external_sync_conflict"))
    if kind == "tool.adapter.save.callback":
        return direction == "adapter_to_host" and session_generation(item, ["operation_id", "session_id", "generation", "document_key", "lastsave", "forcesave_type", "result_digest"]) and token(item["operation_id"]) and token(item["document_key"]) and token(item["lastsave"]) and item["forcesave_type"] == 1 and isinstance(item["result_digest"], str) and DIGEST.fullmatch(item["result_digest"]) is not None
    if kind == "tool.adapter.export.request":
        return direction == "host_to_adapter" and session_generation(item, ["operation_id", "session_id", "generation", "expected_revision", "format", "destination_capability"]) and token(item["operation_id"]) and token(item["expected_revision"]) and item["format"] == "application/pdf" and token(item["destination_capability"])
    if kind == "tool.adapter.export.result":
        shape = direction == "adapter_to_host" and session_generation(item, ["operation_id", "session_id", "generation", "disposition", "revision", "error"]) and token(item["operation_id"]) and token(item["revision"])
        return shape and ((item["disposition"] == "exported" and item["error"] is None) or (item["disposition"] == "rejected" and valid_error(item["error"])))
    if kind == "tool.adapter.event":
        return direction == "adapter_to_host" and session_generation(item, ["event_id", "session_id", "generation", "sequence", "code"]) and token(item["event_id"]) and isinstance(item["sequence"], int) and not isinstance(item["sequence"], bool) and item["sequence"] >= 1 and item["code"] in CONTRACT["contracts"]["event_codes"]
    if kind in ["tool.adapter.recover.request", "tool.adapter.close.request"]:
        return direction == "host_to_adapter" and session_generation(item, ["request_id", "session_id", "generation"]) and token(item["request_id"])
    if kind == "tool.adapter.recover.result":
        shape = direction == "adapter_to_host" and session_generation(item, ["request_id", "session_id", "generation", "state", "revision", "error"]) and token(item["request_id"])
        return shape and ((item["state"] in ["ready_clean", "ready_dirty"] and token(item["revision"]) and item["error"] is None) or (item["state"] == "failed" and item["revision"] is None and valid_error(item["error"])))
    if kind == "tool.adapter.close.result":
        shape = direction == "adapter_to_host" and session_generation(item, ["request_id", "session_id", "generation", "state", "error"]) and token(item["request_id"])
        return shape and ((item["state"] == "closed" and item["error"] is None) or (item["state"] == "failed" and valid_error(item["error"])))
    return False

def valid_frame(value):
    return exact(value, CONTRACT["wire"]["envelope_fields"]) and not contains_forbidden(value) and value["profile"] == CONTRACT["wire"]["profile"] and UUID.fullmatch(value["message_id"]) is not None and value["direction"] in CONTRACT["wire"]["directions"] and value["type"] in CONTRACT["wire"]["message_types"] and valid_payload(value["type"], value["direction"], value["payload"])

def parse_frame(raw):
    if not valid_frame(strict_loads(raw)): fail("invalid frame")

def vector(name):
    return next(item for item in CONTRACT["positive_vectors"] if item["name"] == name)

def negative_bytes(item):
    if "raw_utf8" in item: return item["raw_utf8"].encode()
    if "raw_base64" in item: return base64.b64decode(item["raw_base64"])
    value = json.loads(json.dumps(vector(item["base"])["value"]))
    if "set" in item:
        parts = item["set"]
        if len(parts) == 2: value[parts[0]] = parts[1]
        else: value[parts[0]][parts[1]] = parts[2]
    else: del value[item["delete"][0]][item["delete"][1]]
    return canonical(value)

def validate():
    expected = (ROOT / "PINNED-SHA256").read_text().strip()
    actual = hashlib.sha256(BYTES).hexdigest()
    if actual != expected: fail("contract digest")
    for item in CONTRACT["positive_vectors"]:
        parse_frame(canonical(item["value"]))
        print("PASS", item["name"])
    for item in CONTRACT["negative_vectors"]:
        raw = negative_bytes(item)
        try: parse_frame(raw)
        except ValueError: print("PASS rejects", item["name"])
        else: fail(item["name"] + " accepted")
    print(f"TOOL_ADAPTER_V1_PY_OK positive={len(CONTRACT['positive_vectors'])} negative={len(CONTRACT['negative_vectors'])} sha256={actual}")

if "--message-stdin" in sys.argv: parse_frame(sys.stdin.buffer.read())
elif "--emit-vector" in sys.argv: sys.stdout.buffer.write(canonical(vector(sys.argv[sys.argv.index("--emit-vector") + 1])["value"]))
elif "--emit-negative" in sys.argv:
    name = sys.argv[sys.argv.index("--emit-negative") + 1]
    try: item = next(candidate for candidate in CONTRACT["negative_vectors"] if candidate["name"] == name)
    except StopIteration: fail("negative " + name)
    sys.stdout.buffer.write(negative_bytes(item))
else: validate()
