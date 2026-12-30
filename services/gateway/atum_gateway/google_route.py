"""The protected Google model route (launch items G2-08·CM and the Google fence, G2-19).

Atum Desktop sends every model call of an assistant that may hold Gmail, Calendar or Drive
data to the alias `google-protected`, whatever model the call named, and only while this
gateway lists it in /v1/models (atum-app docs/contracts/2026-10-04-google-protected-route.md).
Google's Limited Use policy lets that data reach only the model named in Google's review,
Gemini 2.5 Flash on Vertex AI, with zero data retention and never for training.

config.yaml serves the alias through one exact OpenRouter endpoint with that policy. This
module is the second key. Just before a provider call leaves, the metering hook asks
whether the call belongs to a protected request (server-side state only: never a string a
client or a fallback path could set) and, if so, whether the call is exactly the pinned
shape below: an allowlist of every key LiteLLM hands the provider call, each with its
pinned value. A router fallback, a retry, a config edit, a client override that slipped
through or a LiteLLM upgrade that forwards something new is refused before the provider
sees a byte. Changing the model or the endpoint means a new review, then both keys
together.
"""

from __future__ import annotations

import hmac
import os
import re
from typing import Any

ALIAS = "google-protected"
MODEL = "openrouter/google/gemini-2.5-flash"
# An exact endpoint, not the base `google-vertex` slug, which matches every Vertex region.
ENDPOINT = "google-vertex/global"
PROVIDER = {
    "order": [ENDPOINT],
    "only": [ENDPOINT],
    "allow_fallbacks": False,
    "require_parameters": True,
    "data_collection": "deny",
    "zdr": True,
    # USD per million tokens, the price pinned in atum-models.yaml.
    "max_price": {"prompt": 0.30, "completion": 2.50, "request": 0},
}
EXTRA_BODY = {"usage": {"include": True}, "provider": PROVIDER}
# The managed OpenRouter key: config.yaml's `api_key: os.environ/OPENROUTER_API_KEY`. The
# provider call must carry exactly this key, so it is billed to (and governed by the
# privacy settings of) the managed account.
CREDENTIAL = "OPENROUTER_API_KEY"
# Where LiteLLM sends an OpenRouter call that names no endpoint (config.yaml's entry names
# none, and the call may not): litellm.api_base, else OPENROUTER_API_BASE, else this. Only a
# staging gateway may point it elsewhere (the end-to-end tests point it at a stub), the way
# only staging may carry the operator token; anywhere else such a call is refused.
OPENROUTER = "https://openrouter.ai/api/v1"
# Seconds: the per-wait upstream bounds every model in config.yaml sets (F3; raised by the
# reliability plan §6.1 A to at least Hermes's own waits: 600 s non-streamed, 120 s
# between streamed chunks). LiteLLM resolves a streaming call's own `timeout` to the
# deployment's `stream_timeout`, so a streamed call arrives with both at STREAM_TIMEOUT.
REQUEST_TIMEOUT = 600
STREAM_TIMEOUT = 120
# The protected entry's litellm_params in config.yaml: these keys and nothing else.
DEPLOYMENT = frozenset({"model", "api_key", "timeout", "stream_timeout", "extra_body"})

# What else a provider call under the alias may carry. Everything outside these sets is
# refused, even an empty or None value: an allowlist, so a new LiteLLM parameter (a
# fallback list, an endpoint, a header, a retry count) is refused until reviewed.
#
# The request fields the metering hook accepts from a client (hooks.CLIENT_FIELDS, less
# `model` and `metadata`, which have their own rules, and `max_completion_tokens`, which
# the hook folds into `max_tokens`). Each is the client's own request, honoured or refused
# by OpenRouter under `require_parameters`; none of them picks a provider or an endpoint.
REQUEST = frozenset({
    "messages", "max_tokens", "temperature", "top_p", "stream", "stream_options", "stop",
    "presence_penalty", "frequency_penalty", "tools", "tool_choice", "parallel_tool_calls",
    "response_format", "seed", "user", "n", "best_of", "logit_bias",
})
# LiteLLM's own bookkeeping for the call (LiteLLM 1.102.1 and 1.102.2, the proxy's chat path):
# identifiers, logging, the router's record of the deployment, the shared transport, and
# the proxy's note to take back out of the client's stream the usage chunk it asked the
# provider for. None of them changes where the request goes or what it carries.
BOOKKEEPING = frozenset({
    "metadata", "model_info", "litellm_call_id", "litellm_trace_id", "litellm_logging_obj",
    "proxy_server_request", "secret_fields", "shared_session", "_litellm_strip_stream_usage",
})
# LiteLLM switches the router always passes, off. On, they would send the call through a
# client object or another proxy, cache Google-derived answers, retry, or relax limits.
OFF = frozenset({
    "client", "caching", "max_retries", "use_litellm_proxy", "use_in_pass_through", "use_xai_oauth",
    "allow_client_keepalive_override", "merge_reasoning_content_in_choices",
})
# Set by the metering hook on a protected call (and stripped from anything a client sends).
MARK = "atum_google_protected"
_NAME = re.compile(r"[A-Za-z0-9_.-]{1,64}")


