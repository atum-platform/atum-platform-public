from types import SimpleNamespace

import httpx
import pytest
from fastapi import HTTPException
from starlette.datastructures import Headers

import atum_gateway.auth as auth
from atum_gateway.pricing import Rates
from atum_gateway.settings import Settings

PRINCIPAL = "20000000-0000-4000-8000-000000000001"


class AuthResult:
    """Keep the auth boundary test independent of LiteLLM's optional JWT extras."""
    def __init__(self, **kwargs):
        self.__dict__.update(kwargs)


def use_settings(monkeypatch, operator=None, store=False):
    configured = Settings("unused", "https://platform.test/api/matrix/v1/me", Rates(), {}, None, operator,
                          *(("https://market.test", "k" * 32) if store else ()))
    monkeypatch.setattr(auth, "settings", lambda: configured)


@pytest.fixture(autouse=True)
def empty_cache(monkeypatch):
    auth._cache.clear()
    monkeypatch.setattr(auth, "UserAPIKeyAuth", AuthResult)


async def test_platform_identity_is_resolved_once_and_cached(monkeypatch):
    use_settings(monkeypatch)
    seen = []

    def platform(request):
        seen.append(request.headers["authorization"])
        return httpx.Response(200, json={"issuer": "i", "subject": "s", "principal": PRINCIPAL})

    client = httpx.AsyncClient(transport=httpx.MockTransport(platform))
    assert await auth.resolve_principal("token", client) == PRINCIPAL
    assert await auth.resolve_principal("token", client) == PRINCIPAL
    assert seen == ["Bearer token"]


@pytest.mark.parametrize("status, body", [(401, {}), (200, {"principal": "not-a-uuid"})])
async def test_rejected_or_malformed_identity_is_401(monkeypatch, status, body):
    use_settings(monkeypatch)
    client = httpx.AsyncClient(transport=httpx.MockTransport(lambda r: httpx.Response(status, json=body)))
    with pytest.raises(HTTPException) as refused:
        await auth.resolve_principal("token", client)
    assert refused.value.status_code == 401


async def test_operator_path_needs_the_exact_configured_token(monkeypatch):
    use_settings(monkeypatch, operator="operator-secret")
    request = SimpleNamespace(headers={"x-atum-principal": PRINCIPAL})
    operator = await auth.user_api_key_auth(request, "Bearer operator-secret")
    assert operator.user_id == PRINCIPAL and operator.metadata["atum_operator"] is True

    async def refuse(token, client=None, **_):
        raise HTTPException(status_code=401)

    monkeypatch.setattr(auth, "resolve_principal", refuse)
    with pytest.raises(HTTPException):
        await auth.user_api_key_auth(request, "Bearer operator-secre")


async def test_without_operator_configured_any_token_goes_to_the_platform(monkeypatch):
    use_settings(monkeypatch)
    calls = []

    async def platform(token, client=None, **_):
        calls.append(token)
        return PRINCIPAL

    monkeypatch.setattr(auth, "resolve_principal", platform)
    await auth.user_api_key_auth(SimpleNamespace(headers={"x-atum-principal": PRINCIPAL}), "Bearer anything")
    assert calls == ["anything"]
    with pytest.raises(HTTPException):
        await auth.user_api_key_auth(SimpleNamespace(headers={}), "")


async def test_cloud_headers_are_classified_before_the_cached_mas_or_operator_paths(monkeypatch):
    use_settings(monkeypatch, operator="c" * 43)
    calls = []

    async def platform(token, client=None, **_):
        calls.append(token)
        return PRINCIPAL

    monkeypatch.setattr(auth, "resolve_principal", platform)
    request = SimpleNamespace(headers={"authorization": "Bearer " + "c" * 43,
      "x-atum-controller": "20000000-0000-4000-8000-000000000002", "x-atum-model-grant": "g" * 43},
      method="POST", url=SimpleNamespace(path="/chat/completions", query=""))
    result = await auth.user_api_key_auth(request, "Bearer " + "c" * 43)
    assert result.user_id == "cloud:20000000-0000-4000-8000-000000000002"
    assert result.metadata["atum_cloud_controller"] == "20000000-0000-4000-8000-000000000002"
    assert calls == []
    request.headers["x-atum-principal"] = PRINCIPAL
    with pytest.raises(HTTPException) as refused:
        await auth.user_api_key_auth(request, "Bearer " + "c" * 43)
    assert refused.value.status_code == 401


CLOUD_TUPLE = {"authorization": "Bearer " + "c" * 43,
               "x-atum-controller": "20000000-0000-4000-8000-000000000002", "x-atum-model-grant": "g" * 43}


def cloud_request(method, path, query=""):
    return SimpleNamespace(headers=dict(CLOUD_TUPLE), method=method, url=SimpleNamespace(path=path, query=query))


