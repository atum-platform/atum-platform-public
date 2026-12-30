import pytest

import atum_gateway.settings as settings_module


@pytest.fixture(autouse=True)
def fresh_settings(monkeypatch, tmp_path):
    models = tmp_path / "models.yaml"
    models.write_text("binh-minh:\n  input_usd_per_mtok: '0.30'\n  output_usd_per_mtok: '2.50'\n  max_output_tokens: 4096\n")
    monkeypatch.setenv("ATUM_LEDGER_DSN", "postgresql://unused")
    monkeypatch.setenv("ATUM_MODELS_FILE", str(models))
    monkeypatch.delenv("ATUM_GATEWAY_ENVIRONMENT", raising=False)
    monkeypatch.delenv("ATUM_OPERATOR_TOKEN", raising=False)
    monkeypatch.delenv("ATUM_BRAIN_EMBEDDINGS_ENABLED", raising=False)
    settings_module.settings.cache_clear()
    yield
    settings_module.settings.cache_clear()


def test_production_refuses_the_operator_token(monkeypatch):
    monkeypatch.setenv("ATUM_OPERATOR_TOKEN", "acts-as-anyone")
    with pytest.raises(RuntimeError, match="staging"):
        settings_module.settings()


def test_staging_may_use_the_operator_token(monkeypatch):
    monkeypatch.setenv("ATUM_OPERATOR_TOKEN", "acts-as-anyone")
    monkeypatch.setenv("ATUM_GATEWAY_ENVIRONMENT", "staging")
    assert settings_module.settings().operator_token == "acts-as-anyone"


def test_production_without_the_token_loads():
    assert settings_module.settings().operator_token is None


def test_brain_embeddings_ship_off_and_require_exact_true(monkeypatch):
    assert settings_module.settings().brain_embeddings_enabled is False
    settings_module.settings.cache_clear()
    monkeypatch.setenv("ATUM_BRAIN_EMBEDDINGS_ENABLED", "TRUE")
    assert settings_module.settings().brain_embeddings_enabled is False
    settings_module.settings.cache_clear()
    monkeypatch.setenv("ATUM_BRAIN_EMBEDDINGS_ENABLED", "true")
    assert settings_module.settings().brain_embeddings_enabled is True


def test_every_served_alias_is_priced_and_every_price_is_served():
    """A served alias without a price is refused before any call; a price without an alias
    is dead. The two files must name the same models."""
    from pathlib import Path

    import yaml

    root = Path(__file__).resolve().parents[1]
    served = {model["model_name"] for model in yaml.safe_load((root / "config.yaml").read_text())["model_list"]}
    priced = settings_module.load_models(root / "atum-models.yaml")
    assert served == set(priced)
    for alias, price in priced.items():
        assert price.max_output_tokens > 0 and price.output_usd_per_mtok > 0, alias


def test_the_retired_name_serves_what_the_default_serves_at_its_price():
    """binh-minh is kept only so old desktop builds keep answering as Nguyệt Thực."""
    from pathlib import Path

    import yaml

    root = Path(__file__).resolve().parents[1]
    served = {m["model_name"]: m["litellm_params"]["model"]
              for m in yaml.safe_load((root / "config.yaml").read_text())["model_list"]}
    priced = settings_module.load_models(root / "atum-models.yaml")
    assert served["binh-minh"] == served["nguyet-thuc"]
    assert priced["binh-minh"] == priced["nguyet-thuc"]


