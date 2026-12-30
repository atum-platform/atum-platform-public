#!/usr/bin/env python3
"""Dependency-free cross-language validator for the Phase 0 fixture bytes."""

from __future__ import annotations

import hashlib
import hmac
import json
import re
import unicodedata
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent
FIXTURES = ROOT / "fixtures"
UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
SUBJECT = re.compile(r"^ps_[A-Za-z0-9_-]{8,128}$")
CONSENT = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$")


def load(name: str) -> dict[str, Any]:
    return json.loads((FIXTURES / name).read_text(encoding="utf-8"))


def canonical(value: Any) -> str:
    if isinstance(value, dict):
        return "{" + ",".join(
            json.dumps(unicodedata.normalize("NFC", key), ensure_ascii=False, separators=(",", ":"))
            + ":" + canonical(value[key])
            for key in sorted(value)
        ) + "}"
    if isinstance(value, list):
        return "[" + ",".join(canonical(entry) for entry in value) + "]"
    if isinstance(value, str):
        value = unicodedata.normalize("NFC", value)
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


def uuid8(key: bytes, message: str) -> str:
    raw = bytearray(hmac.new(key, message.encode("utf-8"), hashlib.sha256).digest()[:16])
    raw[6] = (raw[6] & 0x0F) | 0x80
    raw[8] = (raw[8] & 0x3F) | 0x80
    text = raw.hex()
    return f"{text[:8]}-{text[8:12]}-{text[12:16]}-{text[16:20]}-{text[20:]}"


def strict_keys(value: Any, keys: set[str]) -> bool:
    return isinstance(value, dict) and set(value) == keys


def valid_turn(value: Any, version: str) -> bool:
    if not strict_keys(value, {"profile", "turn_id", "conversation_id", "subject", "message", "context"}):
        return False
    if value["profile"] != f"atum.turn-memory/{version}" or not UUID.match(value["turn_id"]) or not UUID.match(value["conversation_id"]):
        return False
    subject = value["subject"]
    base = {"subject_id", "installation_id", "locale", "display_name"}
    if not isinstance(subject, dict) or not SUBJECT.match(subject.get("subject_id", "")) or not UUID.match(subject.get("installation_id", "")):
        return False
    if not isinstance(subject.get("locale"), str) or not 2 <= len(subject["locale"]) <= 35:
        return False
    if not isinstance(subject.get("display_name"), str) or not 1 <= len(subject["display_name"]) <= 200:
        return False
    if version == "1":
        if set(subject) != base:
            return False
    elif subject.get("authority") == "guest":
        if set(subject) != base | {"authority"}:
            return False
    elif subject.get("authority") == "linked":
        if set(subject) != base | {"authority", "link_epoch"} or not isinstance(subject.get("link_epoch"), int) or not 1 <= subject["link_epoch"] <= 2_147_483_647:
            return False
    else:
        return False
    message = value["message"]
    if not strict_keys(message, {"text", "attachments"}) or not isinstance(message["text"], str) or not 1 <= len(message["text"]) <= 20_000 or message["attachments"] != []:
        return False
    context = value["context"]
    if not strict_keys(context, {"channel", "client", "capabilities", "memory", "handoff"}):
        return False
    if context["channel"] != "atum" or context["client"] not in {"web", "desktop", "mobile"} or context["handoff"] is not None:
        return False
    if context["capabilities"] != {"version": 1, "enabled": []}:
        return False
    memory = context["memory"]
    return strict_keys(memory, {"state", "context_id", "entries"}) and memory["state"] == "not_supplied" and UUID.match(memory["context_id"]) is not None and memory["entries"] == []


def main() -> None:
    turns = load("turn-memory-vectors.json")
    for vector in turns["vectors"]:
        actual = valid_turn(vector["value"], vector["schema"][-1])
        assert actual is vector["valid"], vector["name"]

    derivations = load("derivation-vectors.json")
    key = bytes.fromhex(derivations["key_hex"])
    assert len(key) == 32
    assert CONSENT.match(derivations["canonical_guest_consent_at"])
    assert derivations["canonical_guest_consent_at"].endswith(".123456Z")
    for vector in derivations["vectors"]:
        assert not vector["message"].endswith("\n"), vector["name"]
        assert uuid8(key, vector["message"]) == vector["conversation_id"], vector["name"]
    for vector in derivations["fingerprints"]:
        assert canonical(json.loads(vector["canonical_json"])) == vector["canonical_json"], vector["name"]
        assert hashlib.sha256(vector["canonical_json"].encode("utf-8")).hexdigest() == vector["sha256"], vector["name"]

    contract = load("phase0-contract.json")
    assert contract["app"]["guest_enabled"] is True
    assert contract["app"]["direct_profile"] == "atum.turn-memory/2"
    outcomes = {entry["outcome"]: entry for entry in contract["outcome_actions"]}
    assert outcomes["guest_limit_reached"]["action"] == {"kind": "connect_account", "app": "skinexa"}
    assert outcomes["quota_unavailable"]["login_remedy"] is False
    assert all(entry["auto_redispatch"] is False for entry in outcomes.values())
    authority = load("authority-vectors.json")
    by_name = {entry["name"]: entry for entry in authority["vectors"]}
    assert by_name["never-linked current guest"]["G"] is True
    assert by_name["unlinked only after fresh explicit reconsent"]["G"] is True
    assert by_name["old artifact after microsecond reconsent"]["G"] is False
    assert by_name["validation never creates a missing installation"]["writes"] == 0
    assert load("lane-x.json")["quota_failure_mode"] == "fail_closed"
    assert load("lane-p.json")["apply"] is False
    assert load("lane-c.json")["quota_unavailable_login_remedy"] is False
    print("PASS app-bots/v2 fixtures")


if __name__ == "__main__":
    main()
