import hashlib
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from fastapi import HTTPException

from atum_gateway.cloud import charge_model_call, cloud_headers, grant_result, reserve_model_call
from atum_gateway.ledger import Ledger
from atum_gateway.admission import ContextOverflow

CONTROLLER = "15800000-0000-4000-8000-000000000001"
CREDENTIAL = "c" * 43
GRANT = "g" * 43
RESERVATION = "15800000-0000-4000-8000-000000000002"
OWNER = "15800000-0000-4000-8000-000000000003"
AGENT = "15800000-0000-4000-8000-000000000004"


def request(headers):
    return SimpleNamespace(headers=headers)


class Cursor:
    def __init__(self, row): self.row = row
    async def fetchone(self): return self.row


class Conn:
    def __init__(self, rows): self.rows, self.calls = list(rows), []
    async def execute(self, sql, args): self.calls.append((sql, args)); return Cursor(self.rows.pop(0))


class Context:
    def __init__(self, value, events, name): self.value, self.events, self.name = value, events, name
    async def __aenter__(self): self.events.append(self.name); return self.value
    async def __aexit__(self, *_): return False


class Pool:
    def __init__(self, conn, events): self.conn, self.events = conn, events
    def connection(self): return Context(self.conn, self.events, "connection")


class TransactionConn(Conn):
    def __init__(self, rows, events): super().__init__(rows); self.events = events
    def transaction(self): return Context(self, self.events, "transaction")


def live():
    return {"state": "active", "owner": OWNER, "reservationId": RESERVATION, "aliases": ["default"],
            "ceilingMicroProtons": 100, "alias": "default", "model": "nguyet-thuc", "effort": "medium",
            "policyDigest": "a" * 64, "contextBudget": 1000, "outputBudget": 100,
            "maxTurnMicroProtons": 100}


def managed_projection(*, sweep=False):
    """Exact jsonb_build_object fields from the live pre-0336 grant chain."""
    result = {"state": "active", "owner": OWNER, "agentPrincipal": AGENT,
              "reservationId": RESERVATION, "funding": "wallet", "aliases": ["nguyet-thuc"],
              "ceilingMicroProtons": 300, "expiresAt": 1_800_000_000_000,
              "alias": "nguyet-thuc", "model": "nguyet-thuc", "effort": "medium",
              "policyDigest": "a" * 64, "contextBudget": 1_000_000,
              "outputBudget": 16_384, "maxTurnMicroProtons": 300}
    if sweep:
        result.update(kind="managed", contextBudget=8_000, outputBudget=1_000)
    return result


def google_projection(*, sweep=False):
    """Exact jsonb_build_object fields from the live pre-0316/pre-0336 Google branch."""
    result = {"state": "active", "owner": OWNER, "agentPrincipal": AGENT,
              "reservationId": RESERVATION, "funding": "wallet", "aliases": ["google-protected"],
              "ceilingMicroProtons": 300, "expiresAt": 1_800_000_000_000,
              "alias": "google-protected", "model": "google-protected",
              "googlePolicy": "limited_use_v1", "latchState": "eligible",
              "contextBudget": 1_032_192, "outputBudget": 16_384,
              "maxTurnMicroProtons": 300}
    if sweep:
        result.update(kind="google_protected", contextBudget=8_000, outputBudget=1_000)
    return result


def test_cloud_headers_require_the_three_credentials_and_refuse_human_mixing():
    headers = {"authorization": f"Bearer {CREDENTIAL}", "x-atum-controller": CONTROLLER, "x-atum-model-grant": GRANT}
    assert cloud_headers(request(headers)) is not None
    for patch in [{"x-atum-model-grant": None}, {"x-atum-principal": OWNER}, {"cookie": "legacy=x"}, {"origin": "https://x"},
                  {"x-atum-controller": "not-a-uuid"}, {"authorization": "Bearer short"},
                  {"authorization": CREDENTIAL}, {"authorization": f"Basic {CREDENTIAL}"},
                  {"authorization": f"Bearer {CREDENTIAL}x"}, {"x-atum-model-grant": GRANT+"x"}]:
        trial = dict(headers)
        for key, value in patch.items():
            if value is None: trial.pop(key, None)
            else: trial[key] = value
        with pytest.raises(HTTPException) as error: cloud_headers(request(trial))
        assert error.value.status_code == 401
    assert cloud_headers(request({"authorization": "Bearer human"})) is None


