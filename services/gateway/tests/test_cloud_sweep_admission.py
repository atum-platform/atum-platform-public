"""A cloud follow-up sweep call through the metering hook and the real grant check.

The grant is the live 0316 sweep projection (8,000 input / 1,000 output, ceiling sized to
exactly that worst case). The request is shaped like the controller broker's: Hermes's own
``max_tokens`` clamped to the grant's output budget and the grant's effort pinned. Its size
matches the largest tool-free sweep request measured from the real Hermes runtime (about
12 KB of system prompt and the fitter's 5,000-byte evidence prompt).
"""
import os
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi import HTTPException

import atum_gateway.hooks as hooks
from atum_gateway.cloud import reserve_model_call
from atum_gateway.admission import ContextOverflow
from atum_gateway.context import current_request
from atum_gateway.pricing import Rates
from atum_gateway.settings import Settings, load_models

OWNER = "15800000-0000-4000-8000-000000000003"
RESERVATION = "15800000-0000-4000-8000-000000000002"
HEADERS = {"authorization": "Bearer " + "c" * 43, "x-atum-controller": "15800000-0000-4000-8000-000000000001",
           "x-atum-model-grant": "g" * 43}
RATES = Rates()


class Cursor:
    def __init__(self, row): self.row = row
    async def fetchone(self): return self.row


class Conn:
    def __init__(self, rows): self.rows, self.calls = list(rows), []
    async def execute(self, sql, args): self.calls.append((sql, args)); return Cursor(self.rows.pop(0))


def sweep_projection(price):
    ceiling = hooks.hold_micro_protons(price, 8_000, 1_000, RATES)
    return {"state": "active", "owner": OWNER, "agentPrincipal": OWNER, "reservationId": RESERVATION,
            "funding": "trial", "aliases": ["nguyet-thuc"], "ceilingMicroProtons": ceiling,
            "expiresAt": 1_800_000_000_000, "alias": "nguyet-thuc", "model": "nguyet-thuc",
            "effort": "medium", "policyDigest": "a" * 64, "kind": "managed",
            "contextBudget": 8_000, "outputBudget": 1_000, "maxTurnMicroProtons": ceiling}


@pytest.fixture
def sweep(monkeypatch):
    models = load_models(Path(os.environ.get("ATUM_MODELS_FILE", Path(__file__).parents[1] / "atum-models.yaml")))
    configured = Settings("unused", "unused", RATES, models, None, None)
    conn = Conn([(sweep_projection(models["nguyet-thuc"]),), ({"state": "reserved", "reservationId": RESERVATION},)])

    class Ledger:
        async def cloud_reserve_model(self, headers, alias, effort, inputs, outputs, amount, key, **kwargs):
            return await reserve_model_call(conn, headers, alias, effort, inputs, outputs, amount, key)

    async def get_ledger():
        return Ledger()

    monkeypatch.setattr(hooks, "settings", lambda: configured)
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks, "_ensure_sweeper", lambda: None)
    token = current_request.set(SimpleNamespace(headers=HEADERS))
    hooks._open.clear()
    yield conn
    hooks._open.clear()
    current_request.reset(token)


def text(size):
    sentence = "The owner asked to confirm the Q4 invoice for the Saigon office by Friday. "
    return (sentence * (size // len(sentence) + 1))[:size]


def body(system_bytes, **extra):
    return {"model": "nguyet-thuc", "messages": [{"role": "system", "content": text(system_bytes)},
                                                 {"role": "user", "content": text(5_000)}],
            "stream": True, "stream_options": {"include_usage": True}, **extra}


async def pre_call(data):
    caller = SimpleNamespace(metadata={}, user_id="cloud:controller")
    return await hooks.proton_meter.async_pre_call_hook(caller, None, data, "acompletion")


async def test_a_measured_sweep_request_is_admitted_within_its_grant(sweep):
    data = await pre_call(body(12_300, max_tokens=1_000, reasoning_effort="medium"))
    assert data["max_tokens"] == 1_000
    sql, args = sweep.calls[1]
    assert "cloud_admission_model_reserve" in sql and args[2] == "nguyet-thuc"


@pytest.mark.parametrize("request_body,overflow", [
    pytest.param(body(20_000, max_tokens=1_000, reasoning_effort="medium"), True, id="input-over-8000"),
    pytest.param(body(12_300, reasoning_effort="medium"), False, id="unclamped-output"),
])
async def test_a_sweep_request_beyond_its_grant_is_refused_before_reservation(sweep, request_body, overflow):
    with pytest.raises(ContextOverflow if overflow else HTTPException) as refused:
        await pre_call(request_body)
    if overflow:
        assert refused.value.status_code == 400
        assert refused.value.to_dict()["code"] == "context_length_exceeded"
    else:
        assert (refused.value.status_code, refused.value.detail) == (403, "atum_cloud_budget_denied")
    assert len(sweep.calls) == 1
