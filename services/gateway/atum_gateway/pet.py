"""Narrow, catalog-funded boundary for the personal-pet draft model alias.

The pet renderer can make at most two model calls for one user-visible draft
round (the original design and one repair).  It is deliberately separate from
ordinary managed inference: it uses no customer wallet hold or paid Store
prefix, and the database records the platform subsidy against the authenticated
owner and a request UUID supplied only in a header.
"""

from __future__ import annotations

import uuid
from typing import Any

from fastapi import HTTPException

HATCH_ALIAS = "hatch"
HATCH_MAX_INPUT_TOKENS = 12_000
HATCH_MAX_REQUEST_BYTES = 512 * 1024
HATCH_MAX_CALLS_PER_ROUND = 2
HATCH_MAX_ROUND_CEILING = 20_000_000_000
PET_OPERATION_HEADER = "x-atum-pet-operation"


def operation_id(request: Any) -> str:
    """Return the canonical request-bound operation UUID, never body metadata."""
    value = request.headers.get(PET_OPERATION_HEADER) if request is not None else None
    try:
        parsed = uuid.UUID(str(value))
    except (ValueError, TypeError, AttributeError):
        raise HTTPException(status_code=400, detail="atum_pet_operation_required") from None
    if str(parsed) != value:
        raise HTTPException(status_code=400, detail="atum_pet_operation_required")
    return str(parsed)


def reservation_id(value: Any) -> str:
    """Validate the service-only reservation returned by the database function."""
    try:
        return str(uuid.UUID(str(value)))
    except (ValueError, TypeError, AttributeError):
        raise ValueError("invalid pet reservation") from None
