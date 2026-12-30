"""Cloud-controller grant authentication for the model gateway.

Cloud traffic never falls through to the human MAS cache or staging operator path.
The controller credential, controller id and model grant are all required together and
the database check is intentionally performed for every request.
"""

from __future__ import annotations

import hashlib
import json
import logging
import re
import uuid
from contextlib import nullcontext
from datetime import datetime
from dataclasses import dataclass
from typing import Any

from fastapi import HTTPException, Request
from atum_gateway.admission import ContextOverflow, ReserveRefused
from atum_gateway.company_turn import CompanyTurnHeaders, company_turn_headers
from atum_gateway.company_work import CompanyWorkHeaders, company_work_headers
from atum_gateway.mac_jobs import MacHeaders, mac_headers, check_grant

_TOKEN = re.compile(r"^[A-Za-z0-9_-]{43}$")
_POLICY_DIGEST = "53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03"
MANAGED_ALIASES = frozenset({'nguyet-thuc', 'deepseek', 'gemini', 'nhat-thuc', 'glm', 'default', 'glm-plus', 'kimi', 'opus', 'grok', 'gemini-pro', 'qwen', 'sonnet'})
_DEFAULT_CONTEXT = 1_000_000
_DEFAULT_OUTPUT = 16_384
_DEFAULT_MAX_TURN = 10_317_213_000
log = logging.getLogger("atum.gateway")


@dataclass(frozen=True)
class CloudHeaders:
    controller: str
    credential: str
    grant: str


@dataclass(frozen=True)
class CloudGrant:
    owner: str
    reservation: str
    aliases: frozenset[str]
    ceiling: int
    alias: str
    model: str
    effort: str | None
    policy_digest: str | None
    context_tokens: int
    max_output_tokens: int
    max_turn_micro_protons: int
    expires_at: float | None = None
    kind: str | None = None
    google_policy: str | None = None
    latch_state: str | None = None


def cloud_headers(request: Request, api_key: str | None = None) -> (
    CloudHeaders | MacHeaders | CompanyWorkHeaders | CompanyTurnHeaders | None
):
    """Return a complete managed credential tuple, or reject partial/mixed auth.

    ``api_key`` is LiteLLM's parsed Authorization value; reading the raw header here
    keeps tests and non-LiteLLM callers on the same boundary.
    """
    turn = company_turn_headers(request, api_key)
    if turn is not None:
        return turn
    cw = company_work_headers(request, api_key)
    if cw is not None:
        return cw
    mac = mac_headers(request, api_key)
    if mac is not None:
        return mac
    headers = request.headers
    controller = headers.get("x-atum-controller")
    grant = headers.get("x-atum-model-grant")
    authorization = headers.get("authorization")
    cloud_present = controller is not None or grant is not None
    if not cloud_present:
        return None
    if headers.get("x-atum-principal") is not None or headers.get("cookie") is not None or headers.get("origin") is not None:
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized")
    if not controller or not grant or not authorization:
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized")
    matched = re.fullmatch(r"Bearer ([A-Za-z0-9_-]{43})", authorization)
    if matched is None:
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized")
    credential = matched.group(1)
    if api_key is not None and api_key not in (credential, authorization):
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized")
    try:
        canonical = str(uuid.UUID(controller))
        if controller != canonical:
            raise ValueError
    except ValueError:
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized") from None
    if not _TOKEN.fullmatch(credential) or not _TOKEN.fullmatch(grant):
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized")
    return CloudHeaders(controller=controller, credential=credential, grant=grant)


def _digest(value: str) -> str:
    return hashlib.sha256(value.encode("ascii")).hexdigest()


def _json(value: Any) -> Any:
    return value if isinstance(value, dict) else json.loads(value)


