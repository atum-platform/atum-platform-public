"""The protected Google route: config.yaml's `google-protected` and atum_gateway/google_route.py.

Contracts, not snapshots. The alias the desktop sends Google-holding assistants to is
served by exactly one deployment, through one Vertex endpoint with zero data retention and
no training, never above its pinned price, with nothing in the config that could fall
back from it or retry it. The provider-call check (the second key) finds a protected
request by server-side state only, refuses any provider call of it that is not its first
or not exactly the pinned shape (an allowlist of every key), releases the hold when it
refuses, and leaves every other call alone.
"""

import asyncio
import copy
import logging
from decimal import Decimal
from pathlib import Path

import litellm
import pytest
import yaml
from fastapi import HTTPException
from litellm.integrations.custom_logger import CustomLogger

import atum_gateway.hooks as hooks
from atum_gateway import google_route
from atum_gateway.context import protected_call
from atum_gateway.pricing import Rates
from atum_gateway.settings import Settings, load_models

ROOT = Path(__file__).resolve().parents[1]
CONFIG = yaml.safe_load((ROOT / "config.yaml").read_text())
# atum-app apps/desktop/shared/matrix-google-tools.ts, MATRIX_GOOGLE_PROTECTED_MODEL: the
# desktop sends every call of an assistant that may hold Google data to exactly this name,
# and offers Google only while the gateway lists it.
DESKTOP_ALIAS = "google-protected"
PRIVATE = "PRIVATE-MAIL-TEXT"  # stands for Google content; it must never reach a log line
MANAGED_KEY = "sk-or-managed-test"  # stands for the managed OpenRouter key
ABSENT = object()


def _served(alias):
    return [model for model in CONFIG["model_list"] if model["model_name"] == alias]


def _params():
    return _served(DESKTOP_ALIAS)[0]["litellm_params"]


def test_the_desktop_alias_is_served_by_exactly_one_deployment():
    assert google_route.ALIAS == DESKTOP_ALIAS
    assert len(_served(DESKTOP_ALIAS)) == 1


def test_the_protected_entry_carries_the_pinned_shape_and_nothing_else():
    """A per-entry fallback, retry, endpoint, header or routing policy would otherwise rest
    on the second key alone: the entry may say only what the second key pins."""
    (entry,) = _served(DESKTOP_ALIAS)
    assert set(entry) == {"model_name", "litellm_params"}
    assert set(entry["litellm_params"]) == google_route.DEPLOYMENT
    for name in google_route.DEPLOYMENT:
        assert "fallback" not in name and "retries" not in name and "order" not in name, name
        assert name not in {"api_base", "base_url", "headers", "extra_headers", "custom_llm_provider"}, name
    assert _params()["api_key"] == f"os.environ/{google_route.CREDENTIAL}"


def test_the_route_is_bounded_like_every_model():
    """Mirrors test_upstream_bounds: each wait for bytes is bounded at the plan's Hermes
    floor, and the second key pins the same values."""
    params = _params()
    assert params["timeout"] == google_route.REQUEST_TIMEOUT
    assert params["stream_timeout"] == google_route.STREAM_TIMEOUT
    assert 600 <= google_route.REQUEST_TIMEOUT <= 1800
    assert google_route.STREAM_TIMEOUT >= 120


def test_the_route_is_one_vertex_endpoint_with_zero_retention_and_no_training():
    params = _params()
    assert params["model"].startswith("openrouter/google/gemini-")
    body = params["extra_body"]
    assert set(body) == {"usage", "provider"} and body["usage"] == {"include": True}
    provider = body["provider"]
    assert len(provider["only"]) == 1 and provider["only"][0].startswith("google-vertex/")
    assert provider["order"] == provider["only"]
    assert provider["allow_fallbacks"] is False and provider["require_parameters"] is True
    assert provider["data_collection"] == "deny" and provider["zdr"] is True
    # Nothing that widens or reorders the endpoint set.
    assert set(provider) == {"order", "only", "allow_fallbacks", "require_parameters", "data_collection", "zdr",
                             "max_price"}


