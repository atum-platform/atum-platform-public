import json
from types import SimpleNamespace

import httpx
import pytest
from fastapi import FastAPI

import atum_gateway.systemone as systemone
from atum_gateway.pricing import Rates

PRINCIPAL = "20000000-0000-4000-8000-000000000001"
TOKEN = "30000000-0000-4000-8000-000000000001"


class FakeLedger:
    def __init__(self, claim=None):
        self.claim = claim or {"state": "claimed", "token": TOKEN}
        self.calls = []

    async def group_route_claim(self, *args):
        self.calls.append(("claim", args))
        return self.claim

    async def hold(self, *args):
        self.calls.append(("hold", args))
        return {"hold": "40000000-0000-4000-8000-000000000001"}

    async def group_route_resolve(self, *args):
        self.calls.append(("resolve", args))
        return {"state": "failed" if args[4] is None else "completed"}


def body(**changes):
    value = {
        "roomId": "!room:test",
        "eventId": "$event",
        "candidateIds": ["@a:test", "@b:test"],
        "version": 1,
        "state": {"message": "Which bot can help?"},
        "questions": {
            "agent_0": {"type": "noul", "instructions": "Does A have useful work?"},
            "agent_1": {"type": "noul", "instructions": "Does B have useful work?"},
        },
    }
    value.update(changes)
    return value


@pytest.fixture
def app(monkeypatch):
    ledger = FakeLedger()

    async def get_ledger():
        return ledger

    async def authenticated(_request, value):
        assert value == "Bearer owner-token"
        return SimpleNamespace(metadata={"atum_principal": PRINCIPAL})

    async def upstream(payload, api_key):
        assert api_key == "managed-key"
        assert payload["candidateIds"] == ["@a:test", "@b:test"]
        return {
            "model": "typesafe/jev-1.13-20260917",
            "answers": {
                "agent_0": {"type": "noul", "noul": 0.95},
                "agent_1": {"type": "noul", "noul": 0.09},
            },
            "usage": {"input_tokens": 381, "output_tokens": 40, "cost": 0.000016002},
        }

    monkeypatch.setattr(systemone, "ledger", get_ledger)
    monkeypatch.setattr(systemone, "settings", lambda: SimpleNamespace(rates=Rates()))
    monkeypatch.setattr(systemone, "request_openrouter", upstream)
    monkeypatch.setenv("OPENROUTER_API_KEY", "managed-key")
    result = FastAPI()
    systemone.install_systemone_route(authenticated, result)
    return result, ledger


async def post(app, value, headers=None):
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://test") as client:
        return await client.post(systemone.PATH, json=value, headers={"Authorization": "Bearer owner-token", **(headers or {})})


async def test_claims_routes_bills_and_persists_only_the_narrow_answer(app):
    api, ledger = app
    response = await post(api, body())
    assert response.status_code == 200
    assert response.json() == {
        "answers": {"agent_0": {"type": "noul", "noul": 0.95}, "agent_1": {"type": "noul", "noul": 0.09}},
    }
    kinds = [call[0] for call in ledger.calls]
    assert kinds == ["claim", "hold", "resolve"]
    persisted = ledger.calls[-1][1][4]
    assert persisted == response.json()
    assert "Which bot" not in str(ledger.calls[-1])
    assert ledger.calls[-1][1][5] == "40000000-0000-4000-8000-000000000001"
    assert ledger.calls[-1][1][7] is True


async def test_completed_claim_replays_without_provider_or_billing(monkeypatch):
    cached = {"answers": {"agent_0": {"type": "noul", "noul": 0}, "agent_1": {"type": "noul", "noul": 1}}}
    ledger = FakeLedger({"state": "completed", "response": cached})

    async def get_ledger():
        return ledger

    async def authenticated(_request, _value):
        return SimpleNamespace(metadata={"atum_principal": PRINCIPAL})

    async def provider(*_):
        pytest.fail("completed decision reached OpenRouter")

    monkeypatch.setattr(systemone, "ledger", get_ledger)
    monkeypatch.setattr(systemone, "request_openrouter", provider)
    api = FastAPI()
    systemone.install_systemone_route(authenticated, api)
    response = await post(api, body())
    assert response.status_code == 200 and response.json() == cached
    assert [call[0] for call in ledger.calls] == ["claim"]


async def test_pending_claim_is_not_billed(monkeypatch):
    ledger = FakeLedger({"state": "pending"})

    async def get_ledger():
        return ledger

    async def authenticated(_request, _value):
        return SimpleNamespace(metadata={"atum_principal": PRINCIPAL})

    monkeypatch.setattr(systemone, "ledger", get_ledger)
    api = FastAPI()
    systemone.install_systemone_route(authenticated, api)
    response = await post(api, body())
    assert response.status_code == 202 and response.headers["retry-after"] == "1"
    assert [call[0] for call in ledger.calls] == ["claim"]


