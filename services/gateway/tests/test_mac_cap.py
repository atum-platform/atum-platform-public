"""Focused contracts for the Matrix Mac edge's frozen claim and refusal shape.

These are real imports of `atum_gateway.mac_cap` (stdlib only).  The hook/ledger integration is
covered separately by the gateway suite and the SQL replay; this file pins the external header
and the closed diagnostic envelope the queued app worker consumes.
"""

import pytest

from atum_gateway.mac_cap import AgentClaimError, agent_claim, daily_cap_body

AGENT = "26900000-0000-4000-8000-0000000000a1"
CAP = {"dailyProtons": 200000, "timeZone": "Asia/Ho_Chi_Minh", "warningPercent": 80,
       "counts": "atum_billed_only"}
SPEND = {"day": "2026-10-21", "usedProtons": 200123}


class Headers(dict):
    def getlist(self, name):
        value = self.get(name)
        if value is None:
            return []
        return list(value) if isinstance(value, list) else [value]


def test_no_claim_keeps_the_old_client_compatibility():
    assert agent_claim({}) is None
    assert agent_claim(Headers()) is None


def test_one_canonical_uuid_is_the_claim():
    assert agent_claim({"x-atum-agent": AGENT}) == AGENT


@pytest.mark.parametrize("value", [
    AGENT.upper(), "{%s}" % AGENT, " " + AGENT, AGENT.replace("-", ""), "not-a-uuid", "",
    123, True,
])
def test_a_malformed_claim_is_refused_never_ignored(value):
    with pytest.raises(AgentClaimError):
        agent_claim({"x-atum-agent": value})


def test_duplicate_claims_are_refused():
    with pytest.raises(AgentClaimError):
        agent_claim(Headers({"x-atum-agent": [AGENT, AGENT]}))
    with pytest.raises(AgentClaimError):
        agent_claim({"x-atum-agent": [AGENT, AGENT]})


@pytest.mark.parametrize("browser", [{"cookie": "sid=x"}, {"origin": "https://atum.test"}])
def test_a_browser_context_cannot_claim_an_agent(browser):
    with pytest.raises(AgentClaimError):
        agent_claim({"x-atum-agent": AGENT, **browser})


def test_a_valid_detail_keeps_only_the_closed_facts():
    detail = {"state": "denied", "reason": "daily_cap_exhausted", "cap": CAP, "spend": SPEND,
              "secret": "must-not-leak"}
    body = daily_cap_body(__import__("json").dumps(detail))
    assert body == {"error": "atum_daily_cap_exhausted", "retryable": False,
                    "details": {"reason": "daily_cap_exhausted", "cap": CAP, "spend": SPEND}}
    assert "secret" not in str(body)


@pytest.mark.parametrize("detail", [
    None, "", "not-json", "[]", "{}",
    '{"reason":"daily_cap_exhausted"}',
    '{"state":"open","reason":"daily_cap_exhausted","cap":%s,"spend":%s}' % (
        __import__("json").dumps(CAP), __import__("json").dumps(SPEND)),
])
def test_a_malformed_detail_publishes_only_the_reason(detail):
    assert daily_cap_body(detail) == {
        "error": "atum_daily_cap_exhausted", "retryable": False,
        "details": {"reason": "daily_cap_exhausted"}}


def test_each_fact_is_validated_independently():
    body = daily_cap_body(__import__("json").dumps({
        "state": "denied", "reason": "daily_cap_exhausted",
        "cap": {**CAP, "timeZone": "UTC"}, "spend": SPEND}))
    assert body["details"] == {"reason": "daily_cap_exhausted", "spend": SPEND}
    body = daily_cap_body(__import__("json").dumps({
        "state": "denied", "reason": "daily_cap_exhausted",
        "cap": CAP, "spend": {**SPEND, "day": "2026-02-30"}}))
    assert body["details"] == {"reason": "daily_cap_exhausted", "cap": CAP}


@pytest.mark.parametrize("cap", [
    {**CAP, "dailyProtons": 0}, {**CAP, "dailyProtons": True}, {**CAP, "dailyProtons": 1.5},
    {**CAP, "dailyProtons": "200000"}, {**CAP, "warningPercent": 79},
    {**CAP, "counts": "all"}, {**CAP, "timeZone": "Asia/Tokyo"},
])
def test_a_cap_fact_outside_the_contract_is_dropped(cap):
    body = daily_cap_body(__import__("json").dumps({
        "state": "denied", "reason": "daily_cap_exhausted", "cap": cap, "spend": SPEND}))
    assert "cap" not in body["details"] and body["details"]["spend"] == SPEND


@pytest.mark.parametrize("used", [-1, True, 1.5, "1", None])
def test_an_invalid_spend_figure_is_dropped(used):
    body = daily_cap_body(__import__("json").dumps({
        "state": "denied", "reason": "daily_cap_exhausted",
        "cap": CAP, "spend": {"day": "2026-10-21", "usedProtons": used}}))
    assert "spend" not in body["details"] and body["details"]["cap"] == CAP
