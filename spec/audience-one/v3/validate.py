#!/usr/bin/env python3
"""Validate the S1a host/local-FS contract and canonical wire bytes."""

from __future__ import annotations

import base64
import binascii
import hashlib
import json
import re
import sys
import unicodedata
from datetime import datetime
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent
CONTRACT_PATH = ROOT / "host-fs-contract.json"
PIN_PATH = ROOT / "PINNED-SHA256"
HANDLE = re.compile(r"h_[A-Za-z0-9_-]{8,254}\Z")
TOKEN = re.compile(r"[A-Za-z0-9_-]{8,256}\Z")
UUID = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z")
BASE64 = re.compile(r"(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?\Z")
RFC3339 = re.compile(
    r"\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d"
    r"(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\Z"
, re.ASCII)
MESSAGE_TYPE = re.compile(r"[a-z][a-z0-9]*(?:\.[a-z][a-z0-9]*)+\Z")
MAX_SAFE_INTEGER = 9_007_199_254_740_991
ERROR_CODES = {
    "invalid_handle", "not_found", "not_readable", "not_directory", "not_file", "tcc_denied",
    "device_offline", "stale_revision", "payload_too_large", "internal_error",
}


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def obj(value: Any, label: str) -> dict[str, Any]:
    require(type(value) is dict, f"{label} must be an object")
    return value


def arr(value: Any, label: str) -> list[Any]:
    require(type(value) is list, f"{label} must be an array")
    return value


def strings(value: Any, label: str) -> list[str]:
    result = arr(value, label)
    require(all(type(item) is str for item in result), f"{label} must contain strings")
    return result


def reject_duplicate_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


def parse_integer_lexeme(value: str) -> int:
    require(value != "-0", "negative zero is not a canonical integer")
    parsed = int(value)
    require(-MAX_SAFE_INTEGER <= parsed <= MAX_SAFE_INTEGER, "integer exceeds interoperable range")
    return parsed


def reject_non_integer_number(value: str) -> float:
    raise ValueError(f"non-integer JSON number is forbidden: {value}")


def parse_json_document(raw: bytes, *, canonical_numbers: bool = False) -> Any:
    require(not raw.startswith(b"\xef\xbb\xbf"), "UTF-8 BOM is forbidden")
    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError as error:
        raise ValueError("frame is not strict UTF-8") from error
    try:
        options: dict[str, Any] = {
            "object_pairs_hook": reject_duplicate_pairs,
            "parse_constant": lambda value: (_ for _ in ()).throw(ValueError(f"invalid JSON number: {value}")),
        }
        if canonical_numbers:
            options.update(parse_int=parse_integer_lexeme, parse_float=reject_non_integer_number)
        return json.loads(text, **options)
    except json.JSONDecodeError as error:
        raise ValueError("invalid JSON frame") from error


def canonical_value(value: Any) -> Any:
    if type(value) is str:
        require(not any(0xD800 <= ord(character) <= 0xDFFF for character in value),
                "JSON strings must contain Unicode scalar values")
        return unicodedata.normalize("NFC", value)
    if type(value) is list:
        return [canonical_value(item) for item in value]
    if type(value) is dict:
        normalized: dict[str, Any] = {}
        for key, item in value.items():
            require(type(key) is str and not any(0xD800 <= ord(character) <= 0xDFFF for character in key),
                    "JSON object keys must contain Unicode scalar values")
            normalized_key = unicodedata.normalize("NFC", key)
            require(normalized_key not in normalized, "keys collide after NFC normalization")
            normalized[normalized_key] = canonical_value(item)
        return normalized
    require(value is None or type(value) in (bool, int), "canonical JSON permits only integer numerics")
    if type(value) is int:
        require(-MAX_SAFE_INTEGER <= value <= MAX_SAFE_INTEGER, "integer exceeds interoperable range")
    return value


def canonical_json_bytes(value: Any) -> bytes:
    return json.dumps(
        canonical_value(value), ensure_ascii=False, allow_nan=False, sort_keys=True, separators=(",", ":")
    ).encode("utf-8")


