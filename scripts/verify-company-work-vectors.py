#!/usr/bin/env python3
"""Independent Python 3 cross-language conformance verifier for REQ-SPACE-WORK-SPLIT-01 Phase 2 P0-pack.

Verifies without Node or third-party dependencies:
1. Exact length-prefixed PINNED-SHA256 digests of spec/company-work/v1,
   spec/work-route/v1.8, and spec/mobile-native-api/v1.7.
2. Canonical action bytes (§6.2) for Reply, Deny, Stop, and reserved AllowOnce/Answer
   (including G-ACP HOLD allowOnce=false, kind_not_enabled 403, keyPurpose, ASCII-only,
   and tampered-payload digest divergence).
3. Host proof canonical bytes (§6.4) for all 6 HostOp operations + bodySha256 + 8
   auxiliary signed domains (MintRequest, DesignateRequest, HostStatement, CleanupClaim,
   CleanupReceipt).
4. Role & permission matrix (§5.3, approve inert = reply in v1).
5. All 28 §10.2 refusal codes + 15 Door refusal codes with exact HTTP statuses.
6. Both RD-7 B4 boundary refusal fixtures + R4-1/R4-2 invariants.
7. F-1..F-4 company-capabilities byte-identity digests.
"""

from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
CW_ROOT = ROOT / "spec/company-work/v1"
WR18_ROOT = ROOT / "spec/work-route/v1.8"
MNA17_ROOT = ROOT / "spec/mobile-native-api/v1.7"


def canonical_json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def signed_bytes(domain: str, payload: Any) -> bytes:
    return f"atum.company-work.v1\x00{domain}\x00{canonical_json(payload)}".encode("utf-8")


def sha256_hex(data: bytes | str) -> str:
    raw = data.encode("utf-8") if isinstance(data, str) else data
    return hashlib.sha256(raw).hexdigest()


def sha256_b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode("ascii")


def b64u_decode(text: str) -> bytes:
    pad = "=" * ((4 - len(text) % 4) % 4)
    return base64.urlsafe_b64decode(text + pad)


def verify_pack_pin(pack_dir: Path) -> str:
    contract = json.loads((pack_dir / "contract.json").read_text(encoding="utf-8"))
    pinned = (pack_dir / "PINNED-SHA256").read_text(encoding="utf-8").strip()
    digest = hashlib.sha256()
    for rel in contract["pack_files"]:
        encoded = rel.encode("utf-8")
        body = (pack_dir / rel).read_bytes()
        digest.update(len(encoded).to_bytes(4, "big"))
        digest.update(encoded)
        digest.update(len(body).to_bytes(8, "big"))
        digest.update(body)
    computed = digest.hexdigest()
    assert computed == pinned, f"{pack_dir}: pin mismatch {computed} != {pinned}"
    return computed


def verify_canonical_actions() -> int:
    vec = json.loads((CW_ROOT / "fixtures/vectors/canonical-actions.vectors.json").read_text(encoding="utf-8"))
    assert vec["profile"] == "atum.company-work.canonical-actions/1"
    g_acp = vec["gAcpDecision"]
    assert g_acp["verdict"] == "HOLD_ALLOW_ONCE"
    assert g_acp["allowOnce"] is False
    assert g_acp["answer"] is False
    assert g_acp["enabledActionKinds"] == ["Reply", "Deny", "Stop"]
    assert g_acp["reservedActionKinds"] == ["AllowOnce", "Answer"]
    assert g_acp["refusalCode"] == "kind_not_enabled"
    assert g_acp["refusalStatus"] == 403

    for name, key in vec["publicKeys"].items():
        assert sha256_b64u(b64u_decode(key["spkiB64u"])) == key["kid"], f"kid mismatch {name}"

    expected_key_purpose = {
        "Reply": "identity",
        "Deny": "identity",
        "Stop": "identity",
        "AllowOnce": "approval",
        "Answer": "identity",
    }
    seen_kinds = set()
    assert len(vec["cases"]) == 7
    for case in vec["cases"]:
        kind = case["kind"]
        seen_kinds.add(kind)
        payload = case["payload"]
        assert payload["exp"] == payload["iat"] + 120, f"{case['id']}: exp != iat + 120"
        assert payload["client"]["keyPurpose"] == expected_key_purpose[kind], case["id"]
        assert case["keyPurpose"] == expected_key_purpose[kind], case["id"]
        if kind in ("AllowOnce", "Answer"):
            assert case["enabled"] is False, f"{case['id']}: reserved kind must be disabled"
            assert case["refusalCode"] == "kind_not_enabled", case["id"]
            assert case["refusalStatus"] == 403, case["id"]
        else:
            assert case["enabled"] is True, case["id"]

        assert payload["client"]["jkt"] == vec["publicKeys"][case["keyName"]]["kid"]
        if kind == "Reply":
            assert payload["textSha256"] == sha256_hex(case["text"])
        raw = signed_bytes(kind, payload)
        # §6.2 requires strictly ASCII-only canonical action bytes (except the two NUL separators)
        assert all(b == 0 or (0x20 <= b <= 0x7E) for b in raw), f"{case['id']}: non-ASCII byte"
        assert raw.decode("utf-8") == case["canonicalBytesUtf8"], f"{case['id']}: canonical utf8 mismatch"
        assert sha256_hex(raw) == case["canonicalBytesSha256"], f"{case['id']}: sha256 mismatch"

        tampered = signed_bytes(kind, case["tamperedPayload"])
        assert sha256_hex(tampered) != case["canonicalBytesSha256"], f"{case['id']}: tampered digest collided"

    assert seen_kinds == {"Reply", "Deny", "Stop", "AllowOnce", "Answer"}
    return len(vec["cases"])