def test_pre_0226_default_grant_is_the_only_legacy_shape_accepted():
    legacy = {"state": "active", "owner": OWNER, "reservationId": RESERVATION,
              "aliases": ["default"], "ceilingMicroProtons": 600}
    parsed = grant_result(legacy)
    assert parsed.alias == "default" and parsed.model == "nguyet-thuc" and parsed.effort == "medium"
    assert parsed.max_turn_micro_protons == 600 and parsed.context_tokens == 1_000_000
    assert parsed.policy_digest == "53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03"
    with pytest.raises(HTTPException):
        grant_result({**legacy, "aliases": ["sonnet"]})
    with pytest.raises(HTTPException):
        grant_result({**legacy, "accessToken": "synthetic-only"})


@pytest.mark.parametrize(("projection", "kind", "effort", "policy", "latch"), [
    pytest.param(managed_projection(), None, "medium", None, None, id="managed-chat"),
    pytest.param(managed_projection(sweep=True), "managed", "medium", None, None, id="managed-sweep"),
    pytest.param(google_projection(), None, None, "limited_use_v1", "eligible", id="google-chat"),
    pytest.param(google_projection(sweep=True), "google_protected", None, "limited_use_v1", "eligible",
                 id="google-sweep"),
])
def test_live_sql_projection_shapes_are_accepted(projection, kind, effort, policy, latch):
    parsed = grant_result(projection)
    assert parsed.kind == kind
    assert parsed.effort == effort
    assert parsed.google_policy == policy
    assert parsed.latch_state == latch
    assert parsed.context_tokens == projection["contextBudget"]
    assert parsed.max_output_tokens == projection["outputBudget"]


@pytest.mark.parametrize("projection", [
    managed_projection(), managed_projection(sweep=True), google_projection(), google_projection(sweep=True),
], ids=["managed-chat", "managed-sweep", "google-chat", "google-sweep"])
def test_live_sql_projection_shapes_still_refuse_unknown_keys(projection):
    with pytest.raises(HTTPException) as error:
        grant_result({**projection, "futureAuthority": "not-reviewed"})
    assert (error.value.status_code, error.value.detail) == (401, "atum_cloud_unauthorized")


def native_company_projection(private=False):
    member = "50000000-0000-4000-8000-000000000005"
    audience = ({"kind": "private_pair", "companyId": OWNER, "memberPrincipal": member,
                 "membershipIncarnation": "60000000-0000-4000-8000-000000000006",
                 "roomId": "!private:atum.test", "audiencePartitionId": "70000000-0000-4000-8000-000000000007",
                 "disclosureEpoch": 1} if private else
                {"kind": "channel", "companyId": OWNER, "channelId": "50000000-0000-4000-8000-000000000005",
                 "roomId": "!channel:atum.test", "audiencePartitionId": "70000000-0000-4000-8000-000000000007",
                 "disclosureEpoch": 1})
    payer = {"kind": "company_wallet", "companyId": OWNER}
    return {
        "schemaVersion": 2, "state": "active",
        "grantProfile": "atum.company-private-cos/2" if private else "atum.company-ai/2",
        "owner": {"kind": "company", "companyId": OWNER}, "payer": payer,
        "agentPrincipal": "80000000-0000-4000-8000-000000000008",
        "executorId": "90000000-0000-4000-8000-000000000009",
        "taskId": "a0000000-0000-4000-8000-00000000000a",
        "invocationId": "b0000000-0000-4000-8000-00000000000b", "audience": audience,
        "lease": {"homeId": "c0000000-0000-4000-8000-00000000000c",
                  "holderId": "d0000000-0000-4000-8000-00000000000d", "leaseToken": "l" * 43,
                  "leaseGeneration": 2, "expiresAtMs": 1_010_000},
        "reservationId": RESERVATION, "funding": "company_wallet",
        "slice": {"fundingReservationId": "e0000000-0000-4000-8000-00000000000e",
                  "cloudAdmissionReservationId": RESERVATION, "payer": payer,
                  "ceilingMicroProtons": 600, "computeSeconds": 900, "startedAtMs": 100_000,
                  "hardDeadlineMs": 995_000, "expiresAtMs": 1_000_000, "settlementMarginMs": 5_000,
                  "maxRequests": 1000, "maxConcurrent": 8},
        "alias": "default", "model": "nguyet-thuc", "effort": "medium", "policyDigest": "a" * 64,
        "contextBudget": 1_000_000, "outputBudget": 16_384, "maxTurnMicroProtons": 300,
        "toolProfile": "peer",
    }


@pytest.mark.parametrize("private", [False, True])
def test_native_company_projection_accepts_peer_tools_without_a_gateway_tool_allowlist(private):
    parsed = grant_result(native_company_projection(private))
    assert parsed.owner == OWNER and parsed.reservation == RESERVATION
    assert parsed.alias == "default" and parsed.model == "nguyet-thuc"
    assert parsed.ceiling == 600 and parsed.max_turn_micro_protons == 300