def parse_json_frame(raw: bytes) -> Any:
    value = parse_json_document(raw, canonical_numbers=True)
    require(canonical_json_bytes(value) == raw, "frame is not canonical JSON")
    return value


RAW = CONTRACT_PATH.read_bytes()
CONTRACT = obj(parse_json_document(RAW), "contract")
TYPE_SPECS = {
    item["type"]: item
    for item in (obj(value, "message type") for value in arr(obj(CONTRACT["wire"], "wire")["message_types"], "message_types"))
}


def validate_json_integer(value: Any, label: str, minimum: int = 0, maximum: int = MAX_SAFE_INTEGER) -> None:
    require(type(value) is int and minimum <= value <= maximum, f"invalid {label}")


def validate_uuid(value: Any, label: str) -> None:
    require(type(value) is str and UUID.fullmatch(value) is not None, f"invalid {label}")


def validate_token(value: Any, label: str, nullable: bool = False) -> None:
    if nullable and value is None:
        return
    require(type(value) is str and TOKEN.fullmatch(value) is not None, f"invalid {label}")


def validate_handle(value: Any, nullable: bool = False) -> None:
    if nullable and value is None:
        return
    require(type(value) is str and HANDLE.fullmatch(value) is not None, "invalid_handle")


def validate_timestamp(value: Any) -> None:
    require(type(value) is str and RFC3339.fullmatch(value) is not None, "invalid timestamp")
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise ValueError("invalid timestamp") from error
    require(parsed.tzinfo is not None and parsed.utcoffset() is not None, "timestamp requires UTC offset")


def validate_scalar_string(value: Any, label: str, minimum: int = 1, maximum: int = 255) -> None:
    require(type(value) is str and minimum <= len(value) <= maximum
            and not any(0xD800 <= ord(character) <= 0xDFFF for character in value), f"invalid {label}")


def validate_entry(value: Any) -> None:
    entry = obj(value, "entry")
    require(
        set(entry) == {"handle", "parent_handle", "name", "kind", "size_bytes", "modified_at", "readable"},
        "entry fields changed",
    )
    validate_handle(entry["handle"])
    validate_handle(entry["parent_handle"], nullable=True)
    validate_scalar_string(entry["name"], "entry name")
    require(entry["name"] not in (".", "..") and re.search(r"[\x00-\x1f\x7f/\\]", entry["name"]) is None,
            "invalid entry name")
    require(type(entry["kind"]) is str and entry["kind"] in ("directory", "file", "symlink"), "invalid entry kind")
    if entry["size_bytes"] is not None:
        validate_json_integer(entry["size_bytes"], "entry size")
    validate_timestamp(entry["modified_at"])
    require(type(entry["readable"]) is bool, "invalid readable flag")