def grant_result(value: Any) -> CloudGrant:
    """Validate the fixed projections the gateway receives from DA's live check."""
    try:
        data = _json(value)
        if not isinstance(data, dict):
            raise ValueError
        base_keys = {"state", "owner", "agentPrincipal", "reservationId", "funding", "aliases",
                     "ceilingMicroProtons", "expiresAt"}
        managed_keys = {"alias", "model", "effort", "policyDigest", "contextBudget",
                        "outputBudget", "maxTurnMicroProtons"}
        google_keys = {"alias", "model", "googlePolicy", "latchState", "contextBudget",
                       "outputBudget", "maxTurnMicroProtons"}
        projection_keys = {"kind"}
        company = data.get("funding") == "company_wallet"
        if data.get("schemaVersion") != 2 and not {
                "state", "owner", "reservationId", "aliases", "ceilingMicroProtons"} <= set(data):
            raise ValueError
        if company:
            if data.get("schemaVersion") == 2:
                native_keys = {
                    "schemaVersion", "state", "grantProfile", "owner", "payer", "agentPrincipal",
                    "executorId", "taskId", "invocationId", "audience", "lease", "reservationId",
                    "funding", "slice", "alias", "model", "effort", "policyDigest", "contextBudget",
                    "outputBudget", "maxTurnMicroProtons", "toolProfile",
                }
                if set(data) != native_keys or data["grantProfile"] not in (
                        "atum.company-ai/2", "atum.company-private-cos/2") or data["toolProfile"] != "peer":
                    raise ValueError
                owner_doc, payer, audience, lease, funded = (
                    data["owner"], data["payer"], data["audience"], data["lease"], data["slice"])
                if not all(isinstance(value, dict) for value in (owner_doc, payer, audience, lease, funded)):
                    raise ValueError
                if set(owner_doc) != {"kind", "companyId"} or owner_doc["kind"] != "company":
                    raise ValueError
                owner = str(uuid.UUID(str(owner_doc["companyId"])))
                private = data["grantProfile"] == "atum.company-private-cos/2"
                if payer != {"kind": "company_wallet", "companyId": owner} or audience.get("companyId") != owner \
                        or (audience.get("kind") == "private_pair") != private:
                    raise ValueError
                expected_audience = ({"kind", "companyId", "memberPrincipal", "membershipIncarnation", "roomId",
                                      "audiencePartitionId", "disclosureEpoch"} if private else
                                     {"kind", "companyId", "channelId", "roomId", "audiencePartitionId",
                                      "disclosureEpoch"})
                if set(audience) != expected_audience or set(lease) != {
                        "homeId", "holderId", "leaseToken", "leaseGeneration", "expiresAtMs"} or set(funded) != {
                        "fundingReservationId", "cloudAdmissionReservationId", "payer", "ceilingMicroProtons",
                        "computeSeconds", "startedAtMs", "hardDeadlineMs", "expiresAtMs", "settlementMarginMs",
                        "maxRequests", "maxConcurrent"}:
                    raise ValueError
                for field in ("agentPrincipal", "executorId", "taskId", "invocationId"):
                    uuid.UUID(str(data[field]))
                for field in ("homeId", "holderId"):
                    uuid.UUID(str(lease[field]))
                uuid.UUID(str(audience["audiencePartitionId"]))
                if private:
                    uuid.UUID(str(audience["memberPrincipal"]))
                    uuid.UUID(str(audience["membershipIncarnation"]))
                else:
                    uuid.UUID(str(audience["channelId"]))
                if audience["kind"] != ("private_pair" if private else "channel") \
                        or not isinstance(audience["roomId"], str) \
                        or not re.fullmatch(r"![!-9;-~]{1,255}:[!-~]{1,255}", audience["roomId"]) \
                        or not isinstance(lease["leaseToken"], str) or not _TOKEN.fullmatch(lease["leaseToken"]):
                    raise ValueError
                for number in (audience["disclosureEpoch"], lease["leaseGeneration"], lease["expiresAtMs"]):
                    if isinstance(number, bool) or not isinstance(number, int) or not 1 <= number <= 9_007_199_254_740_991:
                        raise ValueError
                reservation = str(uuid.UUID(str(data["reservationId"])))
                funding_reservation = str(uuid.UUID(str(funded["fundingReservationId"])))
                admission_reservation = str(uuid.UUID(str(funded["cloudAdmissionReservationId"])))
                if reservation != admission_reservation or funding_reservation == admission_reservation \
                        or funded["payer"] != payer or funded["maxRequests"] != 1000 \
                        or funded["maxConcurrent"] != 8:
                    raise ValueError
                times = [funded.get(name) for name in ("computeSeconds", "startedAtMs", "hardDeadlineMs",
                                                        "expiresAtMs", "settlementMarginMs")]
                if any(not isinstance(value, int) or isinstance(value, bool) or value <= 0 for value in times) \
                        or funded["hardDeadlineMs"] > funded["startedAtMs"] + 7_200_000 \
                        or funded["computeSeconds"] > 86400 \
                        or funded["expiresAtMs"] > funded["startedAtMs"] + funded["computeSeconds"] * 1000 \
                        or funded["hardDeadlineMs"] != min(funded["expiresAtMs"], funded["startedAtMs"] + 7_200_000) - funded["settlementMarginMs"] \
                        or funded["hardDeadlineMs"] <= funded["startedAtMs"] \
                        or funded["hardDeadlineMs"] >= funded["expiresAtMs"] \
                        or lease["expiresAtMs"] < funded["hardDeadlineMs"]:
                    raise ValueError
                # Reduce only after validating every native authority field. The shared
                # budget parser below remains the one source of model limits.
                data = {
                    "state": data["state"], "owner": owner, "agentPrincipal": data["agentPrincipal"],
                    "reservationId": reservation, "funding": "company_wallet", "aliases": [data["alias"]],
                    "ceilingMicroProtons": funded["ceilingMicroProtons"], "expiresAt": funded["hardDeadlineMs"],
                    "alias": data["alias"], "model": data["model"], "effort": data["effort"],
                    "policyDigest": data["policyDigest"], "contextBudget": data["contextBudget"],
                    "outputBudget": data["outputBudget"], "maxTurnMicroProtons": data["maxTurnMicroProtons"],
                }
            else:
                company_keys = {"grantProfile", "payer", "requesterPrincipal", "taskId", "scope", "lease", "tools"}
                if set(data) != base_keys | managed_keys | company_keys:
                    raise ValueError
                owner_doc, payer, scope = data["owner"], data["payer"], data["scope"]
                if not all(isinstance(value, dict) for value in (owner_doc, payer, scope)):
                    raise ValueError
                if set(owner_doc) != {"kind", "companyId"} or owner_doc["kind"] != "company":
                    raise ValueError
                owner = str(uuid.UUID(str(owner_doc["companyId"])))
                if payer != {"kind": "company_wallet", "companyId": owner} or scope.get("companyId") != owner:
                    raise ValueError
                private = data["grantProfile"] == "atum.company-private-cos/1"
                if (data["grantProfile"] not in ("atum.company-ai/1", "atum.company-private-cos/1")
                        or (scope.get("scopeKind") == "company_private_cos") != private
                        or (not private and scope.get("historyScope") != "channel_shared_history")
                        or data["alias"] != "default" or data["tools"] != []):
                    raise ValueError
                for field in ("requesterPrincipal", "taskId", "agentPrincipal"):
                    uuid.UUID(str(data[field]))
                # Only the already-validated company envelope may enter the shared bounds parser.
                data = {key: value for key, value in data.items() if key not in company_keys}
                data["owner"] = owner
        else:
            owner = str(uuid.UUID(str(data["owner"])))
        expiry = data.get("expiresAt")
        expires_at = (expiry / 1000 if isinstance(expiry, (int, float)) else
                      datetime.fromisoformat(expiry.replace("Z", "+00:00")).timestamp() if expiry else None)
        reservation = str(uuid.UUID(str(data["reservationId"])))
        aliases = data["aliases"]
        ceiling = data["ceilingMicroProtons"]
        # Gateway deploy precedes 0226. The old DA response can authorize only
        # Default, so synthesize its already-pinned Luna bounds during that one
        # compatibility interval; no non-default alias can pass this branch.
        if (data.get("state") == "active" and aliases == ["default"]
                and "alias" not in data and set(data) <= base_keys and isinstance(ceiling, int)
                and not isinstance(ceiling, bool) and ceiling > 0):
            return CloudGrant(owner=owner, reservation=reservation, aliases=frozenset(aliases), ceiling=ceiling,
                              alias="default", model="nguyet-thuc", effort="medium",
                              policy_digest=_POLICY_DIGEST, context_tokens=_DEFAULT_CONTEXT,
                              max_output_tokens=_DEFAULT_OUTPUT,
                              max_turn_micro_protons=min(ceiling, _DEFAULT_MAX_TURN), expires_at=expires_at)
        alias = data["alias"]
        model = data["model"]
        context_tokens = data["contextBudget"]
        max_output_tokens = data["outputBudget"]
        max_turn = data["maxTurnMicroProtons"]
        kind = data.get("kind")
        integers = (ceiling, context_tokens, max_output_tokens, max_turn)
        if (data.get("state") != "active" or not isinstance(alias, str)
                or re.fullmatch(r"[a-z0-9][a-z0-9-]{0,39}", alias) is None
                or not isinstance(model, str) or re.fullmatch(r"[a-z0-9][a-z0-9-]{0,39}", model) is None
                or aliases != [alias]
                or any(not isinstance(value, int) or isinstance(value, bool) or value <= 0 for value in integers)
                or max_turn > ceiling):
            raise ValueError
        if alias == "google-protected":
            if (not set(data) <= base_keys | google_keys | projection_keys
                    or model != "google-protected" or kind not in (None, "google_protected")
                    or data["googlePolicy"] != "limited_use_v1"
                    or data["latchState"] not in ("eligible", "latched")):
                raise ValueError
            effort = None
            policy_digest = None
            google_policy = data["googlePolicy"]
            latch_state = data["latchState"]
        else:
            effort = data["effort"]
            policy_digest = data["policyDigest"]
            if (not set(data) <= base_keys | managed_keys | projection_keys
                    or alias not in MANAGED_ALIASES or model not in MANAGED_ALIASES
                    or (alias != model and not (alias == "default" and model == "nguyet-thuc"))
                    or kind not in (None, "managed") or effort not in ("low", "medium", "high")
                    or not isinstance(policy_digest, str)
                    or re.fullmatch(r"[a-f0-9]{64}", policy_digest) is None):
                raise ValueError
            google_policy = None
            latch_state = None
        return CloudGrant(owner=owner, reservation=reservation, aliases=frozenset(aliases), ceiling=ceiling,
                          alias=alias, model=model, effort=effort, policy_digest=policy_digest,
                          context_tokens=context_tokens, max_output_tokens=max_output_tokens,
                          max_turn_micro_protons=max_turn, expires_at=expires_at, kind=kind, google_policy=google_policy,
                          latch_state=latch_state)
    except (KeyError, TypeError, ValueError, json.JSONDecodeError):
        raise HTTPException(status_code=401, detail="atum_cloud_unauthorized") from None


