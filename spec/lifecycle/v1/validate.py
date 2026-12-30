import base64
import hashlib
import json
import re
from pathlib import Path

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey


def decode(value: str) -> bytes:
    if "=" in value:
        raise ValueError("padding forbidden")
    raw = base64.urlsafe_b64decode(value + "=" * ((4 - len(value) % 4) % 4))
    if base64.urlsafe_b64encode(raw).decode().rstrip("=") != value:
        raise ValueError("noncanonical base64url")
    return raw


contract_path = Path(__file__).parent / "lifecycle-contract.json"
contract_bytes = contract_path.read_bytes()
expected_digest = (Path(__file__).parent / "PINNED-SHA256").read_text().strip()
assert hashlib.sha256(contract_bytes).hexdigest() == expected_digest
contract = json.loads(contract_bytes)
fixture = contract["fixture"]
payload = decode(fixture["payload_base64url"])
key = Ed25519PublicKey.from_public_bytes(decode(fixture["public_key_base64url"]))
key.verify(decode(fixture["signature_base64url"]), contract["signing"]["domain"].encode() + payload)
parsed = json.loads(payload.decode("utf-8"))
assert parsed["profile"] == contract["profile"]
assert parsed["event"]["event_id"] == fixture["event_id"]
assert re.fullmatch(r"ps_[A-Za-z0-9_-]{43}", parsed["event"]["data"]["pairwise_subject"])
try:
    key.verify(decode(fixture["signature_base64url"]), b"atum.agent-grant.v1\0" + payload)
    raise AssertionError("domain crossover accepted")
except Exception as error:
    if isinstance(error, AssertionError):
        raise
print("LIFECYCLE_V1_OK implementation=python vectors=4")