def validate_host_message(value: Any) -> dict[str, Any]:
    message = obj(value, "message")
    require(set(message) == {"profile", "message_id", "direction", "type", "payload"}, "message fields changed")
    require(message["profile"] == "atum.host-fs/1", "unexpected wire profile")
    validate_uuid(message["message_id"], "message id")
    require(type(message["type"]) is str, "invalid message type")
    spec = TYPE_SPECS.get(message["type"])
    require(spec is not None and message["direction"] == spec["direction"], "unknown type or direction")
    payload = obj(message["payload"], "payload")
    require(set(payload) == set(spec["payload"]), f"{message['type']} payload fields changed")

    for key in ("parent_handle", "file_handle", "root_handle", "removed_handle"):
        if key in payload:
            validate_handle(payload[key], nullable=key != "file_handle")
    for key in ("revision", "cursor", "next_cursor", "since_revision", "subscription_id", "selection_ref"):
        if key in payload:
            validate_token(payload[key], key, nullable=key in ("cursor", "next_cursor", "since_revision"))
    if "request_id" in payload:
        validate_uuid(payload["request_id"], "request id")
    if "handles" in payload:
        handles = arr(payload["handles"], "handles")
        require(len(handles) <= 256 and len(handles) == len(set(map(repr, handles))), "invalid selection")
        for handle in handles:
            validate_handle(handle)
    if "entries" in payload:
        entries = arr(payload["entries"], "entries")
        require(len(entries) <= (1000 if message["type"] == "host.fs.enumerated" else 256), "too many entries")
        for entry in entries:
            validate_entry(entry)
    if payload.get("entry") is not None:
        validate_entry(payload["entry"])

    if message["type"] == "host.fs.read":
        validate_json_integer(payload["offset_bytes"], "offset")
        validate_json_integer(payload["length_bytes"], "length", minimum=1, maximum=1_048_576)
    elif message["type"] == "host.fs.content":
        validate_json_integer(payload["offset_bytes"], "content offset")
        content = payload["content_base64"]
        require(type(content) is str and len(content) <= 1_398_104 and BASE64.fullmatch(content) is not None,
                "invalid base64")
        try:
            base64.b64decode(content, validate=True)
        except (binascii.Error, ValueError) as error:
            raise ValueError("invalid base64") from error
        require(type(payload["eof"]) is bool, "invalid eof flag")
        validate_scalar_string(payload["mime_type"], "mime type")
    elif message["type"] == "host.fs.changed":
        require(type(payload["change"]) is str and payload["change"] in ("created", "updated", "removed", "resync_required"),
                "invalid change")
        if payload["change"] == "removed":
            require(payload["removed_handle"] is not None and payload["entry"] is None, "invalid removed change")
        elif payload["change"] in ("created", "updated"):
            require(payload["entry"] is not None and payload["removed_handle"] is None, "invalid entry change")
        else:
            require(payload["entry"] is None and payload["removed_handle"] is None, "invalid resync change")
    elif message["type"] == "host.fs.error":
        require(type(payload["code"]) is str and payload["code"] in ERROR_CODES, "invalid error code")
        require(type(payload["retryable"]) is bool, "invalid retryable flag")
    return message


def validate_app_message(value: Any) -> dict[str, Any]:
    message = obj(value, "app message")
    require(set(message) == {"profile", "message_id", "direction", "type", "payload"}, "app message fields changed")
    require(message["profile"] == "atum.app-iframe/1", "invalid app envelope")
    validate_uuid(message["message_id"], "message id")
    require(type(message["type"]) is str and MESSAGE_TYPE.fullmatch(message["type"]) is not None, "invalid app type")
    payload = obj(message["payload"], "app payload")
    if message["type"] == "app.ready":
        require(message["direction"] == "app_to_host" and set(payload) == {"height"}, "invalid app.ready shape")
        validate_json_integer(payload["height"], "height", maximum=10_000)
    elif message["type"] == "host.appearance":
        require(message["direction"] == "host_to_app" and set(payload) == {"theme", "locale"},
                "invalid host.appearance shape")
        require(type(payload["theme"]) is str and payload["theme"] in ("light", "dark"), "invalid theme")
        require(type(payload["locale"]) is str and payload["locale"] in ("vi", "en"), "invalid locale")
    else:
        raise ValueError("app message type is not allowed")
    return message


def native_response() -> dict[str, Any]:
    for vector in arr(CONTRACT["positive_vectors"], "positive_vectors"):
        item = obj(vector, "positive vector")
        if item["name"] == "enumerated_unicode_native_to_web":
            return validate_host_message(item["value"])
    raise ValueError("native seam response missing")


def workspace_tools(app_claims: list[str], pairing_state: str) -> list[str]:
    require(pairing_state in ("unpaired", "paired_online", "paired_offline", "revoked"), "invalid pairing state")
    result = list(dict.fromkeys(claim for claim in app_claims if claim in ("viewer", "files")))
    if pairing_state in ("paired_online", "paired_offline"):
        result.append("local_files")
    return result


