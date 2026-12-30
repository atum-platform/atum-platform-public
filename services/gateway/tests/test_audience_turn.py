import asyncio
import json
from contextlib import contextmanager, nullcontext
from pathlib import Path
from unittest.mock import Mock, patch

import pytest

from atum_gateway.audience_turn import (GUEST_REQUEST_BYTES, RECEIPT_JSON_BYTES, SOURCE_JSON_BYTES,
                                       VERSION, receipt_json, verified_input_digest)
from atum_gateway.guest_dispatch import dispatch


VECTORS = json.loads(
    (Path(__file__).resolve().parents[3] / "packages/protocol/conformance/audience-turn-v1.json").read_text()
) if (Path(__file__).resolve().parents[3] / "packages/protocol/conformance/audience-turn-v1.json").exists() else None

SOURCE = {
    "room_id": "!room:example.test", "event_id": "$event", "sender": "@friend:example.test",
    "type": "m.room.message", "msgtype": "m.text", "body": "Cho mình xin địa chỉ 🏠",
}
ASSISTANT = "@agent:example.test"
PROOF = {"private": True, "sender": SOURCE["sender"], "members": [SOURCE["sender"], ASSISTANT],
         "invited": [], "source": SOURCE}
TURN = "06120000-0000-4000-8000-000000000000"
DELIVERY = "06120000-0000-4000-8000-000000000001"
SOURCE_ARGS = (SOURCE["room_id"], SOURCE["event_id"], SOURCE["sender"], ASSISTANT)
INPUT_DIGEST = verified_input_digest(PROOF, *SOURCE_ARGS)


@pytest.mark.skipif(VECTORS is None, reason="cross-language fixture is in the repository checkout")
def test_protocol_fixture_bytes_and_decisions():
    assert VECTORS["source"] == SOURCE
    assert VECTORS["receipt"]["input_digest"] == INPUT_DIGEST
    for decision in VECTORS["decisions"]:
        receipt = VECTORS["receipt"] | decision["patch"]
        if decision["allowed"]:
            assert json.loads(receipt_json(receipt, TURN, INPUT_DIGEST)) == receipt
        else:
            with pytest.raises(ValueError, match="audience_receipt_invalid"):
                receipt_json(receipt, TURN, INPUT_DIGEST)


def body(phase, **fields):
    payload = dict(room=SOURCE["room_id"], event=SOURCE["event_id"], sender=SOURCE["sender"], assistant=ASSISTANT,
                   proof=PROOF, audience_version=VERSION, grant={"mode": "audience", "turn": TURN}, **fields)
    return dict(owner="owner", agent="agent", generation=7, computer="computer", incarnation="incarnation",
                phase=phase, payload=payload)


def complete_receipt():
    return dict(version=VERSION, turn=TURN, input_digest=INPUT_DIGEST,
                scope_fence=1, answer="địa chỉ", intents=[{"kind": "share", "ref": "s1"}])


def test_body_is_bound_to_event_room_sender_assistant_and_exact_utf8():
    assert verified_input_digest(PROOF, *SOURCE_ARGS) == INPUT_DIGEST
    for key in ("room_id", "event_id", "sender", "type", "msgtype"):
        with pytest.raises(ValueError, match="audience_source_required"):
            verified_input_digest(PROOF | {"source": SOURCE | {key: "forged"}}, *SOURCE_ARGS)
    assert verified_input_digest(PROOF | {"source": SOURCE | {"body": "different"}}, *SOURCE_ARGS) != INPUT_DIGEST
    other_assistant = "@other:example.test"
    assert verified_input_digest(PROOF | {"members": [SOURCE["sender"], other_assistant]},
                                 *SOURCE_ARGS[:3], other_assistant) != INPUT_DIGEST
    with pytest.raises(ValueError, match="audience_source_required"):
        verified_input_digest(PROOF | {"invited": [SOURCE["sender"], SOURCE["sender"]]}, *SOURCE_ARGS)


