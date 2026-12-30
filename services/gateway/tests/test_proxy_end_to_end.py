"""The real LiteLLM proxy, in process (plan 2026-09-26 reliable local-first chat, F1 and F3).

Our custom auth and callbacks are loaded by path relative to the config file, exactly as
in production (LiteLLM 1.102.1's get_instance_fn); the config sits next to a link to
`atum_gateway`. Stub upstreams stand in for the provider and count what reaches them.

- F1: a client that closes its socket while its hold is pending is released and the
  provider is never asked; a client that stays is answered and settled.
- F3: through the proxy on the `openrouter/` path, with the production config keys scaled
  to 2 s, a hung provider fails within about the timeout and is asked exactly once, even
  when the client sends LiteLLM's timeout and retry headers; a stream that keeps sending
  for three times the timeout comes through whole.
- The protected Google route: config.yaml's own `google-protected` entry, byte for byte
  (only LiteLLM's OpenRouter base URL and the managed key come from the environment, as in
  production), reaches the provider as one Vertex endpoint with zero retention and the
  managed key whatever the client sends in its body or x-litellm-* headers, and settles at
  no more than the pinned price, completed or abandoned. Function tools reach it exactly as
  asked, a tool choice naming anything else is refused, and two identical calls are two
  provider calls (no cache). A provider call that drifts from the pinned shape, or one a
  callback loaded after the meter could still change, is refused before it is sent and its
  hold released; a fallback (after a provider error, a context-window or content-policy
  error, or while the route cools down) never answers it with another model. It is listed
  for a signed-in person and refused to a cloud grant.
- Reasoning effort: config.yaml's `nhat-thuc` entry, endpoint aside, gets an effort it lists
  as OpenRouter's `reasoning.effort` beside its pinned routing, and nothing else of the client's.
"""

import asyncio
import hashlib
import hmac
import json
import logging
import os
import socket
import textwrap
import threading
import time
from decimal import Decimal
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import httpx
import pytest
import yaml

from atum_gateway import google_route
from atum_gateway.pricing import ModelPrice, Rates, hold_micro_protons, usd_to_micro_protons

ROOT = Path(__file__).resolve().parents[1]
PRINCIPAL = "20000000-0000-4000-8000-000000000001"
OPERATOR = "op-spike-token"
TIMEOUT = 2
AUTH = {"Authorization": f"Bearer {OPERATOR}", "x-atum-principal": PRINCIPAL}
PROTECTED = google_route.ALIAS
EFFORT = "nhat-thuc"  # an alias whose atum-models.yaml entry lists reasoning efforts
MANAGED_KEY = "sk-or-managed-stub"  # stands for the managed OpenRouter key (OPENROUTER_API_KEY)
STORE_SERVICE_KEY = "s" * 32  # non-secret fixture key; production loads this from its secret store
COOLDOWN = 2  # seconds a deployment LiteLLM cooled down stays out (router_settings.cooldown_time)
# A test-only callback loaded before the metering hook, as a LiteLLM upgrade, a config edit
# or another callback could act: when a request carries x-test-rewrite, it rewrites that
# request's protected provider call (a JSON object of fields to set) or fails it the way the
# router reads as a context-window or content-policy error. It does nothing otherwise.
REWRITER = textwrap.dedent("""
    import json

    import litellm
    from litellm.integrations.custom_logger import CustomLogger

    class Rewriter(CustomLogger):
        header = "x-test-rewrite"  # the request header this instance acts on

        async def async_pre_call_deployment_hook(self, kwargs, call_type):
            action = ((kwargs.get("metadata") or {}).get("headers") or {}).get(self.header)
            if not action or kwargs.get("model") != "openrouter/google/gemini-2.5-flash":
                return None
            if action == "context_window":
                raise litellm.ContextWindowExceededError(
                    message="This model's maximum context length is 8 tokens", model=kwargs["model"],
                    llm_provider="openrouter")
            if action == "content_policy":
                raise litellm.ContentPolicyViolationError(
                    message="blocked by the provider's safety system", model=kwargs["model"],
                    llm_provider="openrouter")
            return {**kwargs, **json.loads(action)}

    rewriter = Rewriter()
""")


def _free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def _counting(handler, on_get=None):
    class Handler(BaseHTTPRequestHandler):
        calls = 0
        gets = 0  # GETs answered by on_get (OpenRouter's generation records), not counted as calls
        bodies = []  # every request body this upstream received, in order
        headers_seen = []  # and its headers, names lowercased

        def do_POST(self):  # noqa: N802 (http.server naming)
            type(self).calls += 1
            body = json.loads(self.rfile.read(int(self.headers.get("content-length") or 0)) or b"{}")
            type(self).bodies.append(body)
            type(self).headers_seen.append({name.lower(): value for name, value in self.headers.items()})
            handler(self, body)

        def do_GET(self):  # noqa: N802: the platform's /me, for a sign-in token it doesn't know
            if on_get is not None:
                type(self).gets += 1
                on_get(self)
                return
            type(self).calls += 1
            self.send_response(401)
            self.send_header("content-length", "0")
            self.end_headers()

        def log_message(self, *args):
            pass

    return Handler


def _answer(handler, body):
    payload = json.dumps({
        "id": "chatcmpl-spike", "object": "chat.completion", "created": 1, "model": "stub",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": "hello"}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4},
    }).encode()
    handler.send_response(200)
    handler.send_header("content-type", "application/json")
    handler.send_header("content-length", str(len(payload)))
    handler.end_headers()
    handler.wfile.write(payload)


def _turn(handler, body):
    scenario = body["messages"][-1]["content"]
    if scenario == "lost":
        return  # accepted the complete request, then closed before sending a status line
    if scenario == "success":
        return _answer(handler, body)
    if scenario == "stream":
        handler.send_response(200)
        handler.send_header("content-type", "text/event-stream")
        handler.end_headers()
        handler.wfile.write(b'data: {"id":"gen-stub12345","error":{"message":"overloaded","code":429}}\n\n')
        return
    status, _, kind = scenario.partition(" ")
    error = {"message": "stub", "code": int(status)}
    if kind:
        error["error_type"] = kind
    payload = json.dumps({"error": error}).encode()
    handler.send_response(int(status))
    handler.send_header("content-type", "application/json")
    handler.send_header("content-length", str(len(payload)))
    handler.end_headers()
    handler.wfile.write(payload)


def _hang(handler, body):
    time.sleep(30)  # a provider that never answers


def _slow_stream(handler, body):
    handler.send_response(200)
    handler.send_header("content-type", "text/event-stream")
    handler.end_headers()
    for index in range(6):  # one chunk per second: three times the per-wait timeout in total
        chunk = {"id": "gen-slow", "object": "chat.completion.chunk", "created": 1, "model": "stub",
                 "choices": [{"index": 0, "delta": {"content": f"{index} "}, "finish_reason": None}]}
        handler.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        handler.wfile.flush()
        time.sleep(TIMEOUT / 2)
    handler.wfile.write(b"data: [DONE]\n\n")
    handler.wfile.flush()


FIRST_CHUNK_SECONDS = 0.3
COSTED_USD = 0.00001  # what the costed stream's usage chunk reports OpenRouter billed
PROTECTED_USD = 0.0000034  # what the protected stub's plain answer reports


