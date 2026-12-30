"""The advertised effort, provider field, output cap and reserved money agree."""

from decimal import Decimal
from pathlib import Path

import pytest

import atum_gateway.hooks as hooks
from atum_gateway.pricing import ModelPrice, hold_micro_protons
from atum_gateway.settings import load_models
from test_hooks import ledger, pre_call  # existing real hook / fake ledger harness


@pytest.mark.parametrize("field", ["reasoning_effort", "reasoning"])
@pytest.mark.parametrize("effort, ceiling", [("low", 64), ("medium", 128), ("high", 256)])
@pytest.mark.parametrize("requested", [None, 31, 1_000_000])
async def test_each_effort_caps_the_wire_and_exact_hold(ledger, field, effort, ceiling, requested):
    settings = hooks.settings()
    price = ModelPrice(Decimal("2"), Decimal("10"), 256, ("low", "medium", "high"),
                       {"low": 64, "medium": 128, "high": 256})
    settings.models["nhat-thuc"] = price
    raw = {"effort": effort, "max_tokens": 1_000_000, "exclude": True}
    body = {"model": "nhat-thuc", "messages": [{"role": "user", "content": "fixed question"}],
            field: effort if field == "reasoning_effort" else raw,
            "extra_body": {"reasoning": {"effort": "max"}, "max_tokens": 1_000_000}}
    if requested is not None:
        body["max_completion_tokens"] = requested
    data = await pre_call({**body, "proxy_server_request": {"body": dict(body)}})
    cap = min(requested, ceiling) if requested else ceiling
    assert data["max_tokens"] == cap and "max_completion_tokens" not in data
    assert data["reasoning"] == {"effort": effort}
    assert "reasoning_effort" not in data and "extra_body" not in data
    assert [call[0] for call in ledger.calls] == ["hold"]
    assert ledger.calls[0][2] == hold_micro_protons(price, hooks.input_tokens(data), cap, settings.rates)


def test_served_configuration_caps_every_advertised_effort_without_max():
    # Production-image verification intentionally contains only this service.
    # Repository-level frozen-pack equality runs in protocol consumer conformance.
    models = load_models(Path(__file__).resolve().parents[1] / "atum-models.yaml")
    for alias, price in models.items():
        assert set(price.effort_caps) == set(price.efforts)
        assert "max" not in price.efforts, alias
        assert price.output_cap(None) == price.max_output_tokens
        for effort in price.efforts:
            assert 0 < price.output_cap(effort) <= price.max_output_tokens


@pytest.mark.parametrize("caps", [
    {}, {"low": 64}, {"low": 64, "high": 256, "max": 256},
    {"low": 0, "high": 256}, {"low": -1, "high": 256},
    {"low": True, "high": 256}, {"low": 1.5, "high": 256},
    {"low": "64", "high": 256}, {"low": 257, "high": 256},
    [], "unbounded"
])
def test_bad_or_incomplete_caps_stop_configuration_before_serving(tmp_path, caps):
    import yaml

    file = tmp_path / "prices.yaml"
    file.write_text(yaml.safe_dump({"model": {"input_usd_per_mtok": "2", "output_usd_per_mtok": "10",
        "max_output_tokens": 256, "efforts": ["low", "high"], "effort_caps": caps}}))
    with pytest.raises(ValueError, match="effort_caps"):
        load_models(file)


def test_legacy_configuration_retains_its_existing_bounded_ceiling(tmp_path):
    file = tmp_path / "prices.yaml"
    file.write_text("model:\n  input_usd_per_mtok: 2\n  output_usd_per_mtok: 10\n"
                    "  max_output_tokens: 256\n  efforts: [low, high]\n")
    price = load_models(file)["model"]
    assert price.output_cap("low") == price.output_cap("high") == price.output_cap(None) == 256


def test_a_callers_mutable_cap_mapping_cannot_change_reserved_limits():
    caps = {"low": 64}
    price = ModelPrice(Decimal("2"), Decimal("10"), 256, ("low",), caps)
    caps["low"] = 1_000_000
    assert price.output_cap("low") == 64
    with pytest.raises(TypeError):
        price.effort_caps["low"] = 1_000_000