def verify_host_proofs() -> tuple[int, int]:
    vec = json.loads((CW_ROOT / "fixtures/vectors/host-proof.vectors.json").read_text(encoding="utf-8"))
    assert vec["profile"] == "atum.company-work.host-proof/1"
    expected_ops = {
        "company_work_host_statement_set",
        "company_work_host_sync",
        "company_work_ticket_redeem",
        "company_work_ticket_settle",
        "company_work_run_open",
        "company_work_run_close",
    }
    seen_ops = set()
    for case in vec["hostOpCases"]:
        op = case["op"]
        seen_ops.add(op)
        payload = case["payload"]
        assert payload["op"] == op
        file = op.removeprefix("company_work_").replace("_", "-") + ".request.accept.json"
        wire = json.loads((CW_ROOT / "fixtures/device" / file).read_bytes())
        assert wire.pop("hostProof") == {"proof": payload, "signature": case["sig"]}
        assert wire == case["body"]
        assert payload["bodySha256"] == sha256_hex(canonical_json(case["body"])), f"{case['id']}: bodySha256 mismatch"
        raw = signed_bytes("HostOp", payload)
        assert all(b == 0 or (0x20 <= b <= 0x7E) for b in raw), f"{case['id']}: non-ASCII HostOp byte"
        assert raw.decode("utf-8") == case["canonicalBytesUtf8"], case["id"]
        assert sha256_hex(raw) == case["canonicalBytesSha256"], case["id"]
        assert sha256_hex(signed_bytes("HostOp", case["tamperedPayload"])) != case["canonicalBytesSha256"]
        assert case["sig"] != case["tamperedSig"]
        assert case["sig"] != case["wrongDeviceSig"]
    assert len(vec["hostOpCases"]) == 6 and seen_ops == expected_ops
    assert len(vec["auxiliarySignedDomains"]) == 8

    for aux in vec["auxiliarySignedDomains"]:
        raw = signed_bytes(aux["domain"], aux["payload"])
        assert raw.decode("utf-8") == aux["canonicalBytesUtf8"], aux["id"]
        assert sha256_hex(raw) == aux["canonicalBytesSha256"], aux["id"]
        assert aux["sig"] != aux["tamperedSig"]

    return len(vec["hostOpCases"]), len(vec["auxiliarySignedDomains"])