def _costed_stream(handler, body):
    """An OpenRouter stream: a first chunk after a pause, then the usage chunk with its cost."""
    handler.send_response(200)
    handler.send_header("content-type", "text/event-stream")
    handler.end_headers()
    time.sleep(FIRST_CHUNK_SECONDS)
    base = {"id": "gen-costed", "object": "chat.completion.chunk", "created": 1, "model": "stub"}
    for extra in (
        {"choices": [{"index": 0, "delta": {"role": "assistant", "content": "hi"}, "finish_reason": None}]},
        {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        {"choices": [], "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4, "cost": COSTED_USD}},
    ):
        handler.wfile.write(f"data: {json.dumps({**base, **extra})}\n\n".encode())
        handler.wfile.flush()
    handler.wfile.write(b"data: [DONE]\n\n")
    handler.wfile.flush()


ENDPOINT_DOWN = "endpoint down"
NO_ENDPOINT = "no endpoint"
# A stream the client leaves after its first chunk, while the provider keeps generating: it
# settles at the generation's final bill, read from OpenRouter's generation record, which is
# known for one of these and not the other.
ABANDONED = {"abandoned, record known": "gen-abandoned-known-0001",
             "abandoned, record unknown": "gen-abandoned-unknown-01"}
# The known record: OpenRouter billed far above its tokens at this proxy's pinned price.
ABANDONED_USD, ABANDONED_TOKENS = 0.001, (3, 5)


def _long_stream(handler, generation):
    """A long answer, one chunk every 0.1 s for up to 10 s, until the proxy hangs up."""
    handler.send_response(200)
    handler.send_header("content-type", "text/event-stream")
    handler.end_headers()
    base = {"id": generation, "object": "chat.completion.chunk", "created": 1, "model": "stub"}
    try:
        for index in range(100):
            chunk = {**base, "choices": [{"index": 0, "delta": {"content": f"{index} "}, "finish_reason": None}]}
            handler.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
            handler.wfile.flush()
            time.sleep(0.1)
    except OSError:  # the proxy closed the provider call after its client left
        pass


def _generation_record(handler):
    """OpenRouter's GET /api/v1/generation?id=…, for the managed key only."""
    from urllib.parse import parse_qs, urlparse

    url = urlparse(handler.path)
    generation = (parse_qs(url.query).get("id") or [""])[0]
    known = (url.path.endswith("/generation") and generation == ABANDONED["abandoned, record known"]
             and handler.headers.get("authorization") == f"Bearer {MANAGED_KEY}")
    prompt, completion = ABANDONED_TOKENS
    payload = json.dumps({"data": {"id": generation, "total_cost": ABANDONED_USD, "tokens_prompt": prompt,
                                   "tokens_completion": completion, "native_tokens_prompt": prompt,
                                   "native_tokens_completion": completion}} if known else {"error": "not found"})
    handler.send_response(200 if known else 404)
    handler.send_header("content-type", "application/json")
    handler.send_header("content-length", str(len(payload.encode())))
    handler.end_headers()
    handler.wfile.write(payload.encode())


def _protected(handler, body):
    """OpenRouter serving the protected route. A request whose last message is
    ENDPOINT_DOWN gets the 503 OpenRouter answers when no allowed endpoint can serve it;
    NO_ENDPOINT gets its 404 when no endpoint matches the data policy (which LiteLLM
    answers by cooling the deployment down)."""
    last = (body.get("messages") or [{}])[-1].get("content")
    if last in (ENDPOINT_DOWN, NO_ENDPOINT):
        status = 503 if last == ENDPOINT_DOWN else 404
        payload = json.dumps({"error": {"code": status, "message": "no allowed endpoint"}}).encode()
        handler.send_response(status)
        handler.send_header("content-type", "application/json")
        handler.send_header("content-length", str(len(payload)))
        handler.end_headers()
        handler.wfile.write(payload)
        return
    if body.get("stream") and last in ABANDONED:
        _long_stream(handler, ABANDONED[last])
        return
    if body.get("stream"):
        _costed_stream(handler, body)
        return
    payload = json.dumps({
        "id": "gen-protected-1", "object": "chat.completion", "created": 1, "model": "google/gemini-2.5-flash",
        "provider": "Google",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": "hello"}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4, "cost": PROTECTED_USD},
    }).encode()
    handler.send_response(200)
    handler.send_header("content-type", "application/json")
    handler.send_header("content-length", str(len(payload)))
    handler.end_headers()
    handler.wfile.write(payload)


class _Ledger:
    def __init__(self):
        self.calls = []
        self.gate = threading.Event()

    async def hold(self, principal, amount, purpose, key):
        self.calls.append(("hold", key, amount))
        while not self.gate.is_set():  # the client decides while this call waits
            await asyncio.sleep(0.02)
        return {"hold": f"h-{key}"}

    async def settle_usage(self, hold, amount, key):
        self.calls.append(("settle", hold, amount))

    async def release(self, hold, key):
        self.calls.append(("release", hold))

    async def settle_stale_usage_hold(self, minutes):
        return None


def _wait(predicate, seconds=60.0):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.05)
    return False


@pytest.fixture(scope="module")
def proxy(tmp_path_factory):
    import uvicorn

    import atum_gateway.settings as gateway_settings

    work = tmp_path_factory.mktemp("proxy")
    (work / "atum_gateway").symlink_to(ROOT / "atum_gateway", target_is_directory=True)
    (work / "atum_test_rewriter.py").write_text(REWRITER)
    upstreams = {}
    for name, behaviour in {"stub": _answer, "hung": _hang, "slow": _slow_stream, "costed": _costed_stream,
                            PROTECTED: _protected, EFFORT: _answer, "platform": _answer,
                            "nguyet-thuc": _turn}.items():
        server = ThreadingHTTPServer(("127.0.0.1", 0), _counting(
            behaviour, _generation_record if name == PROTECTED else None))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        upstreams[name] = server
    price = "  input_usd_per_mtok: 1\n  output_usd_per_mtok: 1\n  max_output_tokens: 256\n"
    efforts = "  efforts: [low, medium, high]\n  effort_caps: {low: 64, medium: 128, high: 256}\n"
    (work / "models.yaml").write_text("".join(f"{name}:\n{price}{efforts if name == EFFORT else ''}"
                                              for name in upstreams if name != "platform"))
    base = {name: f"http://127.0.0.1:{server.server_address[1]}" for name, server in upstreams.items()}
    # The protected route exactly as production serves it: config.yaml's entry, byte for byte.
    # It names no endpoint, so LiteLLM's OpenRouter base URL comes from OPENROUTER_API_BASE
    # (here the stub; unset in production, where it is https://openrouter.ai/api/v1), and its
    # key from OPENROUTER_API_KEY (here a stub key), both set below.
    protected = next(model for model in yaml.safe_load((ROOT / "config.yaml").read_text())["model_list"]
                     if model["model_name"] == PROTECTED)
    protected_entry = textwrap.indent(yaml.safe_dump([protected], sort_keys=False), "  ")
    # An alias that takes a reasoning effort, as production serves it (config.yaml's entry,
    # its model and pinned routing), with only the endpoint pointed at a stub.
    effort = next(model for model in yaml.safe_load((ROOT / "config.yaml").read_text())["model_list"]
                  if model["model_name"] == EFFORT)
    effort["litellm_params"]["api_base"] = f"{base[EFFORT]}/api/v1"
    effort_entry = textwrap.indent(yaml.safe_dump([effort], sort_keys=False), "  ")
    turn = next(model for model in yaml.safe_load((ROOT / "config.yaml").read_text())["model_list"]
                if model["model_name"] == "nguyet-thuc")
    turn["litellm_params"]["api_base"] = f"{base['nguyet-thuc']}/api/v1"
    turn_entry = textwrap.indent(yaml.safe_dump([turn], sort_keys=False), "  ")
    # The production keys (config.yaml), scaled to 2 s: per-model timeout and stream_timeout,
    # request_timeout by default, and no LiteLLM retries.
    (work / "config.yaml").write_text(f"""
model_list:
  - model_name: stub
    litellm_params:
      model: openai/stub
      api_base: {base["stub"]}/v1
      api_key: sk-stub
      timeout: 20
  - model_name: hung
    litellm_params:
      model: openrouter/google/gemini-2.5-flash
      api_base: {base["hung"]}/api/v1
      api_key: sk-stub
      timeout: {TIMEOUT}
      stream_timeout: {TIMEOUT}
  - model_name: slow
    litellm_params:
      model: openrouter/google/gemini-2.5-flash
      api_base: {base["slow"]}/api/v1
      api_key: sk-stub
      timeout: {TIMEOUT}
      stream_timeout: {TIMEOUT}
  - model_name: costed
    litellm_params:
      model: openrouter/openai/gpt-6-luna
      api_base: {base["costed"]}/api/v1
      api_key: sk-stub
      timeout: {TIMEOUT}
      stream_timeout: {TIMEOUT}
{protected_entry}
{effort_entry}
{turn_entry}
litellm_settings:
  # The test rewriter runs first and does nothing unless a request asks it to (REWRITER).
  callbacks: [atum_test_rewriter.rewriter, atum_gateway.hooks.proton_meter]
  drop_params: true
  request_timeout: {TIMEOUT}
  num_retries: 0
# Not in production (test_google_route checks config.yaml has no fallback): here so tests
# can show that no kind of configured fallback ever answers a protected call. A short
# cooldown, so the cooldown test's cooled-down route is back for the tests after it.
router_settings:
  fallbacks: [{{"{PROTECTED}": ["stub"]}}]
  context_window_fallbacks: [{{"{PROTECTED}": ["stub"]}}]
  content_policy_fallbacks: [{{"{PROTECTED}": ["stub"]}}]
  cooldown_time: {COOLDOWN}
general_settings:
  custom_auth: atum_gateway.auth.user_api_key_auth
  master_key: sk-spike-master
""")
    fake = _Ledger()

    async def get_ledger():
        return fake

    env = {
        "CONFIG_FILE_PATH": str(work / "config.yaml"),
        "ATUM_MODELS_FILE": str(work / "models.yaml"),
        "ATUM_LEDGER_DSN": "unused",
        "ATUM_OPERATOR_TOKEN": OPERATOR,
        "ATUM_GATEWAY_ENVIRONMENT": "staging",
        "LITELLM_LOCAL_MODEL_COST_MAP": "True",
        # The default rates, whatever this machine's environment says (tests price with Rates()).
        "ATUM_USD_VND_RATE": "27000",
        "ATUM_AI_MARKUP_BPS": "15000",
        # The readiness route is public but its statement is HMAC-authenticated by Marketplace.
        # Keep Store delivery off by default for the normal proxy tests below.
        "ATUM_STORE_SERVICE_KEY": STORE_SERVICE_KEY,
        # Where LiteLLM sends an OpenRouter call that names no endpoint, and the managed key.
        "OPENROUTER_API_BASE": f"{base[PROTECTED]}/api/v1",
        "OPENROUTER_API_KEY": MANAGED_KEY,
        # A sign-in token that isn't the operator's is asked of the platform: this one knows none.
        "ATUM_PLATFORM_ME_URL": f"{base['platform']}/api/matrix/v1/me",
    }
    # Explicitly isolate the Store flag/origin too: this module flips them in the
    # live readiness test, and developer shells may have deployment values set.
    store_env = ("ATUM_STORE_MATRIX_ENABLED", "ATUM_STORE_API_ORIGIN")
    saved_env = {name: os.environ.get(name) for name in (*env, *store_env)}
    saved_ledger = gateway_settings.ledger
    os.environ.update(env)
    for name in store_env:
        os.environ.pop(name, None)
    gateway_settings.settings.cache_clear()
    # The hooks file is loaded by path during startup and binds `ledger` then.
    gateway_settings.ledger = get_ledger
    port = _free_port()
    server = uvicorn.Server(uvicorn.Config("litellm.proxy.proxy_server:app", host="127.0.0.1", port=port,
                                           log_level="warning", lifespan="on"))
    thread = threading.Thread(target=server.run, daemon=True)
    thread.start()

    def live():
        try:
            return httpx.get(f"http://127.0.0.1:{port}/health/liveliness", timeout=1).status_code == 200
        except httpx.HTTPError:
            return False

    assert _wait(live, 120), "the LiteLLM proxy did not start"
    # LiteLLM loads its completion path on the first call. On the ASUS, under a deploy's
    # own load, that first call took 30.2 s (2026-09-27), just past a test client's 30 s.
    # The fixture pays it once, with room to spare, so each test times a warm proxy.
    fake.gate.set()
    warm = httpx.post(f"http://127.0.0.1:{port}/v1/chat/completions", headers=AUTH, timeout=300,
                      json={"model": "stub", "messages": [{"role": "user", "content": "warm up"}]})
    assert warm.status_code == 200, (warm.status_code, warm.text[:200])
    assert _wait(lambda: any(call[0] == "settle" for call in fake.calls), 60), fake.calls
    fake.calls.clear()
    yield {"port": port, "ledger": fake, "upstreams": upstreams, "server": server}
    server.should_exit = True
    thread.join(timeout=15)
    for upstream in upstreams.values():
        upstream.shutdown()
    # Leave the process as the other test files expect it.
    gateway_settings.ledger = saved_ledger
    for name, value in saved_env.items():
        if value is None:
            os.environ.pop(name, None)
        else:
            os.environ[name] = value
    gateway_settings.settings.cache_clear()


def _raw_request(port):
    body = json.dumps({"model": "stub", "messages": [{"role": "user", "content": "hi"}]}).encode()
    sock = socket.create_connection(("127.0.0.1", port), timeout=30)
    sock.sendall(
        b"POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        + f"Authorization: Bearer {OPERATOR}\r\nx-atum-principal: {PRINCIPAL}\r\n".encode()
        + f"Content-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body)
    return sock


def _kinds(ledger):
    return [call[0] for call in ledger.calls]


def _assert_live_store_readiness(reply, mode):
    """Check the exact public wire contract, including its actual HMAC.

    This deliberately has no authorization header: importing the configured
    ``custom_auth`` must have registered the narrow readiness route before the
    globally authenticated LiteLLM routes begin serving.
    """
    assert reply.status_code == 200
    assert reply.headers["content-type"].startswith("application/json")
    statement = reply.json()
    assert list(statement) == ["body", "signature"]
    assert list(statement["body"]) == ["mode", "at"]
    assert statement["body"]["mode"] == mode
    assert isinstance(statement["body"]["at"], int)
    assert reply.content == json.dumps(statement, separators=(",", ":")).encode()
    signed = "atum.store-ready/1\0" + json.dumps(statement["body"], separators=(",", ":"))
    expected = hmac.new(STORE_SERVICE_KEY.encode(), signed.encode(), hashlib.sha256).hexdigest()
    assert hmac.compare_digest(statement["signature"], expected)


def test_live_proxy_registers_public_signed_store_readiness_and_fails_closed(proxy):
    """The real LiteLLM app receives the route through its configured auth loader."""
    url = f"http://127.0.0.1:{proxy['port']}/store/ready"
    import atum_gateway.settings as gateway_settings

    # No AUTH headers: every normal proxy route requires custom auth, but the signed
    # read-only delivery statement must be reachable by Marketplace before purchase.
    _assert_live_store_readiness(httpx.get(url, timeout=10), "off")

    try:
        os.environ.update({
            "ATUM_STORE_MATRIX_ENABLED": "true",
            "ATUM_STORE_API_ORIGIN": "https://store.test",
        })
        gateway_settings.settings.cache_clear()
        _assert_live_store_readiness(httpx.get(url, timeout=10), "on")

        # A keyless process cannot claim either mode. LiteLLM serves the route's
        # intentional 503 rather than treating it as an authenticated proxy call.
        os.environ.pop("ATUM_STORE_SERVICE_KEY")
        unavailable = httpx.get(url, timeout=10)
        assert unavailable.status_code == 503
        assert unavailable.json() == {"detail": "atum_store_readiness_unavailable"}
    finally:
        # The remaining proxy lifecycle cases exercise Store-off behavior. Restore the
        # fixture state even if an assertion above fails.
        os.environ["ATUM_STORE_SERVICE_KEY"] = STORE_SERVICE_KEY
        os.environ.pop("ATUM_STORE_MATRIX_ENABLED", None)
        os.environ.pop("ATUM_STORE_API_ORIGIN", None)
        gateway_settings.settings.cache_clear()


def test_a_client_that_left_during_its_hold_is_released_and_the_provider_never_asked(proxy):
    ledger, server, stub = proxy["ledger"], proxy["server"], proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.clear()
    before = stub.calls
    sock = _raw_request(proxy["port"])
    assert _wait(lambda: "hold" in _kinds(ledger), 30), ledger.calls
    sock.close()  # the client's own deadline passed while the gateway waited
    # Deterministic: uvicorn has seen the disconnect before the hold returns.
    assert _wait(lambda: len(server.server_state.connections) == 0, 10)
    ledger.gate.set()
    assert _wait(lambda: "release" in _kinds(ledger), 30), ledger.calls
    time.sleep(0.5)
    assert stub.calls == before
    assert _kinds(ledger) == ["hold", "release"]


def test_a_client_that_stays_gets_its_answer_and_is_settled(proxy):
    ledger, stub = proxy["ledger"], proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = stub.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=30,
                       json={"model": "stub", "messages": [{"role": "user", "content": "hi"}]})
    assert reply.status_code == 200 and reply.json()["choices"][0]["message"]["content"] == "hello"
    assert stub.calls == before + 1
    assert _wait(lambda: "settle" in _kinds(ledger), 30), ledger.calls


@pytest.mark.parametrize("stream", [False, True])
def test_a_hung_provider_fails_in_about_the_timeout_and_is_asked_once(proxy, stream):
    ledger, hung = proxy["ledger"], proxy["upstreams"]["hung"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = hung.calls
    started = time.monotonic()
    # LiteLLM's own override headers must change nothing (the hook drops them).
    headers = {**AUTH, "x-litellm-timeout": "30", "x-litellm-stream-timeout": "30", "x-litellm-num-retries": "5"}
    with httpx.stream("POST", f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=headers, timeout=60,
                      json={"model": "hung", "messages": [{"role": "user", "content": "hi"}], "stream": stream}) as reply:
        text = "".join(reply.iter_text())
    elapsed = time.monotonic() - started
    assert elapsed < TIMEOUT * 3 + 3, (elapsed, reply.status_code, text[:200])
    assert reply.status_code >= 400 or "error" in text.lower(), (reply.status_code, text[:200])
    assert hung.calls == before + 1
    assert _wait(lambda: "release" in _kinds(ledger) or "settle" in _kinds(ledger), 30), ledger.calls


def test_a_long_healthy_stream_is_not_cut(proxy):
    ledger, slow = proxy["ledger"], proxy["upstreams"]["slow"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = slow.calls
    started = time.monotonic()
    text = ""
    with httpx.stream("POST", f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                      json={"model": "slow", "messages": [{"role": "user", "content": "hi"}], "stream": True}) as reply:
        assert reply.status_code == 200
        for line in reply.iter_lines():
            if line.startswith("data: ") and line != "data: [DONE]":
                delta = json.loads(line[6:])["choices"][0].get("delta") or {}
                text += delta.get("content") or ""
    assert text.split() == [str(index) for index in range(6)]
    assert time.monotonic() - started > TIMEOUT * 2
    assert slow.calls == before + 1


def _fields(line):
    return dict(part.split("=", 1) for part in line.split() if "=" in part)


def test_each_settlement_logs_the_callers_wait_and_the_providers_share(proxy):
    """LiteLLM 1.102.1 hands the callback the time it asked the provider and the time the
    first chunk came, so the line that closes a call splits the caller's wait between the
    gateway and the provider, for a stream and for a plain answer (2026-09-27)."""
    ledger = proxy["ledger"]
    ledger.calls.clear()
    ledger.gate.set()
    lines = []
    capture = logging.Handler(logging.INFO)
    capture.emit = lambda record: lines.append(record.getMessage())
    gateway_log = logging.getLogger("atum.gateway")
    gateway_log.addHandler(capture)

    def settled():
        return [line for line in lines if line.startswith("settle ")]

    try:
        with httpx.stream("POST", f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                          json={"model": "costed", "messages": [{"role": "user", "content": "hi"}],
                                "stream": True}) as reply:
            assert reply.status_code == 200
            "".join(reply.iter_text())
        assert _wait(lambda: len(settled()) >= 1, 30), lines
        reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=30,
                           json={"model": "stub", "messages": [{"role": "user", "content": "hi"}]})
        assert reply.status_code == 200
        assert _wait(lambda: len(settled()) >= 2, 30), lines
    finally:
        gateway_log.removeHandler(capture)
    streamed, answered = (_fields(line) for line in settled()[:2])
    assert streamed["source"] == "provider_cost" and streamed["generation"] == "gen-costed", streamed
    # Two clocks (LiteLLM's datetimes, this layer's monotonic): a few milliseconds apart.
    assert int(streamed["provider_ms"]) >= FIRST_CHUNK_SECONDS * 1000 - 50, streamed
    assert int(streamed["wait_ms"]) >= int(streamed["provider_ms"]) - 50, streamed
    assert answered["generation"] == "chatcmpl-spike", answered
    assert min(int(answered[name]) for name in ("wait_ms", "hold_ms", "provider_ms")) >= 0, answered


# What a client could send to steer a protected call elsewhere, in its body: another
# provider, data collection, no ZDR, a model fallback chain, web search, a preset, LiteLLM's
# fallbacks and retries, a shorter wait, its own key, another provider type or API version,
# a mock answer, headers, LiteLLM params, a forged model group. The metering hook drops every
# one of them before the call is routed.
STEERING = {
    "extra_body": {"provider": {"order": ["google-ai-studio"], "allow_fallbacks": True,
                                "data_collection": "allow", "zdr": False}},
    "provider": {"only": ["google-ai-studio"], "zdr": False},
    "models": ["openai/gpt-6-luna"],
    "route": "fallback",
    "transforms": ["middle-out"],
    "plugins": [{"id": "web"}],
    "web_search_options": {"search_context_size": "high"},
    "preset": "@preset/anything",
    "fallbacks": ["stub"],
    "context_window_fallbacks": [{PROTECTED: ["stub"]}],
    "num_retries": 3,
    "max_retries": 5,
    "timeout": 1,
    "stream_timeout": 1,
    "api_key": "sk-or-the-clients-own",
    "api_version": "2099-01-01",
    "custom_llm_provider": "openai",
    "mock_response": "not the provider",
    "headers": {"x-leak": "1"},
    "extra_headers": {"x-leak": "1"},
    "litellm_params": {"metadata": {"atum_hold_key": "gw:someone-else"}},
    "metadata": {"model_group": "stub", "original_model_group": "stub", google_route.MARK: False},
}
# And in request headers LiteLLM reads: an endpoint (the `stub` upstream, set per test), a
# provider, retries, waits, tags, a session, a cache lifetime, Anthropic's provider headers,
# and x-litellm-api-key, which LiteLLM reads as the sign-in token ahead of Authorization
# (here the operator's own, so the call is signed in). An ?api-version= rides along too.
HEADER_STEERING = {
    "x-litellm-custom-provider": "openai",
    "x-litellm-max-retries": "5",
    "x-litellm-num-retries": "3",
    "x-litellm-timeout": "1",
    "x-litellm-stream-timeout": "1",
    "x-litellm-keepalive-seconds": "1",
    "x-litellm-tags": "steer",
    "x-litellm-session-id": "steer",
    "cache-control": "s-maxage=60",
    "anthropic-beta": "prompt-caching-2024-07-31",
    "x-litellm-api-key": f"Bearer {OPERATOR}",
}
# Never sent to OpenRouter on a protected call.
NEVER_SENT = {"models", "route", "transforms", "plugins", "preset", "web_search_options", "zdr", "data_collection",
              "fallbacks", "context_window_fallbacks", "num_retries", "max_retries", "timeout", "stream_timeout",
              "api_key", "api_base", "api_version", "custom_llm_provider", "mock_response", "headers",
              "extra_headers", "litellm_params"}


def _stub_base(proxy):
    return f"http://127.0.0.1:{proxy['upstreams']['stub'].server_address[1]}/v1"


@pytest.fixture
def gateway_lines():
    """The atum.gateway log lines written during one test."""
    lines = []
    capture = logging.Handler(logging.INFO)
    capture.emit = lambda record: lines.append(record.getMessage())
    gateway_log = logging.getLogger("atum.gateway")
    gateway_log.addHandler(capture)
    yield lines
    gateway_log.removeHandler(capture)


def _settled_once(ledger, kinds):
    """The ledger saw exactly `kinds` for the call, and nothing arrives late."""
    assert _wait(lambda: kinds[-1] in _kinds(ledger), 30), ledger.calls
    time.sleep(0.3)
    assert _kinds(ledger) == kinds, ledger.calls


@pytest.mark.parametrize("stream", [False, True])
def test_a_protected_call_reaches_one_vertex_endpoint_with_zero_retention(proxy, stream, gateway_lines):
    """Whatever the client sends, a protected call reaches the provider once, with
    config.yaml's model and routing and the managed key, and nothing of the client's. It
    settles at no more than its tokens at the pinned price."""
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before, before_other = upstream.calls, other.calls
    headers = {**AUTH, **HEADER_STEERING, "x-litellm-api-base": _stub_base(proxy)}
    with httpx.stream("POST", f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=headers, timeout=60,
                      params={"api-version": "2099-01-01"},
                      json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}], "stream": stream,
                            **STEERING}) as reply:
        text = "".join(reply.iter_text())
    assert reply.status_code == 200, (reply.status_code, text[:300])
    assert upstream.calls == before + 1 and other.calls == before_other
    sent, sent_headers = upstream.bodies[-1], upstream.headers_seen[-1]
    # The model and the routing are the second key's (google_route.py), byte for byte.
    assert sent["model"] == google_route.MODEL.removeprefix("openrouter/")
    provider = sent["provider"]
    assert provider == google_route.PROVIDER
    # And what they mean: exactly one Vertex endpoint, tried alone, ZDR, no training.
    assert len(provider["only"]) == 1 and provider["only"][0].startswith("google-vertex")
    assert provider["order"] == provider["only"] and provider["allow_fallbacks"] is False
    assert provider["zdr"] is True and provider["data_collection"] == "deny"
    assert provider["require_parameters"] is True
    assert sent["usage"] == {"include": True}
    assert not set(sent) & NEVER_SENT, set(sent) & NEVER_SENT
    # The managed key, never the client's; none of the client's or LiteLLM's headers.
    assert sent_headers["authorization"] == f"Bearer {MANAGED_KEY}"
    assert not [name for name in sent_headers if name.startswith(("x-litellm", "x-atum", "x-leak", "anthropic"))], (
        sent_headers)
    _settled_once(ledger, ["hold", "settle"])
    # Both stubs report 3 tokens in and 1 out, and this proxy prices every alias at 1 USD per
    # Mtok. The costed stream's bill is above that, so it is cut to the pinned price, and the
    # alert line is written; the plain answer's bill is not.
    pinned = usd_to_micro_protons(ModelPrice(Decimal(1), Decimal(1), 256).usd(3, 1), Rates())
    billed = usd_to_micro_protons(COSTED_USD if stream else PROTECTED_USD, Rates())
    assert ledger.calls[-1][2] == min(billed, pinned)
    alerted = any(line.startswith("atum_google_price_exceeded ") for line in gateway_lines)
    assert alerted == (billed > pinned), gateway_lines


