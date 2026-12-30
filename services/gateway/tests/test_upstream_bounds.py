"""F3 (plan 2026-09-26 reliable local-first chat): the upstream is bounded per wait, not per answer.

A stub OpenAI-compatible server behind LiteLLM's own OpenRouter path. A hung upstream
fails within about the configured timeout; a long, healthy stream that keeps sending is
not cut. The timeouts are scaled down (2 s) to keep the test quick; config.yaml sets the
reliability plan's Hermes floor (600 s non-streamed, 120 s streamed, §6.1 A).
"""

import asyncio
import json
import time
from pathlib import Path

import litellm
import pytest
import yaml

CONFIG = yaml.safe_load((Path(__file__).resolve().parents[1] / "config.yaml").read_text())
TIMEOUT = 2.0


def test_every_model_bounds_its_upstream_and_nothing_retries():
    """Ordinary routes sit at the plan's Hermes floor: 120 s between streamed bytes and
    600-1,800 s for a non-streamed answer (§6.1 A). Hatch keeps its shared 120 s
    design/repair budget. The protected Google route pins its own two waits in
    google_route, checked by test_google_route."""
    for model in CONFIG["model_list"]:
        params = model["litellm_params"]
        name = model["model_name"]
        if name == "google-protected":
            continue
        if name == "hatch":
            assert 0 < params["timeout"] <= 120 and 0 < params["stream_timeout"] <= 120, name
            continue
        assert params["stream_timeout"] >= 120, name
        assert 600 <= params["timeout"] <= 1800, name
    settings = CONFIG["litellm_settings"]
    assert settings["request_timeout"] == 600
    assert settings["num_retries"] == 0


async def _serve(handler):
    server = await asyncio.start_server(handler, "127.0.0.1", 0)
    return server, server.sockets[0].getsockname()[1]


async def _read_request(reader):
    head = await reader.readuntil(b"\r\n\r\n")
    length = next((int(line.split(b":")[1]) for line in head.split(b"\r\n") if line.lower().startswith(b"content-length")), 0)
    if length:
        await reader.readexactly(length)


def _chunk(text):
    body = {"id": "gen-stub", "object": "chat.completion.chunk", "created": 1, "model": "stub",
            "choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}]}
    return f"data: {json.dumps(body)}\n\n".encode()


def _router(port, stream):
    params = dict(CONFIG["model_list"][0]["litellm_params"])
    params.update(api_base=f"http://127.0.0.1:{port}/api/v1", api_key="sk-stub",
                  timeout=TIMEOUT, stream_timeout=TIMEOUT)
    params.pop("extra_body", None)
    return litellm.Router(model_list=[{"model_name": "binh-minh", "litellm_params": params}], num_retries=0)


async def _warm():
    """One quick streamed answer through the same path, so a timed test measures the
    timeout rather than LiteLLM loading its streaming path. That loading took the hung
    test to 8.6 s against its 8 s bound on the ASUS (2026-09-27)."""
    async def answer(reader, writer):
        await _read_request(reader)
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
        writer.write(_chunk("warm"))
        writer.write(b"data: [DONE]\n\n")
        await writer.drain()
        writer.close()

    server, port = await _serve(answer)
    try:
        response = await _router(port, True).acompletion(
            model="binh-minh", messages=[{"role": "user", "content": "hi"}], stream=True)
        text = ""
        async for part in response:
            text += part.choices[0].delta.content or ""
        assert text == "warm", "LiteLLM warm-up did not return the expected stream"
    finally:
        server.close()
        await server.wait_closed()


async def test_a_hung_upstream_fails_in_about_the_timeout():
    async def hang(reader, writer):
        await _read_request(reader)
        await asyncio.sleep(3600)

    await _warm()
    server, port = await _serve(hang)
    router = _router(port, True)
    started = time.monotonic()
    try:
        with pytest.raises(Exception):
            response = await router.acompletion(
                model="binh-minh", messages=[{"role": "user", "content": "hi"}], stream=True)
            async for _ in response:
                pass
    finally:
        server.close()
    elapsed = time.monotonic() - started
    assert elapsed < TIMEOUT * 3 + 2, elapsed


async def test_a_long_healthy_stream_is_not_cut():
    chunks = 6  # one per second: three times the per-wait timeout in total

    async def stream(reader, writer):
        await _read_request(reader)
        writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
        for index in range(chunks):
            writer.write(_chunk(f"{index} "))
            await writer.drain()
            await asyncio.sleep(TIMEOUT / 2)
        writer.write(b"data: [DONE]\n\n")
        await writer.drain()
        writer.close()

    server, port = await _serve(stream)
    started = time.monotonic()
    try:
        response = await _router(port, True).acompletion(
            model="binh-minh", messages=[{"role": "user", "content": "hi"}], stream=True)
        text = ""
        async for part in response:
            text += part.choices[0].delta.content or ""
    finally:
        server.close()
    assert text.split() == [str(index) for index in range(chunks)]
    assert time.monotonic() - started > TIMEOUT * 2


def test_every_model_routes_only_to_providers_that_do_not_train():
    # The Privacy Policy promises that requests go only to providers configured not to
    # train on API data. OpenRouter enforces that per request with data_collection: deny.
    for model in CONFIG["model_list"]:
        provider = model["litellm_params"].get("extra_body", {}).get("provider", {})
        assert provider.get("data_collection") == "deny", model["model_name"]


def test_only_google_protected_route_requires_zdr():
    for model in CONFIG["model_list"]:
        provider = model["litellm_params"]["extra_body"]["provider"]
        if model["model_name"] == "google-protected":
            assert provider["zdr"] is True
        else:
            assert "zdr" not in provider, model["model_name"]
