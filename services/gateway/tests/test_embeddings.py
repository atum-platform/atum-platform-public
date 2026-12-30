import json
import unittest
from decimal import Decimal

import httpx
from fastapi import FastAPI, HTTPException

import atum_gateway.embeddings as embeddings
from atum_gateway.pricing import Rates

CAPABILITY = "embcap_v1_" + "a" * 43
OPERATION = "40000000-0262-4000-8000-000000000001"
RECORDED_PROVIDER_ID = "gen-emb-1792504205-vZ5dImP0RVtrxepYLwu0"


def body(text="xin chào"):
    return {"input": [text], "model": embeddings.MODEL, "encoding_format": "float"}


def provider_body(
    *,
    cost=0,
    include_cost=True,
    model=embeddings.MODEL,
    count=1,
    prompt_tokens=3,
):
    usage = {"prompt_tokens": prompt_tokens, "total_tokens": prompt_tokens}
    if include_cost:
        usage["cost"] = cost
    return {
        "id": "embd-fixture-1",
        "object": "list",
        "model": model,
        "data": [
            {
                "object": "embedding",
                "index": index,
                "embedding": [0.0] * embeddings.DIMENSIONS,
            }
            for index in range(count)
        ],
        "usage": usage,
    }


def recorded_short_response():
    """Sanitized shape of the 2026-10-20 real short-input provider receipt."""
    cost = 3e-08
    return {
        "id": RECORDED_PROVIDER_ID,
        "object": "list",
        "model": "BAAI/bge-m3",
        "provider": "DeepInfra",
        "data": [
            {
                "object": "embedding",
                "index": 0,
                "embedding": [0.01] * embeddings.DIMENSIONS,
            }
        ],
        "usage": {
            "prompt_tokens": 3,
            "total_tokens": 3,
            "cost": cost,
            "is_byok": False,
            "cost_details": {
                "upstream_inference_cost": cost,
                "upstream_inference_prompt_cost": cost,
                "upstream_inference_completions_cost": 0,
            },
        },
    }