def test_every_route_of_one_provider_model_carries_the_same_guard():
    """Every alias that serves the same OpenRouter model as nguyet-thuc must carry the same
    provider guard: the same data_collection/fallback/parameter policy, the same max_price
    ceiling, the same usage accounting and the same byte timeouts. A second alias for the
    model that misses the ceiling would still be called after a price rise and could settle
    above its hold."""
    from pathlib import Path

    import yaml

    root = Path(__file__).resolve().parents[1]
    routes = {row["model_name"]: row["litellm_params"]
              for row in yaml.safe_load((root / "config.yaml").read_text())["model_list"]}
    reference = routes["nguyet-thuc"]
    siblings = {name: params for name, params in routes.items()
                if params["model"] == reference["model"]}
    assert set(siblings) >= {"nguyet-thuc", "binh-minh"}
    for name, params in siblings.items():
        assert params["extra_body"]["provider"] == reference["extra_body"]["provider"], name
        assert params["extra_body"]["usage"] == reference["extra_body"]["usage"], name
        assert params["timeout"] == reference["timeout"], name
        assert params["stream_timeout"] == reference["stream_timeout"], name
    price = settings_module.load_models(root / "atum-models.yaml")["nguyet-thuc"]
    cap = reference["extra_body"]["provider"]["max_price"]
    from decimal import Decimal
    assert Decimal(str(cap["prompt"])) == price.input_usd_per_mtok
    assert Decimal(str(cap["completion"])) == price.output_usd_per_mtok
    assert cap["request"] == 0


def test_the_default_alias_mirrors_the_selected_default_model():
    """`default` is the bounded alias protocol3 grants expose; it must serve and price
    exactly the policy's default model. The full gateway-to-spec contract — every
    curated alias' route, max_price, efforts, context/output budgets and hold ceiling
    against spec/model-choice/v1.2/fixtures/policy-map.json — lives in
    scripts/verify-managed-model-policy.mjs, which the quality job runs from the repo
    root (the image build context is services/gateway alone, so spec/ is not present
    inside this container)."""
    from pathlib import Path

    import yaml

    root = Path(__file__).resolve().parents[1]
    routes = {row["model_name"]: row["litellm_params"]
              for row in yaml.safe_load((root / "config.yaml").read_text())["model_list"]}
    priced = settings_module.load_models(root / "atum-models.yaml")
    assert routes["default"]["model"] == routes["nguyet-thuc"]["model"]
    assert priced["default"] == priced["nguyet-thuc"]


@pytest.mark.parametrize("efforts", ["[xhigh]", "[max]", "[high, high]", "[minimal]", "high", "[1]"])
def test_an_effort_outside_low_medium_high_stops_the_gateway_at_startup(tmp_path, efforts):
    models = tmp_path / "efforts.yaml"
    models.write_text("nhat-thuc:\n  input_usd_per_mtok: '2.00'\n  output_usd_per_mtok: '10.00'\n"
                      f"  max_output_tokens: 16384\n  efforts: {efforts}\n")
    with pytest.raises(ValueError, match="nhat-thuc: efforts"):
        settings_module.load_models(models)


def test_an_alias_lists_its_efforts_or_none(tmp_path):
    models = tmp_path / "efforts.yaml"
    models.write_text("a:\n  input_usd_per_mtok: '1'\n  output_usd_per_mtok: '1'\n  max_output_tokens: 1\n"
                      "  efforts: [low, high]\n"
                      "b:\n  input_usd_per_mtok: '1'\n  output_usd_per_mtok: '1'\n  max_output_tokens: 1\n")
    loaded = settings_module.load_models(models)
    assert loaded["a"].efforts == ("low", "high") and loaded["b"].efforts == ()


def test_efforts_are_offered_only_where_the_gateway_can_send_them():
    """The gateway writes OpenRouter's `reasoning.effort`, so an alias that lists efforts is
    served through OpenRouter; the protected Google route's pinned shape has no room for one;
    and no alias offers more than REASONING_EFFORTS."""
    from pathlib import Path

    import yaml

    from atum_gateway import google_route

    root = Path(__file__).resolve().parents[1]
    served = {m["model_name"]: m["litellm_params"]["model"]
              for m in yaml.safe_load((root / "config.yaml").read_text())["model_list"]}
    priced = settings_module.load_models(root / "atum-models.yaml")
    assert any(price.efforts for price in priced.values())
    for alias, price in priced.items():
        assert set(price.efforts) <= set(settings_module.REASONING_EFFORTS), alias
        if price.efforts:
            assert served[alias].startswith("openrouter/"), alias
    assert priced[google_route.ALIAS].efforts == ()
