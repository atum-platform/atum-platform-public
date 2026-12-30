#!/usr/bin/env python3
"""Produce a reviewable catalog candidate from public GETs or captured bytes.

No credentials, inference, environment reads, deployment, or live policy updates.
A re-pin still requires a new contract/policy revision and a reviewed migration.
"""
import argparse
import hashlib
import json
from datetime import datetime, timezone
from decimal import Decimal, ROUND_CEILING
from pathlib import Path
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
MODELS_URL = "https://openrouter.ai/api/v1/models"
ZDR_URL = "https://openrouter.ai/api/v1/endpoints/zdr"


def decimal(value):
    return format(Decimal(str(value)), "f").rstrip("0").rstrip(".") if "." in format(Decimal(str(value)), "f") else str(value)


def candidate(selection, model_bytes, endpoint_bytes):
    models = {m["id"]: m for m in json.loads(model_bytes)["data"]}
    endpoints = json.loads(endpoint_bytes)["data"]
    policy = {"profile": "atum.managed-model-policy/1", "policyVersion": selection["policyVersion"],
              "defaultModel": selection["defaultModel"], "models": []}
    metadata = []
    reservation_prices = {}
    for selected in selection["models"]:
        model = models[selected["id"]]
        assert model["context_length"] >= 128000 and "tools" in model["supported_parameters"]
        assert "text" in model["architecture"]["output_modalities"]
        assert not any(x in model["id"] for x in [":", "-exp", "latest"])
        assert "preview" not in model["id"] or selected.get("allowPreview") is True
        safety = selected["retention"] == "safety_retention"
        assert not safety or model["id"].startswith("google/gemini-"), "Gemini-only retention exception"
        context, output = selected["contextBudget"], selected["outputBudget"]
        # Pin headline prices only within their first context tier. No free/auto routes.
        pricing = model["pricing"]
        for tier in pricing.get("overrides", []):
            assert context < tier["min_prompt_tokens"], "context crosses catalog price tier"
        input_rate, output_rate = (Decimal(pricing[k]) * 1000000 for k in ("prompt", "completion"))
        compatibility = selected.get("liveCompatibilityPin") is True
        if compatibility:
            input_rate = Decimal(selected["inputUsdPerMtok"])
            output_rate = Decimal(selected["outputUsdPerMtok"])
        assert input_rate > 0 and output_rate > 0
        reservation_rate = input_rate
        if model["id"].startswith("anthropic/"):
            reservation_rate = max(input_rate, *(Decimal(pricing[k])*1000000 for k in
                ("input_cache_write", "input_cache_write_1h") if k in pricing))
        reservation_prices[selected["alias"]] = decimal(reservation_rate)
        eligible = [e for e in endpoints if e["model_id"] == model["id"]
                    and (e.get("safety_retention") is False or safety)
                    and e.get("status") == 0 and "tools" in e.get("supported_parameters", [])
                    and "reasoning_effort" in e.get("supported_parameters", [])
                    and e["context_length"] >= context + output
                    and (e.get("max_completion_tokens") or 0) >= output
                    and Decimal(e["pricing"]["prompt"]) <= Decimal(pricing["prompt"])
                    and Decimal(e["pricing"]["completion"]) <= Decimal(pricing["completion"])]
        assert eligible, f"no price/privacy/tool-compatible endpoint: {model['id']}"
        efforts = [e for e in ("low", "medium", "high") if e in model.get("reasoning", {}).get("supported_efforts", [])]
        assert efforts and "reasoning_effort" in model["supported_parameters"]
        default = model["reasoning"].get("default_effort")
        if default not in efforts:
            default = "high" if "high" in efforts else efforts[-1]
        hold = int(((context * reservation_rate + output * output_rate) * Decimal("1.20"))
                   .to_integral_value(rounding=ROUND_CEILING)) * 40500
        policy["models"].append(dict(alias=selected["alias"], displayName=selected.get("displayName", model["name"]),
            providerModel=model["id"], providerCanonical=model["canonical_slug"],
            providerContextBudget=model["context_length"], providerOutputLimit=model["top_provider"]["max_completion_tokens"],
            contextBudget=context, outputBudget=output, efforts=efforts, defaultEffort=default,
            inputModalities=selected.get("inputModalities", ["text"]), inputUsdPerMtok=selected["inputUsdPerMtok"] if compatibility else decimal(input_rate), outputUsdPerMtok=selected["outputUsdPerMtok"] if compatibility else decimal(output_rate),
            maxTurnMicroProtons=hold, supportsTools=True))
        metadata.append(dict(alias=selected["alias"], retention=selected["retention"], noTraining=True,
            providerOnly=[] if compatibility else sorted({e["tag"] for e in eligible})))
    digest = hashlib.sha256(json.dumps(dict(policy=policy, reservationInputUsdPerMtok=reservation_prices, routes=metadata), ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    return {"policy": policy, "shelfPolicyDigest": digest, "routes": metadata, "reservationInputUsdPerMtok": reservation_prices}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--selection", type=Path, default=ROOT / "spec/model-choice/openrouter-selection.json")
    parser.add_argument("--snapshot", type=Path, help="offline captured directory; no network")
    parser.add_argument("--out", type=Path, required=True, help="NEW candidate directory (never an existing frozen pack)")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=False)
    if args.snapshot:
        raw = [(args.snapshot / name).read_bytes() for name in ("models.json", "zdr-endpoints.json")]
        captured_at = json.loads((args.snapshot / "snapshot.json").read_text())["capturedAt"]
    else:
        raw = []
        for url in (MODELS_URL, ZDR_URL):
            with urlopen(url, timeout=60) as response:
                raw.append(response.read())
        captured_at = datetime.now(timezone.utc).isoformat()
    result = candidate(json.loads(args.selection.read_text()), *raw)
    manifest = {"capturedAt": captured_at, "requests": [dict(url=url, file=name, sha256=hashlib.sha256(body).hexdigest())
        for url, name, body in zip((MODELS_URL, ZDR_URL), ("models.json", "zdr-endpoints.json"), raw)]}
    for name, body in zip(("models.json", "zdr-endpoints.json"), raw):
        (args.out / name).write_bytes(body)
    for name, value in (("snapshot.json", manifest), ("candidate.json", result)):
        (args.out / name).write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")
    print(f"candidate={args.out} models={len(result['policy']['models'])} digest={result['shelfPolicyDigest']}")


if __name__ == "__main__":
    main()