TOOLS = [{"type": "function", "function": {"name": "add", "description": "Adds two numbers.",
                                           "parameters": {"type": "object", "properties": {"a": {"type": "number"}}}}}]


@pytest.mark.parametrize("choice", ["auto", "required", "none", {"type": "function", "function": {"name": "add"}}])
def test_a_protected_call_with_tools_reaches_the_provider_exactly_as_asked(proxy, choice):
    """Function tools the client runs itself, with a mode or one of them by name as the
    choice: the provider gets exactly the client's request and the pinned route, nothing more."""
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = upstream.calls
    messages = [{"role": "user", "content": "add 1 and 2"}]
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                       json={"model": PROTECTED, "messages": messages, "tools": TOOLS, "tool_choice": choice,
                             "parallel_tool_calls": False, "max_tokens": 32})
    assert reply.status_code == 200, (reply.status_code, reply.text[:300])
    assert upstream.calls == before + 1
    assert upstream.bodies[-1] == {
        "model": google_route.MODEL.removeprefix("openrouter/"), "messages": messages, "stream": False,
        "max_tokens": 32, "tools": TOOLS, "tool_choice": choice, "parallel_tool_calls": False,
        **google_route.EXTRA_BODY,
    }
    _settled_once(ledger, ["hold", "settle"])


