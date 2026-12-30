"""Offline contract → configured provider → reservation price seam (no supplier calls)."""
import hashlib
import json
from decimal import Decimal
from pathlib import Path

import unittest
from functools import partial, update_wrapper
import yaml

from atum_gateway.pricing import Rates, hold_micro_protons
from atum_gateway.pricing import ModelPrice

ROOT = Path(__file__).resolve().parents[2]
PACK = ROOT / "spec/model-choice/v1.8/fixtures"


def load_models(path):
    """Project declared YAML into the adopted pricing value object for the repo seam.

    Real settings loading is separately exercised by the archived gateway tests.
    This check needs only standard-library unittest, PyYAML and pure pricing code.
    """
    result = {}
    for alias, raw in yaml.safe_load(path.read_text()).items():
        spec = dict(raw)
        for key in ("input_usd_per_mtok", "output_usd_per_mtok", "reservation_input_usd_per_mtok"):
            if key in spec:
                spec[key] = Decimal(str(spec[key]))
        result[alias] = ModelPrice(**spec)
    return result



def check_declared_shelf_matches_gateway_and_bounded_price(alias):
    policy = json.loads((PACK / "shelf-policy.json").read_text())
    catalog = json.loads((PACK / "shelf-catalog.json").read_text())
    reserves = json.loads((PACK / "shelf-reservation-input-prices.json").read_text())
    routes = json.loads((PACK / "shelf-routes.json").read_text())
    digest = hashlib.sha256(json.dumps(dict(policy=policy, reservationInputUsdPerMtok=reserves, routes=routes), sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()).hexdigest()
    assert digest == catalog["shelfPolicyDigest"]
    model = next(row for row in policy["models"] if row["alias"] == alias)
    price = load_models(ROOT / "services/gateway/atum-models.yaml")[alias]
    config = yaml.safe_load((ROOT / "services/gateway/config.yaml").read_text())
    route = next(row["litellm_params"] for row in config["model_list"] if row["model_name"] == alias)
    assert route["model"] == "openrouter/" + model["providerModel"]
    assert route["api_key"] == "os.environ/OPENROUTER_API_KEY"
    assert route["extra_body"]["usage"]["include"] is True
    provider = route["extra_body"]["provider"]
    assert provider["data_collection"] == "deny"
    assert provider["allow_fallbacks"] is False
    assert provider["require_parameters"] is True
    assert Decimal(str(provider["max_price"]["prompt"])) == price.input_usd_per_mtok == Decimal(model["inputUsdPerMtok"])
    assert Decimal(str(provider["max_price"]["completion"])) == price.output_usd_per_mtok == Decimal(model["outputUsdPerMtok"])
    assert provider["max_price"]["request"] == 0
    assert price.context_tokens == (1000000 if alias == "nguyet-thuc" else model["contextBudget"])
    assert price.max_output_tokens == model["outputBudget"]
    assert list(price.efforts) == model["efforts"]
    assert price.default_effort == model["defaultEffort"]
    assert hold_micro_protons(price, model["contextBudget"], price.max_output_tokens, Rates()) == model["maxTurnMicroProtons"]
    display = next(row for row in catalog["models"] if row["alias"] == alias)
    assert Decimal(display["inputProtonsPerMtok"]) == price.input_usd_per_mtok * 40500
    assert Decimal(display["outputProtonsPerMtok"]) == price.output_usd_per_mtok * 40500


def check_public_capture_and_retention_route_evidence():
    import importlib.util
    evidence = ROOT / "evidence/openrouter/2026-11-09"
    manifest = json.loads((evidence / "snapshot.json").read_text())
    for request in manifest["requests"]:
        assert hashlib.sha256((evidence / request["file"]).read_bytes()).hexdigest() == request["sha256"]
    spec = importlib.util.spec_from_file_location("repin", ROOT / "scripts/repin-openrouter-catalog.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    candidate = module.candidate(json.loads((ROOT / "spec/model-choice/openrouter-selection.json").read_text()),
        (evidence / "models.json").read_bytes(), (evidence / "zdr-endpoints.json").read_bytes())
    assert candidate["policy"] == json.loads((PACK / "shelf-policy.json").read_text())
    assert candidate["routes"] == json.loads((PACK / "shelf-routes.json").read_text())
    catalog = json.loads((PACK / "shelf-catalog.json").read_text())
    configured = yaml.safe_load((ROOT / "services/gateway/config.yaml").read_text())
    routes = {row["model_name"]: row["litellm_params"] for row in configured["model_list"]}
    for row in candidate["routes"]:
        display = next(m for m in catalog["models"] if m["alias"] == row["alias"])
        provider = routes[row["alias"]]["extra_body"]["provider"]
        assert provider["data_collection"] == "deny"
        if row["alias"] in ("nguyet-thuc", "nhat-thuc"):
            assert "only" not in provider and "zdr" not in provider
        else:
            assert "zdr" not in provider
            assert provider["only"] == row["providerOnly"]
        assert display["noTraining"] is True and display["retention"] == row["retention"]
        assert (display["retention"] == "safety_retention") == display["providerModel"].startswith("google/gemini-")
        if row["alias"] in ("sonnet", "opus"):
            price = load_models(ROOT / "services/gateway/atum-models.yaml")[row["alias"]]
            assert price.reservation_input_usd_per_mtok == Decimal(display["reservationInputUsdPerMtok"])
    google_protected = routes["google-protected"]["extra_body"]["provider"]
    assert google_protected["zdr"] is True and google_protected["data_collection"] == "deny"


def check_repin_refuses_privacy_relaxation_and_missing_eligible_endpoint():
    import importlib.util
    evidence = ROOT / "evidence/openrouter/2026-11-09"
    spec = importlib.util.spec_from_file_location("repin", ROOT / "scripts/repin-openrouter-catalog.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    selection = json.loads((ROOT / "spec/model-choice/openrouter-selection.json").read_text())
    selection["models"][0]["retention"] = "safety_retention"
    with unittest.TestCase().assertRaisesRegex(AssertionError, "Gemini-only"):
        module.candidate(selection, (evidence / "models.json").read_bytes(), (evidence / "zdr-endpoints.json").read_bytes())
    selection["models"][0]["retention"] = "zero_data_retention"
    with unittest.TestCase().assertRaisesRegex(AssertionError, "no price/privacy/tool-compatible endpoint"):
        module.candidate(selection, (evidence / "models.json").read_bytes(), b'{"data": []}')


def check_live_gateway_routing_moves_only_nhat_thuc_to_terra():
    import subprocess
    original = yaml.safe_load((ROOT / "tests/gateway/before.yaml").read_text())
    current = yaml.safe_load((ROOT / "services/gateway/config.yaml").read_text())
    old_routes = {r["model_name"]: r["litellm_params"] for r in original["model_list"]}
    new_routes = {r["model_name"]: r["litellm_params"] for r in current["model_list"]}
    for alias in ("default", "nguyet-thuc", "binh-minh"):
        assert new_routes[alias] == old_routes[alias]
    assert new_routes["nhat-thuc"]["model"] == "openrouter/openai/gpt-6.1-terra"
    assert new_routes["nhat-thuc"]["extra_body"]["provider"]["max_price"] == {
        "prompt": 1.0, "completion": 5.0, "request": 0,
    }
    prices = load_models(ROOT / "services/gateway/atum-models.yaml")
    for alias in ("default", "nguyet-thuc", "binh-minh"):
        assert prices[alias].input_usd_per_mtok == Decimal("0.20")
        assert prices[alias].output_usd_per_mtok == Decimal("0.75")
        assert prices[alias].max_output_tokens == 65536
    assert hold_micro_protons(prices["nguyet-thuc"], 140000, 65536, Rates()) == 3749611500
    assert hold_micro_protons(prices["nhat-thuc"], 120000, 65536, Rates()) == 21757248000


def check_anthropic_hold_covers_long_cache_writes_without_repricing_settlement(alias):
    from atum_gateway.pricing import usd_to_micro_protons
    model = next(m for m in json.loads((PACK / "shelf-policy.json").read_text())["models"] if m["alias"] == alias)
    raw = next(m for m in json.loads((ROOT / "evidence/openrouter/2026-11-09/models.json").read_text())["data"] if m["id"] == model["providerModel"])
    price = load_models(ROOT / "services/gateway/atum-models.yaml")[alias]
    cache_rate = max(Decimal(raw["pricing"][key])*1000000 for key in ("input_cache_write", "input_cache_write_1h"))
    assert price.reservation_input_usd_per_mtok == cache_rate == price.input_usd_per_mtok * 2
    cache_cost = (128000*cache_rate + 16384*price.output_usd_per_mtok)/1000000
    assert hold_micro_protons(price, 128000, 16384, Rates()) == usd_to_micro_protons(cache_cost * Decimal("1.20"), Rates())
    assert price.usd(128000,0) == Decimal(128000)*price.input_usd_per_mtok/1000000


def check_display_catalog_only_names_pinned_candidate_routes():
    display = json.loads((ROOT / "spec/model-choice/atum-display-2026-11-27.json").read_text())
    shortlist = display["shortlist"]
    extras = display["showMore"]
    assert [row["alias"] for row in shortlist] == ["nguyet-thuc", "nhat-thuc", "sonnet"]
    assert [row["alias"] for row in extras] == [
        "opus", "gemini-pro", "grok", "kimi", "qwen", "deepseek", "glm-plus", "gemini", "glm",
    ]
    policy = json.loads((PACK / "shelf-policy.json").read_text())
    assert {row["alias"]: row["model"] for row in shortlist + extras} == {
        row["alias"]: row["providerModel"] for row in policy["models"]
    }


def load_tests(loader, tests, pattern):
    cases = []
    for model in json.loads((PACK / "shelf-policy.json").read_text())["models"]:
        cases.append(unittest.FunctionTestCase(update_wrapper(partial(check_declared_shelf_matches_gateway_and_bounded_price, model["alias"]), check_declared_shelf_matches_gateway_and_bounded_price),
            description="declared shelf / " + model["alias"]))
    for test in (check_public_capture_and_retention_route_evidence,
                 check_repin_refuses_privacy_relaxation_and_missing_eligible_endpoint,
                 check_live_gateway_routing_moves_only_nhat_thuc_to_terra,
                 check_display_catalog_only_names_pinned_candidate_routes):
        cases.append(unittest.FunctionTestCase(test))
    for alias in ("sonnet", "opus"):
        cases.append(unittest.FunctionTestCase(update_wrapper(partial(check_anthropic_hold_covers_long_cache_writes_without_repricing_settlement, alias), check_anthropic_hold_covers_long_cache_writes_without_repricing_settlement),
            description="cache-write reservation / " + alias))
    return unittest.TestSuite(cases)


if __name__ == "__main__":
    unittest.main()
