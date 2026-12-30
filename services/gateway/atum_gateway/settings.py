"""Gateway settings from the environment; loaded once per process."""

from __future__ import annotations

import asyncio
import logging
import os
from contextlib import asynccontextmanager
from dataclasses import dataclass
from decimal import Decimal
from functools import lru_cache
from pathlib import Path
from typing import Any
from weakref import WeakKeyDictionary

import yaml

from atum_gateway.http_client import close_async_client
from atum_gateway.ledger import Ledger
from atum_gateway.pricing import ModelPrice, Rates

log = logging.getLogger("atum_gateway.settings")

DEFAULT_ME_URL = "https://api.atumplatform.com/api/matrix/v1/me"
# The reasoning efforts an alias may list in atum-models.yaml. Higher levels ("xhigh",
# "max") are not offered until an alias has its own output cap and hold sized for them:
# reasoning tokens count against the output cap, so a Max turn on today's cap could come
# back cut off or empty.
REASONING_EFFORTS = ("low", "medium", "high")


@dataclass(frozen=True)
class Settings:
    ledger_dsn: str
    platform_me_url: str
    rates: Rates
    models: dict[str, ModelPrice]
    protected_instructions: str | None
    # Staging only: lets an operator act as a given principal for acceptance tests.
    operator_token: str | None
    store_origin: str | None = None
    store_key: str | None = None
    # Source ships dark. Parent activation requires native recipe proof and an
    # attributable OpenRouter embedding cost receipt, not merely a configured key.
    brain_embeddings_enabled: bool = False


def load_models(path: Path) -> dict[str, ModelPrice]:
    raw = yaml.safe_load(path.read_text()) or {}
    models = {}
    for alias, spec in raw.items():
        efforts = _efforts(alias, spec.get("efforts"))
        caps = spec.get("effort_caps")
        if caps is not None and (not isinstance(caps, dict) or set(caps) != set(efforts)):
            raise ValueError(f"{alias}: effort_caps must name every advertised effort exactly once")
        models[alias] = ModelPrice(
            input_usd_per_mtok=Decimal(str(spec["input_usd_per_mtok"])),
            output_usd_per_mtok=Decimal(str(spec["output_usd_per_mtok"])),
            max_output_tokens=int(spec["max_output_tokens"]),
            efforts=efforts,
            effort_caps=caps or {},
            context_tokens=int(spec.get("context_tokens", 2_000_000)),
            default_effort=spec.get("default_effort"),
            reservation_input_usd_per_mtok=(Decimal(str(spec["reservation_input_usd_per_mtok"]))
                if "reservation_input_usd_per_mtok" in spec else None),
        )
    return models


def _efforts(alias: str, listed: object) -> tuple[str, ...]:
    """An alias's `efforts:` list; a value outside REASONING_EFFORTS stops the gateway at
    startup rather than reach a provider."""
    if listed is None:
        return ()
    if not isinstance(listed, list) or not all(
            isinstance(effort, str) and effort in REASONING_EFFORTS for effort in listed) or len(set(listed)) != len(listed):
        raise ValueError(f"{alias}: efforts must be distinct values from {', '.join(REASONING_EFFORTS)}")
    return tuple(listed)


@lru_cache(maxsize=1)
def settings() -> Settings:
    env = os.environ
    operator = env.get("ATUM_OPERATOR_TOKEN") or None
    # The operator token can act as any principal: acceptance tests on staging only.
    if operator and env.get("ATUM_GATEWAY_ENVIRONMENT") != "staging":
        raise RuntimeError("ATUM_OPERATOR_TOKEN requires ATUM_GATEWAY_ENVIRONMENT=staging")
    instructions_file = env.get("ATUM_PROTECTED_INSTRUCTIONS_FILE")
    instructions = Path(instructions_file).read_text().strip() if instructions_file else None
    store_origin = env.get("ATUM_STORE_API_ORIGIN") if env.get("ATUM_STORE_MATRIX_ENABLED") == "true" else None
    store_key = env.get("ATUM_STORE_SERVICE_KEY") if store_origin else None
    if env.get("ATUM_STORE_MATRIX_ENABLED") == "true":
        from urllib.parse import urlsplit
        origin = urlsplit(store_origin or "")
        if (origin.scheme != "https" or not origin.netloc or origin.path not in ("","/") or origin.query or origin.fragment
            or origin.username or origin.password or not store_key or not 32 <= len(store_key.encode()) <= 256
            or store_key.strip() != store_key or any(c in store_key for c in "\r\n\0")):
            raise RuntimeError("invalid Store service configuration")
        store_origin = store_origin.rstrip("/")
    return Settings(
        ledger_dsn=env["ATUM_LEDGER_DSN"],
        platform_me_url=env.get("ATUM_PLATFORM_ME_URL", DEFAULT_ME_URL),
        rates=Rates(int(env.get("ATUM_USD_VND_RATE", "27000")), int(env.get("ATUM_AI_MARKUP_BPS", "15000"))),
        models=load_models(Path(env.get("ATUM_MODELS_FILE", "/app/atum/atum-models.yaml"))),
        protected_instructions=instructions or None,
        operator_token=operator,
        store_origin=store_origin,
        store_key=store_key,
        brain_embeddings_enabled=env.get("ATUM_BRAIN_EMBEDDINGS_ENABLED") == "true",
    )


_ledgers: WeakKeyDictionary[asyncio.AbstractEventLoop, Ledger] = WeakKeyDictionary()
_ledger_locks: WeakKeyDictionary[asyncio.AbstractEventLoop, asyncio.Lock] = WeakKeyDictionary()


async def ledger() -> Ledger:
    loop = asyncio.get_running_loop()
    if loop in _ledgers:
        return _ledgers[loop]
    async with _ledger_locks.setdefault(loop, asyncio.Lock()):
        if loop not in _ledgers:
            candidate = Ledger(settings().ledger_dsn)
            try:
                await candidate.open()
            except BaseException:
                try:
                    await candidate.close()
                except Exception:
                    pass
                raise
            _ledgers[loop] = candidate
        return _ledgers[loop]


async def close_ledger() -> None:
    """Only the owning event loop can close its pool."""
    loop = asyncio.get_running_loop()
    async with _ledger_locks.setdefault(loop, asyncio.Lock()):
        current = _ledgers.pop(loop, None)
        _ledger_locks.pop(loop, None)
    if current is not None:
        await current.close()


async def close_shared_resources() -> None:
    """Close shared gateway DB pool and pooled HTTP client on shutdown."""
    for closer in (close_ledger, close_async_client):
        try:
            await closer()
        except Exception:
            log.warning("shutdown cleanup failed for %s", closer.__name__)


def install_shutdown_handler(app: Any | None = None) -> None:
    """Wire clean resource teardown into the FastAPI/LiteLLM app lifespan once."""
    if app is None:
        try:
            from litellm.proxy.proxy_server import app
        except ImportError:
            return
    if getattr(app.state, "atum_shutdown_handler", False):
        return
    original_lifespan = app.router.lifespan_context

    @asynccontextmanager
    async def _lifespan(target_app: Any):
        async with original_lifespan(target_app) as state:
            try:
                yield state
            finally:
                await close_shared_resources()

    app.router.lifespan_context = _lifespan
    app.state.atum_shutdown_handler = True