@pytest.mark.parametrize("change", [
    {"tool_choice": {"type": "web_search"}},
    {"tool_choice": {"type": "function", "function": {"name": "web_search"}}},
    {"parallel_tool_calls": "yes"},
], ids=["provider-tool", "undeclared-function", "parallel-not-a-bool"])
def test_a_protected_tool_choice_naming_anything_else_is_refused_before_it_is_sent(proxy, change, gateway_lines):
    """A choice that names a provider-side tool (or a function the call doesn't declare) is
    refused before a byte leaves, and the hold released."""
    ledger = proxy["ledger"]
    protected = proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before_protected, before_other = protected.calls, other.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}], "tools": TOOLS,
                             "tool_choice": "auto", **change})
    assert reply.status_code == 503 and "atum_google_route_unavailable" in reply.text, (
        reply.status_code, reply.text[:300])
    assert protected.calls == before_protected and other.calls == before_other
    _settled_once(ledger, ["hold", "release"])
    refused = [line for line in gateway_lines if line.startswith("google_route_refused ")]
    assert refused and _fields(refused[0])["reason"] in {"tool_choice", "parallel_tool_calls"}, gateway_lines


# What a client could send to have LiteLLM cache a protected answer and serve it again:
# Cache-Control, LiteLLM's cache headers and its `cache` body controls.
CACHE_HEADERS = {"cache-control": "max-age=600, s-maxage=600", "x-litellm-cache-ttl": "600",
                 "x-litellm-cache-key": "same-answer", "x-litellm-cache-namespace": "steer"}