def verify_ticket_bindings() -> None:
    # Decode the actual compact credentials, independently of Node's expected claims.
    vector = json.loads((CW_ROOT / "fixtures/vectors/assertion-ticket-conformance.vectors.json").read_bytes())
    assert {c["purpose"] for c in vector["signedValidJwts"]} == {"read", "Reply", "Deny", "Stop"}
    for case in vector["signedValidJwts"]:
        head, body, signature = map(b64u_decode, case["jwt"].split("."))
        assert json.loads(head) == {"alg": "EdDSA", "typ": "atum-company-work+jwt", "kid": vector["jwks"]["keys"][0]["kid"]}
        assert len(signature) == 64
        claims = json.loads(body)
        kind = case["purpose"]
        assert claims["space"] == "company" and claims["purpose"] == kind
        assert claims["aud"] == "atum-company-work:" + claims["host"]["id"]
        assert claims["exp"] - claims["iat"] == (60 if kind == "read" else 120)
        if kind == "read":
            continue
        wire = json.loads((CW_ROOT / f"fixtures/door/{kind.lower()}.request.accept.json").read_bytes())
        assert wire["ticket"] == case["jwt"]
        action = wire["action"]
        assert sha256_hex(signed_bytes(kind, action)) == claims["act"]["digest"]
        assert claims["act"]["actionId"] == action["actionId"]
        assert claims["actor"]["ref"] == claims["sub"]
        assert claims["actor"]["authority"] == claims["authority"] in ("reply", "approve")
        assert claims["cnf"]["jkt"] == claims["client"]["jkt"] == action["client"]["jkt"]
        for field in ("company", "host", "designation", "env", "inc", "cgen"):
            assert claims[field] == action[field]
        if kind == "Reply":
            assert sha256_hex(wire["text"]) == action["textSha256"]


def verify_role_matrix() -> int:
    vec = json.loads((CW_ROOT / "fixtures/vectors/role-permission-matrix.vectors.json").read_text(encoding="utf-8"))
    assert vec["approveInertInV1"] is True
    assert vec["gAcpAllowOnceEnabled"] is False
    assert len({(r["callerId"], r["action"]) for r in vec["cases"]}) == len(vec["cases"]) == 165
    for row in vec["cases"]:
        c = row["caller"]
        action = row["action"]
        active_human = (
            c["principalKind"] == "human"
            and c["humanActive"]
            and c["companyOpen"]
            and c["membershipState"] == "active"
            and c["role"] is not None
        )
        is_admin = c["role"] in ("owner", "admin")
        if not active_human:
            expected_allowed, expected_reason = False, "not_member"
        elif action in ("configure_work_and_spend", "set_member_authority", "change_project_audience"):
            expected_allowed, expected_reason = (True, None) if is_admin else (False, "authority_denied")
        elif action == "designate_and_release_host":
            if not is_admin:
                expected_allowed, expected_reason = False, "authority_denied"
            elif not c["onProject"]:
                expected_allowed, expected_reason = False, "no_project"
            else:
                expected_allowed, expected_reason = True, None
        elif action in ("allow_once", "answer_question"):
            expected_allowed, expected_reason = False, "kind_not_enabled"
        elif action == "host_only_controls":
            expected_allowed, expected_reason = False, "host_only"
        elif action == "create_remote_thread_or_project":
            expected_allowed, expected_reason = False, "not_in_v1"
        elif not c["onProject"]:
            expected_allowed, expected_reason = False, "no_project"
        elif not c["workSwitchOn"] or not c["designationActive"]:
            expected_allowed, expected_reason = False, "host_suspended"
        elif action == "read_diff_ios":
            expected_allowed, expected_reason = False, "diff_forbidden"
        elif action in ("see_host_card_and_project", "list_and_read_threads", "read_diff_desktop"):
            expected_allowed, expected_reason = True, None
        else:
            eff = "approve" if is_admin else c["memberAuthority"]
            expected_allowed, expected_reason = (True, None) if eff in ("reply", "approve") else (False, "authority_denied")

        assert row["allowed"] is expected_allowed, f"{row['callerId']} x {action}: allowed mismatch"
        if not expected_allowed:
            assert row["reason"] == expected_reason, f"{row['callerId']} x {action}: reason mismatch"
    return len(vec["cases"])


