import base64
import copy
import hashlib
import json
import re
from datetime import datetime
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey


def decode(value: str) -> bytes:
    if "=" in value:
        raise ValueError("padding forbidden")
    raw = base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))
    if base64.urlsafe_b64encode(raw).decode().rstrip("=") != value:
        raise ValueError("noncanonical base64url")
    return raw


def exact_keys(value: dict, expected: set[str]) -> None:
    if set(value) != expected:
        raise ValueError(f"unexpected keys: {sorted(value)}")


UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
PAIRWISE = re.compile(r"^ps_[A-Za-z0-9_-]{43}$")
DIGEST = re.compile(r"^[A-Za-z0-9_-]{43}$")
UTC_MILLIS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")
OPERATIONS = {"claim.redeemed", "link.unlinked"}


def assert_uuid(value: object) -> None:
    if not isinstance(value, str) or UUID.fullmatch(value) is None:
        raise ValueError("invalid uuid")


def assert_timestamp(value: object) -> None:
    if not isinstance(value, str) or UTC_MILLIS.fullmatch(value) is None:
        raise ValueError("invalid timestamp")
    try:
        parsed = datetime.strptime(value, "%Y-%m-%dT%H:%M:%S.%fZ")
    except ValueError as error:
        raise ValueError("invalid timestamp") from error
    if parsed.strftime("%Y-%m-%dT%H:%M:%S.%fZ")[:-4] + "Z" != value:
        raise ValueError("invalid timestamp")


def assert_event(payload: dict) -> None:
    exact_keys(payload, {"app_id", "app_version_id", "audience", "event", "expires_at", "issued_at", "issuer", "key_id", "operation", "profile", "protocol_version", "purpose"})
    if payload.get("profile") != "atum.app-lifecycle/2" or payload.get("operation") not in OPERATIONS:
        raise ValueError("invalid operation/profile")
    event = payload.get("event", {})
    exact_keys(event, {"app_id", "app_version_id", "data", "event_id", "occurred_at", "profile", "type"})
    if event.get("type") != payload["operation"]:
        raise ValueError("event operation mismatch")
    if event.get("app_id") != payload.get("app_id") or event.get("app_version_id") != payload.get("app_version_id"):
        raise ValueError("event app binding mismatch")
    assert_uuid(payload.get("app_id"))
    assert_uuid(payload.get("app_version_id"))
    assert_uuid(event.get("event_id"))
    assert_timestamp(event.get("occurred_at"))
    assert_timestamp(payload.get("issued_at"))
    assert_timestamp(payload.get("expires_at"))
    data = event.get("data", {})
    epoch = data.get("link_epoch")
    if not isinstance(epoch, int) or isinstance(epoch, bool) or not 1 <= epoch <= 2_147_483_647:
        raise ValueError("invalid link_epoch")
    if not isinstance(data.get("pairwise_subject"), str) or PAIRWISE.fullmatch(data["pairwise_subject"]) is None:
        raise ValueError("invalid pairwise subject")
    if not isinstance(data.get("external_account_ref_hash"), str) or DIGEST.fullmatch(data["external_account_ref_hash"]) is None:
        raise ValueError("invalid external ref hash")
    assert_uuid(data.get("installation_id"))
    if "link_id" in data:
        raise ValueError("link_id forbidden")

    if payload["operation"] == "claim.redeemed":
        if event.get("profile") != "atum.claims/1":
            raise ValueError("wrong claim event profile")
        exact_keys(data, {"claim_id", "external_account_ref_hash", "installation_id", "link_epoch", "pairwise_subject"})
        assert_uuid(data.get("claim_id"))
    else:
        if event.get("profile") != "atum.link/1":
            raise ValueError("wrong unlink event profile")
        exact_keys(data, {"assertions_revoked_at", "data_disposition", "external_account_ref_hash", "installation_id", "link_epoch", "pairwise_subject", "reason"})
        assert_timestamp(data.get("assertions_revoked_at"))
        if data.get("data_disposition") != "app_retains":
            raise ValueError("unlink may not authorize deletion")
        if data.get("reason") not in {"member_disconnected", "app_requested", "operator", "membership_suspended", "membership_retired"}:
            raise ValueError("invalid unlink reason")


directory = Path(__file__).parent
contract_bytes = (directory / "lifecycle-contract.json").read_bytes()
expected_digest = (directory / "PINNED-SHA256").read_text().strip()
assert hashlib.sha256(contract_bytes).hexdigest() == expected_digest
contract = json.loads(contract_bytes)
assert contract["profile"] == "atum.app-lifecycle/2"
assert contract["protocol_release"] == "0.7.12"
assert contract["signing"]["domain"] == "atum.app-lifecycle.v2\0"
assert contract["predecessor"] == {
    "profile": "atum.app-lifecycle/1",
    "sha256": "f2829a22606f3ee5f2f77c5cd19f553360265bf0eb4ca5b974695def55a078d6",
}

key = Ed25519PublicKey.from_public_bytes(decode(contract["fixture_key"]["public_key_base64url"]))
for fixture in contract["fixtures"]:
    payload = decode(fixture["payload_base64url"])
    signature = decode(fixture["signature_base64url"])
    assert len(signature) == 64
    key.verify(signature, contract["signing"]["domain"].encode() + payload)
    try:
        key.verify(signature, b"atum.app-lifecycle.v1\0" + payload)
        raise AssertionError("v1 signing-domain crossover accepted")
    except InvalidSignature:
        pass
    parsed = json.loads(payload.decode("utf-8"))
    assert_event(parsed)
    assert parsed["operation"] == fixture["operation"]
    assert parsed["event"]["event_id"] == fixture["event_id"]

claim = json.loads(decode(contract["fixtures"][0]["payload_base64url"]).decode())
invalid_payloads = []
for mutation in ("unknown_operation", "mismatch", "missing_epoch", "zero", "negative", "fraction", "link_id"):
    value = copy.deepcopy(claim)
    if mutation == "unknown_operation":
        value["operation"] = "identity.deleted"
    elif mutation == "mismatch":
        value["operation"] = "link.unlinked"
    elif mutation == "missing_epoch":
        del value["event"]["data"]["link_epoch"]
    elif mutation == "zero":
        value["event"]["data"]["link_epoch"] = 0
    elif mutation == "negative":
        value["event"]["data"]["link_epoch"] = -1
    elif mutation == "fraction":
        value["event"]["data"]["link_epoch"] = 1.5
    else:
        value["event"]["data"]["link_id"] = "11111111-1111-4111-8111-111111111111"
    invalid_payloads.append(value)

for value in invalid_payloads:
    try:
        assert_event(value)
        raise AssertionError("mandatory lifecycle v2 negative vector accepted")
    except ValueError:
        pass

unlink = json.loads(decode(contract["fixtures"][1]["payload_base64url"]).decode())
unlink["event"]["data"]["data_disposition"] = "app_deletes"
try:
    assert_event(unlink)
    raise AssertionError("unlink deletion inference accepted")
except ValueError:
    pass

assert len(contract["mandatory_negative_vectors"]) == 32
assert len(set(contract["mandatory_negative_vectors"])) == 32
print("LIFECYCLE_V2_OK implementation=python fixtures=2 targeted_negative_vectors=8 catalogue=32")