CACHE_BODY = {"cache": {"ttl": 600, "s-maxage": 600, "no-cache": False, "no-store": False}, "caching": True}


@pytest.mark.parametrize("stream", [False, True])
def test_two_identical_protected_calls_both_reach_the_provider(proxy, stream):
    """No cache: Google-derived answers are never kept, so never served again. Two identical
    protected calls that ask for caching are two provider calls, two LiteLLM calls (different
    call ids), and two separately metered holds."""
    import litellm

    assert litellm.cache is None  # the proxy, as configured, has no cache at all
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = upstream.calls
    request = {"model": PROTECTED, "messages": [{"role": "user", "content": "the same question"}], "stream": stream,
               "temperature": 0, "seed": 7, **CACHE_BODY}
    call_ids = []
    for _ in range(2):
        with httpx.stream("POST", f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", timeout=60,
                          headers={**AUTH, **CACHE_HEADERS}, json=request) as reply:
            text = "".join(reply.iter_text())
        assert reply.status_code == 200, (reply.status_code, text[:300])
        assert "x-litellm-cache-key" not in reply.headers  # LiteLLM's mark of an answer from its cache
        call_ids.append(reply.headers.get("x-litellm-call-id"))
        assert _wait(lambda: _kinds(ledger).count("settle") == len(call_ids), 30), ledger.calls
    assert upstream.calls == before + 2
    assert all(call_ids) and call_ids[0] != call_ids[1], call_ids
    assert upstream.bodies[-1] == upstream.bodies[-2] and "cache" not in upstream.bodies[-1]
    _settled_once(ledger, ["hold", "settle", "hold", "settle"])
    holds = [call[1] for call in ledger.calls if call[0] == "hold"]
    assert holds[0] != holds[1]


