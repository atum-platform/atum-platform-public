"""Loop-local pooled httpx.AsyncClient shared by gateway HTTP hot paths.

All five gateway async HTTP sites (auth, store, hooks, systemone, embeddings)
use follow_redirects=False and standard TLS verification. Sharing one pooled
client eliminates repeat TCP+TLS handshakes per request while keeping each call
site's timeout intact and preserving compatibility with test monkeypatches.
"""

from __future__ import annotations

import asyncio
from contextlib import asynccontextmanager
from typing import Any, AsyncIterator
from http.cookiejar import CookieJar, DefaultCookiePolicy
from weakref import WeakKeyDictionary

import httpx

DEFAULT_TIMEOUT_SECONDS = 10.0
_REAL_ASYNC_CLIENT = httpx.AsyncClient
_clients: WeakKeyDictionary[asyncio.AbstractEventLoop, httpx.AsyncClient] = WeakKeyDictionary()


def _get_shared_client() -> httpx.AsyncClient:
    loop = asyncio.get_running_loop()
    client = _clients.get(loop)
    if client is None or client.is_closed:
        client = _REAL_ASYNC_CLIENT(
            # Share sockets only. Never forward one principal's cookies to another.
            cookies=CookieJar(policy=DefaultCookiePolicy(allowed_domains=())),
            timeout=DEFAULT_TIMEOUT_SECONDS,
            follow_redirects=False,
            limits=httpx.Limits(
                max_connections=100,
                max_keepalive_connections=20,
                keepalive_expiry=30.0,
            ),
        )
        _clients[loop] = client
    return client


@asynccontextmanager
async def borrowed_async_client(
    explicit: httpx.AsyncClient | None = None,
    *,
    timeout: float = DEFAULT_TIMEOUT_SECONDS,
    httpx_module: Any = httpx,
) -> AsyncIterator[httpx.AsyncClient]:
    """Yield an AsyncClient for one call, reusing the shared pool when possible.

    - If ``explicit`` is given (e.g. a unit test's MockTransport client), yield
      it directly without closing it.
    - If a test monkeypatched ``httpx.AsyncClient`` on ``httpx_module``, create
      and close an instance from that patched callable so test stubs keep working.
    - Otherwise yield the loop-local pooled client without closing it.
    """
    if explicit is not None:
        yield explicit
        return
    cls = getattr(httpx_module, "AsyncClient", _REAL_ASYNC_CLIENT)
    if cls is not _REAL_ASYNC_CLIENT:
        async with cls(timeout=timeout, follow_redirects=False) as temp_client:
            yield temp_client
        return
    yield _get_shared_client()


async def close_async_client() -> None:
    """Close and clear the shared AsyncClient (lifespan teardown & tests)."""
    client = _clients.pop(asyncio.get_running_loop(), None)
    if client is not None and not client.is_closed:
        await client.aclose()
