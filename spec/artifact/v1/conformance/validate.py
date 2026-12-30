#!/usr/bin/env python3
"""Independent validator for the frozen Atum artifact v1 bytes.

Black-box: imports no Atum application code, opens no network socket, and
touches no database. Two layers run over every vector:

  1. JSON Schema 2020-12 (`artifact.schema.json`) — the structural gate.
  2. Runtime rules below — canonical bytes, Unicode normalisation and category
     bans, code-point length, forbidden-authority key scanning, platform
     copy-key impersonation, the state/reference/panel/failure/requirement
     cross-field invariants, and cross-artifact uniqueness.

Both layers are normative.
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
SCHEMA_BYTES = (SPEC / "artifact.schema.json").read_bytes()
VECTOR_BYTES = (ROOT / "vectors.json").read_bytes()
SCHEMA = json.loads(SCHEMA_BYTES)
VECTORS = json.loads(VECTOR_BYTES)
WIRE = VECTORS["wire"]

MAX_DOCUMENT_BYTES = WIRE["maximum_document_bytes"]
SAFE_INTEGER = 9_007_199_254_740_991
FORBIDDEN_KEYS = frozenset(WIRE["forbidden_keys"])
PLATFORM_COPY_KEYS = frozenset(WIRE["platform_authored_copy_keys"])
PLATFORM_COPY_NAMESPACE = re.compile(r"(proposal|execution)\.[a-z_]+\Z")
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
    if not isinstance(value, str):
        return False
    if value != unicodedata.normalize("NFC", value):
        return False
    if not 1 <= len(value) <= maximum:
        return False
    if value != value.strip() or "  " in value or value.strip() == "":
        return False
    if any(unicodedata.category(char) in BANNED_CATEGORIES for char in value):
        return False
    if any(char in BLANK_HOMOGLYPHS for char in value):
        return False
    if value in PLATFORM_COPY_KEYS or PLATFORM_COPY_NAMESPACE.fullmatch(value):
        return False
    return True


def locale_map(value, maximum: int) -> bool:
    if not isinstance(value, dict) or WIRE["required_locale"] not in value:
        return False
    if not 1 <= len(value) <= WIRE["maximum_locales"]:
        return False
    return all(presentation_text(text, maximum) for text in value.values())


def valid_artifact(item) -> bool:
    if not isinstance(item, dict) or set(item) != set(WIRE["artifact_fields"]):
        return False
    presentation = item["presentation"]
    if not locale_map(presentation["title"], WIRE["maximum_title_length"]):
        return False
    if presentation["body"] is not None and not locale_map(presentation["body"], WIRE["maximum_body_length"]):
        return False
    if presentation["cta"] is not None and not locale_map(presentation["cta"], WIRE["maximum_cta_length"]):
        return False

    panel, state = item["panel"], item["state"]
    # P1 intent and view are one decision: `none` carries no view, and any
    # opening intent must name the closed view kind the host will render.
    if (panel["intent"] == "none") != (panel["view"] is None):
        return False

    has_reference = item["reference"] is not None
    has_failure = item["failure"] is not None
    has_requirement = item["requirement"] is not None

    if state == "ready":
        # S1 a ready artifact is fetchable and carries no failure or requirement.
        return has_reference and not has_failure and not has_requirement
    if state == "generating":
        # S2 the resource id is already stable while the bytes are still being written.
        return has_reference and not has_failure and not has_requirement
    if state == "failed":
        # S3 the failure code is mandatory and the panel must not offer to open
        # something that does not exist. The user-visible sentence is authored
        # by the platform from `failure.reason`, never by the app.
        return has_failure and not has_requirement and panel["intent"] == "none"
    # S4 start_required: owed but not yet startable. No reference exists yet, and
    # the requirement names the affordance that starts it.
    return has_requirement and not has_reference and not has_failure and panel["intent"] == "none"


def valid_document(value) -> bool:
    if list(VALIDATOR.iter_errors(value)):
        return False
    if contains_forbidden_key(value):
        return False
    artifacts = value["artifacts"]
    if not all(valid_artifact(item) for item in artifacts):
        return False
    ids = [item["artifact_id"] for item in artifacts]
    if len(ids) != len(set(ids)):
        return False                                    # U1 stable ids are unique
    resources = [(item["kind"], item["reference"]["resource_id"])
                 for item in artifacts if item["reference"] is not None]
    if len(resources) != len(set(resources)):
        return False                                    # U2 one descriptor per (kind, resource)
    return True


def parse_document(raw: bytes):
    value = strict_loads(raw)
    if not valid_document(value):
        fail("artifact schema")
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


def first_with_state(artifacts, state):
    for item in artifacts:
        if item["state"] == state:
            return item
    fail("no artifact in state " + state)


def mutated(item):
    value = clone(item["source_vector"])
    artifacts = value["artifacts"]
    first = artifacts[0]
    mutation, field = item["mutation"], item["field"]
    if mutation == "set_document":
        value[field] = item["value"]
    elif mutation == "set_artifact":
        first[field] = item["value"]
    elif mutation == "delete_artifact_key":
        first.pop(field, None)
    elif mutation == "set_presentation":
        first["presentation"][field] = item["value"]
    elif mutation == "set_title":
        first["presentation"]["title"][field] = item["value"]
    elif mutation == "delete_title_locale":
        first["presentation"]["title"].pop(field, None)
    elif mutation == "set_body":
        first["presentation"]["body"][field] = item["value"]
    elif mutation == "set_cta":
        first["presentation"]["cta"][field] = item["value"]
    elif mutation == "set_panel":
        first["panel"][field] = item["value"]
    elif mutation == "set_panel_pair":
        first["panel"]["intent"], first["panel"]["view"] = item["value"]
    elif mutation == "set_reference":
        first["reference"][field] = item["value"]
    elif mutation == "set_failure":
        first["failure"][field] = item["value"]
    elif mutation == "delete_failure_key":
        first["failure"].pop(field, None)
    elif mutation == "set_generating_failure":
        first_with_state(artifacts, "generating")["failure"] = item["value"]
    elif mutation == "set_start_required_field":
        first_with_state(artifacts, "start_required")[field] = item["value"]
    elif mutation == "duplicate_first_artifact":
        artifacts.append(json.loads(json.dumps(first, ensure_ascii=False)))
    elif mutation == "collide_reference":
        artifacts[1]["kind"] = first["kind"]
        artifacts[1]["reference"]["resource_id"] = first["reference"]["resource_id"]
    elif mutation == "repeat_artifacts":
        copies = []
        for index in range(item["value"]):
            copy = json.loads(json.dumps(first, ensure_ascii=False))
            copy["artifact_id"] = f"art_{index:08d}"
            copy["reference"]["resource_id"] = f"res_{index:08d}"
            copies.append(copy)
        value["artifacts"] = copies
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
        return b'{"profile":"atum.artifact/1",' + canonical[1:]
    if mutation == "indented":
        return json.dumps(value, ensure_ascii=False, sort_keys=True, indent=2).encode("utf-8")
    if mutation == "ascii_escaped":
        return json.dumps(value, ensure_ascii=True, sort_keys=True,
                          separators=(",", ":")).encode("utf-8")
    if mutation == "invalid_utf8":
        return canonical + b"\xff"
    if mutation == "repeat_2048":
        return canonical * 2048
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
        "artifact.schema.json": hashlib.sha256(SCHEMA_BYTES).hexdigest(),
        "conformance/vectors.json": hashlib.sha256(VECTOR_BYTES).hexdigest(),
    }
    if pins != actual:
        fail(f"pinned digests differ: pinned={pins} actual={actual}")
    return actual["conformance/vectors.json"]


def validate() -> int:
    vectors_digest = check_pins()
    Draft202012Validator.check_schema(SCHEMA)
    if VECTORS["profile"] != "atum.artifact.conformance/1" or WIRE["profile"] != "atum.artifact/1":
        fail("profile metadata")
    if WIRE["states"] != ["start_required", "generating", "ready", "failed"]:
        fail("state set must include failed and start_required")
    if WIRE["superseded"]["ArtifactStatus"] != ["generating", "ready"]:
        fail("superseded ArtifactStatus record")
    if WIRE["panel_views"] != ["interactive_view", "document", "image", "file"]:
        fail("panel views must match ResourceViewKindSchema")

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
    print(f"ARTIFACT_V1_OK positive={len(VECTORS['positive_vectors'])} "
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
