#!/usr/bin/env python3
"""Black-box validator for the language-neutral Atum claims v1 contract."""

from __future__ import annotations

import json
import re
import sys
import uuid
from datetime import datetime
from pathlib import Path
from urllib.parse import urldefrag, urlsplit

import yaml
from jsonschema import Draft202012Validator, FormatChecker


ROOT = Path(__file__).resolve().parent.parent
SCHEMA_PATH = ROOT / "claims.schema.json"
VECTORS_PATH = ROOT / "conformance" / "vectors.json"
OPENAPI_PATH = ROOT / "openapi.yaml"


def build_format_checker() -> FormatChecker:
    checker = FormatChecker()

    @checker.checks("uuid", raises=(ValueError, AttributeError))
    def is_uuid(value: object) -> bool:
        return isinstance(value, str) and str(uuid.UUID(value)) == value.lower()

    @checker.checks("date-time", raises=(ValueError, TypeError))
    def is_date_time(value: object) -> bool:
        if not isinstance(value, str):
            return False
        if not re.fullmatch(
            r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})",
            value,
        ):
            return False
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed.tzinfo is not None

    @checker.checks("uri", raises=(ValueError, AttributeError))
    def is_uri(value: object) -> bool:
        if not isinstance(value, str):
            return False
        parsed = urlsplit(value)
        _ = parsed.port
        return bool(
            parsed.scheme
            and parsed.hostname
            and parsed.username is None
            and parsed.password is None
            and not any(character.isspace() for character in value)
        )

    return checker


def load_json(path: Path) -> object:
    with path.open(encoding="utf-8") as source:
        return json.load(source)


def resolve_pointer(document: object, pointer: str) -> object:
    current = document
    if not pointer:
        return current
    if not pointer.startswith("/"):
        raise ValueError(f"unsupported JSON pointer: #{pointer}")
    for raw_part in pointer[1:].split("/"):
        part = raw_part.replace("~1", "/").replace("~0", "~")
        if not isinstance(current, dict) or part not in current:
            raise KeyError(f"unresolved JSON pointer: #{pointer}")
        current = current[part]
    return current


def check_openapi_refs(openapi: object, schema: object) -> list[str]:
    errors: list[str] = []

    def visit(value: object, location: str) -> None:
        if isinstance(value, dict):
            reference = value.get("$ref")
            if isinstance(reference, str) and not reference.startswith("#"):
                file_part, fragment = urldefrag(reference)
                if file_part != "./claims.schema.json":
                    errors.append(f"{location}: unsupported external reference {reference}")
                else:
                    try:
                        resolve_pointer(schema, fragment)
                    except (KeyError, ValueError) as error:
                        errors.append(f"{location}: {error}")
            for key, child in value.items():
                visit(child, f"{location}/{key}")
        elif isinstance(value, list):
            for index, child in enumerate(value):
                visit(child, f"{location}/{index}")

    visit(openapi, "openapi")
    return errors


