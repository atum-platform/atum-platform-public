#!/usr/bin/env python3
"""Independent validator for the frozen Atum affordance v1 bytes.

Black-box: imports no Atum application code, opens no network socket, and
touches no database. Two layers run over every vector:

  1. JSON Schema 2020-12 (`affordance.schema.json`) — the structural gate.
  2. Runtime rules below — the parts a JSON Schema `pattern` cannot express:
     canonical bytes, Unicode normalisation and category bans, code-point
     length, forbidden-authority key scanning, platform copy-key
     impersonation, and cross-field / cross-affordance uniqueness.

Both layers are normative. A certification implementation MUST reject a
document that either layer rejects.
"""

from __future__ import annotations

import hashlib
import json
import pathlib
import re
import sys
import unicodedata

from jsonschema import Draft202012Validator

ROOT = pathlib.Path(__file__).resolve().parent
SPEC = ROOT.parent
SCHEMA_BYTES = (SPEC / "affordance.schema.json").read_bytes()
VECTOR_BYTES = (ROOT / "vectors.json").read_bytes()
SCHEMA = json.loads(SCHEMA_BYTES)
VECTORS = json.loads(VECTOR_BYTES)
WIRE = VECTORS["wire"]

MAX_DOCUMENT_BYTES = WIRE["maximum_document_bytes"]
SAFE_INTEGER = 9_007_199_254_740_991
FORBIDDEN_KEYS = frozenset(WIRE["forbidden_keys"])
PLATFORM_COPY_KEYS = frozenset(WIRE["platform_authored_copy_keys"])
PLATFORM_COPY_NAMESPACE = re.compile(r"(proposal|execution)\.[a-z_]+\Z")
# Hangul fillers and the halfwidth filler render as blank width in most stacks
# and are the standard way to fake padding or an empty label.
BLANK_HOMOGLYPHS = frozenset("ᅠㅤﾠ")
BANNED_CATEGORIES = frozenset(("Cc", "Cf", "Zl", "Zp", "Cs", "Co"))
VALIDATOR = Draft202012Validator(SCHEMA)


class Reject(Exception):
    pass


def fail(message: str) -> None:
    raise Reject(message)


# --------------------------------------------------------------------------
# Canonical bytes
# --------------------------------------------------------------------------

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


def canonical_json(value) -> bytes:
    return json.dumps(normalized(value), ensure_ascii=False, sort_keys=True,
                      separators=(",", ":")).encode("utf-8")