def test_a_foreign_litellm_api_key_header_is_a_sign_in_never_a_provider_key(proxy):
    """LiteLLM reads x-litellm-api-key as the caller's sign-in token, ahead of Authorization.
    One the platform doesn't know is refused before anything is held or asked."""
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    platform = proxy["upstreams"]["platform"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before, asked = upstream.calls, platform.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", timeout=30,
                       headers={**AUTH, "x-litellm-api-key": "sk-or-the-clients-own"},
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]})
    assert reply.status_code == 401, (reply.status_code, reply.text[:200])
    assert platform.calls == asked + 1 and upstream.calls == before and ledger.calls == []


def test_litellms_own_admin_session_token_and_master_key_are_refused(proxy):
    """GHSA-7hp6-4w63-5g45 (2026-10-05): LiteLLM decrypts a non-`sk-` bearer as a UI/CLI
    session token and trusts the role inside it. Our custom auth answers every route first,
    so even a genuine proxy-admin session token, minted by this proxy's own key, is just an
    unknown sign-in: refused on chat and on the admin routes, before anything is held. So is
    the master key, which no client ever uses."""
    from litellm.proxy._types import LiteLLM_UserTable
    from litellm.proxy.auth.auth_checks import ExperimentalUIJWTToken

    admin = ExperimentalUIJWTToken.get_cli_jwt_auth_token(
        user_info=LiteLLM_UserTable(user_id="spike-admin", user_role="proxy_admin"))
    # LiteLLM itself would take it as a proxy admin, were its own check ever reached.
    assert ExperimentalUIJWTToken.get_key_object_from_ui_hash_key(admin).user_role == "proxy_admin"
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    ledger.calls.clear()
    before = upstream.calls
    base = f"http://127.0.0.1:{proxy['port']}"
    for token in (admin, "sk-spike-master"):
        bearer = {"Authorization": f"Bearer {token}"}
        replies = [
            httpx.post(f"{base}/v1/chat/completions", headers=bearer, timeout=30,
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]}),
            httpx.post(f"{base}/key/generate", headers=bearer, timeout=30, json={}),
            httpx.get(f"{base}/user/info", headers=bearer, timeout=30),
        ]
        assert [reply.status_code for reply in replies] == [401, 401, 401], [r.text[:200] for r in replies]
    assert upstream.calls == before and ledger.calls == []


@pytest.mark.parametrize("field", ["api_base", "base_url"])
def test_a_client_endpoint_in_the_body_is_refused_before_anything_is_held(proxy, field):
    """LiteLLM itself refuses an endpoint in a request body, during sign-in."""
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before, before_other = upstream.calls, other.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=30,
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}],
                             field: _stub_base(proxy)})
    assert reply.status_code >= 400, (reply.status_code, reply.text[:200])
    assert upstream.calls == before and other.calls == before_other and ledger.calls == []


def test_an_ordinary_call_that_claims_the_protected_group_is_still_answered(proxy):
    """Nothing trusts a model-group name or a client's mark: an ordinary call that claims
    them gets its ordinary answer, not a refusal."""
    ledger, stub = proxy["ledger"], proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = stub.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=30,
                       json={"model": "stub", "messages": [{"role": "user", "content": "hi"}],
                             "metadata": {"model_group": PROTECTED, "original_model_group": PROTECTED,
                                          google_route.MARK: True}})
    assert reply.status_code == 200, (reply.status_code, reply.text[:200])
    assert stub.calls == before + 1
    _settled_once(ledger, ["hold", "settle"])


# Rewrites of the protected provider call that a LiteLLM upgrade, a config edit or another
# callback could make after the metering hook (REWRITER makes them): another endpoint (the
# `stub` upstream, which would count the call), another account's key, another provider, an
# answer that never asks the provider, extra headers, retries, a longer wait, LiteLLM's own
# fallbacks, the routing dropped.
REWRITES = [
    {"api_base": "STUB"},
    {"api_key": "sk-or-someone-else"},
    {"custom_llm_provider": "openai", "api_base": "STUB"},
    {"mock_response": "not the provider"},
    {"extra_headers": {"x-leak": "1"}},
    {"num_retries": 2},
    {"timeout": 601},
    {"fallbacks": ["stub"]},
    {"extra_body": {"usage": {"include": True}}},
]


@pytest.mark.parametrize("rewrite", REWRITES, ids=lambda rewrite: "+".join(rewrite))
def test_a_drifted_provider_call_is_refused_before_it_is_sent_and_its_hold_released(proxy, rewrite, gateway_lines):
    """The real refusal path. The check refuses the rewritten call before a byte leaves, the
    client gets 503 atum_google_route_unavailable, the configured fallback is refused too,
    and the hold is released once, by the check itself."""
    ledger = proxy["ledger"]
    protected = proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before_protected, before_other = protected.calls, other.calls
    headers = {**AUTH, "x-test-rewrite": json.dumps(rewrite).replace("STUB", _stub_base(proxy))}
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=headers, timeout=60,
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]})
    assert reply.status_code == 503 and "atum_google_route_unavailable" in reply.text, (
        reply.status_code, reply.text[:300])
    assert protected.calls == before_protected and other.calls == before_other
    _settled_once(ledger, ["hold", "release"])
    refused = [line for line in gateway_lines if line.startswith("google_route_refused ")]
    assert refused and "reason=retry" not in refused[0], gateway_lines  # the rewritten call itself
    # Then the configured fallback's call, refused as the request's second provider call: the
    # per-request state, not metadata, reached it through LiteLLM's fallback path.
    assert any("reason=retry" in line for line in refused[1:]), gateway_lines
    assert any(line.startswith("release ") and line.endswith("reason=google_route_refused")
               for line in gateway_lines), gateway_lines


@pytest.mark.parametrize("failure", ["context_window", "content_policy"])
def test_a_context_window_or_content_policy_fallback_never_answers_a_protected_call(proxy, failure, gateway_lines):
    """LiteLLM answers these errors from their own fallback lists. The fallback's provider
    call belongs to the protected request, so it is refused: the fallback model is never
    asked, nothing reached any provider, and the hold is released."""
    ledger = proxy["ledger"]
    protected = proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before_protected, before_other = protected.calls, other.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", timeout=60,
                       headers={**AUTH, "x-test-rewrite": failure},
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]})
    assert reply.status_code >= 400, (reply.status_code, reply.text[:300])
    assert protected.calls == before_protected and other.calls == before_other
    _settled_once(ledger, ["hold", "release"])
    # The fallback was tried, and refused: not merely never reached.
    assert any(line.startswith("google_route_refused ") for line in gateway_lines), gateway_lines


