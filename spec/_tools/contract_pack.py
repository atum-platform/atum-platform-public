#!/usr/bin/env python3
"""Standard-library checker for Atum data-only contract packs.

A pack is a directory (for example spec/cloud-execution/v1) holding README.md,
contract.json and the fixtures or documents that contract.json declares. The
pack's bytes are pinned by PINNED-SHA256 over the files listed in pack_files.

This checker and contract_pack.mjs implement the same rules independently; the
pack is valid only when both pass. The rules are described in spec/_tools/README.md.

Usage:
  python3 spec/_tools/contract_pack.py <pack-dir> [<pack-dir> ...]
  python3 spec/_tools/contract_pack.py --print-digest <pack-dir>
"""

from __future__ import annotations

import hashlib
import base64
import json
import re
import sys
import unicodedata
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, NoReturn

CATEGORIES = frozenset({
    "type", "missing", "unknown_field", "enum", "const", "bound", "pattern", "normalization",
    "unique", "variant", "forbidden_field", "invariant", "transition",
})
MAX_SAFE = 9007199254740991
NUMBER_START = set("-0123456789")
NUMBER_CHARS = set("0123456789+-.eE")


class PackError(Exception):
    """The pack itself is malformed or does not match its pin."""


def fail(message: str) -> NoReturn:
    raise PackError(message)


# ---------------------------------------------------------------- strict JSON


def load_json(path: Path, name: str) -> Any:
    raw = path.read_bytes()
    if raw.startswith(b"\xef\xbb\xbf"):
        fail(f"{name}: byte order mark")
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        fail(f"{name}: not UTF-8")
    scan_numbers(text, name)

    def pairs(items: list[tuple[str, Any]]) -> dict:
        keys = [key for key, _ in items]
        if len(keys) != len(set(keys)):
            fail(f"{name}: duplicate object key")
        return dict(items)

    def constant(token: str) -> NoReturn:
        fail(f"{name}: non-finite number {token}")

    try:
        value = json.loads(text, object_pairs_hook=pairs, parse_constant=constant)
    except json.JSONDecodeError as error:
        fail(f"{name}: invalid JSON ({error.msg})")
    check_integers(value, name)
    return value


def scan_numbers(text: str, name: str) -> None:
    """Every number in a pack file is an integer written without fraction or exponent."""
    index, length, in_string, escaped = 0, len(text), False, False
    while index < length:
        char = text[index]
        if in_string:
            if escaped:
                escaped = False
            elif char == "\\":
                escaped = True
            elif char == '"':
                in_string = False
            index += 1
            continue
        if char == '"':
            in_string = True
            index += 1
            continue
        if char in NUMBER_START:
            end = index
            while end < length and text[end] in NUMBER_CHARS:
                end += 1
            token = text[index:end]
            if any(mark in token for mark in ".eE"):
                fail(f"{name}: non-integer number {token}")
            index = end
            continue
        index += 1


def check_integers(value: Any, name: str) -> None:
    if isinstance(value, bool) or value is None or isinstance(value, str):
        return
    if isinstance(value, int):
        if abs(value) > MAX_SAFE:
            fail(f"{name}: integer outside the safe range")
        return
    if isinstance(value, float):
        fail(f"{name}: non-integer number")
    if isinstance(value, list):
        for item in value:
            check_integers(item, name)
        return
    if isinstance(value, dict):
        for item in value.values():
            check_integers(item, name)


def canonical(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True)


def same(left: Any, right: Any) -> bool:
    if isinstance(left, bool) != isinstance(right, bool):
        return False
    return canonical(left) == canonical(right)


# ---------------------------------------------------------------- pack digest


def pack_digest(root: Path, files: list[str]) -> str:
    """Length-prefixed path and body of each declared file, in declared (sorted) order."""
    digest = hashlib.sha256()
    for relative in files:
        encoded = relative.encode("utf-8")
        body = (root / relative).read_bytes()
        digest.update(len(encoded).to_bytes(4, "big"))
        digest.update(encoded)
        digest.update(len(body).to_bytes(8, "big"))
        digest.update(body)
    return digest.hexdigest()


def safe_relative(relative: str) -> bool:
    if not relative or relative.startswith("/") or "\\" in relative:
        return False
    parts = relative.split("/")
    return all(part not in ("", ".", "..") for part in parts)


# ---------------------------------------------------------------- schema checks