_COMPRESSIBLE_REFUSALS = frozenset({"input_bound", "grant_ceiling", "turn_ceiling"})


async def check_model_call(conn: Any, headers: CloudHeaders | MacHeaders, alias: str, effort: str | None,
                             input_tokens: int, output_tokens: int, ceiling: int,
                             request_key: str) -> CloudGrant:
    """Live-check credentials and request bounds without allocating a hold.

    The caller supplies a connection with a transaction scope.  A grant revocation,
    controller rotation or stop between requests therefore refuses the next request;
    no value is cached here.
    """
    numbers = (input_tokens, output_tokens, ceiling)
    if (any(not isinstance(value, int) or isinstance(value, bool) or value <= 0 for value in numbers)
            or not isinstance(request_key, str)):
        raise HTTPException(status_code=400, detail="atum_cloud_invalid")
    if isinstance(headers, MacHeaders):
        grant = grant_result(await check_grant(conn, headers))
    else:
        row = await (await conn.execute(
            "select atum.cloud_model_grant_check(%s, %s::uuid, %s)",
            (_digest(headers.grant), headers.controller, _digest(headers.credential)),
        )).fetchone()
        grant = grant_result(row[0] if row else None)
    # Evaluate every bound. Compression can reduce both input and its cost
    # estimate; recheck all authorization and money predicates on the retry.
    refused = [name for name, failed in (
        ("alias", alias != grant.alias or alias not in grant.aliases),
        ("effort", effort != grant.effort),
        ("input_bound", input_tokens > grant.context_tokens),
        ("output_bound", output_tokens > grant.max_output_tokens),
        ("grant_ceiling", ceiling > grant.ceiling),
        ("turn_ceiling", ceiling > grant.max_turn_micro_protons),
    ) if failed]
    if refused:
        log.info("cloud_model_refused predicates=%s reservation=%s request_key=%s "
                 "input_tokens=%d input_bound=%d output_tokens=%d output_bound=%d "
                 "ceiling=%d grant_ceiling=%d turn_ceiling=%d",
                 ",".join(refused), grant.reservation, request_key,
                 input_tokens, grant.context_tokens, output_tokens, grant.max_output_tokens,
                 ceiling, grant.ceiling, grant.max_turn_micro_protons)
        # Compression shrinks the input and its cost estimate, so only refusals made
        # of the input bound plus input-driven cost bounds are recoverable by it.
        # Authorization mismatches (alias, effort, output bound) stay denials.
        if "input_bound" in refused and set(refused) <= _COMPRESSIBLE_REFUSALS:
            raise ContextOverflow()
        raise HTTPException(status_code=403, detail="atum_cloud_budget_denied")
    return grant


