"""Per-request state shared by the auth dependency and the hooks: the HTTP request the
current task serves, and whether it is a protected Google call.

It lives in its own module, imported normally, because LiteLLM loads the callback file
(and may load the auth file) by path: a variable defined in either of those would not be
the same object on both sides. LiteLLM authenticates in a FastAPI dependency and runs the
pre-call hook later in the same request context, so the hook can ask whether the client
is still there before anything is spent (plan 2026-09-26 reliable local-first chat, F1).
"""

from __future__ import annotations

from contextvars import ContextVar
from typing import Any

current_request: ContextVar[Any] = ContextVar("atum_request", default=None)
# When authentication began (time.monotonic()), the first moment this layer sees a request,
# so a call's settlement can log how long the caller waited in total.
request_received: ContextVar[float | None] = ContextVar("atum_request_received", default=None)
# The protected Google route's state for this request (google_route.Call), or None: set by
# the metering hook for a call made under `google-protected`, read just before each provider
# call. LiteLLM runs the request's retries and fallbacks in tasks created after the hook, so
# they all inherit it; unlike request metadata, no LiteLLM path can drop it and no client
# can set it.
protected_call: ContextVar[Any] = ContextVar("atum_protected_call", default=None)