def test_a_protected_call_is_never_answered_by_another_model(proxy):
    """Production has no fallback; this proxy has one, from the protected route to `stub`.
    When the protected endpoint is down the call fails, the fallback model is never asked,
    and nothing streamed, so the hold is released."""
    ledger = proxy["ledger"]
    protected = proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before_protected, before_other = protected.calls, other.calls
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": ENDPOINT_DOWN}]})
    assert reply.status_code >= 400, (reply.status_code, reply.text[:300])
    assert protected.calls == before_protected + 1
    assert other.calls == before_other
    _settled_once(ledger, ["hold", "release"])


def test_a_cooled_down_protected_route_is_never_answered_by_its_fallback(proxy, gateway_lines):
    """OpenRouter's 404 (no endpoint matches the data policy) makes LiteLLM cool the only
    deployment down. The next protected request then goes straight to the fallback, so its
    very first provider call is the fallback's: refused all the same, before it is sent."""
    ledger = proxy["ledger"]
    protected = proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before_protected, before_other = protected.calls, other.calls
    try:
        reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                           json={"model": PROTECTED, "messages": [{"role": "user", "content": NO_ENDPOINT}]})
        assert reply.status_code >= 400, (reply.status_code, reply.text[:300])
        assert protected.calls == before_protected + 1 and other.calls == before_other
        _settled_once(ledger, ["hold", "release"])
        ledger.calls.clear()
        gateway_lines.clear()
        reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                           json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]})
        assert reply.status_code >= 400, (reply.status_code, reply.text[:300])
        # Cooled down: the protected endpoint wasn't asked again, and the fallback never was.
        assert protected.calls == before_protected + 1 and other.calls == before_other
        _settled_once(ledger, ["hold", "release"])
        # The request's first provider call was the fallback's, refused as another model.
        refused = [line for line in gateway_lines if line.startswith("google_route_refused ")]
        assert refused and "reason=model" in refused[0], gateway_lines
    finally:
        time.sleep(COOLDOWN + 0.5)  # the route is back for the tests after this one


def _loaded(kind):
    """The proxy's own instance of a callback config.yaml loaded by path."""
    import litellm

    return next(callback for callback in litellm.callbacks if type(callback).__name__ == kind)


@pytest.mark.parametrize("kind", ["rewriting", "idle", "instance-attribute"])
def test_a_rewriter_loaded_after_the_meter_stops_every_protected_call(proxy, kind, gateway_lines):
    """The check is final only if nothing after it can change the call: LiteLLM runs these
    hooks in callback order. With a rewriter loaded after the meter, a protected call is
    refused before it is sent (the rewriter would have sent it to `stub`), even when that
    rewriter would do nothing (the check can't know, so it fails closed), and even when the
    rewriting hook is set on a plain CustomLogger instance rather than its class."""
    import litellm
    from litellm.integrations.custom_logger import CustomLogger

    ledger = proxy["ledger"]
    protected = proxy["upstreams"][PROTECTED].RequestHandlerClass
    other = proxy["upstreams"]["stub"].RequestHandlerClass
    meter = _loaded("ProtonMeter")
    rewrite = {"api_base": _stub_base(proxy)} if kind != "idle" else None
    if kind == "instance-attribute":
        late = CustomLogger()

        async def to_stub(kwargs, call_type):  # LiteLLM calls the instance's attribute
            return {**kwargs, **rewrite} if kwargs.get("model") == google_route.MODEL else None

        late.async_pre_call_deployment_hook = to_stub
    else:
        late = type(_loaded("Rewriter"))()  # a second instance of the test rewriter, after the meter,
        late.header = "x-test-rewrite-late"  # acting on its own header (the first one stays idle)
    litellm.callbacks.append(late)
    try:
        assert litellm.callbacks.index(late) > litellm.callbacks.index(meter)
        ledger.calls.clear()
        ledger.gate.set()
        before_protected, before_other = protected.calls, other.calls
        headers = dict(AUTH)
        if kind == "rewriting":
            headers[late.header] = json.dumps(rewrite)
        reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=headers, timeout=60,
                           json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]})
        assert reply.status_code == 503 and "atum_google_route_unavailable" in reply.text, (
            reply.status_code, reply.text[:300])
        assert protected.calls == before_protected and other.calls == before_other
        _settled_once(ledger, ["hold", "release"])
        refused = [line for line in gateway_lines if line.startswith("google_route_refused ")]
        assert refused and _fields(refused[0])["reason"] == "rewritten", gateway_lines
        # An ordinary call is not the check's business: answered as usual.
        ledger.calls.clear()
        reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=30,
                           json={"model": "stub", "messages": [{"role": "user", "content": "hi"}]})
        assert reply.status_code == 200 and other.calls == before_other + 1
        _settled_once(ledger, ["hold", "settle"])
    finally:
        litellm.callbacks.remove(late)


@pytest.mark.parametrize("last", list(ABANDONED))
def test_an_abandoned_protected_stream_settles_at_no_more_than_the_pinned_price(proxy, last, gateway_lines,
                                                                                monkeypatch):
    """A client that leaves a protected stream after its first chunk: the call settles at
    OpenRouter's final bill, never above the pinned price: its final tokens at that price
    when the generation record has them, else the worst case its hold covered at that price
    (never the hold, which adds a margin). The cut writes the alert line."""
    # The proxy's own copy of the metering hook (loaded by path): reconcile after 0.2 s, not 15.
    reconcile = type(_loaded("ProtonMeter")).async_log_success_event.__globals__
    monkeypatch.setitem(reconcile, "RECONCILE_DELAYS", (0.2, 0.2))
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before, looked_up = upstream.calls, upstream.gets
    with httpx.stream("POST", f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                      json={"model": PROTECTED, "messages": [{"role": "user", "content": last}],
                            "stream": True}) as reply:
        assert reply.status_code == 200
        first = next(line for line in reply.iter_lines() if line.startswith("data: "))
    # Left after the first chunk (closing the stream closes the connection).
    assert json.loads(first[6:])["choices"][0]["delta"]["content"] == "0 "
    assert upstream.calls == before + 1
    _settled_once(ledger, ["hold", "settle"])
    held, charged = ledger.calls[0][2], ledger.calls[-1][2]
    alert = [_fields(line) for line in gateway_lines if line.startswith("atum_google_price_exceeded ")]
    settle = next(_fields(line) for line in gateway_lines if line.startswith("settle "))
    assert len(alert) == 1 and int(alert[0]["pinned"]) == charged and settle["source"] == "pinned_price", gateway_lines
    if last == "abandoned, record known":
        pinned = usd_to_micro_protons(ModelPrice(Decimal(1), Decimal(1), 256).usd(*ABANDONED_TOKENS), Rates())
        assert charged == pinned and alert[0]["basis"] == "tokens"
        assert int(alert[0]["cost"]) == min(usd_to_micro_protons(ABANDONED_USD, Rates()), held)
        assert upstream.gets == looked_up + 1
    else:
        # The hold is the worst case at the pinned price plus a 20% margin; the charge is
        # that worst case alone.
        assert alert[0]["basis"] == "worst_case" and int(alert[0]["cost"]) == held
        assert charged < held and abs(charged * 12_000 - held * 10_000) <= 12_000 * 40_500, (charged, held)
        assert upstream.gets == looked_up + 2  # asked after each delay, never answered