async def reserve_model_call(conn: Any, headers: CloudHeaders | MacHeaders, alias: str, effort: str | None,
                             input_tokens: int, output_tokens: int, ceiling: int,
                             request_key: str, *, admission=None) -> CloudGrant:
    """Live-check the grant and allocate one bounded call in one DB transaction.

    The caller supplies a connection with a transaction scope.  A grant revocation,
    controller rotation or stop between requests therefore refuses the next request;
    no value is cached here.
    """
    grant = await check_model_call(conn, headers, alias, effort, input_tokens,
                                   output_tokens, ceiling, request_key)
    async with admission(grant) if admission is not None else nullcontext():
        row = await (await conn.execute(
            "select atum.cloud_admission_model_reserve(%s::uuid, %s, %s, %s)",
            (grant.reservation, request_key, alias, ceiling),
        )).fetchone()
        result = _json(row[0] if row else None)
        if result.get("state") != "reserved" or result.get("reservationId") != grant.reservation:
            facts = result.get("admission")
            classification = facts.get("classification") if isinstance(facts, dict) else None
            # Closed predicates only: SQL error text and request bodies never enter logs.
            predicate = classification if classification in {
                "capacity_pending", "funding_exhausted", "settled_budget_exhausted",
                "single_call_exceeds_slice", "reservation_closed", "authority_revoked",
                "daily_cap_exhausted",
            } else result.get("reason") if result.get("reason") in {
                "budget_exhausted", "daily_cap_exhausted", "reservation_closed",
            } else "unknown"
            log.info("cloud_model_refused predicates=%s reservation=%s request_key=%s",
                     predicate, grant.reservation, request_key)
            if classification == "daily_cap_exhausted" or result.get("reason") == "daily_cap_exhausted":
                raise ReserveRefused(403, "atum_daily_cap_exhausted", facts)
            # Keep established wire codes while consuming the richer SQL facts.
            if classification in {"capacity_pending", "funding_exhausted",
                                  "settled_budget_exhausted", "single_call_exceeds_slice"}:
                status = 402
            elif classification in {"reservation_closed", "authority_revoked"}:
                status = 403
            else:
                status = 402 if result.get("reason") == "budget_exhausted" else 403
            raise ReserveRefused(status, "atum_cloud_budget_denied", facts)
    return grant


async def charge_model_call(conn: Any, reservation: str, request_key: str, amount: int) -> None:
    if not isinstance(amount, int) or isinstance(amount, bool) or amount < 0:
        raise HTTPException(status_code=503, detail="atum_cloud_accounting_unavailable")
    row = await (await conn.execute("select atum.cloud_admission_charge(%s::uuid, %s, %s)",
        (reservation, request_key, amount))).fetchone()
    result = _json(row[0] if row else None)
    if result.get("state") == "denied" and result.get("reason") == "reservation_closed":
        log.info("cloud_model_charge code=reservation_closed reservation=%s request_key=%s amount=%d",
                 reservation, request_key, amount)
        return
    if result.get("state") != "charged":
        raise HTTPException(status_code=503, detail="atum_cloud_accounting_unavailable")