async def test_openrouter_transport_is_fixed_and_receives_only_state_and_questions():
    seen = {}

    def upstream(request):
        seen["url"] = str(request.url)
        seen["headers"] = dict(request.headers)
        seen["body"] = json.loads(request.content)
        return httpx.Response(200, json={"model": "typesafe/jev-1.13-20260917", "answers": {}})

    client = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
    try:
        result = await systemone.request_openrouter(body(), "server-only-key", client)
    finally:
        await client.aclose()
    assert result["model"] == "typesafe/jev-1.13-20260917"
    assert seen["url"] == systemone.OPENROUTER_SYSTEMONE
    assert seen["headers"]["authorization"] == "Bearer server-only-key"
    assert seen["body"] == {"model": "jev-1.13", "state": body()["state"], "questions": body()["questions"]}


async def test_openrouter_retries_a_rate_limit_before_failing_the_event():
    calls = 0

    def upstream(_request):
        nonlocal calls
        calls += 1
        if calls == 1:
            return httpx.Response(429, headers={"Retry-After": "0"})
        return httpx.Response(200, json={"model": "typesafe/jev-1.13-20260917", "answers": {}})

    client = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
    try:
        result = await systemone.request_openrouter(body(), "server-only-key", client)
    finally:
        await client.aclose()
    assert calls == 2
    assert result["model"] == "typesafe/jev-1.13-20260917"


@pytest.mark.parametrize("bad", [
    body(candidateIds=["@b:test", "@a:test"]),
    body(questions={"agent_0": {"type": "noul", "instructions": "x"}}),
    body(version=2),
    {"model": "jev-1.13"},
])
async def test_malformed_or_openrouter_shaped_bodies_never_claim_or_call(app, bad):
    api, ledger = app
    response = await post(api, bad)
    assert response.status_code == 400
    assert ledger.calls == []


async def test_privileged_headers_are_rejected_before_identity_or_provider(app):
    api, ledger = app
    response = await post(api, body(), {"X-Atum-Store-Task": "anything"})
    assert response.status_code == 403
    assert ledger.calls == []


async def test_clean_provider_refusal_releases_before_marking_the_event_failed(app, monkeypatch):
    api, ledger = app

    async def refused(*_):
        raise systemone.ProviderCleanRefusal()

    monkeypatch.setattr(systemone, "request_openrouter", refused)
    response = await post(api, body())
    assert response.status_code == 502
    assert [call[0] for call in ledger.calls] == ["claim", "hold", "resolve"]
    assert ledger.calls[-1][1][4] is None
    assert ledger.calls[-1][1][7] is False


async def test_ambiguous_provider_failure_settles_the_full_hold_before_marking_failed(app, monkeypatch):
    api, ledger = app

    async def failed(*_):
        raise systemone.ProviderAmbiguousFailure()

    monkeypatch.setattr(systemone, "request_openrouter", failed)
    response = await post(api, body())
    assert response.status_code == 503
    assert [call[0] for call in ledger.calls] == ["claim", "hold", "resolve"]
    assert ledger.calls[-1][1][4] is None
    assert ledger.calls[-1][1][7] is True


@pytest.mark.parametrize("upstream", [
    {"model": "typesafe/jev-1.14-20260917", "answers": {"agent_0": {"type": "noul", "noul": 0.95}, "agent_1": {"type": "noul", "noul": 0.09}}},
    {"model": "typesafe/jev-1.13-20260917", "answers": {"agent_0": {"type": "noul", "noul": 1.01}, "agent_1": {"type": "noul", "noul": 0.09}}},
])
async def test_wrong_pinned_model_or_malformed_score_is_charged_and_failed(app, monkeypatch, upstream):
    api, ledger = app

    async def malformed(*_):
        return upstream

    monkeypatch.setattr(systemone, "request_openrouter", malformed)
    response = await post(api, body())
    assert response.status_code == 503
    assert [call[0] for call in ledger.calls] == ["claim", "hold", "resolve"]
    assert ledger.calls[-1][1][4] is None
    assert ledger.calls[-1][1][7] is True


async def test_insufficient_protons_marks_claim_failed_without_upstream_or_settlement(app, monkeypatch):
    api, ledger = app

    async def insufficient(*_):
        raise systemone.LedgerError("ledger_insufficient_protons")

    monkeypatch.setattr(ledger, "hold", insufficient)
    response = await post(api, body())
    assert response.status_code == 402
    assert response.json()["error"]["code"] == "insufficient_protons"
    assert [call[0] for call in ledger.calls] == ["claim", "resolve"]
    assert ledger.calls[-1][1][4] is None
    assert ledger.calls[-1][1][5] is None


async def test_atomic_resolution_failure_never_returns_the_provider_answer(app, monkeypatch):
    api, ledger = app

    async def unavailable(*_):
        raise RuntimeError("ledger unavailable")

    monkeypatch.setattr(ledger, "group_route_resolve", unavailable)
    monkeypatch.setattr(systemone, "RESOLVE_ATTEMPTS", 1)
    response = await post(api, body())
    assert response.status_code == 503
    assert [call[0] for call in ledger.calls] == ["claim", "hold"]
