#!/usr/bin/env python3
"""Loopback-only actual gateway route + real ledger + fake OpenRouter fixture.

Used only by packages/managed-brain/scripts/embedding-meter-proof.mjs. It accepts
no provider credential, logs no body and exposes only digest/count proof stats.
"""

from __future__ import annotations

import asyncio
import json
import os
import sys
from pathlib import Path
from typing import Any

from fastapi import FastAPI
import uvicorn

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "services" / "gateway"))
sys.path.insert(0, str(ROOT / "services" / "gateway" / "tests"))

import atum_gateway.embeddings as embeddings  # noqa: E402
from atum_gateway.pricing import Rates  # noqa: E402
from embedding_meter_proof import PsqlMeter  # noqa: E402


def vector_for(value: str) -> list[float]:
    index = 0 if "ALPHA" in value else 1 if "BRAVO" in value else 2
    return [1.0 if position == index else 0.0 for position in range(embeddings.DIMENSIONS)]


class FakeOpenRouter:
    def __init__(self) -> None:
        self.calls: list[dict[str, Any]] = []
        self.clean_refused: set[str] = set()

    async def __call__(
        self, parsed: embeddings.ParsedRequest, _key: str
    ) -> embeddings.ProviderReply:
        self.calls.append(
            {
                "payloadSha256": parsed.payload_sha256,
                "inputCount": len(parsed.inputs),
                "model": embeddings.MODEL,
                "dimensions": embeddings.DIMENSIONS,
            }
        )
        if any("BRAVO_CLEAN_REFUSAL" in value for value in parsed.inputs) and parsed.payload_sha256 not in self.clean_refused:
            self.clean_refused.add(parsed.payload_sha256)
            raise embeddings.ProviderCleanRefusal(429)
        if any("DELAY_" in value for value in parsed.inputs):
            await asyncio.sleep(1.2)
        prompt_tokens = min(parsed.token_bound, max(1, sum(len(value) for value in parsed.inputs) // 4))
        request_id = f"embd-native-{parsed.payload_sha256[:24]}-{len(self.calls)}"
        body = {
            "id": request_id,
            "object": "list",
            "model": embeddings.MODEL,
            "data": [
                {"object": "embedding", "index": index, "embedding": vector_for(value)}
                for index, value in enumerate(parsed.inputs)
            ],
            "usage": {
                "prompt_tokens": prompt_tokens,
                "total_tokens": prompt_tokens,
                "cost": 0.000001,
            },
        }
        return embeddings.ProviderReply(
            json.dumps(body, separators=(",", ":")).encode(), None
        )


def build_app() -> FastAPI:
    dsn = os.environ["ATUM_PROOF_CONTROL_DSN"]
    meter = PsqlMeter(dsn)
    provider = FakeOpenRouter()
    app = FastAPI()

    async def get_meter() -> PsqlMeter:
        return meter

    embeddings.install_embedding_route(
        app,
        meter_provider=get_meter,
        enabled=lambda: True,
        rates=lambda: Rates(),
        api_key=lambda: "credential-free-fake-openrouter-key-12345",
        provider=provider,
    )

    @app.get("/proof/stats")
    async def stats() -> dict[str, Any]:
        return {
            "providerCalls": len(provider.calls),
            "requests": provider.calls,
            "bodyFree": True,
        }

    return app


if __name__ == "__main__":
    port = int(os.environ["ATUM_PROOF_GATEWAY_PORT"])
    uvicorn.run(build_app(), host="127.0.0.1", port=port, log_level="warning")
