#!/usr/bin/env python3
"""Cross-language verifier for Atum action canonical-JSON vectors."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
from typing import Any


VECTORS_PATH = Path(__file__).with_name("action-canonicalization.json")


def has_lone_surrogate(value: str) -> bool:
    index = 0
    while index < len(value):
        code = ord(value[index])
        if 0xD800 <= code <= 0xDBFF:
            if index + 1 >= len(value) or not 0xDC00 <= ord(value[index + 1]) <= 0xDFFF:
                return True
            index += 2
            continue
        if 0xDC00 <= code <= 0xDFFF:
            return True
        index += 1
    return False


def validate(value: Any, depth: int = 0) -> None:
    if depth > 32:
        raise ValueError("depth")
    if value is None or isinstance(value, bool):
        return
    if isinstance(value, str):
        if has_lone_surrogate(value):
            raise ValueError("lone surrogate")
        return
    if isinstance(value, int):
        return
    if isinstance(value, float):
        if value != value or value in (float("inf"), float("-inf")):
            raise ValueError("non-finite number")
        return
    if isinstance(value, list):
        for nested in value:
            validate(nested, depth + 1)
        return
    if isinstance(value, dict):
        for key, nested in value.items():
            if not isinstance(key, str) or not 1 <= len(key) <= 100:
                raise ValueError("key")
            if key in {"__proto__", "constructor", "prototype"} or has_lone_surrogate(key):
                raise ValueError("unsafe key")
            validate(nested, depth + 1)
        return
    raise ValueError("non-JSON value")


def canonicalize(value: Any) -> str:
    validate(value)
    if isinstance(value, dict):
        pieces = []
        for key in sorted(value):
            pieces.append(f"{json.dumps(key, ensure_ascii=False)}:{canonicalize(value[key])}")
        return "{" + ",".join(pieces) + "}"
    if isinstance(value, list):
        return "[" + ",".join(canonicalize(item) for item in value) + "]"
    if isinstance(value, float) and value == 0:
        return "0"
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def main() -> None:
    document = json.loads(VECTORS_PATH.read_text(encoding="utf-8"))
    assert document["profile"] == "atum.action-canonical-json/1"
    for vector in document["vectors"]:
        try:
            encoded = canonicalize(vector["value"])
        except ValueError:
            if vector["valid"]:
                raise AssertionError(f"{vector['name']}: rejected valid vector")
            continue
        if not vector["valid"]:
            raise AssertionError(f"{vector['name']}: accepted invalid vector")
        if encoded != vector["canonical"]:
            raise AssertionError(f"{vector['name']}: canonical bytes differ")
        digest = hashlib.sha256(encoded.encode("utf-8")).hexdigest()
        if digest != vector["sha256"]:
            raise AssertionError(f"{vector['name']}: SHA-256 differs")
    print(f"ACTION_CANONICAL_JSON_OK vectors={len(document['vectors'])}")


if __name__ == "__main__":
    main()