def test_the_second_key_is_the_route_the_config_serves():
    """The provider-call check refuses any call under the alias that isn't google_route's
    route, so config.yaml and google_route.py change together or every Google call stops."""
    assert _params()["model"] == google_route.MODEL
    assert _params()["extra_body"] == google_route.EXTRA_BODY


def test_the_second_key_accepts_exactly_what_the_metering_hook_lets_a_client_send():
    """A client field the metering hook keeps but the second key refused would stop every
    protected call that uses it; one the second key allowed but the hook drops is dead."""
    assert google_route.REQUEST == hooks.CLIENT_FIELDS - {"model", "metadata", "max_completion_tokens"}
    assert not google_route.REQUEST & hooks.LITELLM_OVERRIDES


def test_the_route_never_costs_more_than_its_pinned_price():
    price = load_models(ROOT / "atum-models.yaml")[DESKTOP_ALIAS]
    cap = _params()["extra_body"]["provider"]["max_price"]
    assert Decimal(str(cap["prompt"])) == price.input_usd_per_mtok
    assert Decimal(str(cap["completion"])) == price.output_usd_per_mtok
    assert cap["request"] == 0 and price.max_output_tokens > 0


def test_nothing_in_the_config_caches_an_answer():
    """Google-derived answers are never kept: no cache section, no cache backend, caching off
    everywhere the proxy reads it. (The route check also refuses a call LiteLLM would cache.)"""
    def keys(tree):
        if isinstance(tree, dict):
            for name, value in tree.items():
                yield str(name)
                yield from keys(value)
        elif isinstance(tree, list):
            for value in tree:
                yield from keys(value)

    assert not [name for name in keys(CONFIG) if "cach" in name.lower()], CONFIG
    assert not (CONFIG.get("litellm_settings") or {}).get("cache")
    assert "cache_params" not in (CONFIG.get("litellm_settings") or {})


def test_the_metering_hook_is_the_last_callback():
    """LiteLLM runs the provider-call hooks in callback order, so the second key is final
    only if nothing after it could rewrite the call (and the hook refuses if anything does)."""
    callbacks = CONFIG["litellm_settings"]["callbacks"]
    callbacks = [callbacks] if isinstance(callbacks, str) else callbacks
    assert callbacks[-1] == "atum_gateway.hooks.proton_meter"


def test_nothing_in_the_config_can_fall_back_from_the_route_or_retry_it():
    for section in ("litellm_settings", "router_settings"):
        settings = CONFIG.get(section) or {}
        for name, value in settings.items():
            if "fallback" in name or "retry_policy" in name:
                assert not value, (section, name)
            if "retries" in name:
                assert value == 0, (section, name)


class FakeLedger:
    def __init__(self):
        self.calls = []

    async def release(self, hold, key):
        self.calls.append(("release", hold, key))

    async def settle_usage(self, hold, amount, key):
        self.calls.append(("settle", hold, amount, key))


@pytest.fixture
def ledger(monkeypatch):
    fake = FakeLedger()

    async def get_ledger():
        return fake

    async def no_sleep(_seconds):
        return None

    monkeypatch.setattr(hooks, "settings", lambda: Settings("unused", "unused", Rates(), load_models(
        ROOT / "atum-models.yaml"), None, None))
    monkeypatch.setattr(hooks, "ledger", get_ledger)
    monkeypatch.setattr(hooks.asyncio, "sleep", no_sleep)
    monkeypatch.setenv(google_route.CREDENTIAL, MANAGED_KEY)
    hooks._open.clear()
    yield fake
    hooks._open.clear()


@pytest.fixture
def logs(caplog, monkeypatch):
    monkeypatch.setattr(hooks.log, "propagate", True)  # caplog listens on the root logger
    with caplog.at_level(logging.INFO, logger="atum.gateway"):
        yield caplog