# Audit lead gateway/auth.py/cloud-headers-authenticated-without-credential-check (2026-11-06).
# The format-only cloud tuple is verified against the database only inside the completion pre-call
# hook, so any other LiteLLM route that trusts custom_auth must never accept it as an identity.
@pytest.mark.parametrize("method,path,query", [
    ("GET", "/models", ""), ("GET", "/v1/models", ""), ("GET", "/health", ""), ("GET", "/model/info", ""),
    ("GET", "/v1/model/info", ""), ("GET", "/key/info", ""), ("GET", "/user/info", ""),
    ("GET", "/spend/logs", ""), ("POST", "/key/generate", ""), ("POST", "/v1/embeddings", ""),
    ("GET", "/chat/completions", ""), ("POST", "/chat/completions", "debug=1"),
    ("POST", "/chat/completions/", ""), ("POST", "/v1/chat/completions/extra", ""),
])
async def test_a_cloud_tuple_is_refused_outside_chat_completions(monkeypatch, method, path, query):
    use_settings(monkeypatch, operator="c" * 43)
    with pytest.raises(HTTPException) as refused:
        await auth.user_api_key_auth(cloud_request(method, path, query), "Bearer " + "c" * 43)
    assert refused.value.status_code == 401
    assert refused.value.detail == "atum_cloud_unauthorized"


@pytest.mark.parametrize("path", ["/chat/completions", "/v1/chat/completions"])
async def test_a_cloud_tuple_is_still_accepted_on_the_two_chat_completion_paths(monkeypatch, path):
    use_settings(monkeypatch, operator="c" * 43)
    result = await auth.user_api_key_auth(cloud_request("POST", path), "Bearer " + "c" * 43)
    assert result.user_id == "cloud:20000000-0000-4000-8000-000000000002"


def test_the_identity_cache_stays_bounded(monkeypatch):
    monkeypatch.setattr(auth, "MAX_CACHED", 3)
    for i in range(10):
        auth._remember(f"digest-{i}", PRINCIPAL)
    assert len(auth._cache) <= 3 and "digest-9" in auth._cache


# The binding's own list, so a new binding header is covered here automatically.
from atum_gateway.store import _BINDING_HEADERS as STORE_HEADERS  # noqa: E402

assert len(STORE_HEADERS) >= 6


def count_me(monkeypatch, statuses=None):
    """Route auth's own /me client to a mock and count the lookups it makes."""
    seen = []
    real = httpx.AsyncClient

    def platform(request):
        seen.append(request.url.path)
        status = statuses.pop(0) if statuses else 200
        return httpx.Response(status, json={"principal": PRINCIPAL} if status == 200 else {})

    monkeypatch.setattr(auth.httpx, "AsyncClient", lambda **kw: real(transport=httpx.MockTransport(platform)))
    return seen


async def test_store_mode_keeps_the_cache_for_ordinary_calls(monkeypatch):
    use_settings(monkeypatch, store=True)
    seen = count_me(monkeypatch)
    for _ in range(2):
        result = await auth.user_api_key_auth(SimpleNamespace(headers={}), "Bearer token")
        assert result.user_id == PRINCIPAL
    assert len(seen) == 1


@pytest.mark.parametrize("store", [True, False])
@pytest.mark.parametrize("header", [*STORE_HEADERS, "X-Atum-Store-Task"])
async def test_any_store_header_alone_rechecks_sign_in_every_call(monkeypatch, header, store):
    use_settings(monkeypatch, store=store)
    seen = count_me(monkeypatch)
    await auth.user_api_key_auth(SimpleNamespace(headers={}), "Bearer token")  # warms the cache
    for _ in range(3):
        # Starlette's case-insensitive headers, as LiteLLM hands them over.
        result = await auth.user_api_key_auth(SimpleNamespace(headers=Headers({header: "x"})), "Bearer token")
        assert result.user_id == PRINCIPAL
    assert len(seen) == 4
    await auth.user_api_key_auth(SimpleNamespace(headers={}), "Bearer token")
    assert len(seen) == 4  # an ordinary call still rides the (refreshed) cache


@pytest.mark.parametrize("refusal", [401, 403])
async def test_a_fresh_refusal_evicts_the_cached_identity(monkeypatch, refusal):
    use_settings(monkeypatch, store=True)
    seen = count_me(monkeypatch, statuses=[200, refusal, 200])
    await auth.user_api_key_auth(SimpleNamespace(headers={}), "Bearer token")
    with pytest.raises(HTTPException) as refused:
        await auth.user_api_key_auth(SimpleNamespace(headers={"x-atum-store-task": "x"}), "Bearer token")
    assert refused.value.status_code == 401
    assert auth._cache == {}
    await auth.user_api_key_auth(SimpleNamespace(headers={}), "Bearer token")
    assert len(seen) == 3  # the next ordinary call looked the token up again


async def test_a_fresh_refusal_on_a_malformed_principal_also_evicts(monkeypatch):
    use_settings(monkeypatch)
    answers = [{"principal": PRINCIPAL}, {"principal": "not-a-uuid"}]
    real = httpx.AsyncClient
    monkeypatch.setattr(auth.httpx, "AsyncClient",
      lambda **kw: real(transport=httpx.MockTransport(lambda r: httpx.Response(200, json=answers.pop(0)))))
    await auth.resolve_principal("token")
    with pytest.raises(HTTPException):
        await auth.resolve_principal("token", fresh=True)
    assert auth._cache == {}

async def test_mac_occurrence_uses_fresh_mas_and_never_operator_or_identity_cache(monkeypatch):
    from test_mac_jobs import signed
    from unittest.mock import AsyncMock
    request, _ = signed()
    resolver = AsyncMock(return_value=PRINCIPAL)
    monkeypatch.setattr(auth, "resolve_principal", resolver)
    result = await auth.user_api_key_auth(request, "mas-owner")
    resolver.assert_awaited_once_with("mas-owner", fresh=True)
    assert result.user_id == PRINCIPAL
    assert request.state.atum_mac_job_owner == PRINCIPAL
    assert result.api_key != "mas-owner"