@pytest.mark.parametrize("patch", [
    {"toolProfile": "restricted"},
    {"grantProfile": "atum.company-ai/1"},
    {"slice": {**native_company_projection()["slice"], "maxConcurrent": 1}},
    {"lease": {**native_company_projection()["lease"], "homeId": "not-a-uuid"}},
])
def test_native_company_projection_refuses_reduced_or_malformed_authority(patch):
    with pytest.raises(HTTPException) as error:
        grant_result({**native_company_projection(), **patch})
    assert (error.value.status_code, error.value.detail) == (401, "atum_cloud_unauthorized")


@pytest.mark.parametrize("projection", [
    {**managed_projection(sweep=True), "kind": "google_protected"},
    {**google_projection(sweep=True), "kind": "managed"},
    {**google_projection(), "googlePolicy": "unreviewed"},
    {**google_projection(), "latchState": "none"},
    {**managed_projection(), "contextBudget": 0},
    {**managed_projection(), "outputBudget": True},
    {**managed_projection(), "maxTurnMicroProtons": 301},
])
def test_projection_authority_and_budget_values_are_validated(projection):
    with pytest.raises(HTTPException) as error:
        grant_result(projection)
    assert (error.value.status_code, error.value.detail) == (401, "atum_cloud_unauthorized")


@pytest.mark.asyncio
async def test_google_grant_can_reserve_only_the_protected_alias_without_effort():
    headers = cloud_headers(request({"authorization": f"Bearer {CREDENTIAL}",
                                     "x-atum-controller": CONTROLLER, "x-atum-model-grant": GRANT}))
    conn = Conn([(google_projection(),), ({"state": "reserved", "reservationId": RESERVATION},)])
    grant = await reserve_model_call(
        conn, headers, "google-protected", None, 8_000, 1_000, 300, "gateway:google")
    assert grant.alias == grant.model == "google-protected"
    assert conn.calls[1][1] == (RESERVATION, "gateway:google", "google-protected", 300)

    refused = Conn([(google_projection(),)])
    with pytest.raises(HTTPException) as error:
        await reserve_model_call(refused, headers, "nguyet-thuc", None, 1, 1, 1, "gateway:wrong-route")
    assert (error.value.status_code, error.value.detail) == (403, "atum_cloud_budget_denied")
    assert len(refused.calls) == 1


@pytest.mark.asyncio
async def test_live_check_and_suballocation_share_the_same_connection_and_never_use_a_human_cache():
    headers = cloud_headers(request({"authorization": f"Bearer {CREDENTIAL}", "x-atum-controller": CONTROLLER, "x-atum-model-grant": GRANT}))
    conn = Conn([(live(),), ({"state": "reserved", "reservationId": RESERVATION},)])
    result = await reserve_model_call(conn, headers, "default", "medium", 10, 20, 90, "gateway:1")
    assert result.owner == OWNER
    assert len(conn.calls) == 2
    assert conn.calls[0][1] == (hashlib.sha256(GRANT.encode()).hexdigest(), CONTROLLER, hashlib.sha256(CREDENTIAL.encode()).hexdigest())
    assert conn.calls[1][1] == (RESERVATION, "gateway:1", "default", 90)


@pytest.mark.asyncio
async def test_gateway_ledger_wraps_live_grant_check_and_suballocation_in_one_database_transaction():
    headers = cloud_headers(request({"authorization": f"Bearer {CREDENTIAL}", "x-atum-controller": CONTROLLER, "x-atum-model-grant": GRANT}))
    events = []
    conn = TransactionConn([(live(),), ({"state": "reserved", "reservationId": RESERVATION},)], events)
    gateway_ledger = Ledger("unused")
    gateway_ledger._pool = Pool(conn, events)
    await gateway_ledger.cloud_reserve_model(headers, "default", "medium", 10, 20, 90, "gateway:transaction")
    assert events == ["connection", "transaction"]
    assert len(conn.calls) == 2


