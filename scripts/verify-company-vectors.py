#!/usr/bin/env python3
"""Independent exact-byte and policy vectors for company contract packs."""

from __future__ import annotations

import hashlib
import json
import re
import sys
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

ROOT = Path(__file__).resolve().parent.parent


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def verify_board(loaded: list[dict[str, Any]]) -> None:
    done, eligibility = loaded
    require(done["origin"] == "cos" and done["completionAuthority"]["signal"]["kind"] == "matrix_event",
            "Done must retain an exact human completion signal even when CoS applies it")
    for vector in eligibility["vectors"]:
        eligible = vector["accepted"] and vector["status"] != "done" and not vector["archived"] and vector["hasDue"]
        require(eligible == vector["eligible"], vector["name"])


def verify_board_v11(loaded: list[dict[str, Any]]) -> None:
    page, commit = loaded
    for item in page["items"]:
        require(bool(item["claim"]["holderId"]), "claim holderId")
        require(bool(re.fullmatch(r"[A-Za-z0-9_-]{32,512}", item["claim"]["leaseToken"])), "claim leaseToken")
        require(len(item["recipients"]) == len(item["recipientMemberRefs"]), "one fact per recipient")
        require(all(fact["memberRef"] in item["recipientMemberRefs"] for fact in item["recipients"]), "recipient identity")
        require(all(fact["preferenceSource"] == "company_default" for fact in item["recipients"]), "default facts labelled")
        require(len(item["timeZone"]) >= 3, "card time zone")
    require(bool(page["items"][0]["claim"]["leaseExpiresAt"]), "claim expiry")
    require(commit["claimToken"] == page["items"][0]["claim"]["leaseToken"], "commit claim token")
    require(commit["claimGeneration"] >= 1, "commit claim generation")


def verify_project_brain_v4(loaded: list[dict[str, Any]]) -> None:
    brief, commit = loaded[0]["brief"], loaded[1]
    require("commitments" not in brief, "v4 cannot contain a second commitment ledger")
    require(all(task["accepted"] and task["status"] != "suggested" for task in brief["tasks"]["accepted"]),
            "accepted task projection drift")
    require(all(not task["accepted"] and task["status"] == "suggested" for task in brief["tasks"]["suggested"]),
            "Suggested projection drift")
    require(commit["boardRevision"] == brief["freshness"]["boardRevision"], "board revision mismatch")


def verify_project_brain_v41(loaded: list[dict[str, Any]]) -> None:
    snapshot, checkpoint = loaded
    require(1 <= len(snapshot["displayName"]) <= 120, "display name bound")
    require(all(task["accepted"] and task["status"] != "suggested" for task in snapshot["acceptedTasks"]), "accepted drift")
    require(all(not task["accepted"] and task["status"] == "suggested" for task in snapshot["suggestedTasks"]), "Suggested drift")
    require(bool(re.fullmatch(r"[0-9a-f]{64}", snapshot["cardRevisionDigest"])), "card digest shape")
    require(checkpoint["state"] == "caught_up", "checkpoint state")
    require(checkpoint["factsStreamPosition"] >= checkpoint["observedStreamPosition"], "checkpoint caught up")
    observed = datetime.fromisoformat(checkpoint["observedAt"].replace("Z", "+00:00"))
    valid = datetime.fromisoformat(checkpoint["checkpointValidUntil"].replace("Z", "+00:00"))
    require(0 < (valid - observed).total_seconds() <= 300, "checkpoint validity window")


def verify_ai_release_b(loaded: list[dict[str, Any]]) -> None:
    binding = loaded[0]["items"][0]
    require(binding["owner"]["kind"] == "company" and isinstance(binding["owner"]["companyId"], str),
            "assignment: explicit company owner branch required")
    require("ownerUserId" not in binding and "ownerUserId" not in binding["owner"],
            "assignment: personal owner fields forbidden")
    grant = loaded[1]
    require(grant["grantProfile"] == "atum.company-ai/1" and grant["funding"] == "company_wallet",
            "grant: Company AI profile and funding discriminator required")
    require(grant["owner"]["kind"] == "company" and grant["payer"]["kind"] == "company_wallet"
            and grant["owner"]["companyId"] == grant["payer"]["companyId"] == grant["scope"]["companyId"],
            "grant: company owner, payer and scope must match")
    require(grant["tools"] == [], "grant: Company AI answer profile has no model tools")
    require("ownerUserId" not in grant and "trial" not in grant,
            "grant: personal authority fields forbidden")