def test_the_models_list_names_the_protected_route_for_a_signed_in_person(proxy):
    """The desktop offers Google only while its person's own /v1/models lists the route."""
    reply = httpx.get(f"http://127.0.0.1:{proxy['port']}/v1/models", headers=AUTH, timeout=30)
    assert reply.status_code == 200, (reply.status_code, reply.text[:200])
    assert PROTECTED in {model["id"] for model in reply.json()["data"]}
    assert httpx.get(f"http://127.0.0.1:{proxy['port']}/v1/models", timeout=30).status_code == 401


@pytest.mark.parametrize("scenario", ["success", "lost", "429", "400 invalid_request", "403 permission_denied",
                                      "400", "403", "stream", "dispatch unavailable"])
def test_company_turn_provider_evidence_through_proxy(proxy, monkeypatch, scenario):
    ledger = proxy["ledger"]
    upstream = proxy["upstreams"]["nguyet-thuc"].RequestHandlerClass
    before = upstream.calls
    ledger.calls.clear()
    monkeypatch.setenv("ATUM_COMPANY_TURN_ENABLED", "true")
    token = "T" * 43
    marker = "x-atum-company-turn"
    headers = {"authorization": "Bearer atum-company-turn-unbillable", marker: token}
    meter = _loaded("ProtonMeter")
    state = meter.async_pre_call_hook.__globals__
    monkeypatch.setitem(state, "RECONCILE_DELAYS", (0,))
    generations = []

    async def lookup(generation):
        generations.append(generation)
        return None

    async def reserve(turn, alias, amount, key):
        assert turn.digest == hashlib.sha256(token.encode()).hexdigest() and alias == "nguyet-thuc"
        ledger.calls.append(("reserve", key, amount))
        return "turn"

    async def charge(turn, key, amount):
        assert turn == "turn"
        ledger.calls.append(("charge", key, amount))

    monkeypatch.setitem(state, "generation_bill", lookup)
    monkeypatch.setattr(ledger, "company_turn_reserve_model", reserve, raising=False)
    async def dispatch(turn, key):
        assert turn == "turn"
        ledger.calls.append(("dispatch", key))
        if scenario == "dispatch unavailable":
            raise ConnectionError("dispatch unavailable")

    monkeypatch.setattr(ledger, "company_turn_charge_model", charge, raising=False)
    monkeypatch.setattr(ledger, "company_turn_dispatch_model", dispatch, raising=False)
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=headers, timeout=30,
                       json={"model": "nguyet-thuc", "messages": [{"role": "user", "content": scenario}],
                             "stream": scenario == "stream"})
    if scenario == "dispatch unavailable":
        assert reply.status_code >= 400 and upstream.calls == before
        key = ledger.calls[0][1]
        assert ledger.calls[1:] == [("dispatch", key), ("charge", key, 0)]
        assert key not in state["_open"]
        return
    assert upstream.calls == before + 1, (reply.status_code, reply.text[:300], ledger.calls)
    assert marker not in upstream.headers_seen[-1] and token not in str(upstream.bodies[-1])
    assert upstream.headers_seen[-1]["authorization"] == f"Bearer {MANAGED_KEY}"
    assert ledger.calls[0][0] == "reserve"
    key = ledger.calls[0][1]
    # 0655's SQL dispatch mark precedes the one provider send.
    assert ledger.calls[1] == ("dispatch", key), ledger.calls
    assert _wait(lambda: key not in state["_open"], 5), ledger.calls
    if scenario == "success":
        assert reply.status_code == 200
        assert _wait(lambda: len(ledger.calls) == 3, 5)
        assert ledger.calls[2][:2] == ("charge", key) and 0 < ledger.calls[2][2] <= ledger.calls[0][2]
    elif scenario in ("429", "400 invalid_request", "403 permission_denied"):
        assert ledger.calls[2:] == [("charge", key, 0)]
    else:
        assert ledger.calls[2:] == []
        if scenario == "stream":
            assert _wait(lambda: generations == ["gen-stub12345"], 5)


def test_a_cloud_grant_is_refused_the_protected_route(proxy):
    """Cloud tasks never read Google: a controller grant (Default only) can't reach it."""
    ledger, upstream = proxy["ledger"], proxy["upstreams"][PROTECTED].RequestHandlerClass
    ledger.calls.clear()
    before = upstream.calls
    cloud = {"Authorization": "Bearer " + "c" * 43, "x-atum-controller": "15800000-0000-4000-8000-000000000001",
             "x-atum-model-grant": "g" * 43}
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=cloud, timeout=30,
                       json={"model": PROTECTED, "messages": [{"role": "user", "content": "hi"}]})
    assert reply.status_code == 403, (reply.status_code, reply.text[:200])
    assert upstream.calls == before and ledger.calls == []


@pytest.mark.parametrize("field", ["reasoning_effort", "reasoning"])
@pytest.mark.parametrize("effort, cap", [("low", 64), ("medium", 128), ("high", 256)])
def test_a_reasoning_effort_reaches_openrouter_in_its_own_field_beside_the_pinned_routing(proxy, field, effort, cap):
    """MP-1: the client's reasoning_effort is never forwarded as sent. An effort the alias
    lists reaches OpenRouter as `reasoning.effort`, written by the gateway, beside the
    alias's own routing (data collection denied, usage accounting). A client's raw `reasoning`
    (here asking for a token budget) never reaches the provider."""
    ledger, upstream = proxy["ledger"], proxy["upstreams"][EFFORT].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = upstream.calls
    choice = {"reasoning": {"effort": effort, "max_tokens": 100_000, "exclude": True}}
    if field == "reasoning_effort":
        choice["reasoning_effort"] = effort
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                       json={"model": EFFORT, "messages": [{"role": "user", "content": "think about it"}],
                             "extra_body": {"reasoning": {"effort": "max"}, "max_tokens": 100_000}, **choice})
    assert reply.status_code == 200, (reply.status_code, reply.text[:300])
    assert upstream.calls == before + 1
    sent_body = upstream.bodies[-1]
    assert sent_body.get("reasoning") == {"effort": effort}, sent_body
    assert "reasoning_effort" not in sent_body
    assert "extra_body" not in sent_body and sent_body["max_tokens"] == cap
    configured = next(model for model in yaml.safe_load((ROOT / "config.yaml").read_text())["model_list"]
                      if model["model_name"] == EFFORT)["litellm_params"]
    assert sent_body["model"] == configured["model"].removeprefix("openrouter/")
    assert sent_body["provider"] == configured["extra_body"]["provider"]
    assert sent_body["usage"] == {"include": True}
    _settled_once(ledger, ["hold", "settle"])
    from atum_gateway.hooks import input_tokens
    price = ModelPrice(Decimal("1"), Decimal("1"), 256)
    assert ledger.calls[0][2] == hold_micro_protons(price, input_tokens(sent_body), cap, Rates())


@pytest.mark.parametrize("alias", [EFFORT, "stub", PROTECTED])
@pytest.mark.parametrize("field", ["reasoning_effort", "reasoning"])
@pytest.mark.parametrize("effort", ["max", "xhigh", "unsupported", None, 7])
def test_unsupported_effort_is_400_without_a_hold_or_provider_call(proxy, alias, field, effort):
    ledger, upstream = proxy["ledger"], proxy["upstreams"][alias].RequestHandlerClass
    ledger.calls.clear()
    ledger.gate.set()
    before = upstream.calls
    choice = effort if field == "reasoning_effort" else {"effort": effort}
    reply = httpx.post(f"http://127.0.0.1:{proxy['port']}/v1/chat/completions", headers=AUTH, timeout=60,
                       json={"model": alias, "messages": [{"role": "user", "content": "hi"}], field: choice})
    assert reply.status_code == 400, (reply.status_code, reply.text[:300])
    assert "atum_invalid_effort" in reply.text
    assert upstream.calls == before and ledger.calls == []