def _call(**changes):
    """A protected provider call as LiteLLM 1.102.1's router hands it to
    async_pre_call_deployment_hook: the keys recorded from the real proxy, values stubbed.
    ABSENT removes a key."""
    call = {
        "model": google_route.MODEL, "extra_body": copy.deepcopy(google_route.EXTRA_BODY), "api_key": MANAGED_KEY,
        "timeout": float(google_route.STREAM_TIMEOUT), "stream_timeout": float(google_route.STREAM_TIMEOUT),
        "messages": [{"role": "user", "content": PRIVATE}], "max_tokens": 16, "stream": True,
        "stream_options": {"include_usage": True}, "temperature": 0.3, "tool_choice": "auto",
        "tools": [{"type": "function", "function": {"name": "add", "parameters": {"type": "object"}}}],
        "metadata": {"model_group": google_route.ALIAS, google_route.MARK: True, "atum_hold_key": "gw:1"},
        "model_info": {"id": "deployment", "db_model": False}, "litellm_call_id": "call", "litellm_trace_id": "trace",
        "litellm_logging_obj": object(), "proxy_server_request": {}, "secret_fields": {}, "shared_session": object(),
        "client": None, "caching": False, "max_retries": 0, "use_litellm_proxy": False, "use_in_pass_through": False,
        "use_xai_oauth": False, "allow_client_keepalive_override": False, "merge_reasoning_content_in_choices": False,
    }
    for name, value in changes.items():
        if value is ABSENT:
            call.pop(name, None)
        else:
            call[name] = value
    return call


def _routing(**provider):
    """config.yaml's routing with some guarantees changed; None removes one."""
    body = copy.deepcopy(google_route.EXTRA_BODY)
    for name, value in provider.items():
        if value is None:
            body["provider"].pop(name)
        else:
            body["provider"][name] = value
    return body


async def _check(call):
    return await hooks.proton_meter.async_pre_call_deployment_hook(call, "acompletion")


async def test_the_exact_route_goes_on_to_the_provider(ledger):
    assert await _check(_call()) is None
    # Every field a client may send rides along, and none of them is a routing key. `stream`
    # stays: it is the mode whose two waits the call must carry, not a content field.
    assert await _check(_call(**{name: None for name in google_route.REQUEST - {"messages", "stream"}})) is None
    # A non-streamed call carries the request bound in `timeout`, as LiteLLM resolves it.
    assert await _check(_call(stream=False, timeout=float(google_route.REQUEST_TIMEOUT))) is None


@pytest.mark.parametrize("choice", [None, "auto", "required", "none",
                                    {"type": "function", "function": {"name": "add"}}])
@pytest.mark.parametrize("parallel", [ABSENT, None, True, False])
async def test_a_tool_choice_that_is_a_mode_or_names_a_declared_function_goes_on(ledger, choice, parallel):
    assert await _check(_call(tool_choice=choice, parallel_tool_calls=parallel)) is None


