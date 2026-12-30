"""Enrollment comes from trusted platform configuration, never request JSON."""
import hashlib
import hmac
import uuid
from dataclasses import dataclass
from errors import Failure

@dataclass(frozen=True)
class Enrollment:
    computer: str
    incarnation: str
    digest: str
    owners: frozenset[str]

def canonical_uuid(value):
    if not isinstance(value, str):
        raise Failure('invalid_request', 400)
    try:
        if str(uuid.UUID(value)) != value:
            raise ValueError()
    except ValueError:
        raise Failure('invalid_request', 400) from None
    return value

def bearer(headers):
    value = headers.get('authorization', '')
    if not value.startswith('Bearer ') or not value[7:] or len(value) > 8192:
        raise Failure('credential_denied', 401)
    return value[7:]

def authenticate(headers, enrollments):
    token = bearer(headers)
    digest = hashlib.sha256(token.encode()).hexdigest()
    for entry in enrollments:
        if (entry.computer == headers.get('x-atum-computer')
                and entry.incarnation == headers.get('x-atum-incarnation')
                and hmac.compare_digest(entry.digest, digest)):
            return entry
    raise Failure('host_denied')
