#!/usr/bin/env python3
"""Independent validator for the frozen Atum app-match v1 bytes."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import sys
from pathlib import Path

from jsonschema import Draft202012Validator, FormatChecker


ROOT = Path(__file__).resolve().parent


def decode_base64url(value: str) -> bytes:
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


def main() -> int:
    schema = json.loads((ROOT / "match.schema.json").read_text(encoding="utf-8"))
    vectors = json.loads((ROOT / "vectors.json").read_text(encoding="utf-8"))
    Draft202012Validator.check_schema(schema)
    failures: list[str] = []
    passed = 0

    for case in vectors["hmac_vectors"]:
        key = decode_base64url(case["key_base64url"])
        payload = f"atum.match/v1\0{case['kind']}\0{case['normalized']}".encode()
        actual = base64.urlsafe_b64encode(
            hmac.new(key, payload, hashlib.sha256).digest()
        ).decode().rstrip("=")
        if len(key) != 32 or actual != case["expected"]:
            failures.append(f"{case['name']}: HMAC bytes differ")
        else:
            passed += 1
            print(f"PASS {case['name']}")

    definitions = schema["$defs"]
    checker = FormatChecker()
    for case in vectors["schema_vectors"]:
        validator = Draft202012Validator(
            {"$ref": f"#/$defs/{case['schema']}", "$defs": definitions},
            format_checker=checker,
        )
        valid = not list(validator.iter_errors(case["value"]))
        if valid and case.get("runtime_rule") == "unique_identifier_kinds":
            kinds = [item["kind"] for item in case["value"]["identifiers"]]
            valid = len(kinds) == len(set(kinds))
        if valid != case["valid"]:
            failures.append(f"{case['name']}: validity was {valid}")
        else:
            passed += 1
            print(f"PASS {case['name']}")

    if failures:
        for failure in failures:
            print(f"FAIL {failure}", file=sys.stderr)
        return 1
    print(f"MATCH_V1_OK vectors={passed}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
