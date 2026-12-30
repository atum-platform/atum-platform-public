#!/usr/bin/env python3
"""Validate the exact Audience-of-1 F0 artifact with no application imports."""

from __future__ import annotations

import hashlib
import json
import re
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent
CONTRACT_PATH = ROOT / "contract.json"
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


def unique(values: list[str], label: str) -> None:
    require(len(values) == len(set(values)), f"{label} must be unique")


def main() -> int:
    raw = CONTRACT_PATH.read_bytes()
    actual_hash = hashlib.sha256(raw).hexdigest()
    expected_hash = PIN_PATH.read_text(encoding="utf-8").strip()
    require(actual_hash == expected_hash, f"contract hash mismatch: {actual_hash}")
    contract = as_object(json.loads(raw), "contract")
    require(contract.get("profile") == "atum.audience-one/1", "unexpected profile")

    protocol = as_object(contract.get("protocol"), "protocol")
    require(protocol.get("published_action_release") == "0.7.1", "published release changed")
    require(protocol.get("next_release") == "0.7.2", "next release changed")
    require(protocol.get("compatibility") == "strictly-additive", "0.7.2 must remain strictly additive")
    require(protocol.get("published_action_tag") == "atum-protocol-v0.7.1", "published tag changed")
    require(protocol.get("published_action_sha256") == "f7e4b2037b88abad9f602e02c4e43080414958ce72bbcb16e107d91f2edd7887",
            "published 0.7.1 baseline pin changed")

    allocations = contract.get("migration_allocations")
    require(isinstance(allocations, list), "migration_allocations must be an array")
    allocations = [as_object(item, "migration allocation") for item in allocations]
    require([item.get("number") for item in allocations] == ["0029", "0030"], "migration allocation order changed")
    require(all(item.get("owner") == "P1" for item in allocations), "P1 must own 0029 and 0030")

    required_route_ids = {
        "pairing.request", "pairing.exchange", "device.heartbeat", "execution.claim",
        "execution.renew", "execution.progress", "execution.settle", "device.revoke",
    }
    auth_contexts = as_object(contract.get("auth_contexts"), "auth_contexts")
    routes_raw = contract.get("routes")
    require(isinstance(routes_raw, list), "routes must be an array")
    routes = [as_object(item, "route") for item in routes_raw]
    route_ids = [str(route.get("id")) for route in routes]
    unique(route_ids, "route ids")
    require(required_route_ids.issubset(route_ids), "required route missing")
    for route in routes:
        require(route.get("owner") == "P1", f"route {route.get('id')} must be P1-owned")
        require(route.get("auth") in auth_contexts, f"route {route.get('id')} has unknown auth context")
        require(str(route.get("path", "")).startswith("/api/"), f"route {route.get('id')} must be route-owned")
    require("validates CSRF" in str(auth_contexts.get("owner_session_path")), "device revoke auth must validate CSRF")

    dtos = as_object(contract.get("dtos"), "dtos")
    required_dtos = {
        "PairingRequest", "PairingOffer", "PairingExchange", "PairingGrant", "Heartbeat", "HeartbeatAck",
        "Claim", "ClaimResult", "Renew", "LeaseAck", "Progress", "ProgressAck", "Settle", "SettlementAck",
        "Revoke", "RevocationAck",
    }
    require(required_dtos.issubset(dtos), "required DTO missing")
    revoke_forbidden = as_strings(as_object(dtos.get("Revoke"), "dto Revoke").get("forbidden"), "Revoke.forbidden")
    require("installation_id" in revoke_forbidden, "Revoke must forbid body-selected installation_id")

    enums = as_object(contract.get("enums"), "enums")
    enum_bindings = {
        "Heartbeat": {"presence": "presence"},
        "HeartbeatAck": {"credential_state": "credential_state"},
        "ClaimResult": {"result": "claim_result"},
        "Progress": {"state": "progress_state"},
        "ProgressAck": {"authoritative_state": "execution_state"},
        "Settle": {"outcome": "settlement_outcome"},
        "SettlementAck": {"authoritative_state": "execution_state"},
        "RevocationAck": {"state": "installation_state"},
    }

    def vector_issues(dto_name: str, value: dict[str, Any]) -> set[str]:
        shape = as_object(dtos.get(dto_name), f"dto {dto_name}")
        required = as_strings(shape.get("required"), f"{dto_name}.required")
        optional = as_strings(shape.get("optional"), f"{dto_name}.optional")
        forbidden = as_strings(shape.get("forbidden", []), f"{dto_name}.forbidden")
        allowed = set(required + optional)
        issues: set[str] = set()
        if value.get("profile") != contract.get("profile"):
            issues.add("wrong_profile")
        if not set(required).issubset(value):
            issues.add("missing_required")
        if not set(value).issubset(allowed):
            issues.add("undeclared_field")
        if not set(forbidden).isdisjoint(value):
            issues.add("forbidden_field")
        for field, enum_name in enum_bindings.get(dto_name, {}).items():
            if field in value and str(value[field]) not in as_strings(enums.get(enum_name), f"enums.{enum_name}"):
                issues.add("invalid_enum")
        return issues

    vectors_raw = contract.get("vectors")
    require(isinstance(vectors_raw, list), "vectors must be an array")
    vectors = [as_object(item, "vector") for item in vectors_raw]
    require(len(vectors) == 18, "fixture count must remain 18")
    vector_names = [str(vector.get("name")) for vector in vectors]
    unique(vector_names, "vector names")
    for vector in vectors:
        dto_name = str(vector.get("dto"))
        value = as_object(vector.get("value"), f"vector {vector.get('name')} value")
        issues = vector_issues(dto_name, value)
        require(not issues, f"{vector.get('name')} failed: {sorted(issues)}")
        print(f"PASS {vector.get('name')}")

    negative_raw = contract.get("negative_vectors")
    require(isinstance(negative_raw, list), "negative_vectors must be an array")
    negative_vectors = [as_object(item, "negative vector") for item in negative_raw]
    require(len(negative_vectors) == 8, "rejection fixture count must remain 8")
    unique([str(vector.get("name")) for vector in negative_vectors], "negative vector names")
    for vector in negative_vectors:
        issues = vector_issues(str(vector.get("dto")), as_object(vector.get("value"), "negative vector value"))
        expected = str(vector.get("rejection"))
        require(expected in issues, f"{vector.get('name')} did not produce {expected}: {sorted(issues)}")
        print(f"PASS rejects {vector.get('name')}")

    errors_raw = contract.get("errors")
    require(isinstance(errors_raw, list), "errors must be an array")
    errors = [as_object(item, "error") for item in errors_raw]
    unique([str(error.get("code")) for error in errors], "error codes")
    for error in errors:
        require(not error.get("requires_retry_after") or error.get("retryable") is True,
                f"{error.get('code')} retry guidance is inconsistent")

    copy_raw = contract.get("copy")
    require(isinstance(copy_raw, list), "copy must be an array")
    copy_entries = [as_object(item, "copy entry") for item in copy_raw]
    copy_keys = [str(entry.get("key")) for entry in copy_entries]
    unique(copy_keys, "copy keys")
    for key in {
        "routing.machine", "routing.unpaired", "routing.offline", "proposal.expired", "proposal.cancelled",
        "proposal.decision_failed", "execution.revoked", "failure.owner_message", "completion.badge",
        "device.stale", "pairing.browser_code", "companion.transport_offline", "companion.integrity_failure",
        "companion.unpaired",
    }:
        require(key in copy_keys, f"required copy key missing: {key}")
    copy_parameters = as_object(contract.get("copy_parameters"), "copy_parameters")
    for entry in copy_entries:
        require(bool(str(entry.get("vi", "")).strip()) and bool(str(entry.get("en", "")).strip()),
                f"copy {entry.get('key')} must be bilingual")
        declared = sorted(as_strings(entry.get("parameters"), f"copy {entry.get('key')} parameters"))
        placeholders = sorted(set(re.findall(r"\{([a-z_]+)\}", f"{entry.get('vi')} {entry.get('en')}")))
        require(declared == placeholders, f"copy {entry.get('key')} parameter declaration drift")
        require(set(declared).issubset(copy_parameters), f"copy {entry.get('key')} uses unknown parameter")

    matrix_raw = contract.get("state_matrix")
    require(isinstance(matrix_raw, list), "state_matrix must be an array")
    matrix = [as_object(item, "state matrix row") for item in matrix_raw]
    unique([f"{row.get('surface')}:{row.get('state')}" for row in matrix], "state matrix rows")
    for row in matrix:
        require(str(row.get("copy_key")) in copy_keys, f"state matrix {row.get('state')} has unknown copy key")
        for field in ("placement", "primary_action", "persistence", "timeout", "announcement", "voice"):
            require(bool(str(row.get(field, "")).strip()), f"state matrix {row.get('state')} misses {field}")
    matrix_states = {str(row.get("state")) for row in matrix}
    for required_state in {
        "proposed", "expired", "cancelled", "decision_failed", "execution_revoked", "device_stale",
        "device_offline", "pairing_success", "pairing_failed", "companion_transport_offline", "companion_unpaired",
    }:
        require(required_state in matrix_states, f"required state matrix row missing: {required_state}")

    transitions = as_object(contract.get("transitions"), "transitions")
    for transition_name, enum_name in {
        "pairing": "pairing_state", "proposal": "proposal_state",
        "installation": "installation_state", "execution": "execution_state",
    }.items():
        allowed_states = set(as_strings(enums.get(enum_name), f"enums.{enum_name}"))
        for transition in as_strings(transitions.get(transition_name), f"transitions.{transition_name}"):
            parts = transition.split("->")
            require(len(parts) == 2 and all(part in allowed_states for part in parts),
                    f"invalid {transition_name} transition: {transition}")
    execution_transitions = as_strings(transitions.get("execution"), "transitions.execution")
    for terminal in ("partial", "succeeded", "failed", "cancelled", "interrupted", "revoked"):
        require(not any(transition.startswith(f"{terminal}->") for transition in execution_transitions),
                f"terminal execution state has outgoing transition: {terminal}")
    state_projections = as_object(contract.get("state_projections"), "state_projections")
    for projection in ("execution.revoked", "progress.partial", "pairing.exchanged"):
        require(bool(str(state_projections.get(projection, "")).strip()), f"missing state projection: {projection}")
    transport_rules = as_strings(contract.get("transport_rules"), "transport_rules")
    require(any("only Settle.outcome partial" in rule for rule in transport_rules),
            "partial progress/receipt distinction is missing")

    view_models = as_object(contract.get("view_models"), "view_models")
    for surface in ("browser", "companion"):
        models_raw = view_models.get(surface)
        require(isinstance(models_raw, list), f"view_models.{surface} must be an array")
        models = [as_object(item, f"{surface} view model") for item in models_raw]
        unique([str(model.get("name")) for model in models], f"{surface} view-model names")

    serialized = json.dumps(contract, ensure_ascii=False, separators=(",", ":"))
    for forbidden_phrase in ("platform_service_credential", "auth.users.id"):
        require(forbidden_phrase not in serialized, f"forbidden authority phrase present: {forbidden_phrase}")
    settle = next((vector for vector in vectors if vector.get("dto") == "Settle"), None)
    require(settle is not None, "settlement vector missing")
    require('"url"' not in json.dumps(settle["value"].get("resource_refs")), "resource refs must be URL-free")

    print(f"PASS contract sha256 {actual_hash}")
    print(f"PASS {len(vectors)} shared vectors and {len(negative_vectors)} rejections (Python)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