SUITES: dict[str, tuple[str, tuple[tuple[str, str], ...], Callable[[list[dict[str, Any]]], None]]] = {
    "board": (
        "COMPANY_BOARD_VECTORS_OK",
        (
            ("spec/company-board/v1/fixtures/mutation-done.event.json", "3ad5d240c8bd0a53fe5ba0eb3b4c7824cf32fc61c25191bba0124c995e12fbd3"),
            ("spec/company-board/v1/fixtures/reminder-eligibility.vectors.json", "f0ddd2acb07f80bf44bd7117739717e6f0b7a4bfac6b92948faf03fceca02091"),
        ),
        verify_board,
    ),
    "board-v11": (
        "COMPANY_BOARD_V11_VECTORS_OK",
        (
            ("spec/company-board/v1.1/fixtures/reminder-work.response.json", "760a9f57cf05be860c1ef22006bc3b5c812af7432dcbf9400f65f07e0739e94f"),
            ("spec/company-board/v1.1/fixtures/reminder-commit.request.json", "6ddc9e7edbcc965416e4436215c06e03465a7d2a043ff79055da31470c555138"),
        ),
        verify_board_v11,
    ),
    "project-brain-v4": (
        "COMPANY_PROJECT_BRAIN_V4_VECTORS_OK",
        (
            ("spec/company-project-brain/v4/fixtures/brain-live.response.json", "0748f1a60bfe15100a7a45d359db3a683aa5a3c18ffee6ec47c0e875006f312a"),
            ("spec/company-project-brain/v4/fixtures/summary-commit.request.json", "48765631de6778f402edfe1e7c43d0f3360859ed047deeb124c9126d86e6cdff"),
        ),
        verify_project_brain_v4,
    ),
    "project-brain-v41": (
        "COMPANY_PROJECT_BRAIN_V41_VECTORS_OK",
        (
            ("spec/company-project-brain/v4.1/fixtures/snapshot.response.json", "504cdde14824f4756b621782359b6337a8afcfd640ab36b33af23c4cbcd681c9"),
            ("spec/company-project-brain/v4.1/fixtures/checkpoint.response.json", "b926ec090cc8a4145e4fd12dfba73b29b83e640ad00d14b6330b8d0c40e41207"),
        ),
        verify_project_brain_v41,
    ),
    "ai-release-b": (
        "COMPANY_AI_VECTORS_OK",
        (
            ("spec/company-ai/v1/fixtures/assignment-work.response.json", "e1495bfbe6c551d2fbe27a900323a557bc41e07a1823ac783afa49ae81723ab1"),
            ("spec/company-funding/v2/fixtures/gateway-grant.response.json", "2800188722f5fb07c7d364e8fd831a5fe90cf305152123d934849c3ec7a80593"),
        ),
        verify_ai_release_b,
    ),
}


def main(argv: list[str]) -> None:
    names = argv if argv else list(SUITES.keys())
    for name in names:
        require(name in SUITES, f"unknown company vector suite: {name} (expected one of: {', '.join(SUITES)})")
        banner, vectors, verify = SUITES[name]
        loaded: list[dict[str, Any]] = []
        for relative, expected in vectors:
            raw = (ROOT / relative).read_bytes()
            require(hashlib.sha256(raw).hexdigest() == expected, f"{relative}: byte digest drift")
            text = raw.decode("utf-8")
            value = json.loads(text)
            require(json.dumps(value, ensure_ascii=False, separators=(",", ":")) + "\n" == text,
                    f"{relative}: not compact exact JSON")
            loaded.append(value)
        verify(loaded)
        print(f"{banner} vectors={len(vectors)}")


if __name__ == "__main__":
    main(sys.argv[1:])
