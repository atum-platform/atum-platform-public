"""Grant -> hook -> FIFO/Ledger -> LiteLLM HTTP handler -> real OpenAI SDK.

No provider or database network access. Only SQL transport is replaced, so the
refusal must traverse the production admission path before it reaches the wire.
The body is the same closed contract as the controller broker's preflight.
"""
import json

import httpx
import pytest
from fastapi import FastAPI
from litellm.proxy._types import ProxyException
from litellm.proxy.proxy_server import openai_exception_handler
from openai import AsyncOpenAI, BadRequestError

from atum_gateway import hooks
from test_admission import bridge
from test_hooks import ledger, pre_call


@pytest.mark.asyncio
@pytest.mark.parametrize("stream", [False, True])
@pytest.mark.parametrize("turn_ceiling", [False, True])
async def test_input_overflow_wire_and_sdk_have_no_accounting_effect(bridge, monkeypatch, stream, turn_ceiling):
    db, client = bridge
    execute = db.execute
    calls = []

    async def small_input_grant(sql, args):
        calls.append(sql)
        cursor = await execute(sql, args)
        if "grant_check" in sql:
            result = (await cursor.fetchone())[0]
            result["contextBudget"] = 100
            if turn_ceiling:
                result["maxTurnMicroProtons"] = 1
            return type(cursor)(fetchone=db.row(result))
        return cursor

    monkeypatch.setattr(db, "execute", small_input_grant)
    app = FastAPI()
    app.add_exception_handler(ProxyException, openai_exception_handler)
    upstream = []

    @app.post("/v1/chat/completions")
    async def completion():
        await pre_call({"model": "default", "stream": stream, "max_tokens": 10,
                        "messages": [{"role": "user", "content": "private sentinel " * 100}],
                        "tools": [{"type": "function", "function": {"name": "example",
                                  "parameters": {"type": "object", "properties": {}}}}]})
        upstream.append(True)
        raise AssertionError("overflow reached upstream")

    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url="http://gateway") as http:
        reply = await http.post("/v1/chat/completions")
        assert reply.status_code == 400
        wire = reply.json()
        assert wire == {"error": {"message": "Maximum context length exceeded.",
                       "type": "invalid_request_error", "param": None,
                       "code": "context_length_exceeded"}}
        sdk = AsyncOpenAI(api_key="test", base_url="http://gateway/v1", http_client=http, max_retries=0)
        with pytest.raises(BadRequestError) as error:
            await sdk.chat.completions.create(model="default", messages=[], stream=stream)
        assert error.value.status_code == 400
        assert error.value.code == "context_length_exceeded"
        assert error.value.message == "Error code: 400 - " + str(wire)
        assert "maximum context length" in error.value.message.lower()
        assert "private sentinel" not in json.dumps(wire)
    assert len(calls) == 2 and all("grant_check" in sql for sql in calls)
    assert not db.holds and not upstream and not hooks._open and not client._admission.slices