class Call:
    """One protected request, held in a ContextVar (context.protected_call) by the metering
    hook: its hold key, and how many provider calls it has made. LiteLLM runs every retry
    and fallback of a request in that request's context, so they all see this object."""

    __slots__ = ("key", "attempts")

    def __init__(self) -> None:
        self.key: str | None = None
        self.attempts = 0


def marked(kwargs: dict) -> bool:
    """Whether a provider call carries the metering hook's mark in its metadata."""
    params = kwargs.get("litellm_params")
    for metadata in (kwargs.get("metadata"), kwargs.get("litellm_metadata"),
                     params.get("metadata") if isinstance(params, dict) else None):
        if isinstance(metadata, dict) and metadata.get(MARK) is True:
            return True
    return False


def unexpected(kwargs: dict) -> list[str]:
    """The keys of a provider call outside the pinned shape, as names safe to log."""
    allowed = DEPLOYMENT | REQUEST | BOOKKEEPING | OFF
    return sorted(name if isinstance(name, str) and _NAME.fullmatch(name) else "?"
                  for name in kwargs if name not in allowed)


def _bounded(value: Any, expected: int) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and value == expected


def _timeouts(kwargs: dict) -> bool:
    """The waits a protected call carries: `stream_timeout` is always the streamed bound,
    and `timeout` is LiteLLM's resolution of the call's own mode."""
    expected = STREAM_TIMEOUT if kwargs.get("stream") else REQUEST_TIMEOUT
    return (_bounded(kwargs.get("timeout"), expected)
            and _bounded(kwargs.get("stream_timeout"), STREAM_TIMEOUT))


def _credential(value: Any) -> bool:
    managed = os.environ.get(CREDENTIAL) or ""
    return bool(managed) and isinstance(value, str) and hmac.compare_digest(value.encode(), managed.encode())


def _openrouter_base() -> str:
    import litellm  # the process-wide base URL LiteLLM itself reads

    return (litellm.api_base or os.environ.get("OPENROUTER_API_BASE") or OPENROUTER).rstrip("/")


def _endpoint() -> bool:
    return _openrouter_base() == OPENROUTER or os.environ.get("ATUM_GATEWAY_ENVIRONMENT") == "staging"


def generation_url() -> str:
    """Where to read a generation's final bill: the OpenRouter the calls went to, under the
    same rule as the calls (only staging may point it elsewhere; anywhere else it is
    OpenRouter itself, and the managed key never goes to another host for it)."""
    return (_openrouter_base() if _endpoint() else OPENROUTER) + "/generation"


def _function_tools(kwargs: dict) -> bool:
    """Tools the client runs itself. Any other kind (a provider's web search, a grounding
    tool) would have the provider send the content to another service."""
    tools = kwargs.get("tools")
    if tools is None:
        return True
    return isinstance(tools, list) and all(isinstance(tool, dict) and tool.get("type") == "function" for tool in tools)


# The tool choices OpenAI's chat API defines, none of which names a tool.
TOOL_MODES = frozenset({"auto", "required", "none"})


def _declared(kwargs: dict) -> set[str]:
    """The names of the function tools the call declares."""
    names = set()
    for tool in kwargs.get("tools") or []:
        function = tool.get("function") if isinstance(tool, dict) else None
        if isinstance(function, dict) and isinstance(function.get("name"), str):
            names.add(function["name"])
    return names


def _tool_choice(kwargs: dict) -> bool:
    """No choice, a mode, or one of the call's own function tools by name, and nothing
    else: a choice that names a provider-side tool (web search, grounding) would have the
    provider send the content to another service, whatever `tools` says."""
    choice = kwargs.get("tool_choice")
    if choice is None or (isinstance(choice, str) and choice in TOOL_MODES):
        return True
    if not (isinstance(choice, dict) and set(choice) == {"type", "function"} and choice["type"] == "function"):
        return False
    function = choice["function"]
    return (isinstance(function, dict) and set(function) == {"name"} and isinstance(function["name"], str)
            and function["name"] in _declared(kwargs))


def drift(kwargs: dict[str, Any]) -> str | None:
    """None when a provider call is exactly the protected route; else what differs, as a
    word safe to log (never request content)."""
    if kwargs.get("model") != MODEL:
        return "model"
    if kwargs.get("extra_body") != EXTRA_BODY:
        return "routing"
    if not _credential(kwargs.get("api_key")):
        return "credential"
    if not _endpoint():
        return "endpoint"
    if not _timeouts(kwargs):
        return "timeout"
    if any(kwargs.get(name) for name in OFF):
        return "switches"
    if unexpected(kwargs):
        return "fields"
    if not _function_tools(kwargs):
        return "tools"
    if not _tool_choice(kwargs):
        return "tool_choice"
    if kwargs.get("parallel_tool_calls") is not None and not isinstance(kwargs["parallel_tool_calls"], bool):
        return "parallel_tool_calls"
    return None