@pytest.mark.asyncio
async def test_alias_ceiling_and_denied_reservation_stop_before_upstream():
    headers = cloud_headers(request({"authorization": f"Bearer {CREDENTIAL}", "x-atum-controller": CONTROLLER, "x-atum-model-grant": GRANT}))
    cases = [
      ("other", "medium", 1, 1, 1, [(live(),)], 403),
      ("default", "high", 1, 1, 1, [(live(),)], 403),
      ("default", "medium", 1001, 1, 1, [(live(),)], 400),
      ("default", "medium", 1, 101, 1, [(live(),)], 403),
      ("default", "medium", 1, 1, 101, [(live(),)], 403),
      ("default", "medium", 1, 1, 1, [(live(),), ({"state": "denied", "reason": "budget_exhausted"},)], 402),
    ]
    for alias, effort, inputs, outputs, ceiling, rows, status in cases:
        with pytest.raises((HTTPException, ContextOverflow)) as error:
            await reserve_model_call(Conn(rows), headers, alias, effort, inputs, outputs, ceiling, "gateway:1")
        assert error.value.status_code == status


@pytest.mark.asyncio
async def test_daily_cap_refusal_is_its_own_terminal_sandbox_code():
    headers = cloud_headers(request({"authorization": f"Bearer {CREDENTIAL}", "x-atum-controller": CONTROLLER, "x-atum-model-grant": GRANT}))
    refusal = {"state": "denied", "reason": "daily_cap_exhausted",
               "cap": {"dailyProtons": 200000, "timeZone": "Asia/Ho_Chi_Minh",
                       "warningPercent": 80, "counts": "atum_billed_only"},
               "spend": {"day": "2026-10-21", "usedProtons": 200123}}
    with pytest.raises(HTTPException) as error:
        await reserve_model_call(Conn([(live(),), (refusal,)]), headers, "default", "medium", 10, 20, 90, "gateway:daily")
    assert (error.value.status_code, error.value.detail) == (403, "atum_daily_cap_exhausted")
    # The funding denial keeps its own code and status.
    with pytest.raises(HTTPException) as error:
        await reserve_model_call(Conn([(live(),), ({"state": "denied", "reason": "budget_exhausted"},)]),
                                 headers, "default", "medium", 10, 20, 90, "gateway:funding")
    assert (error.value.status_code, error.value.detail) == (402, "atum_cloud_budget_denied")


@pytest.mark.asyncio
async def test_charge_uses_the_authoritative_reservation_request_key_only():
    conn = Conn([({"state": "charged", "reservationId": RESERVATION},)])
    await charge_model_call(conn, RESERVATION, "gateway:1", 50)
    assert conn.calls[0][1] == (RESERVATION, "gateway:1", 50)
    with pytest.raises(HTTPException): await charge_model_call(Conn([({"state": "denied"},)]), RESERVATION, "gateway:1", 50)


@pytest.mark.asyncio
async def test_late_charge_after_settlement_is_an_expected_closed_code():
    with patch("atum_gateway.cloud.log.info") as log_info:
        await charge_model_call(Conn([({"state": "denied", "reason": "reservation_closed"},)]),
                                RESERVATION, "gateway:late", 50)
    log_info.assert_called_once_with(
        "cloud_model_charge code=reservation_closed reservation=%s request_key=%s amount=%d",
        RESERVATION, "gateway:late", 50)

from atum_gateway.cloud import MANAGED_ALIASES
SHELF_ALIASES = sorted(MANAGED_ALIASES - {"default"})

@pytest.mark.parametrize("alias", SHELF_ALIASES)
def test_openrouter_curated_grants(alias):
    value = managed_projection()
    value.update(alias=alias, model=alias, aliases=[alias])
    assert grant_result(value).alias == alias

@pytest.mark.parametrize("alias", ["muse", "anthropic/claude-sonnet-5.5", "unknown"])
def test_uncurated_grant_refused(alias):
    value = managed_projection()
    value.update(alias=alias, model=alias, aliases=[alias])
    with pytest.raises(HTTPException):
        grant_result(value)


@pytest.mark.parametrize("patch", [
    {"lease": {**native_company_projection()["lease"], "leaseToken": "bad"}},
    {"lease": {**native_company_projection()["lease"], "leaseGeneration": True}},
    {"audience": {**native_company_projection()["audience"], "kind": "other"}},
    {"audience": {**native_company_projection()["audience"], "disclosureEpoch": 0}},
    {"slice": {**native_company_projection()["slice"], "hardDeadlineMs": 994_000}},
])
def test_native_writer_and_funding_scalars_fail_closed(patch):
    with pytest.raises(HTTPException):
        grant_result({**native_company_projection(), **patch})