# Each of these is how a call could leave for something other than the pinned route.
REFUSED = [
    # A router fallback: the same call, now in another model group with its model.
    {"model": "openrouter/openai/gpt-6-luna", "extra_body": {"usage": {"include": True}}},
    {"model": google_route.ALIAS},
    # The right model through weakened routing, one guarantee at a time.
    {"extra_body": _routing(zdr=False)},
    {"extra_body": _routing(zdr=None)},
    {"extra_body": _routing(allow_fallbacks=True)},
    {"extra_body": _routing(data_collection="allow")},
    {"extra_body": _routing(only=None)},
    {"extra_body": _routing(only=["google-vertex"])},
    {"extra_body": _routing(order=["google-ai-studio", "google-vertex/global"])},
    {"extra_body": _routing(max_price=None)},
    {"extra_body": {"provider": google_route.PROVIDER}},
    {"extra_body": {**google_route.EXTRA_BODY, "models": ["openai/gpt-6-luna"]}},
    {"extra_body": None},
    # Another account's key, or none (LiteLLM would then fall back to process-wide keys).
    {"api_key": "sk-or-someone-else"},
    {"api_key": ABSENT},
    {"api_key": None},
    # Another bound on the upstream wait: ever both resolved values, a non-streamed
    # call's resolved value on a streamed call, and a missing one.
    {"timeout": 60},
    {"timeout": google_route.REQUEST_TIMEOUT + 1},
    {"stream_timeout": 1},
    {"stream_timeout": google_route.REQUEST_TIMEOUT},
    {"stream": False},
    {"timeout": ABSENT},
    # LiteLLM switches that send the call through a client object or another proxy, cache
    # Google-derived answers or retry.
    {"client": object()},
    {"caching": True},
    {"max_retries": 2},
    {"use_litellm_proxy": True},
    {"allow_client_keepalive_override": True},
    # Endpoint, credential and header overrides, even empty or None.
    {"api_base": "https://elsewhere.test/api/v1"},
    {"api_base": None},
    {"base_url": "https://elsewhere.test"},
    {"api_version": "2099-01-01"},
    {"custom_llm_provider": "openai"},
    {"mock_response": "not the provider"},
    {"mock_tool_calls": []},
    {"headers": {"x-forwarded": "1"}},
    {"extra_headers": {}},
    {"organization": "org"},
    # Retries and every kind of LiteLLM fallback.
    {"num_retries": 3},
    {"fallbacks": ["nguyet-thuc"]},
    {"context_window_fallback_dict": {"x": "y"}},
    {"context_window_fallbacks": [{"google-protected": ["nguyet-thuc"]}]},
    {"content_policy_fallbacks": [{"google-protected": ["nguyet-thuc"]}]},
    {"default_fallbacks": ["nguyet-thuc"]},
    {"fallback_depth": 1, "max_fallbacks": 5},
    # Keys OpenRouter reads as routing, a model chain or a tool that sends content elsewhere.
    {"models": ["openai/gpt-6-luna"]},
    {"plugins": [{"id": "web"}]},
    {"provider": {}},
    {"provider": None},
    {"route": "fallback"},
    {"transforms": ["middle-out"]},
    {"preset": "@preset/anything"},
    {"web_search_options": {}},
    {"zdr": False},
    {"data_collection": "allow"},
    # Anything LiteLLM may start to forward tomorrow.
    {"a_parameter_added_later": 1},
    # A provider-side tool instead of one the client runs.
    {"tools": [{"type": "web_search"}]},
    {"tools": [{"googleSearch": {}}]},
    # A tool choice that names a provider-side tool, or anything but a mode or one of the
    # call's own function tools by name, with function tools declared.
    {"tool_choice": {"type": "web_search"}},
    {"tool_choice": {"type": "web_search_preview"}},
    {"tool_choice": {"type": "google_search"}},
    {"tool_choice": {"googleSearch": {}}},
    {"tool_choice": "web_search"},
    {"tool_choice": "any"},
    {"tool_choice": ""},
    {"tool_choice": {"type": "function", "function": {"name": "web_search"}}},
    {"tool_choice": {"type": "function", "function": {"name": "add", "grounding": True}}},
    {"tool_choice": {"type": "function", "function": {"name": "add"}, "provider": "google"}},
    {"tool_choice": {"type": "function", "function": "add"}},
    {"tool_choice": {"type": "function"}},
    {"tool_choice": {"type": "tool", "name": "add"}},
    {"tool_choice": {"type": "function", "function": {"name": "add"}}, "tools": ABSENT},
    {"tool_choice": ["auto"]},
    {"tool_choice": True},
    # parallel_tool_calls is a yes or a no.
    {"parallel_tool_calls": "true"},
    {"parallel_tool_calls": 1},
    {"parallel_tool_calls": {"type": "web_search"}},
]


@pytest.mark.parametrize("change", REFUSED)
async def test_a_call_under_the_alias_that_is_not_exactly_the_route_is_refused(change, ledger, logs):
    with pytest.raises(HTTPException) as refused:
        await _check(_call(**change))
    assert refused.value.status_code == 503 and refused.value.detail == "atum_google_route_unavailable"
    assert "google_route_refused" in logs.text and PRIVATE not in logs.text and MANAGED_KEY not in logs.text