def verify_refusals_and_b4_and_f1_f4() -> tuple[int, int, int]:
    refusals = json.loads((CW_ROOT / "fixtures/vectors/refusal-codes.vectors.json").read_text(encoding="utf-8"))
    assert len(refusals["platformAndGateway"]) == 28
    assert len(refusals["door"]) == 15
    platform = {
        400: "bad_signature", 401: "bad_host_proof grant_superseded", 402: "funding_unavailable payer_stopped",
        403: "capability_off not_member no_project authority_denied kind_not_enabled host_suspended host_released device_not_registered",
        404: "host_unknown", 409: "stale_binding resume_conflict erase_authorized cleanup_required cleanup_superseded fresh_acceptance_required ticket_void idempotency_conflict",
        410: "ticket_expired", 426: "contract_unsupported", 429: "daily_limit rate_limited", 503: "host_unavailable unavailable",
    }
    door = {
        400: "bad_signature", 403: "authority_changed diff_forbidden", 404: "not_available",
        409: "cursor_stale view_changed run_changed already_resolved idempotency_conflict", 413: "body_too_large",
        426: "contract_unsupported", 429: "queue_full", 503: "authority_unavailable visibility_unavailable unavailable",
    }
    for name, expected in (("platformAndGateway", platform), ("door", door)):
        assert {r["code"]: r["status"] for r in refusals[name]} == {
            code: status for status, codes in expected.items() for code in codes.split()
        }

    b4_host = json.loads((CW_ROOT / "fixtures/boundary/b4-rd7-refuses-company-host.accept.json").read_text(encoding="utf-8"))
    b4_proj = json.loads((CW_ROOT / "fixtures/boundary/b4-rd7-refuses-claimed-project.accept.json").read_text(encoding="utf-8"))
    assert b4_host["rd7Rule"] == "C1" and b4_host["confirmedSealOnly"] is True and b4_host["personalScopeAdmitted"] is False
    assert b4_host["rd7PlatformMintRefusal"]["status"] == 403 and b4_host["rd7DoorRefusal"]["status"] == 404
    assert b4_proj["rd7Rule"] == "C3" and b4_proj["personalScopeAdmitted"] is False and b4_proj["rd7DoorRefusal"]["status"] == 404

    b4_vec = json.loads((CW_ROOT / "fixtures/vectors/rd7-boundary-b4.vectors.json").read_text(encoding="utf-8"))
    assert "work_floor_read" in b4_vec["rolloutExemptOperations"]

    amendments = json.loads((WR18_ROOT / "amendment-cases.json").read_bytes())
    for row in amendments:
        data = row["data"]
        if row["id"].startswith("r4-1"):
            receipt = data["receipt"]
            erased = receipt["kind"] == "erase"
            discharged = data["history"] + [receipt["transition"]] if erased else []
            valid = (receipt["dischargedTransitions"] == discharged and data["deviceReferencesCleared"] is erased
                     and data["b1Blocked"] is not erased and data["unit1RollbackBlocked"] is not erased)
        else:
            assert data["unit2Installed"] and data["ownerBearer"] and not data["workBlockPresent"]
            assert not data["rollout"] and not data["entitled"] and data["op"] == "work_floor_read"
            valid = (data["status"] == 200 and data["response"]["routeEpoch"] == 7
                     and data["response"]["minimumAcceptanceEpoch"] == data["newAcceptanceEpoch"] == 8)
        assert valid is row["valid"], row["id"]

    f1_f4 = json.loads((MNA17_ROOT / "fixtures/vectors/company-capabilities-f1-f4.vectors.json").read_text(encoding="utf-8"))
    digests: dict[str, str] = {}
    for case in f1_f4["cases"]:
        assert case["body"] is not None
        compact = json.dumps(case["body"], separators=(",", ":"), ensure_ascii=False)
        d = sha256_hex(compact)
        assert d == case["compactJsonSha256"], f"{case['id']}: F-1..F-4 digest mismatch"
        digests[case["id"]] = d
    for case in f1_f4["cases"]:
        if case["byteIdenticalTo"] is not None:
            assert digests[case["id"]] == digests[case["byteIdenticalTo"]], f"{case['id']} != {case['byteIdenticalTo']}"

    return len(refusals["platformAndGateway"]) + len(refusals["door"]), 2, len(f1_f4["cases"])


def main() -> None:
    if not __debug__:
        raise RuntimeError("verification requires Python assertions")
    cw_pin = verify_pack_pin(CW_ROOT)
    wr_pin = verify_pack_pin(WR18_ROOT)
    mna_pin = verify_pack_pin(MNA17_ROOT)
    action_count = verify_canonical_actions()
    host_op_count, aux_count = verify_host_proofs()
    verify_ticket_bindings()
    matrix_count = verify_role_matrix()
    refusal_count, b4_count, f_count = verify_refusals_and_b4_and_f1_f4()
    print(
        f"COMPANY_WORK_PYTHON_CONFORMANCE_OK "
        f"pins=3 actions={action_count} host_ops={host_op_count} aux_domains={aux_count} "
        f"matrix={matrix_count} refusals={refusal_count} b4={b4_count} f1_f4={f_count} "
        f"cw={cw_pin[:12]} wr18={wr_pin[:12]} mna17={mna_pin[:12]}"
    )


if __name__ == "__main__":
    main()