@pytest.mark.asyncio
@pytest.mark.parametrize("mask", range(1, 64))
async def test_input_and_cost_bounds_become_overflow_and_all_predicates_are_logged(mask, caplog, monkeypatch):
    import logging
    # hooks.py sets propagate=False on import; caplog listens on the root logger (same as test_hooks.py).
    monkeypatch.setattr(logging.getLogger("atum.gateway"), "propagate", True)
    from atum_gateway.cloud import CloudHeaders
    from atum_gateway.admission import retry_admission

    names = ["alias", "effort", "input_bound", "output_bound", "grant_ceiling", "turn_ceiling"]
    # A turn ceiling below the grant ceiling makes the two price guards separable.
    projection = {**live(), "maxTurnMicroProtons": 50}
    alias = "other" if mask & 1 else "default"
    effort = "high" if mask & 2 else "medium"
    inputs = 1001 if mask & 4 else 1000
    outputs = 101 if mask & 8 else 100
    ceiling = 101 if mask & 16 else 51 if mask & 32 else 50
    # Exceeding the grant ceiling necessarily also exceeds the turn ceiling.
    expected = [name for name, failed in zip(names, [mask & 1, mask & 2, mask & 4,
                mask & 8, mask & 16, mask & (16 | 32)]) if failed]
    conn = Conn([(projection,)])
    with caplog.at_level("INFO", logger="atum.gateway"), pytest.raises(Exception) as error:
        await reserve_model_call(conn, CloudHeaders(CONTROLLER, CREDENTIAL, GRANT),
                                 alias, effort, inputs, outputs, ceiling, "gw:bounds")
    exc = error.value
    # Only input plus input-driven cost refusals are recoverable by compression;
    # an alias, effort or output-bound mismatch stays a denial even with input over.
    compressible = "input_bound" in expected and set(expected) <= {
        "input_bound", "grant_ceiling", "turn_ceiling"}
    assert exc.status_code == (400 if compressible else 403)
    if not compressible:
        assert exc.detail == "atum_cloud_budget_denied"
    assert not retry_admission(exc)
    # Only the read-only live check ran: no reservation, charge, or release.
    assert len(conn.calls) == 1 and "grant_check" in conn.calls[0][0]
    assert f"predicates={','.join(expected)} " in caplog.text
    assert CREDENTIAL not in caplog.text and GRANT not in caplog.text


@pytest.mark.asyncio
@pytest.mark.parametrize("classification,status,detail", [
    ("capacity_pending", 402, "atum_cloud_budget_denied"),
    ("funding_exhausted", 402, "atum_cloud_budget_denied"),
    ("settled_budget_exhausted", 402, "atum_cloud_budget_denied"),
    ("single_call_exceeds_slice", 402, "atum_cloud_budget_denied"),
    ("reservation_closed", 403, "atum_cloud_budget_denied"),
    ("authority_revoked", 403, "atum_cloud_budget_denied"),
    ("daily_cap_exhausted", 403, "atum_daily_cap_exhausted"),
])
async def test_sql_refusal_status_codes_and_safe_predicate_logs(classification, status, detail, caplog, monkeypatch):
    import logging
    monkeypatch.setattr(logging.getLogger("atum.gateway"), "propagate", True)
    from atum_gateway.cloud import CloudHeaders
    from atum_gateway.admission import ReserveRefused
    conn = Conn([(live(),), ({"state": "denied", "reason": "secret upstream text",
                 "admission": {"classification": classification, "retryable": False}},)])
    with caplog.at_level("INFO", logger="atum.gateway"), pytest.raises(ReserveRefused) as error:
        await reserve_model_call(conn, CloudHeaders(CONTROLLER, CREDENTIAL, GRANT),
                                 "default", "medium", 1000, 100, 100, "gw:sql")
    assert (error.value.status_code, error.value.detail) == (status, detail)
    assert f"predicates={classification} " in caplog.text
    assert "secret upstream text" not in caplog.text
    assert len(conn.calls) == 2 and "model_reserve" in conn.calls[1][0]


@pytest.mark.asyncio
async def test_compressed_input_still_denied_when_turn_ceiling_cannot_fund_it():
    from atum_gateway.cloud import CloudHeaders
    projection = {**live(), "maxTurnMicroProtons": 50}
    conn = Conn([(projection,), (projection,)])
    headers = CloudHeaders(CONTROLLER, CREDENTIAL, GRANT)
    with pytest.raises(ContextOverflow):
        await reserve_model_call(conn, headers, "default", "medium", 1001, 100, 60, "gw:large")
    # Compression reduces the estimate but cannot make an independently
    # unaffordable output allocation pass the financial guard.
    with pytest.raises(HTTPException) as error:
        await reserve_model_call(conn, headers, "default", "medium", 900, 100, 51, "gw:compressed")
    assert (error.value.status_code, error.value.detail) == (403, "atum_cloud_budget_denied")
    assert len(conn.calls) == 2 and all("grant_check" in sql for sql, _ in conn.calls)