def check(schema: dict, value: Any, path: str, types: dict, out: list) -> None:
    if "ref" in schema:
        check(types[schema["ref"]], value, path, types, out)
        return
    if "anyOf" in schema:
        for option in schema["anyOf"]:
            trial: list = []
            check(option, value, path, types, trial)
            if not trial:
                return
        out.append(("variant", path))
        return
    if "const" in schema:
        if not same(value, schema["const"]):
            out.append(("const", path))
        return
    if "enum" in schema:
        if not isinstance(value, str) or value not in schema["enum"]:
            out.append(("enum", path))
        return
    kind = schema["type"]
    if kind == "string":
        if not isinstance(value, str):
            out.append(("type", path))
            return
        size = len(value)
        if ("maxEncodedBytes" in schema
                and len(json.dumps(value, ensure_ascii=False)[1:-1].encode("utf-8")) > schema["maxEncodedBytes"]):
            out.append(("bound", path))
        if size < schema.get("min", 0) or ("max" in schema and size > schema["max"]):
            out.append(("bound", path))
        if "notValues" in schema and value in schema["notValues"]:
            out.append(("enum", path))
        if "pattern" in schema and re.fullmatch(schema["pattern"], value) is None:
            out.append(("pattern", path))
        if "normalization" in schema and unicodedata.normalize(schema["normalization"], value) != value:
            out.append(("normalization", path))
    elif kind == "integer":
        if isinstance(value, bool) or not isinstance(value, int):
            out.append(("type", path))
            return
        if ("min" in schema and value < schema["min"]) or ("max" in schema and value > schema["max"]):
            out.append(("bound", path))
    elif kind == "boolean":
        if not isinstance(value, bool):
            out.append(("type", path))
    elif kind == "null":
        if value is not None:
            out.append(("type", path))
    elif kind == "object":
        if not isinstance(value, dict):
            out.append(("type", path))
            return
        if "utf8ByteCount" in schema:
            field, count = schema["utf8ByteCount"]
            if not isinstance(value.get(field), str) or len(value[field].encode("utf-8")) != value.get(count):
                out.append(("bound", path))
        if "instantSpanMs" in schema:
            span = schema["instantSpanMs"]
            try:
                times = [datetime.fromisoformat(value[span[key]].replace("Z", "+00:00"))
                         for key in ("start", "end") if span[key] in value and isinstance(value[span[key]], str)]
                if len(times) == 2:
                    millis = (times[1] - times[0]) // timedelta(milliseconds=1)
                    if not span["min"] <= millis <= span["max"]:
                        out.append(("bound", path))
            except (TypeError, ValueError, OverflowError):
                out.append(("bound", path))
        if (("minProperties" in schema and len(value) < schema["minProperties"])
                or ("maxProperties" in schema and len(value) > schema["maxProperties"])):
            out.append(("bound", path))
        if ("maxEncodedBytes" in schema
                and len(json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8"))
                > schema["maxEncodedBytes"]):
            out.append(("bound", path))
        required, optional = schema.get("required", {}), schema.get("optional", {})
        for key, child in required.items():
            if key not in value:
                out.append(("missing", f"{path}.{key}"))
            else:
                check(child, value[key], f"{path}.{key}", types, out)
        for key, child in optional.items():
            if key in value:
                check(child, value[key], f"{path}.{key}", types, out)
        additional = schema.get("additional", False)
        for key in value:
            if key in required or key in optional:
                continue
            if not additional:
                out.append(("unknown_field", f"{path}.{key}"))
            elif isinstance(additional, dict):
                if "additionalKeys" in schema:
                    check(schema["additionalKeys"], key, f"{path}.{key}#key", types, out)
                check(additional, value[key], f"{path}.{key}", types, out)
    elif kind == "array":
        if not isinstance(value, list):
            out.append(("type", path))
            return
        if len(value) < schema.get("min", 0) or ("max" in schema and len(value) > schema["max"]):
            out.append(("bound", path))
        if ("maxEncodedBytes" in schema
                and len(json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8"))
                > schema["maxEncodedBytes"]):
            out.append(("bound", path))
        if schema.get("unique") and len({canonical(item) for item in value}) != len(value):
            out.append(("unique", path))
        if "prefixItems" in schema:
            for index, item in enumerate(value):
                if index >= len(schema["prefixItems"]):
                    out.append(("bound", f"{path}[{index}]"))
                else:
                    check(schema["prefixItems"][index], item, f"{path}[{index}]", types, out)
        else:
            for index, item in enumerate(value):
                check(schema["items"], item, f"{path}[{index}]", types, out)
    else:
        fail(f"unknown schema type {kind}")


def forbidden(value: Any, names: set, path: str, out: list) -> None:
    if isinstance(value, dict):
        for key, child in value.items():
            if key in names or any(
                "*" in name and re.fullmatch(
                    ".*".join(re.escape(part) for part in name.split("*")), key, re.IGNORECASE | re.DOTALL
                ) for name in names
            ):
                out.append(("forbidden_field", f"{path}.{key}"))
            forbidden(child, names, f"{path}.{key}", out)
    elif isinstance(value, list):
        for index, child in enumerate(value):
            forbidden(child, names, f"{path}[{index}]", out)


MISSING = object()


def lookup(value: Any, dotted: str) -> Any:
    current = value
    for key in (dotted if isinstance(dotted, list) else dotted.split(".")):
        if not isinstance(current, dict) or key not in current:
            return MISSING
        current = current[key]
    return current


def invariants(rules: list, message: str, body: Any, out: list) -> None:
    for rule in rules:
        if rule["message"] != message:
            continue
        when = rule.get("when")
        if when is not None:
            found = lookup(body, when["path"])
            if found is MISSING or not same(found, when["equals"]):
                continue
        op = rule["op"]
        if op == "peer_funded_slice":
            v = lookup(body, rule["left"])
            keys = ("startedAtMs", "expiresAtMs", "computeSeconds", "settlementMarginMs", "hardDeadlineMs")
            valid = isinstance(v, dict) and all(isinstance(v.get(k), int) and not isinstance(v.get(k), bool) for k in keys)
            if valid:
                start, expiry, compute, margin, hard = (v[k] for k in keys)
                valid = (1 <= compute <= 86400 and margin >= 1 and
                         start + compute * 1000 <= MAX_SAFE and start + 7200000 <= MAX_SAFE and
                         expiry <= start + compute * 1000 and hard > start and
                         hard == min(expiry, start + 7200000) - margin)
            if not valid:
                out.append(("invariant", rule["id"]))
        elif op in ("le", "eq"):
            left = lookup(body, rule["left"])
            rights = [lookup(body, item) for item in rule["right"]]
            values = [left, *rights]
            if any(item is MISSING for item in values):
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if any(isinstance(item, bool) or not isinstance(item, int) for item in values):
                out.append(("invariant", rule["id"]))
                continue
            total = sum(rights) + rule.get("offset", 0)
            if (op == "le" and left > total) or (op == "eq" and left != total):
                out.append(("invariant", rule["id"]))
        elif op == "sum_eq":
            lefts = [lookup(body, item) for item in rule["left"]]
            rights = [lookup(body, item) for item in rule["right"]]
            values = [*lefts, *rights]
            if any(item is MISSING for item in values):
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if any(isinstance(item, bool) or not isinstance(item, int) for item in values):
                out.append(("invariant", rule["id"]))
                continue
            left, right = sum(lefts), sum(rights)
            if abs(left) > MAX_SAFE or abs(right) > MAX_SAFE or left != right:
                out.append(("invariant", rule["id"]))
        elif op == "company_board_mutation":
            changes = lookup(body, rule["changes"])
            operation = lookup(body, rule["operation"])
            origin = lookup(body, rule["origin"])
            actor_kind = lookup(body, rule["actorKind"])
            compensates = lookup(body, rule["compensates"])
            completion = lookup(body, rule["completion"])
            marks_done = isinstance(changes, list) and any(
                lookup(change, "field") == "status"
                and lookup(change, "after.field") == "status"
                and lookup(change, "after.value") == "done"
                for change in changes
            )
            if (not isinstance(changes, list) or origin != actor_kind
                    or ((operation == "undo") != (compensates is not None and compensates is not MISSING))
                    or (marks_done != (completion is not None and completion is not MISSING))):
                out.append(("invariant", rule["id"]))
        elif op == "same":
            left, right = lookup(body, rule["left"]), lookup(body, rule["right"])
            if left is MISSING or right is MISSING:
                if rule.get("required") or (rule.get("matchPresence") and left is not right):
                    out.append(("invariant", rule["id"]))
                continue
            if not same(left, right):
                out.append(("invariant", rule["id"]))
        elif op == "requires":
            if lookup(body, rule["left"]) is not MISSING and lookup(body, rule["right"]) is MISSING:
                out.append(("invariant", rule["id"]))
        elif op == "not_same":
            left, right = lookup(body, rule["left"]), lookup(body, rule["right"])
            if left is MISSING or right is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if same(left, right):
                out.append(("invariant", rule["id"]))
        elif op == "prefixed_same":
            left, right = lookup(body, rule["left"]), lookup(body, rule["right"])
            prefix = rule.get("prefix")
            if left is MISSING or right is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if not isinstance(left, str) or not isinstance(right, str) or not isinstance(prefix, str) or left != f"{prefix}{right}":
                out.append(("invariant", rule["id"]))
        elif op == "difference_bounds":
            left, right = lookup(body, rule["left"]), lookup(body, rule["right"])
            if left is MISSING or right is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if (isinstance(left, bool) or isinstance(right, bool)
                    or not isinstance(left, int) or not isinstance(right, int)
                    or abs(left) > MAX_SAFE or abs(right) > MAX_SAFE):
                out.append(("invariant", rule["id"]))
                continue
            diff = left - right
            if (abs(diff) > MAX_SAFE
                    or ("min" in rule and diff < rule["min"])
                    or ("minExclusive" in rule and diff <= rule["minExclusive"])
                    or ("max" in rule and diff > rule["max"])
                    or ("maxExclusive" in rule and diff >= rule["maxExclusive"])):
                out.append(("invariant", rule["id"]))
        elif op == "array_length":
            items = lookup(body, rule["left"])
            if items is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if (not isinstance(items, list)
                    or ("exact" in rule and len(items) != rule["exact"])
                    or ("min" in rule and len(items) < rule["min"])
                    or ("max" in rule and len(items) > rule["max"])):
                out.append(("invariant", rule["id"]))
        elif op == "sorted_unique":
            items = lookup(body, rule["left"])
            if items is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            values = ([lookup(item, rule["element"]) for item in items]
                      if isinstance(items, list) and "element" in rule
                      else items if isinstance(items, list) else [])
            if (not isinstance(items, list) or any(not isinstance(value, str) for value in values)
                    or len(values) != len(set(values))
                    or values != sorted(values, key=lambda value: value.encode("utf-8"))):
                out.append(("invariant", rule["id"]))
        elif op == "count_match":
            items = lookup(body, rule["left"])
            if items is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            if not isinstance(items, list):
                out.append(("invariant", rule["id"]))
                continue
            count = sum(all(same(lookup(item, path), expected) for path, expected in rule["match"].items()) for item in items)
            if count != rule["count"]:
                out.append(("invariant", rule["id"]))
        elif op == "participant_digest":
            company_id = lookup(body, rule["company"])
            kind = lookup(body, rule["kind"])
            participants = lookup(body, rule["participants"])
            output = lookup(body, rule["output"])
            if not isinstance(company_id, str) or not isinstance(kind, str) or not isinstance(participants, list) or not isinstance(output, str):
                out.append(("invariant", rule["id"]))
                continue
            rows = [(lookup(item, rule["member"]), lookup(item, rule["epoch"])) for item in participants]
            if any(not isinstance(member, str) or isinstance(epoch, bool) or not isinstance(epoch, int) for member, epoch in rows):
                out.append(("invariant", rule["id"]))
                continue
            preimage = (f'{rule["prefix"]}\ncompanyId={company_id}\nkind={kind}\n'
                        + ''.join(f'member={member}:{epoch}\n' for member, epoch in rows))
            if hashlib.sha256(preimage.encode("utf-8")).hexdigest() != output:
                out.append(("invariant", rule["id"]))
        elif op == "sha256_b64u_join":
            output = lookup(body, rule["output"])
            parts = [lookup(body, path) for path in rule["parts"]]
            if (not isinstance(output, str)
                    or any(isinstance(part, bool) or not isinstance(part, (str, int)) for part in parts)):
                out.append(("invariant", rule["id"]))
                continue
            preimage = rule["prefix"] + rule["separator"].join(str(part) for part in parts)
            digest = base64.urlsafe_b64encode(hashlib.sha256(preimage.encode("utf-8")).digest()).decode("ascii").rstrip("=")
            if digest != output:
                out.append(("invariant", rule["id"]))
        elif op == "count_priority":
            state, counts = lookup(body, rule["left"]), lookup(body, rule["right"])
            if state is MISSING or counts is MISSING:
                if rule.get("required"):
                    out.append(("invariant", rule["id"]))
                continue
            names = [*rule["priority"], rule["ignored"]]
            if (not isinstance(counts, dict) or set(counts) != set(names)
                    or any(isinstance(counts[name], bool) or not isinstance(counts[name], int)
                           or not 0 <= counts[name] <= MAX_SAFE for name in names)):
                out.append(("invariant", rule["id"]))
                continue
            expected = next((name for name in rule["priority"] if counts[name] > 0),
                            rule["ignored"] if counts[rule["ignored"]] > 0 else rule["empty"])
            if not same(state, expected):
                out.append(("invariant", rule["id"]))
        elif op == "all_same":
            items, right = lookup(body, rule["left"]), lookup(body, rule["right"])
            if items is MISSING or right is MISSING:
                continue
            if not isinstance(items, list):
                out.append(("invariant", rule["id"]))
                continue
            for item in items:
                found = lookup(item, rule["element"])
                if found is MISSING or not same(found, right):
                    out.append(("invariant", rule["id"]))
                    break
        elif op == "agent_sweep_v2_claim_bindings":
            if lookup(body, "decision") != "claimed":
                continue
            admitted = lookup(body, rule["admitted"])
            cursors = lookup(body, rule["cursors"])
            bindings = lookup(body, rule["bindings"])
            valid = isinstance(admitted, list) and isinstance(cursors, dict) and isinstance(bindings, dict)
            if valid:
                by_id = {lookup(item, rule["source"]): lookup(item, rule["binding"]) for item in admitted}
                valid = (set(cursors) == set(bindings)
                         and all(source_id in by_id and same(bindings[source_id], by_id[source_id])
                                 for source_id in cursors))
            if not valid:
                out.append(("invariant", rule["id"]))
        elif op == "agent_sweep_v2_settlement_admission":
            admitted = lookup(body, rule["admitted"])
            admitted_digest = lookup(body, rule["admittedDigest"])
            settlement_digest = lookup(body, rule["settlementDigest"])
            outcomes = lookup(body, rule["outcomes"])
            deltas = lookup(body, rule["deltas"])
            valid = (isinstance(admitted, list) and isinstance(outcomes, list) and isinstance(deltas, dict)
                     and same(admitted_digest, settlement_digest))
            if valid:
                by_id = {lookup(item, rule["source"]): lookup(item, rule["binding"]) for item in admitted}
                outcome_by_id = {lookup(item, rule["outcomeSource"]): item for item in outcomes}
                valid = all(
                    isinstance(lookup(item, rule["outcomeSource"]), str)
                    and lookup(item, rule["outcomeSource"]) in by_id
                    and same(lookup(item, rule["outcomeBinding"]), by_id[lookup(item, rule["outcomeSource"])])
                    for item in outcomes
                )
                if valid:
                    for source_id in deltas:
                        outcome = outcome_by_id.get(source_id)
                        status = MISSING if outcome is None else lookup(outcome, rule["outcomeStatus"])
                        if source_id not in by_id or status not in ("ok", "partial"):
                            valid = False
                            break
            if not valid:
                out.append(("invariant", rule["id"]))
        elif op == "legacy_five_key_projection":
            cursors = lookup(body, rule["cursors"])
            legacy = lookup(body, rule["legacy"])
            mapping = rule["mapping"]
            valid = isinstance(cursors, dict) and isinstance(legacy, dict) and len(legacy) == len(mapping)
            if valid:
                valid = all(
                    legacy_key in legacy
                    and same(legacy[legacy_key], cursors[source_key] if source_key in cursors else None)
                    for legacy_key, source_key in mapping.items()
                )
            if not valid:
                out.append(("invariant", rule["id"]))
        elif op == "erase_location_coverage":
            requested = lookup(body, rule["requested"])
            covered = lookup(body, rule["covered"])
            locations = lookup(body, rule["locations"])
            outcome = lookup(body, rule["outcome"])
            if not isinstance(requested, list) or not isinstance(covered, list) or not isinstance(locations, list):
                out.append(("invariant", rule["id"]))
                continue
            reported = [lookup(item, rule["location"]) for item in locations]
            states = [lookup(item, rule["state"]) for item in locations]
            if any(item is MISSING for item in reported) or any(item is MISSING for item in states):
                out.append(("invariant", rule["id"]))
                continue
            requested_keys = [canonical(item) for item in requested]
            covered_keys = [canonical(item) for item in covered]
            reported_keys = [canonical(item) for item in reported]
            erased_keys = [key for key, state in zip(reported_keys, states) if state == rule["erased"]]
            valid = (len(requested_keys) == len(set(requested_keys))
                     and len(covered_keys) == len(set(covered_keys))
                     and len(reported_keys) == len(set(reported_keys))
                     and set(reported_keys) == set(requested_keys)
                     and set(covered_keys) == set(erased_keys))
            if outcome == rule["complete"]:
                valid = valid and set(covered_keys) == set(requested_keys)
            if not valid:
                out.append(("invariant", rule["id"]))
        elif op == "owner_write_authorization_v25":
            value = body
            valid = isinstance(value, dict) and isinstance(value.get("meta"), dict) \
                and isinstance(value.get("authenticated"), dict)
            if valid:
                meta = value["meta"]
                authenticated = value["authenticated"]
                resolved = value.get("resolvedKey")
                valid = (meta.get("surface") == authenticated.get("surface")
                         and meta.get("authenticatedChannel") == authenticated.get("surface"))
                if valid and "signature" in meta:
                    now = authenticated.get("nowPlatform")
                    issued = meta.get("issuedAt")
                    expires = meta.get("expiresAt")
                    valid = (not isinstance(now, bool) and isinstance(now, int)
                             and not isinstance(issued, bool) and isinstance(issued, int)
                             and not isinstance(expires, bool) and isinstance(expires, int)
                             and issued <= now < expires <= issued + 7_200_000
                             and isinstance(resolved, dict)
                             and resolved.get("state") == "active"
                             and resolved.get("ownerUserId") == authenticated.get("ownerUserId")
                             and resolved.get("signerKeyId") == meta.get("signerKeyId")
                             and resolved.get("signatureValid") is True)
                elif valid:
                    valid = resolved is None
            if not valid:
                out.append(("invariant", rule["id"]))
        elif op == "agent_home_archive_pipeline_v24":
            value = body
            valid = (isinstance(value, dict) and isinstance(value.get("import"), dict)
                     and isinstance(value.get("importReceipt"), dict) and isinstance(value.get("commit"), dict))
            if valid:
                imported, receipt, commit = value["import"], value["importReceipt"], value["commit"]
                move_ids = [imported.get("moveId"), receipt.get("moveId"), commit.get("moveId")]
                lineage = imported.get("lineage")
                valid = (len(set(move_ids)) == 1
                         and same(lineage, receipt.get("lineage"))
                         and same(imported.get("target"), commit.get("target"))
                         and same(receipt.get("target"), commit.get("target"))
                         and isinstance(lineage, dict)
                         and same(lineage.get("source"), commit.get("source"))
                         and imported.get("portableArchiveSha256") == receipt.get("portableArchiveSha256")
                         and imported.get("portableManifestSha256") == receipt.get("portableManifestSha256")
                         and lineage.get("manifestSha256") == imported.get("portableManifestSha256")
                         and lineage.get("generation") == commit.get("selectedGeneration")
                         and lineage.get("placementRevision") == commit.get("expectedPlacementRevision")
                         and isinstance(commit.get("expectedPlacementRevision"), int)
                         and commit.get("nextPlacementRevision") == commit.get("expectedPlacementRevision") + 1)
            if valid and value.get("direction") == "cloud_to_mac":
                exported, export_receipt = value.get("export"), value.get("exportReceipt")
                conversion, conversion_receipt = value.get("conversion"), value.get("conversionReceipt")
                valid = all(isinstance(item, dict)
                            for item in [exported, export_receipt, conversion, conversion_receipt])
                if valid:
                    valid = (all(item.get("moveId") == value["commit"].get("moveId")
                                 for item in [exported, export_receipt, conversion, conversion_receipt])
                             and all(same(item.get("lineage"), value["import"].get("lineage"))
                                     for item in [exported, export_receipt, conversion, conversion_receipt])
                             and exported.get("sourceArchiveSha256") == export_receipt.get("sourceArchiveSha256")
                             and exported.get("sourceArchiveSha256") == conversion.get("sourceArchiveSha256")
                             and conversion.get("sourceArchiveSha256") == conversion_receipt.get("sourceArchiveSha256")
                             and conversion.get("portableArchiveSha256") == conversion_receipt.get("portableArchiveSha256")
                             and conversion.get("portableArchiveSha256") == value["import"].get("portableArchiveSha256")
                             and conversion.get("portableManifestSha256") == value["import"].get("portableManifestSha256"))
            elif valid and value.get("direction") != "mac_to_cloud":
                valid = False
            if not valid:
                out.append(("invariant", rule["id"]))
        else:
            fail(f"unknown invariant op {op}")


def machine_violations(machine: dict, steps: Any) -> list:
    if not isinstance(steps, list) or not steps:
        return [("transition", "steps")]
    allowed = {tuple(item) for item in machine["transitions"]}
    out: list = []
    previous = None
    for index, step in enumerate(steps):
        if not isinstance(step, dict) or set(step) != {"from", "to", "event"}:
            out.append(("transition", f"steps[{index}]"))
            continue
        edge = (step["from"], step["to"], step["event"])
        if index == 0 and step["from"] not in machine["initial"]:
            out.append(("transition", f"steps[{index}].from"))
        if previous is not None and step["from"] != previous:
            out.append(("transition", f"steps[{index}].from"))
        if edge not in allowed:
            out.append(("transition", f"steps[{index}]"))
        previous = step["to"]
    return out


# ---------------------------------------------------------------- the pack


def walk_refs(schema: Any, types: dict, where: str) -> None:
    """Walk schema nodes only: field maps may use any key, and const values are data."""
    if not isinstance(schema, dict):
        fail(f"{where}: a schema must be an object")
    if "ref" in schema:
        if schema["ref"] not in types:
            fail(f"{where}: unknown type {schema['ref']}")
        return
    if "anyOf" in schema:
        for option in schema["anyOf"]:
            walk_refs(option, types, where)
        return
    if "const" in schema or "enum" in schema:
        return
    kind = schema.get("type")
    if kind == "object":
        for field_map in ("required", "optional"):
            for child in schema.get(field_map, {}).values():
                walk_refs(child, types, where)
        if isinstance(schema.get("additional"), dict):
            walk_refs(schema["additional"], types, where)
        if "additionalKeys" in schema:
            walk_refs(schema["additionalKeys"], types, where)
    elif kind == "array":
        if "prefixItems" in schema:
            for item in schema["prefixItems"]:
                walk_refs(item, types, where)
        else:
            walk_refs(schema["items"], types, where)
    elif kind not in ("string", "integer", "boolean", "null"):
        fail(f"{where}: unknown schema type {kind}")


def validate(pack: Path, print_digest: bool = False) -> str:
    contract = load_json(pack / "contract.json", "contract.json")
    if not isinstance(contract, dict):
        fail("contract.json: expected an object")
    for key in ("contract_id", "version", "status", "pack_files"):
        if key not in contract:
            fail(f"contract.json: missing {key}")
    if contract["status"] != "frozen":
        fail("contract.json: status must be frozen")
    files = contract["pack_files"]
    if not isinstance(files, list) or not all(isinstance(item, str) for item in files):
        fail("pack_files: expected a list of paths")
    if files != sorted(files) or len(files) != len(set(files)):
        fail("pack_files must be sorted and unique")
    for relative in files:
        if not safe_relative(relative):
            fail(f"unsafe pack path {relative}")
        if not (pack / relative).is_file():
            fail(f"missing pack file {relative}")
    for needed in ("README.md", "contract.json"):
        if needed not in files:
            fail(f"pack_files must declare {needed}")
    digest = pack_digest(pack, files)
    if print_digest:
        return digest
    pin = (pack / "PINNED-SHA256").read_text(encoding="utf-8").strip()
    if pin != digest:
        fail(f"digest {digest} does not match PINNED-SHA256 {pin}")

    types = contract.get("types", {})
    messages = contract.get("messages", {})
    machines = contract.get("state_machines", {})
    rules = contract.get("invariants", [])
    fixture_relations = contract.get("fixture_relations", [])
    directions = contract.get("directions", {})
    for name, schema in types.items():
        walk_refs(schema, types, f"type {name}")
    for name, message in messages.items():
        if message["direction"] not in directions:
            fail(f"message {name}: unknown direction {message['direction']}")
        walk_refs(message["schema"], types, f"message {name}")
    for name, machine in machines.items():
        states = set(machine["states"])
        if not set(machine["initial"]) <= states or not set(machine["terminal"]) <= states:
            fail(f"machine {name}: unknown initial or terminal state")
        for source, target, _event in machine["transitions"]:
            if source not in states or target not in states:
                fail(f"machine {name}: transition names an unknown state")
            if source in machine["terminal"]:
                fail(f"machine {name}: transition out of terminal state {source}")
    for rule in rules:
        if rule["message"] not in messages:
            fail(f"invariant {rule['id']}: unknown message")
        if rule["op"] == "count_priority":
            priority, ignored, empty = rule.get("priority"), rule.get("ignored"), rule.get("empty")
            if (not isinstance(priority, list) or not priority
                    or not all(isinstance(name, str) and name for name in priority)
                    or len(priority) != len(set(priority))
                    or not isinstance(ignored, str) or not ignored or ignored in priority
                    or empty not in priority):
                fail(f"invariant {rule['id']}: invalid count_priority configuration")

    entries = contract.get("fixtures", [])
    fixture_bodies = {entry["file"]: load_json(pack / entry["file"], entry["file"]) for entry in entries}
    relation_violations: dict[str, list] = {}
    for relation in fixture_relations:
        if relation["op"] != "projected_subset":
            fail(f'fixture relation {relation["id"]}: unknown op {relation["op"]}')
        try:
            source_body = fixture_bodies[relation["source"]["file"]]
            target_body = fixture_bodies[relation["target"]["file"]]
        except KeyError:
            fail(f'fixture relation {relation["id"]}: unknown fixture')
        source = lookup(source_body, relation["source"]["path"])
        target = lookup(target_body, relation["target"]["path"])
        violated = not isinstance(source, list) or not isinstance(target, list)
        if not violated:
            projected = [value for item in source if (value := lookup(item, relation["source"]["element"])) is not MISSING]
            violated = any(not any(same(value, candidate) for candidate in target) for value in projected)
        if violated:
            relation_violations.setdefault(relation["target"]["file"], []).append(("invariant", relation["id"]))
    declared = set()
    positives = set()
    invariant_rejects = set()
    transition_rejects = set()
    counts = {"accept": 0, "reject": 0}
    for entry in entries:
        relative = entry["file"]
        if relative not in files:
            fail(f"fixture {relative} is not in pack_files")
        if relative in declared:
            fail(f"fixture {relative} declared twice")
        declared.add(relative)
        expect = entry["expect"]
        if expect not in counts:
            fail(f"fixture {relative}: expect must be accept or reject")
        if expect == "reject" and entry.get("violation") not in CATEGORIES:
            fail(f"fixture {relative}: reject needs a known violation category")
        if expect == "accept" and "violation" in entry:
            fail(f"fixture {relative}: accept fixtures name no violation")
        body = fixture_bodies[relative]
        found: list = list(relation_violations.get(relative, []))
        if "message" in entry:
            name = entry["message"]
            if name not in messages:
                fail(f"fixture {relative}: unknown message {name}")
            message = messages[name]
            check(message["schema"], body, "$", types, found)
            names = set(directions[message["direction"]].get("forbidden_fields", []))
            forbidden(body, names, "$", found)
            invariants(rules, name, body, found)
            if expect == "accept":
                positives.add(name)
        elif "machine" in entry:
            name = entry["machine"]
            if name not in machines:
                fail(f"fixture {relative}: unknown machine {name}")
            if not isinstance(body, dict) or set(body) != {"steps"}:
                fail(f"fixture {relative}: a sequence fixture is an object with steps only")
            found = machine_violations(machines[name], body["steps"])
            if expect == "accept":
                positives.add(f"machine:{name}")
        else:
            fail(f"fixture {relative}: names neither a message nor a machine")
        if expect == "accept" and found:
            fail(f"fixture {relative}: expected accept, found {sorted(set(found))}")
        if expect == "reject":
            if not found:
                fail(f"fixture {relative}: expected reject ({entry['violation']}), found none")
            categories = {category for category, _ in found}
            if entry["violation"] not in categories:
                fail(f"fixture {relative}: expected {entry['violation']}, found {sorted(categories)}")
            invariant_rejects.update(path for category, path in found if category == "invariant")
            if "machine" in entry and any(category == "transition" for category, _path in found):
                transition_rejects.add(entry["machine"])
        counts[expect] += 1

    for relative in files:
        if relative.startswith("fixtures/") and relative not in declared:
            fail(f"{relative} is in pack_files but no fixture entry uses it")
    fixtures_dir = pack / "fixtures"
    if fixtures_dir.is_dir():
        for path in sorted(fixtures_dir.rglob("*.json")):
            relative = path.relative_to(pack).as_posix()
            if relative not in declared:
                fail(f"{relative} exists but is not declared")
    for name in messages:
        if name not in positives:
            fail(f"message {name} has no accepted fixture or document")
    for name in machines:
        if f"machine:{name}" not in positives:
            fail(f"machine {name} has no accepted sequence")
    if contract.get("require_reject_per_invariant"):
        for rule in rules:
            if rule["id"] not in invariant_rejects:
                fail(f"invariant {rule['id']} has no reject fixture")
    if contract.get("require_illegal_transition_per_machine"):
        for name in machines:
            if name not in transition_rejects:
                fail(f"machine {name} has no illegal-transition reject fixture")
    return (f"OK {contract['contract_id']}/{contract['version']} sha256={digest} "
            f"messages={len(messages)} machines={len(machines)} "
            f"accept={counts['accept']} reject={counts['reject']}")


def main(argv: list[str]) -> int:
    print_digest = "--print-digest" in argv
    packs = [item for item in argv if item != "--print-digest"]
    if not packs:
        print(__doc__, file=sys.stderr)
        return 2
    status = 0
    for item in packs:
        try:
            print(validate(Path(item), print_digest))
        except (PackError, KeyError, TypeError) as error:
            print(f"FAIL {item}: {error}", file=sys.stderr)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