def scalar_fixture_value(unit: str, scalar_length: int) -> str:
    require(len(unit) > 0, "Unicode scalar fixture unit must not be empty")
    repetitions, remainder = divmod(scalar_length, len(unit))
    value = unit * repetitions + unit[:remainder]
    require(len(value) == scalar_length, "Unicode scalar fixture generation failed")
    return value


def validate_unicode_scalar_fixtures() -> None:
    fixtures = arr(CONTRACT["unicode_scalar_fixtures"], "unicode_scalar_fixtures")
    for raw_fixture in fixtures:
        fixture = obj(raw_fixture, "Unicode scalar fixture")
        require(set(fixture) == {"form", "unit", "unit_scalars", "accepted_length", "rejected_length"},
                "Unicode scalar fixture fields changed")
        form = fixture["form"]
        unit = fixture["unit"]
        require(type(unit) is str and type(form) is str, "invalid Unicode scalar fixture")
        validate_json_integer(fixture["unit_scalars"], "unit scalar count", minimum=1)
        require(len(unit) == fixture["unit_scalars"], f"{form} unit scalar count changed")
        require(fixture["accepted_length"] == 255 and fixture["rejected_length"] == 256,
                f"{form} boundary lengths changed")
        if form in ("NFC", "NFD"):
            require(unicodedata.is_normalized(form, unit), f"{form} fixture unit is not {form}")
        elif form == "astral":
            require(any(ord(character) > 0xFFFF for character in unit), "astral fixture lacks an astral scalar")
        else:
            raise ValueError(f"unknown Unicode scalar fixture form: {form}")

        entry = {
            "handle": "h_Rml4dHVyZTAx",
            "parent_handle": None,
            "name": scalar_fixture_value(unit, fixture["accepted_length"]),
            "kind": "file",
            "size_bytes": 0,
            "modified_at": "2026-08-08T12:00:00Z",
            "readable": True,
        }
        validate_entry(entry)
        entry["name"] = scalar_fixture_value(unit, fixture["rejected_length"])
        try:
            validate_entry(entry)
        except ValueError:
            pass
        else:
            raise ValueError(f"{form} 256-scalar entry name was accepted")
        print(f"PASS unicode_scalars {form} accepted=255 rejected=256")