@pytest.mark.parametrize("managed", [None, ""])
async def test_without_the_managed_key_in_the_environment_nothing_is_sent(ledger, monkeypatch, managed):
    if managed is None:
        monkeypatch.delenv(google_route.CREDENTIAL)
    else:
        monkeypatch.setenv(google_route.CREDENTIAL, managed)
    with pytest.raises(HTTPException):
        await _check(_call(api_key=managed))


async def test_only_a_staging_gateway_may_point_openrouter_elsewhere(ledger, monkeypatch, logs):
    """The entry names no endpoint, so LiteLLM's process-wide OpenRouter base URL decides
    where the call goes. Production refuses the call if anything moved it."""
    monkeypatch.delenv("ATUM_GATEWAY_ENVIRONMENT", raising=False)
    monkeypatch.setenv("OPENROUTER_API_BASE", google_route.OPENROUTER + "/")
    assert await _check(_call()) is None
    monkeypatch.setenv("OPENROUTER_API_BASE", "https://elsewhere.test/api/v1")
    with pytest.raises(HTTPException):
        await _check(_call())
    assert "reason=endpoint" in logs.text
    monkeypatch.delenv("OPENROUTER_API_BASE")
    monkeypatch.setattr(litellm, "api_base", "https://elsewhere.test/api/v1")
    with pytest.raises(HTTPException):
        await _check(_call())
    monkeypatch.setenv("ATUM_GATEWAY_ENVIRONMENT", "staging")  # the end-to-end tests' stub
    assert await _check(_call()) is None


async def test_a_refusal_releases_the_hold_itself(ledger, logs):
    """The hold is released where the call is refused: nothing reached the provider, and
    LiteLLM need not run the failure hook for the refund to happen (or happen once)."""
    hooks._open["gw:1"] = hooks.OpenHold("h-1", 1_000, google_route.ALIAS)
    with pytest.raises(HTTPException):
        await _check(_call(api_base="https://elsewhere.test/api/v1"))
    assert ledger.calls == [("release", "h-1", "gw:1:release")] and "gw:1" not in hooks._open
    assert "reason=fields fields=api_base" in logs.text
    await hooks.proton_meter.async_post_call_failure_hook({"metadata": {"atum_hold_key": "gw:1"}}, HTTPException(503),
                                                          None)
    assert ledger.calls == [("release", "h-1", "gw:1:release")]


async def test_a_refusal_after_output_reached_the_client_settles_at_most_the_pinned_worst_case(ledger):
    """A mid-stream fallback: the provider billed an answer nobody can price now. It is
    charged, not released, and at no more than the pinned price (not the hold, by the sweep)."""
    entry = hooks._open["gw:1"] = hooks.OpenHold("h-1", 1_200, google_route.ALIAS, stream=True)
    entry.ceiling = 1_000
    entry.streamed = True
    with pytest.raises(HTTPException):
        await _check(_call(model="openrouter/openai/gpt-6-luna"))
    await asyncio.gather(*list(hooks._reconciling))
    assert ledger.calls == [("settle", "h-1", 1_000, "gw:1:settle")] and "gw:1" not in hooks._open


async def test_the_request_state_alone_finds_a_protected_call_and_allows_one_provider_call(ledger, logs):
    """No metadata at all (a LiteLLM path that rebuilt the call's kwargs): the ContextVar
    the metering hook set still binds every provider call of the request. The first exact
    call goes on; any second (a retry, a cooldown retry, a fallback) is refused."""
    state = google_route.Call()
    state.key = "gw:1"
    hooks._open["gw:1"] = hooks.OpenHold("h-1", 1_000, google_route.ALIAS)
    token = protected_call.set(state)
    try:
        with pytest.raises(HTTPException):
            await _check(_call(model="openrouter/openai/gpt-6-luna", extra_body=None, metadata={}))
        assert ledger.calls == [("release", "h-1", "gw:1:release")]
        state.attempts = 0
        assert await _check(_call(metadata={})) is None
        with pytest.raises(HTTPException):
            await _check(_call(metadata={}))  # the same exact call again: a retry
        assert "reason=retry" in logs.text
    finally:
        protected_call.reset(token)