def test_source_budget_accounts_for_json_escaping_and_repeated_matrix_ids():
    quoted = "\"" * ((SOURCE_JSON_BYTES - 2) // 2)
    verified_input_digest(PROOF | {"source": SOURCE | {"body": quoted}}, *SOURCE_ARGS)
    with pytest.raises(ValueError, match="audience_source_too_large"):
        verified_input_digest(PROOF | {"source": SOURCE | {"body": quoted + "\""}}, *SOURCE_ARGS)
    room = "!" + "r" * 1800
    proof = PROOF | {"source": SOURCE | {"room_id": room, "body": quoted}}
    with pytest.raises(ValueError, match="audience_source_too_large"):
        verified_input_digest(proof, room, *SOURCE_ARGS[1:])


@pytest.mark.parametrize(("phase", "rpc", "fields"), [
    ("current", "audience_turn_check", {}),
    ("running", "audience_turn_running", {}),
    ("completed", "audience_turn_complete", {"receipt": complete_receipt()}),
    ("delivery_list", "audience_delivery_list", {}),
    ("delivery_claim", "audience_delivery_claim", {"delivery": DELIVERY}),
])
def test_gateway_scoped_phases_only_call_bound_sql_inside_host_check(monkeypatch, phase, rpc, fields):
    monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")
    executed = []

    class Conn:
        def execute(self, sql, params):
            executed.append((sql, params))
            cursor = Mock()
            cursor.fetchone.return_value = (True,)
            return cursor

        def transaction(self):
            return nullcontext()

    connection = Conn()
    with patch("atum_gateway.guest_dispatch.value", return_value=True) as authority:
        asyncio.run(dispatch(lambda: nullcontext(connection), Mock(), {"authorization": "Bearer fixture"},
                             body(phase, **fields)))
    assert authority.call_count == 2
    assert authority.call_args.args[0] is connection
    statement, params = executed[-1]
    assert f"atum.{rpc}(" in statement
    assert params[:5] == ("owner", "agent", TURN, 7, INPUT_DIGEST)
    if phase == "completed":
        assert json.loads(params[-1]) == complete_receipt()


@pytest.mark.parametrize("invalid", [
    {"version": "atum.audience-turn/2"},
    {"input_digest": "a" * 64},
    {"intents": [{"kind": "share", "ref": "s1", "value": "unapproved"}]},
    {"answer": "A" * 2001},
])
def test_invalid_receipts_never_reach_effect_sql(monkeypatch, invalid):
    monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")
    conn = Mock()
    conn.transaction.return_value = nullcontext()
    completion = body("completed", receipt=complete_receipt() | invalid)
    with patch("atum_gateway.guest_dispatch.value", return_value=True):
        with pytest.raises(ValueError, match="audience_receipt_invalid"):
            asyncio.run(dispatch(lambda: nullcontext(conn), Mock(), {"authorization": "Bearer fixture"}, completion))
    assert not any("audience_turn_complete" in call.args[0] for call in conn.execute.call_args_list)


def test_flag_default_off_denies_scoped_progress(monkeypatch):
    monkeypatch.delenv("ATUM_AUDIENCE_SCOPES_ENABLED", raising=False)
    conn = Mock()
    with patch("atum_gateway.guest_dispatch.value", return_value=True):
        with pytest.raises(ValueError, match="audience_version_required"):
            asyncio.run(dispatch(lambda: nullcontext(conn), Mock(), {"authorization": "Bearer fixture"},
                                 body("completed", receipt=complete_receipt())))
    conn.execute.assert_not_called()


@pytest.mark.parametrize("denied", [False, True])
def test_reserve_negotiates_scope_and_rolls_back_a_denied_reservation(denied):
    from atum_gateway.guest_authority import GuestAuthority

    queries = []
    scope = {"version": VERSION, "audience": "friends"}
    compiled = {"denied": True} if denied else {
        "scope": scope, "turn": TURN, "input_digest": INPUT_DIGEST, "completed": False,
    }
    committed = set()

    class Connection:
        @contextmanager
        def transaction(self):
            self.pending = set()
            yield
            committed.update(self.pending)

        def execute(self, sql, args):
            queries.append((sql, args))
            cursor = Mock()
            if "guest_contact_lock_for_turn" in sql:
                row = ("contact", 1)
            elif "guest_usage_ceiling" in sql:
                row = (10,)
            elif "hermes_usage_keys" in sql:
                row = ({"applied_limit": 10, "settled": 0},)
            elif "insert into atum_private.guest_events" in sql:
                self.pending.add(args[2])
                row = (args[2],)
            elif "select state,result,publication" in sql:
                row = ("reserved", None, None)
            elif "audience_scope_compile" in sql:
                row = (compiled,)
            else:
                row = None
            cursor.fetchone.return_value = row
            return cursor

    async def verify(room, event):
        assert (room, event) == SOURCE_ARGS[:2]
        return PROOF

    async def enroll(contact):
        assert contact == "contact"
        return {"key_hash": "guest-key", "key": "fixture", "model": "openai/gpt-6-luna"}

    authority = GuestAuthority(lambda: nullcontext(Connection()), verify, enroll, owner="owner", agent="agent",
                               assistant_mxid=ASSISTANT)
    reserve_args = (SOURCE["room_id"], SOURCE["sender"], SOURCE["event_id"])
    assert "scope" not in asyncio.run(authority.reserve(*reserve_args))
    assert not any("audience_scope_compile" in sql for sql, _ in queries)
    committed.clear()
    bound = Mock()
    grant = asyncio.run(authority.reserve(*reserve_args, audience_generation=7, host_check=bound))
    if denied:
        assert grant is None
        assert not committed
    else:
        assert grant["mode"] == "audience"
        assert grant["scope"] == scope
        assert grant["input_digest"] == INPUT_DIGEST
        assert committed == {SOURCE["event_id"]}
    assert queries[-1][1] == (
        "owner", "agent", SOURCE["room_id"], SOURCE["event_id"], SOURCE["sender"], ASSISTANT, 7, "guest-key", INPUT_DIGEST,
    )
    bound.assert_called_once()


@pytest.mark.parametrize("character", ["ệ", "🏠"])
def test_multilingual_audience_reserve_and_completed_fit_the_http_ceiling(monkeypatch, character):
    pytest.importorskip("fastapi")
    from starlette.testclient import TestClient
    from atum_gateway.model_key import VERSION as BRIDGE_VERSION, application

    def wire(value):
        return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    source_count = (SOURCE_JSON_BYTES - 2) // len(character.encode("utf-8"))
    source = SOURCE | {"body": character * source_count}
    proof = PROOF | {"source": source}
    digest = verified_input_digest(proof, *SOURCE_ARGS)
    compiled = {"turn": TURN, "scope": {"version": VERSION}, "input_digest": digest, "completed": False}
    calls = []

    class Connection:
        def __enter__(self): return self
        def __exit__(self, *args): return False
        def transaction(self): return nullcontext()

        def execute(self, sql, args):
            calls.append(sql)
            cursor = Mock()
            if "host_model_key_check" in sql:
                row = (True,)
            elif "guest_contact_lock_for_turn" in sql:
                row = ("contact", 1)
            elif "select key_hash,sealed_key,guest_model" in sql:
                cursor.fetchall.return_value = [("guest-key", "sealed", "openai/gpt-6-luna")]
                return cursor
            elif "guest_usage_ceiling" in sql:
                row = (10,)
            elif "hermes_usage_keys" in sql:
                row = ({"applied_limit": 10, "settled": 0},)
            elif "select state,result,publication" in sql:
                row = ("reserved", None, None)
            elif "audience_scope_compile" in sql:
                assert args[-1] == digest
                row = (compiled,)
            elif "audience_turn_complete" in sql:
                assert args[-2] == digest
                assert len(args[-1].encode("utf-8")) == RECEIPT_JSON_BYTES
                row = ({"state": "completed"},)
            else:
                row = None
            cursor.fetchone.return_value = row
            return cursor

    monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")
    custody = Mock()
    custody.open.return_value = "fixture"
    headers = {"Authorization": "Bearer fixture", "X-Atum-Host-Bridge-Contract": BRIDGE_VERSION}
    reserve = body("reserve")
    reserve["payload"].pop("grant")
    reserve["payload"]["proof"] = proof
    receipt = complete_receipt() | {
        "input_digest": digest, "answer": "🏠" * 1980, "intents": [{"kind": "relay", "question": "X"}],
    }
    available = RECEIPT_JSON_BYTES - len(wire(receipt))
    receipt["intents"][0]["question"] += "x" * available
    assert len(wire(receipt)) == RECEIPT_JSON_BYTES

    with TestClient(application("postgresql://fixture", custody, connect=Connection)) as client:
        path = "/v1/runtime/guest"
        oversized = reserve | {"payload": reserve["payload"] | {"proof": proof | {
            "source": source | {"body": source["body"] + character},
        }}}
        assert len(wire(oversized)) < GUEST_REQUEST_BYTES
        assert client.post(path, headers=headers, content=wire(oversized)).status_code == 503
        assert not any("insert into atum_private.guest_events" in sql for sql in calls)
        custody.open.assert_not_called()

        response = client.post(path, headers=headers, content=wire(reserve))
        assert response.status_code == 200
        assert response.json()["mode"] == "audience"
        assert response.json()["input_digest"] == digest

        completed = body("completed", receipt=receipt)
        completed["payload"]["proof"] = proof | {"invited": [SOURCE["sender"], ASSISTANT]}
        assert len(wire(completed)) <= GUEST_REQUEST_BYTES
        response = client.post(path, headers=headers, content=wire(completed))
        assert response.status_code == 200
        assert response.json() == {"state": "completed"}

        receipt["intents"][0]["question"] += "x"
        assert len(wire(completed)) < GUEST_REQUEST_BYTES
        assert client.post(path, headers=headers, content=wire(completed)).status_code == 503
        assert sum("audience_turn_complete" in sql for sql in calls) == 1