def validate_contract() -> None:
    digest = hashlib.sha256(RAW).hexdigest()
    require(digest == PIN_PATH.read_text(encoding="utf-8").strip(), f"contract hash mismatch: {digest}")
    require(CONTRACT.get("profile") == "atum.audience-one.host-fs/1" and CONTRACT.get("stage") == "S1a"
            and CONTRACT.get("protocol_release") == "0.7.4", "unexpected S1a profile or release")
    canonical = obj(CONTRACT.get("canonical_json"), "canonical_json")
    require(canonical.get("bom_allowed") is False and canonical.get("duplicate_keys_allowed") is False
            and canonical.get("strings") == "NFC"
            and canonical.get("unicode_strings") == "valid Unicode scalar sequences only; unpaired UTF-16 surrogates are forbidden"
            and canonical.get("insignificant_whitespace_allowed") is False,
            "canonical JSON rules changed")
    tools = obj(CONTRACT["workspace_tools"], "workspace_tools")
    require(strings(tools["app"], "app tools") == ["viewer", "files"] and strings(tools["host"], "host tools") == ["local_files"],
            "workspace tool categories changed")
    require(tools["host_presence_source"] == "device_pairing_state_only"
            and tools["app_capability_input_can_change_host_tools"] is False, "HT-1 authority changed")
    iframe = obj(CONTRACT["app_iframe_boundary"], "app_iframe_boundary")
    require(iframe["host_fs_message_types_allowed"] == [] and iframe["local_path_fields_allowed"] == []
            and iframe["host_handles_allowed"] is False and iframe["drag_transfer_allowed"] is False,
            "HT-2 bridge fence changed")
    expected_types = ["host.fs.enumerate", "host.fs.enumerated", "host.fs.read", "host.fs.content", "host.fs.watch",
                      "host.fs.watching", "host.fs.changed", "host.fs.unwatch", "host.fs.unwatched", "host.fs.select",
                      "host.fs.selected", "host.fs.error"]
    require(list(TYPE_SPECS) == expected_types and list(obj(obj(CONTRACT["wire"], "wire")["payload_schemas"],
                                                           "payload_schemas")) == expected_types,
            "message or payload schema set changed")
    validate_unicode_scalar_fixtures()

    positives = arr(CONTRACT["positive_vectors"], "positive_vectors")
    require(len(positives) == 12, "positive fixture count must remain 12")
    for raw_vector in positives:
        vector = obj(raw_vector, "positive vector")
        (validate_host_message if vector["channel"] == "host_fs" else validate_app_message)(vector["value"])
        print(f"PASS {vector['name']}")

    ht1_vectors = arr(CONTRACT["ht1_vectors"], "ht1_vectors")
    require(len(ht1_vectors) == 4, "HT-1 fixture count must remain 4")
    for raw_vector in ht1_vectors:
        vector = obj(raw_vector, "HT-1 vector")
        require(set(vector) == {"name", "app_tools", "pairing_state", "expected_tools"}, "invalid HT-1 vector")
        actual = workspace_tools(strings(vector["app_tools"], "app_tools"), vector["pairing_state"])
        expected = strings(vector["expected_tools"], "expected_tools")
        require(actual == expected, f"{vector['name']} derived {actual} instead of {expected}")
        print(f"PASS HT-1 {vector['name']}")

    negatives = arr(CONTRACT["negative_vectors"], "negative_vectors")
    require(len(negatives) == 39, "adversarial fixture count must remain 39")
    for raw_vector in negatives:
        vector = obj(raw_vector, "negative vector")
        rejected = False
        try:
            if "raw_utf8" in vector:
                parsed = obj(parse_json_frame(vector["raw_utf8"].encode("utf-8")), "negative raw message")
                (validate_app_message if parsed.get("profile") == "atum.app-iframe/1" else validate_host_message)(parsed)
            elif "raw_base64" in vector:
                parsed = obj(parse_json_frame(base64.b64decode(vector["raw_base64"], validate=True)), "negative raw message")
                (validate_app_message if parsed.get("profile") == "atum.app-iframe/1" else validate_host_message)(parsed)
            else:
                value = obj(vector["value"], "negative value")
                (validate_app_message if value.get("profile") == "atum.app-iframe/1" else validate_host_message)(value)
        except (ValueError, TypeError):
            rejected = True
        require(rejected, f"{vector['name']} was accepted")
        print(f"PASS rejects {vector['name']}")
    print(f"HOST_FS_CONTRACT_PY_OK positive={len(positives)} ht1={len(ht1_vectors)} negative={len(negatives)} sha256={digest}")


if __name__ == "__main__":
    if "--message-stdin" in sys.argv:
        wire_bytes = sys.stdin.buffer.read()
        wire_value = obj(parse_json_frame(wire_bytes), "message")
        (validate_app_message if wire_value.get("profile") == "atum.app-iframe/1" else validate_host_message)(wire_value)
        print(f"PASS message {hashlib.sha256(wire_bytes).hexdigest()}")
    elif "--emit-vector" in sys.argv:
        argument_index = sys.argv.index("--emit-vector")
        require(argument_index + 1 < len(sys.argv), "--emit-vector requires a vector name")
        vector_name = sys.argv[argument_index + 1]
        vectors = arr(CONTRACT["positive_vectors"], "positive_vectors")
        vector = next((obj(item, "positive vector") for item in vectors if obj(item, "positive vector").get("name") == vector_name), None)
        require(vector is not None, f"unknown positive vector: {vector_name}")
        value = vector["value"]
        (validate_host_message if vector["channel"] == "host_fs" else validate_app_message)(value)
        sys.stdout.buffer.write(canonical_json_bytes(value))
    elif "--emit-native-response" in sys.argv:
        sys.stdout.buffer.write(canonical_json_bytes(native_response()))
    else:
        validate_contract()
