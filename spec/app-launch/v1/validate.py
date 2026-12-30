import base64
import copy
import hashlib
import json
import re
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit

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
    if not isinstance(value, dict) or set(value) != expected:
        raise ValueError(f"unexpected keys: {sorted(value) if isinstance(value, dict) else value}")


UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$")
PAIRWISE = re.compile(r"^ps_[A-Za-z0-9_-]{43}$")
ROUTE = re.compile(r"^[a-z][a-z0-9_-]{0,63}$")
KEY_ID = re.compile(r"^[!-~]{1,128}$")
ORIGIN = re.compile(r"^https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?::([1-9][0-9]{0,4}))?/?$")
UTC_MILLIS = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")


def assert_uuid(value: object) -> None:
    if not isinstance(value, str) or UUID.fullmatch(value) is None:
        raise ValueError("invalid uuid")


def parse_timestamp(value: object) -> datetime:
    if not isinstance(value, str) or UTC_MILLIS.fullmatch(value) is None:
        raise ValueError("invalid timestamp")
    try:
        parsed = datetime.strptime(value, "%Y-%m-%dT%H:%M:%S.%fZ")
    except ValueError as error:
        raise ValueError("invalid timestamp") from error
    if parsed.strftime("%Y-%m-%dT%H:%M:%S.%fZ")[:-4] + "Z" != value:
        raise ValueError("invalid timestamp")
    return parsed


def assert_origin(value: object) -> None:
    """Canonical HTTPS origin: lowercase ASCII DNS labels with a letter-initial final label (no IP literals), optional non-default port 1..65535 without a leading zero, optional single trailing slash. The grammar is the pattern plus the port rule; urlsplit is only a belt-and-braces check."""
    if not isinstance(value, str) or len(value) > 2048:
        raise ValueError("invalid origin")
    match = ORIGIN.fullmatch(value)
    if match is None:
        raise ValueError("invalid origin")
    if match.group(1) is not None:
        port = int(match.group(1))
        if port < 1 or port > 65535 or port == 443:
            raise ValueError("invalid origin")
    parts = urlsplit(value)
    if parts.scheme != "https" or not parts.hostname or parts.path not in ("", "/") or parts.query or parts.fragment:
        raise ValueError("invalid origin")


def assert_payload(payload: dict) -> None:
    exact_keys(payload, {"app_id", "app_version_id", "audience", "expires_at", "issued_at", "issuer", "key_id", "launch", "operation", "profile", "protocol_version", "purpose", "subject"})
    if payload.get("profile") != "atum.app-launch/1":
        raise ValueError("wrong profile")
    if payload.get("purpose") != "app_launch":
        raise ValueError("wrong purpose")
    if payload.get("operation") != "session.create":
        raise ValueError("wrong operation")
    if payload.get("protocol_version") != 0 or isinstance(payload.get("protocol_version"), bool):
        raise ValueError("wrong protocol_version")
    if not isinstance(payload.get("key_id"), str) or KEY_ID.fullmatch(payload["key_id"]) is None:
        raise ValueError("invalid key_id")
    assert_origin(payload.get("issuer"))
    assert_origin(payload.get("audience"))
    assert_uuid(payload.get("app_id"))
    assert_uuid(payload.get("app_version_id"))
    issued = parse_timestamp(payload.get("issued_at"))
    expires = parse_timestamp(payload.get("expires_at"))
    ttl = (expires - issued).total_seconds()
    if ttl <= 0 or ttl > 60:
        raise ValueError("invalid TTL")
    launch = payload.get("launch")
    exact_keys(launch, {"launch_id", "route_id"})
    assert_uuid(launch.get("launch_id"))
    if not isinstance(launch.get("route_id"), str) or ROUTE.fullmatch(launch["route_id"]) is None:
        raise ValueError("invalid route_id")
    subject = payload.get("subject")
    if not isinstance(subject, dict):
        raise ValueError("invalid subject")
    state = subject.get("link_state")
    if state == "linked":
        exact_keys(subject, {"installation_id", "link_epoch", "link_state", "pairwise_subject"})
        epoch = subject.get("link_epoch")
        if not isinstance(epoch, int) or isinstance(epoch, bool) or not 1 <= epoch <= 2_147_483_647:
            raise ValueError("invalid link_epoch")
    elif state == "shadow":
        exact_keys(subject, {"installation_id", "link_state", "pairwise_subject"})
    else:
        raise ValueError("invalid link_state")
    if not isinstance(subject.get("pairwise_subject"), str) or PAIRWISE.fullmatch(subject["pairwise_subject"]) is None:
        raise ValueError("invalid pairwise subject")
    assert_uuid(subject.get("installation_id"))


