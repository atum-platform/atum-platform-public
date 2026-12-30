"""Thin async client for the Proton ledger functions (spec/proton-ledger/v1).

Connects as ledger_service through the Supabase pooler. Every call is one
function; retries are safe because every write carries an idempotency key.
"""

from __future__ import annotations

import json
import time
from datetime import datetime, timezone
from typing import Any

from atum_gateway.admission import Admission, QueueRequired, retry_admission

from psycopg import OperationalError, errors
from psycopg_pool import AsyncConnectionPool

LEDGER_CODES = {
    "ledger_invalid_argument", "ledger_unknown_principal", "ledger_insufficient_protons",
    "ledger_idempotency_conflict", "ledger_hold_not_found", "ledger_hold_not_open",
    "ledger_self_purchase", "ledger_not_reversible", "ledger_duplicate_reference",
    "brain_embedding_invalid", "brain_embedding_invalid_evidence",
    "brain_embedding_capability_denied", "brain_embedding_privacy_denied",
    "brain_embedding_principal_denied", "brain_embedding_budget_denied",
    "brain_embedding_conflict", "brain_embedding_duplicate_item",
    "brain_embedding_receipt_conflict", "brain_embedding_state_conflict",
    "brain_embedding_hold_closed", "brain_embedding_not_found",
    "brain_embedding_reconcile_not_due", "brain_embedding_repair_unfunded",
    "daily_cap_exhausted", "matrix_invalid", "matrix_hold_conflict",
}


class LedgerError(Exception):
    def __init__(self, code: str, detail: str | None = None):
        super().__init__(code)
        self.code = code
        # PostgreSQL DETAIL, when the function publishes one (the daily-cap facts).
        self.detail = detail


class PetDraftError(Exception):
    """A deliberately small public classification of pet-subsidy SQL errors."""

    def __init__(self, code: str):
        super().__init__(code)
        self.code = code


# libpq settings for every pooled connection. A dead or unreachable database fails in
# seconds instead of holding a paying request open, and a half-open connection is noticed
# by keepalives rather than by a hung query (plan 2026-09-26 reliable local-first chat, F2).
# statement_timeout bounds hung queries below HOLD_TIMEOUT_SECONDS (10s).
POOL_TIMEOUT_SECONDS = 5.0
CONNECTION = {
    "autocommit": True,
    "prepare_threshold": None,
    "connect_timeout": 5,
    "keepalives": 1,
    "keepalives_idle": 30,
    "keepalives_interval": 10,
    "keepalives_count": 3,
    "options": "-c statement_timeout=8000",
}