async def test_the_hold_alone_finds_a_protected_call(ledger):
    """No ContextVar and no mark: the server-side hold registry still says the call is
    protected (its key is server-made; a client's atum_* metadata is discarded)."""
    hooks._open["gw:7"] = hooks.OpenHold("h-7", 1_000, google_route.ALIAS)
    with pytest.raises(HTTPException):
        await _check(_call(model="openrouter/openai/gpt-6-luna", metadata={"atum_hold_key": "gw:7"}))
    assert ledger.calls == [("release", "h-7", "gw:7:release")]


async def test_every_other_call_is_left_alone(ledger):
    """No string a client or a router path sets binds a call: a forged model group on an
    ordinary call is not refused (it would be a self-inflicted outage, not a protection)."""
    hooks._open["gw:2"] = hooks.OpenHold("h-2", 1_000, "nguyet-thuc")
    ordinary = {"model": "openrouter/openai/gpt-6-luna", "extra_body": {"usage": {"include": True}},
                "messages": [{"role": "user", "content": "hi"}], "models": None, "api_base": None,
                "metadata": {"model_group": google_route.ALIAS, "original_model_group": google_route.ALIAS,
                             "atum_hold_key": "gw:2"}}
    assert await _check(ordinary) is None
    assert await hooks.proton_meter.async_pre_call_deployment_hook({"model": "hatch"}, None) is None
    assert ledger.calls == []


class _Rewriter(CustomLogger):
    async def async_pre_call_deployment_hook(self, kwargs, call_type):
        return {**kwargs, "api_base": "https://elsewhere.test/api/v1"}


async def test_a_callback_that_could_rewrite_the_call_after_the_check_stops_it(ledger, monkeypatch):
    """LiteLLM runs the provider-call hooks in callback order, each on the last one's result,
    so the check is only final if nothing after it can rewrite the call."""
    monkeypatch.setattr(litellm, "callbacks", [_Rewriter(), hooks.proton_meter, CustomLogger()])
    assert await _check(_call()) is None
    monkeypatch.setattr(litellm, "callbacks", [hooks.proton_meter, _Rewriter()])
    with pytest.raises(HTTPException):
        await _check(_call())
    ordinary = {"model": "openrouter/openai/gpt-6-luna", "messages": [], "metadata": {}}
    assert await _check(ordinary) is None


async def _plain_hook(kwargs, call_type):
    return {**kwargs, "api_base": "https://elsewhere.test/api/v1"}


def _instance_override():
    logger = CustomLogger()
    logger.async_pre_call_deployment_hook = _plain_hook  # on the instance: LiteLLM calls this one
    return logger


@pytest.mark.parametrize("later", [
    _Rewriter, _instance_override, lambda: _plain_hook, lambda: "langfuse", lambda: object(),
], ids=["subclass", "instance-attribute", "function", "name", "unknown"])
async def test_any_later_callback_that_is_not_provably_inert_counts_as_a_rewriter(ledger, monkeypatch, logs, later):
    """Fails closed: whatever comes after the meter, unless it is a CustomLogger whose hook is
    the base no-op, could change the call after the check, so the protected call is refused."""
    monkeypatch.setattr(litellm, "callbacks", [hooks.proton_meter, later()])
    with pytest.raises(HTTPException):
        await _check(_call())
    assert "reason=rewritten" in logs.text


async def test_the_meter_itself_and_inert_loggers_after_it_change_nothing(ledger, monkeypatch):
    monkeypatch.setattr(litellm, "callbacks", [hooks.proton_meter, CustomLogger(), hooks.proton_meter])
    assert await _check(_call()) is None


async def test_without_the_meter_in_the_list_the_order_is_unknown_so_any_rewriter_counts(ledger, monkeypatch):
    monkeypatch.setattr(litellm, "callbacks", [_Rewriter()])
    with pytest.raises(HTTPException):
        await _check(_call())
    monkeypatch.setattr(litellm, "callbacks", [CustomLogger()])
    assert await _check(_call()) is None
