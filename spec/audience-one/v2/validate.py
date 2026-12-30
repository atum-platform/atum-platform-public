#!/usr/bin/env python3
"""Validate the exact Audience-of-1 F1 amendment with no application imports."""

from __future__ import annotations

import hashlib
import json
import re
from datetime import datetime
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent
CONTRACT_PATH = ROOT / "contract-amendment.json"
PIN_PATH = ROOT / "PINNED-SHA256"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def as_object(value: Any, label: str) -> dict[str, Any]:
    require(isinstance(value, dict), f"{label} must be an object")
    return value


def as_strings(value: Any, label: str) -> list[str]:
    require(isinstance(value, list) and all(isinstance(item, str) for item in value), f"{label} must contain strings")
    return value


def expand(value: dict[str, Any], field: str) -> str:
    if isinstance(value.get(field), str):
        return value[field]
    repeat = as_object(value.get(f"{field}_repeat"), f"{field}_repeat")
    require(isinstance(repeat.get("text"), str) and isinstance(repeat.get("count"), int) and repeat["count"] >= 0,
            f"{field}_repeat is invalid")
    return repeat["text"] * repeat["count"]


def instant(value: Any) -> float:
    if not isinstance(value, str):
        return float("nan")
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp() * 1000
    except ValueError:
        return float("nan")