class MeterError(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.code = code


class FakeMeter:
    def __init__(self):
        self.calls = []
        self.result = None
        self.admit_error = None

    async def embedding_admit(self, **values):
        self.calls.append(("admit", values))
        if self.admit_error:
            raise self.admit_error
        if self.result is not None:
            return {"operation": OPERATION, "state": "settled", "result": self.result}
        return {"operation": OPERATION, "state": "reserved"}

    async def embedding_mark_dispatched(self, operation, payload_sha256):
        self.calls.append(("dispatch", operation, payload_sha256))
        return {"operation": operation, "state": "dispatched", "shouldDispatch": True}

    async def embedding_record_evidence(self, **values):
        self.calls.append(("evidence", values))
        self.result = values["result"]
        return {
            "operation": values["operation"],
            "state": "settled",
            "chargedMicroProtons": 0,
            "result": self.result,
        }

    async def embedding_result_for_publish(self, operation, payload_sha256):
        self.calls.append(("publish", operation, payload_sha256))
        return {
            "operation": operation,
            "state": "settled",
            "publish": True,
            "result": self.result,
        }

    async def embedding_clean_rejection(
        self, operation, payload_sha256, status, reason
    ):
        self.calls.append(("clean", operation, payload_sha256, status, reason))
        return {"operation": operation, "state": "released"}

    async def embedding_mark_ambiguous(
        self, operation, payload_sha256, reason, provider_request_id, response_sha256
    ):
        self.calls.append(
            (
                "ambiguous",
                operation,
                payload_sha256,
                reason,
                provider_request_id,
                response_sha256,
            )
        )
        return {"operation": operation, "state": "reconciliation-pending"}


class EmbeddingRouteTests(unittest.IsolatedAsyncioTestCase):
    def make_app(
        self,
        meter,
        provider,
        *,
        enabled=True,
        key="server-only-openrouter-key-123456789",
    ):
        app = FastAPI()

        async def get_meter():
            return meter

        embeddings.install_embedding_route(
            app,
            meter_provider=get_meter,
            enabled=lambda: enabled,
            rates=lambda: Rates(),
            api_key=lambda: key,
            provider=provider,
        )
        return app

    async def post(
        self, app, value, *, authorization=f"Bearer {CAPABILITY}", headers=None
    ):
        async with httpx.AsyncClient(
            transport=httpx.ASGITransport(app=app), base_url="http://test"
        ) as client:
            return await client.post(
                embeddings.PATH,
                json=value,
                headers={"Authorization": authorization, **(headers or {})},
            )

    async def test_verified_zero_cost_settles_and_replays_without_a_second_provider_call(
        self,
    ):
        meter = FakeMeter()
        provider_calls = 0

        async def provider(_parsed, _key):
            nonlocal provider_calls
            provider_calls += 1
            raw = json.dumps(provider_body(cost=0), separators=(",", ":")).encode()
            return embeddings.ProviderReply(raw, None)

        app = self.make_app(meter, provider)
        first = await self.post(app, body())
        replay = await self.post(app, body())
        self.assertEqual((first.status_code, replay.status_code), (200, 200))
        self.assertEqual(first.json(), replay.json())
        self.assertNotIn("cost", first.json()["usage"])
        self.assertEqual(provider_calls, 1)
        evidence = next(call[1] for call in meter.calls if call[0] == "evidence")
        self.assertEqual(evidence["provider_cost_usd"], "0")

    async def test_missing_cost_is_ambiguous_and_never_blindly_retried(self):
        meter = FakeMeter()
        provider_calls = 0

        async def provider(_parsed, _key):
            nonlocal provider_calls
            provider_calls += 1
            raw = json.dumps(
                provider_body(include_cost=False), separators=(",", ":")
            ).encode()
            return embeddings.ProviderReply(raw, None)

        response = await self.post(self.make_app(meter, provider), body())
        self.assertEqual(response.status_code, 503)
        self.assertEqual(provider_calls, 1)
        self.assertEqual(
            [call[0] for call in meter.calls], ["admit", "dispatch", "ambiguous"]
        )
        self.assertEqual(meter.calls[-1][3], "missing_cost")
        self.assertEqual(meter.calls[-1][4], "embd-fixture-1")
        self.assertEqual(len(meter.calls[-1][5]), 64)

    async def test_clean_429_releases_while_timeout_stays_ambiguous(self):
        clean_meter = FakeMeter()

        async def refused(*_):
            raise embeddings.ProviderCleanRefusal(429)

        clean = await self.post(
            self.make_app(clean_meter, refused), body("clean refusal")
        )
        self.assertEqual(clean.status_code, 429)
        self.assertEqual(
            [call[0] for call in clean_meter.calls], ["admit", "dispatch", "clean"]
        )

        timeout_meter = FakeMeter()

        async def timeout(*_):
            raise embeddings.ProviderAmbiguousFailure("provider_timeout")

        ambiguous = await self.post(
            self.make_app(timeout_meter, timeout), body("timeout")
        )
        self.assertEqual(ambiguous.status_code, 503)
        self.assertEqual(
            [call[0] for call in timeout_meter.calls],
            ["admit", "dispatch", "ambiguous"],
        )
        self.assertEqual(timeout_meter.calls[-1][3], "provider_timeout")

    async def test_insufficient_balance_refuses_before_provider(self):
        meter = FakeMeter()
        meter.admit_error = MeterError("ledger_insufficient_protons")

        async def provider(*_):
            self.fail("provider reached after insufficient balance")

        response = await self.post(self.make_app(meter, provider), body())
        self.assertEqual(response.status_code, 402)
        self.assertEqual(
            response.json()["error"]["code"], "paused_insufficient_protons"
        )
        self.assertEqual([call[0] for call in meter.calls], ["admit"])

    async def test_default_off_and_missing_service_key_open_no_meter(self):
        meter = FakeMeter()

        async def provider(*_):
            self.fail("provider reached")

        off = await self.post(self.make_app(meter, provider, enabled=False), body())
        missing = await self.post(self.make_app(meter, provider, key=""), body())
        self.assertEqual(off.status_code, 503)
        self.assertEqual(off.json()["error"]["code"], "brain_embedding_disabled")
        self.assertEqual(missing.status_code, 503)
        self.assertEqual(
            missing.json()["error"]["code"], "brain_embedding_service_authority_missing"
        )
        self.assertEqual(meter.calls, [])

    async def test_payer_cost_provider_and_privileged_headers_are_not_client_fields(
        self,
    ):
        meter = FakeMeter()

        async def provider(*_):
            self.fail("provider reached")

        for forbidden in ("payer", "cost", "provider", "provider_url"):
            value = body()
            value[forbidden] = "forged"
            response = await self.post(self.make_app(meter, provider), value)
            self.assertEqual(response.status_code, 400, forbidden)
        response = await self.post(
            self.make_app(meter, provider),
            body(),
            headers={"X-Atum-Principal": "forged"},
        )
        self.assertEqual(response.status_code, 403)
        self.assertEqual(meter.calls, [])

    async def test_recorded_provider_model_spelling_is_accepted_and_normalized(self):
        meter = FakeMeter()
        seen = {}

        async def provider(parsed, _key):
            seen["canonical"] = json.loads(parsed.canonical)
            seen["token_bound"] = parsed.token_bound
            raw = json.dumps(recorded_short_response(), separators=(",", ":")).encode()
            return embeddings.ProviderReply(raw, None)

        response = await self.post(self.make_app(meter, provider), body("hi"))
        self.assertEqual(response.status_code, 200)
        payload = response.json()
        self.assertEqual(payload["model"], embeddings.MODEL)
        self.assertEqual(payload["id"], RECORDED_PROVIDER_ID)
        self.assertEqual(
            payload["usage"], {"prompt_tokens": 3, "total_tokens": 3}
        )
        self.assertEqual(seen["canonical"]["model"], embeddings.MODEL)
        self.assertEqual(seen["canonical"]["dimensions"], embeddings.DIMENSIONS)
        self.assertEqual(seen["canonical"]["input"], ["hi"])
        self.assertEqual(seen["token_bound"], 4)
        evidence = next(call[1] for call in meter.calls if call[0] == "evidence")
        self.assertEqual(evidence["provider_request_id"], RECORDED_PROVIDER_ID)
        self.assertEqual(evidence["prompt_tokens"], 3)
        self.assertEqual(evidence["total_tokens"], 3)
        self.assertEqual(Decimal(evidence["provider_cost_usd"]), Decimal("3e-08"))

    async def test_unobserved_provider_model_spellings_remain_ambiguous(self):
        for model in ("BAAI/BGE-M3", "BAAI/bge-m3-v2", "deepinfra/bge-m3"):
            with self.subTest(model=model):
                meter = FakeMeter()

                async def provider(_parsed, _key, model=model):
                    raw = json.dumps(
                        provider_body(model=model, prompt_tokens=1),
                        separators=(",", ":"),
                    ).encode()
                    return embeddings.ProviderReply(raw, None)

                response = await self.post(self.make_app(meter, provider), body("hi"))
                self.assertEqual(response.status_code, 503)
                self.assertEqual(
                    [call[0] for call in meter.calls],
                    ["admit", "dispatch", "ambiguous"],
                )
                self.assertEqual(meter.calls[-1][3], "model_mismatch")

    async def test_short_multilingual_and_batch_reservations_use_conservative_bound(
        self,
    ):
        cases = ((["hi"], 4), (["xin chào"], 11), (["hi", "xin chào"], 15))
        for inputs, expected_bound in cases:
            with self.subTest(inputs=inputs):
                meter = FakeMeter()

                async def provider(parsed, _key):
                    raw = json.dumps(
                        provider_body(count=len(parsed.inputs), prompt_tokens=3),
                        separators=(",", ":"),
                    ).encode()
                    return embeddings.ProviderReply(raw, None)

                response = await self.post(
                    self.make_app(meter, provider),
                    {"input": inputs, "model": embeddings.MODEL},
                )
                self.assertEqual(response.status_code, 200)
                admit = next(call[1] for call in meter.calls if call[0] == "admit")
                self.assertEqual(admit["input_count"], len(inputs))
                self.assertEqual(admit["token_bound"], expected_bound)
                self.assertEqual(
                    admit["hold_amount"],
                    embeddings.hold_amount(expected_bound, Rates()),
                )

    async def test_transport_pins_openrouter_endpoint_model_and_provider(self):
        parsed = embeddings.parse_request(json.dumps(body()).encode())
        seen = {}

        def upstream(request):
            seen["url"] = str(request.url)
            seen["body"] = json.loads(request.content)
            return httpx.Response(
                200, headers={"x-request-id": "fixture-request"}, json=provider_body()
            )

        client = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
        try:
            reply = await embeddings.request_openrouter(parsed, "server-key", client)
        finally:
            await client.aclose()
        self.assertEqual(seen["url"], embeddings.OPENROUTER_EMBEDDINGS)
        self.assertEqual(seen["body"]["model"], embeddings.MODEL)
        self.assertEqual(seen["body"]["provider"]["only"], ["DeepInfra"])
        self.assertFalse(seen["body"]["provider"]["allow_fallbacks"])
        self.assertEqual(reply.request_id, "fixture-request")


class TokenBoundTests(unittest.TestCase):
    def parsed(self, values):
        raw = json.dumps(
            {"input": values, "model": embeddings.MODEL, "encoding_format": "float"}
        ).encode()
        return embeddings.parse_request(raw)

    def test_short_multilingual_and_batch_bounds_include_per_input_overhead(self):
        self.assertEqual(self.parsed(["hi"]).token_bound, 4)
        self.assertEqual(self.parsed(["xin chào"]).token_bound, 11)
        self.assertEqual(self.parsed(["hi", "xin chào"]).token_bound, 15)

    def test_frozen_item_and_batch_limits_are_unchanged(self):
        accepted = self.parsed(["a" * 1998])
        self.assertEqual(accepted.token_bound, 2000)
        with self.assertRaises(HTTPException) as item:
            self.parsed(["a" * 1999])
        self.assertEqual(item.exception.status_code, 413)

        batch = [f"{index:02d}" + "a" * 1996 for index in range(16)]
        self.assertEqual(self.parsed(batch).token_bound, 32_000)
        batch.append("16" + "a" * 1996)
        with self.assertRaises(HTTPException) as total:
            self.parsed(batch)
        self.assertEqual(total.exception.status_code, 400)


class SingleParseDecimalCostTests(unittest.TestCase):
    def test_parse_response_parses_full_payload_once_and_preserves_exact_decimal_cost(
        self,
    ):
        exact_cost_literal = "0.00000000000000000001234567890123456789"
        # Build a realistic 32x1024 payload with an arbitrary-precision cost literal
        # that would lose digits if rounded through binary IEEE-754 float.
        base = provider_body(cost=0, count=32, prompt_tokens=64)
        base["extra_decoy"] = '"usage":{"cost":999}'
        base["data"][0]["nested"] = {"usage": {"cost": 777}}
        raw = json.dumps(base, separators=(",", ":")).replace(
            '"cost":0', f'"cost":{exact_cost_literal}'
        ).encode("utf-8")

        calls: list[bool] = []
        orig_json_loads = embeddings._json_loads

        def counting_loads(payload, *, decimals=False):
            calls.append(decimals)
            return orig_json_loads(payload, decimals=decimals)

        embeddings._json_loads = counting_loads
        try:
            parsed = embeddings.parse_response(
                embeddings.ProviderReply(raw, None),
                expected_count=32,
                token_bound=100,
            )
        finally:
            embeddings._json_loads = orig_json_loads

        self.assertEqual(calls, [False])
        self.assertEqual(parsed.cost_usd, Decimal(exact_cost_literal))
        self.assertEqual(len(parsed.body["data"]), 32)
        self.assertIsInstance(parsed.body["data"][0]["embedding"][0], float)

    def test_parse_response_handles_subnormal_decimal_escaped_usage_key_and_leading_usage(
        self,
    ):
        # 1e-350 underflows IEEE-754 float to 0.0, but must stay exact Decimal('1E-350').
        raw = (
            '{"\\u0075sage":{"prompt_tokens":3,"total_tokens":3,"cost":1e-350},'
            '"id":"embd-escaped","object":"list","model":"baai/bge-m3",'
            '"data":[{"object":"embedding","index":0,"embedding":['
            + ",".join(["0.25"] * embeddings.DIMENSIONS)
            + "]}]}"
        ).encode("utf-8")
        parsed = embeddings.parse_response(
            embeddings.ProviderReply(raw, None),
            expected_count=1,
            token_bound=10,
        )
        self.assertEqual(parsed.cost_usd, Decimal("1e-350"))
        self.assertGreater(parsed.cost_usd, Decimal(0))

    def test_scanner_matches_validated_json_with_escaped_decoys_and_bom(self):
        body = provider_body(cost=0)
        body["data"][0]["nested"] = {"usage": {"cost": 999}}
        decoys = {"value": "usage", "quoted": '\\\\"usage":{[]}\\', "long": "x" * 1048576}
        raw = json.dumps({**decoys, **body}, separators=(",", ":"))
        raw = raw.replace('"usage":{"prompt_tokens"', '"us\\u0061ge" \t:\r\n {"prompt_tokens"')
        raw = raw.replace('"cost":0', '"cost":1.234567891234567891E-23')
        reply = embeddings.ProviderReply(("\ufeff \n" + raw + "\t").encode(), None)
        parsed = embeddings.parse_response(reply, 1, 10)
        self.assertEqual(parsed.cost_usd, Decimal("1.234567891234567891E-23"))

    def test_invalid_json_never_reaches_usage_selection(self):
        raw = json.dumps(provider_body(cost=0), separators=(",", ":"))
        for invalid in (
            raw + "garbage",
            raw[:-1] + ',"usage":{"cost":55}}',
            '{"\\u0075sage":{},' + raw[1:],
            raw.replace('"cost":0', '"cost":0,"cost":1'),
            raw.replace('"cost":0', '"cost":NaN'),
            raw.replace('"cost":0', '"cost":Infinity'),
            raw.replace('"cost":0', '"cost":-Infinity'),
        ):
            with self.subTest(invalid=invalid[-50:]):
                with self.assertRaises(embeddings.ProviderAmbiguousFailure) as ctx:
                    embeddings.parse_response(embeddings.ProviderReply(invalid.encode(), None), 1, 10)
                self.assertEqual(ctx.exception.reason, "malformed_json")

    def test_parse_response_still_rejects_invalid_and_missing_cost_cases(self):
        for bad_literal, expected_reason in (
            ('"0.01"', "invalid_cost"),
            ("true", "invalid_cost"),
            ("-0.001", "invalid_cost"),
            ("null", "invalid_cost"),
        ):
            with self.subTest(bad_literal=bad_literal):
                raw = json.dumps(provider_body(cost=0), separators=(",", ":")).replace(
                    '"cost":0', f'"cost":{bad_literal}'
                ).encode("utf-8")
                with self.assertRaises(embeddings.ProviderAmbiguousFailure) as ctx:
                    embeddings.parse_response(
                        embeddings.ProviderReply(raw, None),
                        expected_count=1,
                        token_bound=10,
                    )
                self.assertEqual(ctx.exception.reason, expected_reason)


if __name__ == "__main__":
    unittest.main()