directory = Path(__file__).parent
contract_bytes = (directory / "app-launch-contract.json").read_bytes()
expected_digest = (directory / "PINNED-SHA256").read_text().strip()
assert hashlib.sha256(contract_bytes).hexdigest() == expected_digest
contract = json.loads(contract_bytes)
assert contract["profile"] == "atum.app-launch/1"
assert contract["protocol_release"] == "0.7.13"
assert contract["signing"]["domain"] == "atum.app-launch.v1\0"
lifecycle_pin = (directory / ".." / ".." / "lifecycle" / "v2" / "PINNED-SHA256").read_text().strip()
assert contract["related_contracts"]["atum.app-lifecycle/2"] == lifecycle_pin

key = Ed25519PublicKey.from_public_bytes(decode(contract["fixture_key"]["public_key_base64url"]))
for fixture in contract["fixtures"]:
    payload = decode(fixture["payload_base64url"])
    signature = decode(fixture["signature_base64url"])
    assert len(signature) == 64
    key.verify(signature, contract["signing"]["domain"].encode() + payload)
    try:
        key.verify(signature, b"atum.app-lifecycle.v2\0" + payload)
        raise AssertionError("lifecycle signing-domain crossover accepted")
    except InvalidSignature:
        pass
    parsed = json.loads(payload.decode("utf-8"))
    assert_payload(parsed)
    assert parsed["operation"] == fixture["operation"]
    assert parsed["launch"]["launch_id"] == fixture["launch_id"]
    assert parsed["subject"]["link_state"] == fixture["subject"]

linked = json.loads(decode(contract["fixtures"][0]["payload_base64url"]).decode())
invalid_payloads = []
for mutation in ("operation", "purpose", "protocol", "path", "route_path", "missing_epoch", "shadow_epoch", "user_id", "email", "display_name", "legacy_subject", "ttl", "key_id_unicode", "key_id_long", "empty_host", "userinfo", "port_zero", "port_high", "port_default", "host_upper", "host_unicode", "host_ipv6", "host_ipv4", "host_hex", "port_leading_zero", "port_unicode_digit"):
    value = copy.deepcopy(linked)
    if mutation == "operation":
        value["operation"] = "session.refresh"
    elif mutation == "purpose":
        value["purpose"] = "app_lifecycle"
    elif mutation == "protocol":
        value["protocol_version"] = 1
    elif mutation == "path":
        value["launch"] = {"launch_id": value["launch"]["launch_id"], "path": "/readings"}
    elif mutation == "route_path":
        value["launch"]["route_id"] = "/readings"
    elif mutation == "missing_epoch":
        del value["subject"]["link_epoch"]
    elif mutation == "shadow_epoch":
        value["subject"]["link_state"] = "shadow"
    elif mutation == "user_id":
        value["subject"]["user_id"] = "11111111-1111-4111-8111-111111111111"
    elif mutation == "email":
        value["subject"]["email"] = "person@example.com"
    elif mutation == "display_name":
        value["display_name"] = "Minh"
    elif mutation == "legacy_subject":
        value["subject"]["pairwise_subject"] = "77777777-7777-4777-8777-777777777777"
    elif mutation == "ttl":
        value["expires_at"] = "2026-09-02T10:01:00.001Z"
    elif mutation == "key_id_unicode":
        value["key_id"] = "k\u00e9y"
    elif mutation == "key_id_long":
        value["key_id"] = "k" * 129
    elif mutation == "empty_host":
        value["issuer"] = "https://"
    elif mutation == "userinfo":
        value["audience"] = "https://user@moon.example"
    elif mutation == "port_zero":
        value["issuer"] = "https://atum.example:0"
    elif mutation == "port_high":
        value["issuer"] = "https://atum.example:65536"
    elif mutation == "port_default":
        value["issuer"] = "https://atum.example:443"
    elif mutation == "host_upper":
        value["issuer"] = "https://Atum.example"
    elif mutation == "host_unicode":
        value["issuer"] = "https://\u00e9.example"
    elif mutation == "host_ipv6":
        value["issuer"] = "https://[::1]"
    elif mutation == "host_ipv4":
        value["issuer"] = "https://127.0.0.1"
    elif mutation == "host_hex":
        value["issuer"] = "https://0x7f.1"
    elif mutation == "port_leading_zero":
        value["issuer"] = "https://atum.example:08443"
    else:
        # Python's \d is Unicode-aware; the grammar uses [0-9] so this Arabic-Indic zero must fail.
        value["issuer"] = "https://x:8\u0660"
    invalid_payloads.append(value)

for accepted in ("https://atum.example:8443/", "https://atum.example/", "https://a.b-c.example:65535", "https://1.a1.example"):
    value = copy.deepcopy(linked)
    value["issuer"] = accepted
    assert_payload(value)

for value in invalid_payloads:
    try:
        assert_payload(value)
        raise AssertionError("mandatory app launch negative vector accepted")
    except ValueError:
        pass

assert len(contract["mandatory_negative_vectors"]) == 38
assert len(set(contract["mandatory_negative_vectors"])) == 38
assert sorted(contract["integration_obligations"]) == ["IO-1", "IO-2", "IO-3", "IO-4"]
print("APP_LAUNCH_V1_OK implementation=python fixtures=2 targeted_negative_vectors=26 catalogue=38")