def strict_loads(raw: bytes):
    if len(raw) > MAX_DOCUMENT_BYTES:
        fail("document byte bound")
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
        return value if abs(value) <= SAFE_INTEGER else fail("integer bound")

    try:
        value = json.loads(raw.decode("utf-8", "strict"), object_pairs_hook=pairs,
                           parse_int=integer, parse_float=lambda _: fail("fractional number"),
                           parse_constant=lambda _: fail("JSON constant"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        fail("JSON")
    if canonical_json(value) != raw:
        fail("canonical JSON")
    return value


# --------------------------------------------------------------------------
# Runtime rules
# --------------------------------------------------------------------------

def contains_forbidden_key(value) -> bool:
    if isinstance(value, list):
        return any(contains_forbidden_key(item) for item in value)
    if not isinstance(value, dict):
        return False
    return any(key in FORBIDDEN_KEYS or contains_forbidden_key(child)
               for key, child in value.items())


def presentation_text(value, maximum: int) -> bool:
    """L-rules for every app-published, user-visible string."""
    if not isinstance(value, str):
        return False
    if value != unicodedata.normalize("NFC", value):
        return False                                    # L3 NFC
    if not 1 <= len(value) <= maximum:
        return False                                    # L2 code-point length
    if value != value.strip() or "  " in value or value.strip() == "":
        return False                                    # L4 whitespace hygiene
    if any(unicodedata.category(char) in BANNED_CATEGORIES for char in value):
        return False                                    # L5 invisible/control
    if any(char in BLANK_HOMOGLYPHS for char in value):
        return False                                    # L5 blank homoglyphs
    if value in PLATFORM_COPY_KEYS or PLATFORM_COPY_NAMESPACE.fullmatch(value):
        return False                                    # L9 no copy-key impersonation
    return True


def locale_map(value, maximum: int) -> bool:
    if not isinstance(value, dict) or WIRE["required_locale"] not in value:
        return False                                    # L1 vi is REQUIRED
    if not 1 <= len(value) <= WIRE["maximum_locales"]:
        return False
    return all(presentation_text(text, maximum) for text in value.values())


def valid_affordance(item) -> bool:
    if not isinstance(item, dict) or set(item) != set(WIRE["affordance_fields"]):
        return False
    if not locale_map(item["label"], WIRE["maximum_label_length"]):
        return False
    if item["hint"] is not None and not locale_map(item["hint"], WIRE["maximum_hint_length"]):
        return False
    availability = item["availability"]
    gated = availability["visibility"] != "always"
    if gated != (item["entitlement"] is not None):
        return False                                    # A1 gate/visibility agreement
    if item["emits"]["action_kind"] == item["kind"]:
        return False                                    # A2 affordance class and emitted
        # action class are distinct namespaced identifiers
    return True


def valid_document(value) -> bool:
    if list(VALIDATOR.iter_errors(value)):
        return False
    if contains_forbidden_key(value):
        return False
    affordances = value["affordances"]
    if not all(valid_affordance(item) for item in affordances):
        return False
    for selector in (lambda item: item["id"],
                     lambda item: item["kind"],
                     lambda item: item["emits"]["action_kind"],
                     lambda item: (item["surface"], item["order"])):
        keys = [selector(item) for item in affordances]
        if len(keys) != len(set(keys)):
            return False                                # A3 uniqueness fences
    return True


def parse_document(raw: bytes):
    value = strict_loads(raw)
    if not valid_document(value):
        fail("affordance schema")
    return value


# --------------------------------------------------------------------------
# Vector plumbing
# --------------------------------------------------------------------------

def vector(name: str):
    for item in VECTORS["positive_vectors"]:
        if item["name"] == name:
            return item
    fail("unknown vector " + name)


def clone(name: str):
    return json.loads(json.dumps(vector(name)["value"], ensure_ascii=False))


def mutated(item):
    value = clone(item["source_vector"])
    first = value["affordances"][0]
    mutation, field = item["mutation"], item["field"]
    if mutation == "set_document":
        value[field] = item["value"]
    elif mutation == "set_affordance":
        first[field] = item["value"]
    elif mutation == "delete_affordance_key":
        first.pop(field, None)
    elif mutation == "set_label":
        first["label"][field] = item["value"]
    elif mutation == "set_hint":
        first["hint"][field] = item["value"]
    elif mutation == "delete_label_locale":
        first["label"].pop(field, None)
    elif mutation == "set_emits":
        first["emits"][field] = item["value"]
    elif mutation == "set_entitlement":
        first["entitlement"][field] = item["value"]
    elif mutation == "set_availability":
        first["availability"][field] = item["value"]
    elif mutation == "duplicate_first_affordance":
        value["affordances"].append(json.loads(json.dumps(first, ensure_ascii=False)))
    elif mutation == "collide_order":
        value["affordances"][1]["order"] = first["order"]
    elif mutation == "collide_kind":
        value["affordances"][1]["kind"] = first["kind"]
    elif mutation == "collide_action_kind":
        value["affordances"][1]["emits"]["action_kind"] = first["emits"]["action_kind"]
    elif mutation == "repeat_affordances":
        copies = []
        for index in range(item["value"]):
            copy = json.loads(json.dumps(first, ensure_ascii=False))
            copy["id"] = f"aff_{index:02d}"
            copy["kind"] = f"app.affordance.n{index}"
            copy["emits"]["action_kind"] = f"app.turn.n{index}"
            copy["order"] = index
            copies.append(copy)
        value["affordances"] = copies
    else:
        fail("unknown mutation " + mutation)
    return value


def byte_mutated(item) -> bytes:
    value = clone(item["source_vector"])
    canonical = canonical_json(value)
    mutation = item["byte_mutation"]
    if mutation == "prepend_bom":
        return b"\xef\xbb\xbf" + canonical
    if mutation == "unsorted_keys":
        return json.dumps(value, ensure_ascii=False, sort_keys=False,
                          separators=(",", ":")).encode("utf-8")
    if mutation == "duplicate_profile_key":
        return b'{"profile":"atum.affordance/1",' + canonical[1:]
    if mutation == "indented":
        return json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2).encode("utf-8")
    if mutation == "ascii_escaped":
        return json.dumps(value, ensure_ascii=True, sort_keys=True,
                          separators=(",", ":")).encode("utf-8")
    if mutation == "invalid_utf8":
        return canonical + b"\xff"
    if mutation == "repeat_512":
        return canonical * 512
    fail("unknown byte mutation " + mutation)


def raw_fixture(item):
    if "raw_utf8" in item:
        return item["raw_utf8"].encode("utf-8")
    if "byte_mutation" in item:
        return byte_mutated(item)
    return None


# --------------------------------------------------------------------------

def check_pins() -> str:
    pins = {}
    for line in (SPEC / "PINNED-SHA256").read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        digest, name = line.split(None, 1)
        pins[name.strip()] = digest
    actual = {
        "affordance.schema.json": hashlib.sha256(SCHEMA_BYTES).hexdigest(),
        "conformance/vectors.json": hashlib.sha256(VECTOR_BYTES).hexdigest(),
    }
    if pins != actual:
        fail(f"pinned digests differ: pinned={pins} actual={actual}")
    return actual["conformance/vectors.json"]


def validate() -> int:
    vectors_digest = check_pins()
    Draft202012Validator.check_schema(SCHEMA)
    if VECTORS["profile"] != "atum.affordance.conformance/1" or WIRE["profile"] != "atum.affordance/1":
        fail("profile metadata")
    if WIRE["action_domains"] != ["self", "platform", "outbound", "machine"]:
        fail("action_domain set is closed and must match migration 0029")
    if WIRE["required_locale"] != "vi":
        fail("vi coverage is required")

    failures: list[str] = []
    for item in VECTORS["positive_vectors"]:
        try:
            if not valid_document(item["value"]):
                failures.append(item["name"] + ": rejected")
                continue
            parse_document(canonical_json(item["value"]))
            print("PASS", item["name"])
        except Reject as error:
            failures.append(f"{item['name']}: {error}")

    for item in VECTORS["negative_vectors"]:
        rejected = False
        try:
            raw = raw_fixture(item)
            if raw is not None:
                parse_document(raw)
            else:
                rejected = not valid_document(mutated(item))
        except Exception:
            rejected = True
        if not rejected:
            failures.append(item["name"] + ": accepted")
        else:
            print("PASS rejects", item["name"])

    if failures:
        for failure in failures:
            print("FAIL " + failure, file=sys.stderr)
        return 1
    print(f"AFFORDANCE_V1_OK positive={len(VECTORS['positive_vectors'])} "
          f"negative={len(VECTORS['negative_vectors'])} vectors_sha256={vectors_digest}")
    return 0


if __name__ == "__main__":
    if "--document-stdin" in sys.argv:
        parse_document(sys.stdin.buffer.read())
        print("PASS document")
    elif "--emit-vector" in sys.argv:
        index = sys.argv.index("--emit-vector")
        sys.stdout.buffer.write(canonical_json(vector(sys.argv[index + 1])["value"]))
    else:
        raise SystemExit(validate())