class Ledger:
    def __init__(self, dsn: str, max_size: int = 16, min_size: int = 2):
        self._admission = Admission()
        self._pool = AsyncConnectionPool(
            dsn, min_size=min_size, max_size=max_size, open=False,
            timeout=POOL_TIMEOUT_SECONDS, kwargs=dict(CONNECTION),
        )

    async def open(self) -> None:
        await self._pool.open()

    async def close(self) -> None:
        await self._pool.close()

    async def _value(self, sql: str, *args: Any) -> Any:
        try:
            async with self._pool.connection() as conn:
                row = await (await conn.execute(sql, args)).fetchone()
        except errors.RaiseException as exc:  # SQLSTATE P0001
            message = (exc.diag.message_primary or "").strip()
            detail = (exc.diag.message_detail or "").strip() or None
            raise LedgerError(message if message in LEDGER_CODES else "ledger_error", detail) from None
        return row[0]

    async def _call(self, sql: str, *args: Any) -> dict:
        value = await self._value(sql, *args)
        return value if isinstance(value, dict) else json.loads(value)

    async def hold(self, principal: str, amount: int, purpose: str, key: str) -> dict:
        return await self._call("select ledger.hold(%s::uuid, %s, %s, %s)", principal, amount, purpose, key)

    async def mac_model_hold(self, principal: str, agent: str, amount: int, key: str) -> dict:
        """The atomic Matrix Mac hold: ownership, cap, ledger hold and attribution in one call."""
        try:
            return await self._call(
                "select atum.matrix_model_hold(%s::uuid, %s::uuid, %s, %s)",
                principal, agent, amount, key,
            )
        except errors.InsufficientPrivilege as exc:  # SQLSTATE 42501 from the SQL ownership refusal
            if (exc.diag.message_primary or "").strip() != "matrix_denied":
                raise
            raise LedgerError("matrix_denied") from None

    async def settle_usage(self, hold: str, amount: int, key: str) -> dict:
        return await self._call("select ledger.settle_usage(%s::uuid, %s, %s)", hold, amount, key)

    async def release(self, hold: str, key: str) -> dict:
        return await self._call("select ledger.release(%s::uuid, %s)", hold, key)

    async def settle_stale_usage_hold(self, older_than_minutes: int) -> str | None:
        """Charges one abandoned usage hold; one short transaction per call (no deadlock)."""
        value = await self._value("select ledger.settle_stale_usage_hold(make_interval(mins => %s))", older_than_minutes)
        return str(value) if value is not None else None

    async def balances(self, principal: str) -> dict:
        return await self._call("select ledger.balances(%s::uuid)", principal)

    async def embedding_admit(self, **values: Any) -> dict:
        """Atomically resolve a trusted capability, reserve Protons and claim items."""
        return await self._call(
            "select atum_private.brain_embedding_admit("
            "%s,%s,%s::text[],%s,%s,%s,%s,%s,%s,%s,%s,%s::numeric,%s,%s,%s)",
            values["capability_sha256"], values["payload_sha256"], values["item_sha256"],
            values["input_count"], values["token_bound"], values["hold_amount"],
            values["embedding_space"], values["model"], values["provider_route"],
            values["dimensions"], values["input_recipe"], values["rate_usd_per_million"],
            values["rate_version"], values["usd_vnd_rate"], values["markup_bps"],
        )

    async def embedding_mark_dispatched(self, operation: str, payload_sha256: str) -> dict:
        return await self._call(
            "select atum_private.brain_embedding_mark_dispatched(%s::uuid,%s)",
            operation, payload_sha256,
        )

    async def embedding_record_evidence(self, **values: Any) -> dict:
        return await self._call(
            "select atum_private.brain_embedding_record_evidence("
            "%s::uuid,%s,%s,%s,%s,%s,%s::numeric,%s,%s::jsonb)",
            values["operation"], values["payload_sha256"], values["response_sha256"],
            values["provider_request_id"], values["prompt_tokens"], values["total_tokens"],
            values["provider_cost_usd"], values["evidence_origin"],
            None if values["result"] is None else json.dumps(
                values["result"], ensure_ascii=False, separators=(",", ":"), allow_nan=False),
        )

    async def embedding_result_for_publish(self, operation: str, payload_sha256: str) -> dict:
        """Recheck durable privacy immediately before returning vector bytes."""
        return await self._call(
            "select atum_private.brain_embedding_result_for_publish(%s::uuid,%s)",
            operation, payload_sha256,
        )

    async def embedding_clean_rejection(
        self, operation: str, payload_sha256: str, status: int, reason: str,
    ) -> dict:
        return await self._call(
            "select atum_private.brain_embedding_clean_rejection(%s::uuid,%s,%s,%s)",
            operation, payload_sha256, status, reason,
        )

    async def embedding_mark_ambiguous(
        self, operation: str, payload_sha256: str, reason: str,
        provider_request_id: str | None = None, response_sha256: str | None = None,
    ) -> dict:
        return await self._call(
            "select atum_private.brain_embedding_mark_ambiguous(%s::uuid,%s,%s,%s,%s)",
            operation, payload_sha256, reason, provider_request_id, response_sha256,
        )

    async def embedding_reconcile_release(self, operation: str, reason: str) -> dict:
        """Explicitly release one due ambiguous hold; never called by generic sweeps."""
        return await self._call(
            "select atum_private.brain_embedding_reconcile_release(%s::uuid,%s)",
            operation, reason,
        )

    async def embedding_reconcile_candidates(self, limit: int = 50) -> list[dict]:
        """Body-free, bounded list of embedding operations whose release is due."""
        value = await self._value(
            "select atum_private.brain_embedding_reconcile_candidates(%s)", limit,
        )
        return value if isinstance(value, list) else json.loads(value)

    async def embedding_operation_status(self, owner: str, operation_key: str) -> dict:
        """Service-role-only owner-scoped status for the native index-retry lane."""
        return await self._call(
            "select atum_private.brain_embedding_operation_status(%s::uuid,%s)",
            owner, operation_key,
        )

    async def store_model_binding(self, principal: str, execution: Any) -> dict:
        from fastapi import HTTPException
        try:
            return await self._call("select atum.matrix_store_model_binding(%s::uuid,%s::uuid,%s::uuid,%s,%s::uuid,%s::uuid)",
                principal,execution.assistant,execution.executor,execution.conversation,execution.lease,execution.invocation)
        except errors.InsufficientPrivilege:
            raise HTTPException(403,"atum_store_execution_denied") from None
        except Exception:
            raise HTTPException(503,"atum_store_unavailable") from None

    async def store_cloud_binding(self, cloud: Any) -> dict:
        from fastapi import HTTPException
        import hashlib
        from atum_gateway.mac_jobs import MacHeaders, check_grant
        from atum_gateway.cloud import grant_result
        if isinstance(cloud, MacHeaders):
            try:
                async with self._pool.connection() as conn:
                    async with conn.transaction():
                        grant_result(await check_grant(conn, cloud))
                        row = await (await conn.execute("select atum.matrix_agent_job_store_binding(%s::uuid,%s)",
                            (cloud.owner, hashlib.sha256(cloud.grant.encode()).hexdigest()))).fetchone()
                        binding = row[0] if row else None
            except errors.InsufficientPrivilege:
                raise HTTPException(403, "atum_store_execution_denied") from None
            # Burn the nonce before Store task creation. This marker is private to
            # this request; reserve_model_call still rechecks signature/placement/grant.
            cloud.replay_admitted = True
            return binding
        try:
            return await self._call("select atum.matrix_store_cloud_model_binding(%s,%s::uuid,%s)",
                hashlib.sha256(cloud.grant.encode()).hexdigest(),cloud.controller,hashlib.sha256(cloud.credential.encode()).hexdigest())
        except errors.InsufficientPrivilege:
            raise HTTPException(403,"atum_store_execution_denied") from None
        except Exception:
            raise HTTPException(503,"atum_store_unavailable") from None

    async def cloud_reserve_model(self, headers: Any, alias: str, effort: str | None,
                                  input_tokens: int, output_tokens: int, ceiling: int,
                                  request_key: str, *, gone=None, deadline=None, recover=None) -> Any:
        from atum_gateway.cloud import check_model_call, reserve_model_call

        async def checked(function, **kwargs):
            async with self._pool.connection() as conn:
                async with conn.transaction():
                    return await function(conn, headers, alias, effort, input_tokens,
                                          output_tokens, ceiling, request_key, **kwargs)

        async def release(result):
            await self.cloud_charge_model(result.reservation, request_key, 0)

        async def connected():
            return False

        from fastapi import HTTPException
        attempt = lambda: checked(reserve_model_call)
        fast_attempt = lambda: checked(reserve_model_call, admission=self._admission.fast_path)
        # Live identity and FIFO gating share the original atomic transaction.
        try:
            return await self._admission.attempt(
                request_key, ceiling, fast_attempt, release, gone or connected, recover)
        except QueueRequired as queued:
            grant = queued.grant
        except HTTPException as exc:
            if not retry_admission(exc):
                raise
            # Only an eligible refusal pays for queue identity resolution.
            grant = await checked(check_model_call)
        return await self._admission.reserve(
            grant, request_key, ceiling, attempt, release,
            gone or connected, deadline if deadline is not None else time.monotonic() + 30, recover)

    async def cloud_charge_model(self, reservation: str, request_key: str, amount: int) -> None:
        from atum_gateway.cloud import charge_model_call
        async with self._pool.connection() as conn:
            async with conn.transaction():
                await charge_model_call(conn, reservation, request_key, amount)
        self._admission.settled(reservation, request_key, amount)

    async def company_work_reserve_model(self, headers: Any, alias: str, ceiling: int, request_key: str) -> Any:
        from atum_gateway.company_work import CompanyWorkReserveDenied, reserve_company_work_call
        async with self._pool.connection() as conn:
            async with conn.transaction():
                try:
                    return await reserve_company_work_call(conn, headers, alias, ceiling, request_key)
                except CompanyWorkReserveDenied as exc:
                    # 0646 can move the run to closing while refusing this call.
                    # Only a completed refusal commits. Invalid results still roll back.
                    denial = exc
        raise denial

    async def company_work_charge_model(self, reservation: str, request_key: str, amount: int) -> None:
        from atum_gateway.company_work import charge_company_work_call
        async with self._pool.connection() as conn:
            async with conn.transaction():
                await charge_company_work_call(conn, reservation, request_key, amount)

    async def company_turn_reserve_model(self, headers: Any, alias: str, ceiling: int, request_key: str) -> str:
        from atum_gateway.company_turn import CompanyTurnReserveDenied, reserve_company_turn_call

        async def reserve():
            async with self._pool.connection() as conn:
                async with conn.transaction():
                    try:
                        return await reserve_company_turn_call(conn, headers, alias, ceiling, request_key)
                    except CompanyTurnReserveDenied as exc:
                        # A refusal can close the turn. Malformed receipts still roll back.
                        denial = exc
            raise denial

        try:
            return await reserve()
        except (OperationalError, OSError):
            # Lost commit acknowledgement: replay only this allocation's key.
            return await reserve()

    async def company_turn_dispatch_model(self, reservation: str, request_key: str) -> None:
        from atum_gateway.company_turn import CompanyTurnDispatchDenied, mark_company_turn_dispatched
        async with self._pool.connection() as conn:
            async with conn.transaction():
                try:
                    await mark_company_turn_dispatched(conn, reservation, request_key)
                    return
                except CompanyTurnDispatchDenied as exc:
                    # Closing an expired turn on the way is a completed SQL decision.
                    denial = exc
        raise denial

    async def company_turn_charge_model(self, reservation: str, request_key: str, amount: int) -> None:
        from atum_gateway.company_turn import charge_company_turn_call
        async with self._pool.connection() as conn:
            async with conn.transaction():
                await charge_company_turn_call(conn, reservation, request_key, amount)

    async def group_route_claim(self, principal: str, room: str, event: str,
                                candidates: list[str], request_sha256: str) -> dict:
        """Claim one canonical Jev group-routing decision.

        The database owns the event-level fence, so two Macs never make separate
        routing calls for the same owner event.  It intentionally receives only
        candidate ids and a digest, never the room's private state or questions.
        """
        return await self._call(
            "select atum.matrix_group_route_claim(%s::uuid,%s,%s,%s::jsonb,%s)",
            principal, room, event, json.dumps(candidates, separators=(",", ":")), request_sha256,
        )

    async def group_route_resolve(self, principal: str, room: str, event: str,
                                  token: str, response: dict | None, hold: str | None,
                                  actual: int, charge: bool, key: str) -> dict:
        """Atomically close the usage hold and persist the canonical route outcome."""
        return await self._call(
            "select atum.matrix_group_route_resolve(%s::uuid,%s,%s,%s::uuid,%s::jsonb,%s::uuid,%s,%s,%s)",
            principal, room, event, token, json.dumps(response, separators=(",", ":")), hold,
            actual, charge, key,
        )

    async def pet_draft_reserve(self, principal: str, operation: str, ceiling: int) -> dict:
        result = await self._pet_call(
            "select atum.matrix_pet_draft_reserve(%s::uuid, %s::uuid, %s)",
            principal, operation, ceiling,
        )
        self._pet_reservation(result)
        return result

    async def pet_draft_settle(self, reservation: str, amount: int) -> dict:
        return await self._pet_call(
            "select atum.matrix_pet_draft_settle(%s::uuid, %s)", reservation, amount,
        )

    async def _pet_call(self, sql: str, *args: Any) -> dict:
        try:
            async with self._pool.connection() as conn:
                row = await (await conn.execute(sql, args)).fetchone()
        except errors.RaiseException as exc:  # SQLSTATE P0001
            code = (exc.diag.message_primary or "").strip()
            raise PetDraftError(code if code == "matrix_invalid" else "pet_temporary") from None
        except errors.InsufficientPrivilege:
            raise PetDraftError("pet_unavailable") from None
        except Exception as exc:
            state = getattr(exc, "sqlstate", None)
            if state == "PT429":
                raise PetDraftError("pet_daily_limit") from None
            if state == "PT409":
                raise PetDraftError("revision_conflict") from None
            # The SQL uses 42501 for both an inactive subsidy policy and a
            # third/foreign/expired draft.  Its detail is intentionally private.
            if state == "42501":
                raise PetDraftError("pet_draft_denied") from None
            raise PetDraftError("pet_temporary") from None
        value = row[0]
        try:
            return value if isinstance(value, dict) else json.loads(value)
        except (TypeError, json.JSONDecodeError):
            raise PetDraftError("pet_temporary") from None

    @staticmethod
    def _pet_reservation(value: dict) -> None:
        try:
            import uuid

            reservation = str(uuid.UUID(str(value["reservation"])))
            expires = datetime.fromisoformat(str(value["expiresAt"]).replace("Z", "+00:00"))
            if str(value["reservation"]) != reservation or expires.tzinfo is None or expires <= datetime.now(timezone.utc):
                raise ValueError
        except (KeyError, TypeError, ValueError):
            raise PetDraftError("pet_temporary") from None