def main() -> int:
    schema = load_json(SCHEMA_PATH)
    vectors = load_json(VECTORS_PATH)
    with OPENAPI_PATH.open(encoding="utf-8") as source:
        openapi = yaml.safe_load(source)

    Draft202012Validator.check_schema(schema)
    if not isinstance(schema, dict) or not isinstance(vectors, dict):
        print("FAIL contract roots must be JSON objects")
        return 1
    if vectors.get("profile") != "atum.claims/1":
        print("FAIL vectors profile is not atum.claims/1")
        return 1
    if not isinstance(openapi, dict) or openapi.get("openapi") != "3.1.0":
        print("FAIL OpenAPI document is not version 3.1.0")
        return 1

    failures: list[str] = check_openapi_refs(openapi, schema)
    required_operations = {
        "claim.create", "claim.inspect", "claim.redeem", "claim.revoke", "claim.redeemed"
    }
    actual_operations: set[str] = set()
    for section_name in ("paths", "webhooks"):
        section = openapi.get(section_name, {})
        if not isinstance(section, dict):
            failures.append(f"OpenAPI {section_name} must be an object")
            continue
        for path_item in section.values():
            if not isinstance(path_item, dict):
                continue
            for operation in path_item.values():
                if isinstance(operation, dict) and isinstance(operation.get("operationId"), str):
                    actual_operations.add(operation["operationId"])
    missing_operations = required_operations - actual_operations
    if missing_operations:
        failures.append(f"OpenAPI missing operations: {sorted(missing_operations)}")

    definitions = schema.get("$defs", {})
    cases = vectors.get("vectors", [])
    runtime_cases = vectors.get("runtime_vectors", [])
    if (
        not isinstance(definitions, dict)
        or not isinstance(cases, list)
        or not isinstance(runtime_cases, list)
    ):
        print("FAIL malformed schema definitions or vectors")
        return 1

    passed = 0
    names: set[str] = set()
    format_checker = build_format_checker()
    for value, format_name in (
        ("not-a-uuid", "uuid"),
        ("not-a-date", "date-time"),
        ("not a uri", "uri"),
    ):
        if format_checker.conforms(value, format_name):
            failures.append(f"format checker dependency unavailable for {format_name}")
    for case in cases:
        if not isinstance(case, dict):
            failures.append("vector is not an object")
            continue
        name = case.get("name")
        schema_name = case.get("schema")
        expected_valid = case.get("valid")
        if not isinstance(name, str) or name in names:
            failures.append(f"invalid or duplicate vector name: {name!r}")
            continue
        names.add(name)
        if schema_name not in definitions:
            failures.append(f"{name}: unknown schema {schema_name!r}")
            continue
        if not isinstance(expected_valid, bool):
            failures.append(f"{name}: valid must be boolean")
            continue

        validator = Draft202012Validator(
            {"$ref": f"#/$defs/{schema_name}", "$defs": definitions},
            format_checker=format_checker,
        )
        errors = sorted(validator.iter_errors(case.get("value")), key=lambda error: list(error.path))
        actual_valid = not errors
        if actual_valid != expected_valid:
            detail = "unexpectedly passed" if actual_valid else "; ".join(error.message for error in errors)
            failures.append(f"{name}: {detail}")
            continue
        passed += 1
        print(f"PASS {name}")

    required_vector_polarity = {
        "ClaimCreateRequest", "ClaimInspectRequest", "ClaimRedeemRequest",
        "ClaimRevokeRequest", "ClaimRedeemedEvent"
    }
    for schema_name in required_vector_polarity:
        polarities = {
            case.get("valid") for case in cases
            if isinstance(case, dict) and case.get("schema") == schema_name
        }
        if polarities != {True, False}:
            failures.append(f"{schema_name}: canonical vectors must include valid and invalid cases")
        wrong_profile_covered = any(
            isinstance(case, dict)
            and case.get("schema") == schema_name
            and case.get("valid") is False
            and isinstance(case.get("value"), dict)
            and case["value"].get("profile") == "atum.claims/2"
            for case in cases
        )
        if not wrong_profile_covered:
            failures.append(f"{schema_name}: missing wrong-profile rejection vector")

    required_runtime_vectors = {
        "redeem rejects claim id not bound to possession nonce",
        "inspect collapses every terminal and unknown claim",
        "lifecycle rejects wrong signed audience",
        "lifecycle replay is idempotent",
    }
    actual_runtime_vectors: set[str] = set()
    for case in runtime_cases:
        if not isinstance(case, dict):
            failures.append("runtime vector is not an object")
            continue
        name = case.get("name")
        if not isinstance(name, str) or name in actual_runtime_vectors:
            failures.append(f"invalid or duplicate runtime vector name: {name!r}")
            continue
        actual_runtime_vectors.add(name)
        if not isinstance(case.get("operation"), str):
            failures.append(f"{name}: runtime vector operation must be a string")
        if not isinstance(case.get("expected"), dict):
            failures.append(f"{name}: runtime vector expected result must be an object")
    missing_runtime_vectors = required_runtime_vectors - actual_runtime_vectors
    if missing_runtime_vectors:
        failures.append(f"missing runtime vectors: {sorted(missing_runtime_vectors)}")

    if failures:
        for failure in failures:
            print(f"FAIL {failure}")
        print(f"NOT CONFORMANT: {passed} passed, {len(failures)} failed")
        return 1

    print(
        f"CONFORMANT: {passed} schema vectors, {len(runtime_cases)} runtime vectors; "
        "JSON Schema and OpenAPI references valid"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
