"""The daily-cap refusal through LiteLLM's real exception serialization and the OpenAI SDK.

The app worker consumes the wire shape, not the inner `HTTPException.detail`.  This test builds
the response with LiteLLM 1.102.2's own `proxy_exception_from_http_exception` /
`ProxyException.to_dict` (the pair behind the proxy's `{"error": ...}` handler), compares it to
the checked-in fixture, and parses the same bytes through the OpenAI SDK's `APIStatusError`.
The fixture is the cross-repo handoff artifact.
"""

import json
from pathlib import Path

import httpx
from fastapi import HTTPException
from litellm.proxy.common_request_processing import (
    proxy_exception_from_http_exception,
    sse_error_payload,
)
from openai import APIStatusError

from atum_gateway.mac_cap import daily_cap_body

FIXTURE = Path(__file__).parent / "fixtures" / "mac_daily_cap_litellm_403.json"
DETAIL = {
    "state": "denied", "reason": "daily_cap_exhausted",
    "cap": {"dailyProtons": 200000, "timeZone": "Asia/Ho_Chi_Minh",
            "warningPercent": 80, "counts": "atum_billed_only"},
    "spend": {"day": "2026-10-21", "usedProtons": 200123},
}


def _cap_exception(detail: str | None) -> HTTPException:
    # The gateway's actual shape: the closed code is the exception text (LiteLLM logs it), and
    # the facts ride as provider_specific_fields (LiteLLM merges them into the wire body).
    exc = HTTPException(status_code=403, detail="atum_daily_cap_exhausted")
    exc.provider_specific_fields = daily_cap_body(detail)
    return exc


def _litellm_serialize(detail: str | None) -> dict:
    proxy = proxy_exception_from_http_exception(_cap_exception(detail), {})
    return {"error": proxy.to_dict()}


def test_fixture_is_the_closed_contract():
    wire = json.loads(FIXTURE.read_text())
    assert set(wire) == {"error"}
    error = wire["error"]
    assert set(error) == {"message", "type", "param", "code", "provider_specific_fields"}
    assert (error["message"], error["type"], error["param"], error["code"]) == (
        "atum_daily_cap_exhausted", "permission_error", None, "403")
    assert error["provider_specific_fields"] == {
        "error": "atum_daily_cap_exhausted", "retryable": False,
        "details": {"reason": "daily_cap_exhausted", "cap": DETAIL["cap"],
                    "spend": DETAIL["spend"]}}


def test_the_wire_fixture_is_the_real_litellm_shape():
    wire = _litellm_serialize(json.dumps(DETAIL))
    assert wire == json.loads(FIXTURE.read_text())
    assert wire["error"]["message"] == "atum_daily_cap_exhausted"
    assert wire["error"]["type"] == "permission_error"
    assert wire["error"]["param"] is None
    assert wire["error"]["code"] == "403"
    assert wire["error"]["provider_specific_fields"]["details"] == {
        "reason": "daily_cap_exhausted", "cap": DETAIL["cap"], "spend": DETAIL["spend"]}
    # The code is a whole token in the structured fields the app's classifier reads.
    fields = [wire["error"].get(name) for name in ("code", "type", "message", "detail")]
    assert any(isinstance(value, str) and "atum_daily_cap_exhausted" in value for value in fields)
    # Diagnostics never become the message, and the message carries no spend numbers.
    assert "200123" not in wire["error"]["message"]
    assert "200000" not in wire["error"]["message"]


def test_the_same_bytes_survive_the_openai_sdk_body():
    wire = _litellm_serialize(json.dumps(DETAIL))
    raw = json.dumps(wire, separators=(",", ":")).encode()
    request = httpx.Request("POST", "http://127.0.0.1:4000/v1/chat/completions")
    response = httpx.Response(403, request=request, content=raw,
                              headers={"content-type": "application/json"})
    error = APIStatusError("atum_daily_cap_exhausted", response=response, body=wire)
    assert error.status_code == 403
    assert error.body == wire
    assert error.body["error"]["message"] == "atum_daily_cap_exhausted"
    assert error.body["error"]["provider_specific_fields"]["details"]["spend"]["usedProtons"] == 200123


def test_the_exception_text_never_carries_the_spend_numbers():
    exc = _cap_exception(json.dumps(DETAIL))
    assert str(exc) == "403: atum_daily_cap_exhausted"
    assert "200123" not in str(exc) and "200000" not in str(exc)
    assert exc.provider_specific_fields["details"]["spend"]["usedProtons"] == 200123


def test_the_streaming_error_frame_keeps_the_code_and_the_facts():
    status, error_obj = sse_error_payload(_cap_exception(json.dumps(DETAIL)))
    assert status == 403
    assert error_obj["message"] == "atum_daily_cap_exhausted"
    assert error_obj["type"] == "permission_error"
    assert error_obj["code"] == "403"
    assert error_obj["provider_specific_fields"] == daily_cap_body(json.dumps(DETAIL))


def test_a_malformed_detail_still_serializes_the_closed_code_and_reason():
    wire = _litellm_serialize("not-json")
    assert wire["error"]["message"] == "atum_daily_cap_exhausted"
    assert wire["error"]["provider_specific_fields"] == {
        "error": "atum_daily_cap_exhausted", "retryable": False,
        "details": {"reason": "daily_cap_exhausted"}}
