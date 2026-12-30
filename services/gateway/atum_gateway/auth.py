"""LiteLLM custom auth: every caller is an Atum principal.

The bearer token is the desktop's MAS domain token; the platform's
GET /api/matrix/v1/me is the one authority that turns it into a principal.
Results are cached briefly by token hash, never by token. A Store-bound call
(any X-Atum-Store-* header, store.has_binding) always re-checks sign-in, so a
revoked session cannot reach paid instructions on a cached identity; every other
call keeps the 60-second cache.
"""

from __future__ import annotations

import hashlib
import hmac
import time
import uuid

import httpx
from fastapi import HTTPException, Request
from litellm.proxy._types import UserAPIKeyAuth

from atum_gateway.cloud import cloud_headers
from atum_gateway.company_turn import CompanyTurnHeaders, company_turn_enabled
from atum_gateway.company_work import CompanyWorkHeaders, company_work_enabled
from atum_gateway.context import current_request, request_received
from atum_gateway.embeddings import install_embedding_route
from atum_gateway.http_client import borrowed_async_client
from atum_gateway.settings import install_shutdown_handler, settings
from atum_gateway.store import has_binding, install_readiness_route
from atum_gateway.systemone import install_systemone_route

# LiteLLM imports this configured custom-auth module while creating its FastAPI app.
# Register the signed readiness route once in that app, before it begins serving.
install_readiness_route()
# Private embedding auth is its own opaque, database-bound capability. It must
# never fall through to MAS user/operator/cloud authentication below.
install_embedding_route()
# Close the shared ledger pool and pooled HTTP client cleanly on FastAPI shutdown.
install_shutdown_handler()

CACHE_SECONDS = 60
MAX_CACHED = 10_000
_cache: dict[str, tuple[str, float]] = {}


def _remember(digest: str, principal: str) -> None:
    now = time.monotonic()
    if len(_cache) >= MAX_CACHED:
        for stale in [k for k, (_, expires) in _cache.items() if expires <= now]:
            del _cache[stale]
        while len(_cache) >= MAX_CACHED:  # still full: drop the oldest insertions
            del _cache[next(iter(_cache))]
    _cache[digest] = (principal, now + CACHE_SECONDS)


def _principal(value: object) -> str:
    try:
        return str(uuid.UUID(str(value)))
    except ValueError:
        raise HTTPException(status_code=401, detail="atum_unauthorized") from None


async def resolve_principal(token: str, client: httpx.AsyncClient | None = None, *, fresh: bool = False) -> str:
    digest = hashlib.sha256(token.encode()).hexdigest()
    hit = _cache.get(digest)
    if hit and hit[1] > time.monotonic() and not fresh:
        return hit[0]
    try:
        async with borrowed_async_client(client, timeout=10, httpx_module=httpx) as http:
            response = await http.get(settings().platform_me_url, headers={"Authorization": f"Bearer {token}"})
    except httpx.HTTPError:
        raise HTTPException(status_code=503, detail="atum_identity_unavailable") from None
    if response.status_code != 200:
        # A fresh refusal also ends the cached identity, so the next ordinary call
        # looks the token up again instead of riding the old entry.
        _cache.pop(digest, None)
        raise HTTPException(status_code=401, detail="atum_unauthorized")
    try:
        principal = _principal(response.json().get("principal"))
    except HTTPException:
        _cache.pop(digest, None)
        raise
    _remember(digest, principal)
    return principal


CLOUD_PATHS = frozenset({"/chat/completions", "/v1/chat/completions"})


async def user_api_key_auth(request: Request, api_key: str) -> UserAPIKeyAuth:
    current_request.set(request)  # for the pre-call hook's disconnect check (context.py)
    request_received.set(time.monotonic())  # for the settlement's timing (context.py)
    # Check this first.  A cloud header is never permitted to fall through into
    # the cached MAS resolver or the staging operator escape hatch.
    cloud = cloud_headers(request, api_key)
    if isinstance(cloud, CompanyTurnHeaders):
        if request.method != "POST" or request.url.query or request.url.path not in CLOUD_PATHS:
            raise HTTPException(401, "atum_company_turn_unauthorized")
        if not company_turn_enabled():
            raise HTTPException(403, "capability_off")
        key_id = cloud.digest[:24]
        return UserAPIKeyAuth(api_key=key_id, user_id=f"company-turn:{key_id}",
                              metadata={"atum_company_turn": True})
    if isinstance(cloud, CompanyWorkHeaders):
        if request.method != "POST" or request.url.query or request.url.path not in CLOUD_PATHS:
            raise HTTPException(status_code=401, detail="atum_company_work_unauthorized")
        if not company_work_enabled():
            raise HTTPException(status_code=403, detail="capability_off")
        key_id = hashlib.sha256(cloud.grant.encode("ascii")).hexdigest()[:24]
        return UserAPIKeyAuth(
            api_key=key_id,
            user_id=f"company-work:{key_id}",
            metadata={"atum_company_work": True},
        )
    from atum_gateway.mac_jobs import MacHeaders
    if isinstance(cloud, MacHeaders):
        principal = await resolve_principal(cloud.credential, fresh=True)
        request.state.atum_mac_job_owner = principal
        return UserAPIKeyAuth(api_key=hashlib.sha256(cloud.credential.encode()).hexdigest()[:24],
                              user_id=principal, metadata={"atum_principal": principal})
    if cloud is not None:
        # cloud_headers checks the tuple's shape only; the controller credential and grant are
        # verified against the database later, inside the completion pre-call hook. So the tuple is
        # an identity for chat completions and nothing else: any other route that trusts custom_auth
        # (models, health, model/info, key and spend management) must not see it as authenticated.
        # Pinned like the Mac-job variant (mac_jobs.py); the controller only ever POSTs these paths.
        if request.method != "POST" or request.url.query or request.url.path not in CLOUD_PATHS:
            raise HTTPException(status_code=401, detail="atum_cloud_unauthorized")
        key_id = hashlib.sha256(cloud.credential.encode()).hexdigest()[:24]
        return UserAPIKeyAuth(api_key=key_id, user_id=f"cloud:{cloud.controller}",
          metadata={"atum_cloud_controller": cloud.controller})
    token = (api_key or "").removeprefix("Bearer ").strip()
    if not token or len(token) > 16384:
        raise HTTPException(status_code=401, detail="atum_unauthorized")
    operator = settings().operator_token
    if operator and hmac.compare_digest(token.encode(), operator.encode()):
        principal = _principal(request.headers.get("x-atum-principal"))
        metadata = {"atum_principal": principal, "atum_operator": True}
    else:
        principal = await resolve_principal(token, fresh=has_binding(request))
        metadata = {"atum_principal": principal}
    key_id = hashlib.sha256(token.encode()).hexdigest()[:24]
    return UserAPIKeyAuth(api_key=key_id, user_id=principal, metadata=metadata)


# This route is deliberately outside LiteLLM: OpenRouter System One has its own
# typed API, while the gateway's proxy hooks meter only chat completions.
install_systemone_route(user_api_key_auth)