def is_sha256(value: Any) -> bool:
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def main() -> int:
    raw = CONTRACT_PATH.read_bytes()
    actual_hash = hashlib.sha256(raw).hexdigest()
    expected_hash = PIN_PATH.read_text(encoding="utf-8").strip()
    require(actual_hash == expected_hash, f"contract hash mismatch: {actual_hash}")
    contract = as_object(json.loads(raw), "contract")
    require(contract.get("profile") == "atum.audience-one/2", "unexpected profile")
    amends = as_object(contract.get("amends"), "amends")
    require(amends.get("profile") == "atum.audience-one/1", "v2 must amend v1")
    require(amends.get("sha256") == "1ad14c470aa6946db95cb324d012e56ecaba7066518086d8fa46f96dff47f6b9",
            "v1 base pin changed")

    milestones = as_object(contract.get("milestones"), "milestones")
    personal = as_object(milestones.get("personal_mac_functional"), "personal_mac_functional")
    distribution = as_object(milestones.get("distribution_ready_future"), "distribution_ready_future")
    require(personal.get("owner") == "Minh", "personal Mac milestone owner changed")
    require("Apple notarization or stapling" in as_strings(personal.get("not_required"), "personal.not_required"),
            "notarization must remain deferred")
    require(distribution.get("blocks_personal_mac_functional") is False
            and distribution.get("blocks_general_distribution") is True, "distribution gate boundary changed")

    ownership = as_object(contract.get("ownership"), "ownership")
    for lane in ("F1", "R1", "R2", "R3", "P5R", "O1", "I1"):
        require(len(as_strings(ownership.get(lane), f"ownership.{lane}")) > 0, f"missing {lane} ownership")

    authority = as_object(contract.get("execution_authority"), "execution_authority")
    executor_kinds = as_strings(authority.get("executor_kinds"), "executor_kinds")
    require(executor_kinds == ["provider", "device"], "executor kinds or server ordering changed")
    forbidden_client_fields = as_strings(authority.get("forbidden_client_fields"), "forbidden_client_fields")
    for field in ("owner_id", "executor_kind", "app_version_id", "installation_id", "scope_fingerprint"):
        require(field in forbidden_client_fields, f"missing forbidden client field {field}")

    provider = as_object(contract.get("provider_transport"), "provider_transport")
    require(provider.get("method") == "POST" and provider.get("path") == "/api/atum/actions/execute",
            "provider endpoint changed")
    require(as_object(provider.get("headers"), "provider headers").get("Idempotency-Key") == "immutable execution_id",
            "provider idempotency authority changed")
    device = as_object(contract.get("device_transport"), "device_transport")
    require("execution_request" in as_strings(device.get("claimed_execution_required"), "claimed_execution_required"),
            "device claim must carry full execution request")
    require("scope_fingerprint" in as_strings(device.get("claimed_execution_required"), "claimed_execution_required"),
            "device claim must carry approved scope fingerprint")
    for field in ("execution_request_key_id", "execution_request_signature"):
        require(field in as_strings(device.get("claimed_execution_required"), "claimed_execution_required"),
                f"device claim must carry {field}")

    bounds = as_object(contract.get("bounds"), "bounds")
    request_bounds = as_object(bounds.get("request_text"), "request_text bounds")
    locale_bounds = as_object(bounds.get("locale"), "locale bounds")
    context_bounds = as_object(bounds.get("bounded_turn_context"), "context bounds")
    memory_bounds = as_object(bounds.get("owner_memory"), "memory bounds")
    require(request_bounds.get("unicode_scalars_max") == 20_000 and request_bounds.get("utf8_bytes_max") == 80_000,
            "request bounds changed")
    require(locale_bounds.get("unicode_scalars_max") == 35 and locale_bounds.get("utf8_bytes_max") == 140,
            "locale bounds changed")
    require(context_bounds.get("items_max") == 20 and memory_bounds.get("items_max") == 50,
            "collection bounds changed")

    projection = as_object(contract.get("browser_projection"), "browser_projection")
    browser_routes = as_object(projection.get("routes"), "browser routes")
    require(browser_routes.get("discovery") == "GET /api/conversations/{conversation_id}/actions",
            "discovery route changed")
    require(browser_routes.get("detail") == "GET /api/actions/{proposal_id}"
            and browser_routes.get("decision") == "POST /api/actions/{proposal_id}/decision"
            and browser_routes.get("completions") == "GET /api/actions/completions"
            and browser_routes.get("completion_viewed") == "POST /api/actions/{execution_id}/viewed"
            and browser_routes.get("devices") == "GET /api/devices", "browser route set changed")
    projection_required = as_strings(projection.get("action_projection_required"), "action_projection_required")
    additional_projection_required = as_strings(projection.get("additional_action_projection_required"),
                                                "additional_action_projection_required")
    for field in ("proposal_id", "source_message_id", "app_name", "confirmation_tier", "progress",
                  "failure_message_id", "reconciliation_deadline"):
        require(field in projection_required, f"projection field missing: {field}")
    replay = as_object(contract.get("replay_and_versioning"), "replay_and_versioning")
    require(as_strings(replay.get("journal_identity"), "journal_identity")
            == ["execution_id", "proposal_id", "request_fingerprint", "scope_fingerprint"], "journal identity changed")
    require("cannot leave a queued execution" in str(replay.get("no_wedge_rule")), "version wedge rule missing")

    def vector_issues(kind: str, value: dict[str, Any]) -> set[str]:
        issues: set[str] = set()
        if kind == "forbidden_client_field":
            if any(field in forbidden_client_fields for field in value):
                issues.add("forbidden_client_field")
            return issues
        if kind == "authority":
            approved = instant(value.get("approved_at"))
            scope_expiry = instant(value.get("scope_expires_at"))
            proposal_expiry = instant(value.get("proposal_expires_at"))
            policy_expiry = instant(value.get("policy_expires_at"))
            if (value.get("executor_kind") not in executor_kinds
                    or value.get("max_executions") != 1
                    or not is_sha256(value.get("request_fingerprint"))
                    or not is_sha256(value.get("scope_fingerprint"))
                    or any(item != item for item in (approved, scope_expiry, proposal_expiry, policy_expiry))
                    or approved >= scope_expiry or scope_expiry - approved > 86_400_000
                    or scope_expiry > proposal_expiry or scope_expiry > policy_expiry):
                issues.add("scope_authority")
            return issues
        if kind == "bounds":
            request_text = expand(value, "request_text")
            locale = expand(value, "locale")
            context = as_strings(value.get("bounded_turn_context"), "bounded_turn_context")
            memory = as_strings(value.get("owner_memory"), "owner_memory")
            if (not 1 <= len(request_text) <= request_bounds["unicode_scalars_max"]
                    or len(request_text.encode("utf-8")) > request_bounds["utf8_bytes_max"]
                    or not locale_bounds["unicode_scalars_min"] <= len(locale) <= locale_bounds["unicode_scalars_max"]
                    or len(locale.encode("utf-8")) > locale_bounds["utf8_bytes_max"]
                    or len(context) > context_bounds["items_max"]
                    or any(not 1 <= len(item) <= context_bounds["item_unicode_scalars_max"]
                           or len(item.encode("utf-8")) > context_bounds["item_utf8_bytes_max"] for item in context)
                    or len(memory) > memory_bounds["items_max"]
                    or any(not 1 <= len(item) <= memory_bounds["content_unicode_scalars_max"]
                           or len(item.encode("utf-8")) > memory_bounds["content_utf8_bytes_max"] for item in memory)):
                issues.add("bounds")
            return issues
        if kind == "replay":
            stored = as_strings(value.get("stored"), "stored replay identity")
            offered = as_strings(value.get("offered"), "offered replay identity")
            if len(stored) != 4 or len(offered) != 4 or stored != offered:
                issues.add("idempotency_conflict")
            return issues
        if kind == "projection":
            if any(field not in value for field in projection_required + additional_projection_required):
                issues.add("missing_projection_field")
            return issues
        issues.add("unknown_vector_kind")
        return issues

    vectors = [as_object(value, "vector") for value in contract.get("vectors", [])]
    require(len(vectors) == 5, "fixture count must remain 5")
    for vector in vectors:
        issues = vector_issues(str(vector.get("kind")), as_object(vector.get("value"), "vector value"))
        require(not issues, f"{vector.get('name')} failed: {sorted(issues)}")
        print(f"PASS {vector.get('name')}")

    negatives = [as_object(value, "negative vector") for value in contract.get("negative_vectors", [])]
    require(len(negatives) == 7, "rejection fixture count must remain 7")
    for vector in negatives:
        issues = vector_issues(str(vector.get("kind")), as_object(vector.get("value"), "negative vector value"))
        require(str(vector.get("rejection")) in issues,
                f"{vector.get('name')} did not produce {vector.get('rejection')}")
        print(f"PASS rejects {vector.get('name')}")

    print(f"PASS amendment sha256 {actual_hash}")
    print(f"PASS {len(vectors)} shared vectors and {len(negatives)} rejections (Python)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
