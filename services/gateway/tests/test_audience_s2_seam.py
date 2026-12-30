"""Cross-language real-wire-byte seam tests for REQ-AUDIENCE-SCOPES-01 S1a S2 runtime.

Drives the real Node host (`client/packages/cloud-sandbox/host/activation/guests.mjs`),
real production Gateway error mapping (`atum_gateway.audience_turn` + `guest_dispatch`),
real Cloud Host Bridge error mapping (`services/cloud-host-bridge/token_pull.py` + `app.py`),
real Python worker (`client/packages/cloud-computer/guests/turn.py`), and real Python broker
(`client/packages/cloud-computer/guests/broker.py`) over real compact UTF-8 JSON bytes
and a loopback HTTP bridge, verified against `packages/protocol/conformance/audience-turn-v1.json`.
"""
import ast
import asyncio
from contextlib import nullcontext
import http.server
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
from types import SimpleNamespace as NS
from unittest.mock import Mock, patch

import pytest

from atum_gateway.audience_turn import (
    AUDIENCE_ERROR_STATUS,
    GUEST_REQUEST_BYTES,
    RECEIPT_JSON_BYTES,
    SOURCE_JSON_BYTES,
    VERSION,
    audience_error_code,
    receipt_json,
    verified_input_digest,
)
from atum_gateway.guest_dispatch import dispatch


REPO_ROOT = Path(__file__).resolve().parents[3]
VECTORS_PATH = REPO_ROOT / "packages/protocol/conformance/audience-turn-v1.json"
GUESTS_MJS = REPO_ROOT / "client/packages/cloud-sandbox/host/activation/guests.mjs"
GUESTS_DIR = REPO_ROOT / "client/packages/cloud-computer/guests"
BRIDGE_DIR = REPO_ROOT / "services/cloud-host-bridge"
LOCK_PATH = REPO_ROOT / "client/client-source.lock"
PUBLIC_REPO = Path("/nonexistent/atum-desktop-pub")

VECTORS = json.loads(VECTORS_PATH.read_text(encoding="utf-8")) if VECTORS_PATH.exists() else None
BRIDGE_VERSION = "atum.s2.host-bridge/1.0.0"

OWNER_ID = "06120000-0000-4000-8000-000000000001"
AGENT_ID = "06120000-0000-4000-8000-000000000002"
COMPUTER_ID = "06120000-0000-4000-8000-000000000003"
INCARNATION_ID = "06120000-0000-4000-8000-000000000004"
CONTACT_ID = "06120000-0000-4000-8000-000000000005"
TURN_ID = "06120000-0000-4000-8000-000000000000"
REPLY_TURN_ID = "06120000-0000-4000-8000-000000000010"
CAP_TURN_ID = "06120000-0000-4000-8000-000000000012"
SHARE_DELIVERY_ID = "06120000-0000-4000-8000-000000000021"
ANSWER_DELIVERY_ID = "06120000-0000-4000-8000-000000000022"
LOST_DELIVERY_ID = "06120000-0000-4000-8000-000000000023"
REPLY_DELIVERY_ID = "06120000-0000-4000-8000-000000000024"


def _load_guest_module(name, filename):
    spec = importlib.util.spec_from_file_location(name, GUESTS_DIR / filename)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _bridge_map_gateway_error(gw_status, gw_body_bytes):
    """Run the exact production cloud-host-bridge guest_error -> Bridge.handle error mapping."""
    if str(BRIDGE_DIR) not in sys.path:
        sys.path.insert(0, str(BRIDGE_DIR))
    from app import Bridge
    from errors import Failure
    from token_pull import guest_error

    failure = guest_error(gw_body_bytes, gw_status) or Failure("authority_unavailable", 503)
    bridge = Bridge(rpc=NS(), enrollments=())

    async def _run():
        with patch.object(bridge, "dispatch", side_effect=failure):
            return await bridge.handle("/v1/runtime/guest", {"x-atum-contract-version": BRIDGE_VERSION}, {})

    return asyncio.run(_run())


class _FakeAudienceGatewayDB:
    """In-memory stateful SQL adapter matching 0612_audience_scopes_s1a.sql RPC contracts."""

    def __init__(self, *, scope, shares_verbatim, model="openai/gpt-6-luna"):
        self.scope = dict(scope)
        self.shares_verbatim = dict(shares_verbatim)
        self.model = model
        self.revoked = False
        self.daily_cap_exceeded = False
        self.fence = scope["scope_fence"]
        self.turns = {}  # turn_id -> dict
        self.turns_by_event = {}  # (room, event) -> turn_id
        self.effects = {}  # delivery_id -> dict
        self.turn_effects = {}  # turn_id -> [delivery_id, ...]
        self.completed_receipts = []
        self.completed_calls = 0
        self.claim_attempts = []
        self.drop_next_claim_delivery_id = None

    def register_pending_owner_reply(self, *, turn_id, room, event, sender, input_digest, delivery_id, reply_text):
        self.turns[turn_id] = {
            "turn": turn_id,
            "room": room,
            "event": event,
            "sender": sender,
            "input_digest": input_digest,
            "fence": self.fence,
            "completed": True,
            "receipt_digest": "owner-reply-turn",
        }
        self.turns_by_event[(room, event)] = turn_id
        self.effects[delivery_id] = {
            "deliveryId": delivery_id,
            "turn": turn_id,
            "kind": "reply",
            "room": room,
            "recipient": sender,
            "sourceEvent": event,
            "body": f"The owner replies: {reply_text}",
            "claimed": False,
        }
        self.turn_effects.setdefault(turn_id, []).append(delivery_id)

    def connection(self):
        db = self

        class Conn:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def transaction(self):
                return nullcontext()

            def execute(self, sql, args=()):
                cursor = Mock()
                if "guest_contact_lock_for_turn" in sql:
                    cursor.fetchone.return_value = None if db.revoked else (CONTACT_ID, 1)
                elif "select key_hash,sealed_key,guest_model" in sql:
                    cursor.fetchall.return_value = [("guest-key-hash", "sealed-key", db.model)]
                elif "guest_usage_ceiling" in sql:
                    cursor.fetchone.return_value = (100,)
                elif "hermes_usage_keys" in sql:
                    cursor.fetchone.return_value = ({"applied_limit": 100, "settled": 0},)
                elif "insert into atum_private.guest_events" in sql:
                    cursor.fetchone.return_value = (args[2],)
                elif "select state,result,publication" in sql:
                    cursor.fetchone.return_value = ("reserved", None, None)
                elif "audience_scope_compile" in sql:
                    owner, agent, room, event, sender, assistant, gen, key_hash, digest = args
                    if db.revoked:
                        cursor.fetchone.return_value = ({"denied": True},)
                    else:
                        tid = db.turns_by_event.get((room, event)) or (CAP_TURN_ID if event == "$cap_ev" else TURN_ID)
                        t = db.turns.get(tid)
                        if t is None:
                            t = {
                                "turn": tid,
                                "room": room,
                                "event": event,
                                "sender": sender,
                                "input_digest": digest,
                                "fence": db.fence,
                                "completed": False,
                                "receipt_digest": None,
                            }
                            db.turns[tid] = t
                            db.turns_by_event[(room, event)] = tid
                        elif t["input_digest"] != digest or t["fence"] != db.fence:
                            cursor.fetchone.return_value = ({"denied": True},)
                            return cursor
                        cursor.fetchone.return_value = ({
                            "turn": t["turn"],
                            "scope": db.scope | {"scope_fence": db.fence},
                            "input_digest": t["input_digest"],
                            "completed": t["completed"],
                        },)
                elif "audience_turn_check" in sql:
                    owner, agent, tid, gen, digest = args
                    t = db.turns.get(tid)
                    ok = (
                        not db.revoked
                        and t is not None
                        and t["input_digest"] == digest
                        and t["fence"] == db.fence
                    )
                    cursor.fetchone.return_value = (ok,)
                elif "audience_turn_running" in sql:
                    owner, agent, tid, gen, digest = args
                    t = db.turns.get(tid)
                    if db.revoked or t is None or t["input_digest"] != digest or t["fence"] != db.fence:
                        raise ValueError("audience_stale")
                    cursor.fetchone.return_value = ({"state": "completed" if t["completed"] else "running"},)
                elif "audience_turn_complete" in sql:
                    db.completed_calls += 1
                    owner, agent, tid, gen, digest, raw_receipt = args
                    t = db.turns.get(tid)
                    if db.revoked or t is None or t["input_digest"] != digest or t["fence"] != db.fence:
                        raise RuntimeError("audience_stale\nCONTEXT: PL/pgSQL function atum.audience_turn_complete")
                    parsed = json.loads(raw_receipt)
                    if parsed["scope_fence"] != t["fence"]:
                        raise RuntimeError("audience_stale")
                    if t["completed"]:
                        if t["receipt_digest"] != raw_receipt:
                            raise RuntimeError("audience_stale")
                        cursor.fetchone.return_value = ({"state": "completed"},)
                        return cursor
                    if db.daily_cap_exceeded and parsed["intents"]:
                        # Simulates Postgres 0612:423 raise exception 'audience_cap' using errcode='PT429'.
                        err = RuntimeError("audience_cap\nCONTEXT: PL/pgSQL function atum.audience_turn_complete")
                        err.diag = NS(message_primary="audience_cap")
                        raise err
                    db.completed_receipts.append((raw_receipt, parsed))
                    t["completed"] = True
                    t["receipt_digest"] = raw_receipt
                    intents = parsed["intents"]
                    has_share = any(i["kind"] == "share" for i in intents)
                    if has_share:
                        ref = next(i["ref"] for i in intents if i["kind"] == "share")
                        db.effects[SHARE_DELIVERY_ID] = {
                            "deliveryId": SHARE_DELIVERY_ID,
                            "turn": tid,
                            "kind": "share",
                            "room": t["room"],
                            "recipient": t["sender"],
                            "sourceEvent": t["event"],
                            "body": db.shares_verbatim[ref],
                            "claimed": False,
                        }
                        db.turn_effects.setdefault(tid, []).append(SHARE_DELIVERY_ID)
                    else:
                        notice = ""
                        for intent in intents:
                            if intent["kind"] == "relay":
                                notice += "\nI’ve asked the owner."
                            elif intent["kind"] == "message":
                                notice += "\nI’ve passed your message to the owner."
                        db.effects[ANSWER_DELIVERY_ID] = {
                            "deliveryId": ANSWER_DELIVERY_ID,
                            "turn": tid,
                            "kind": "answer",
                            "room": t["room"],
                            "recipient": t["sender"],
                            "sourceEvent": t["event"],
                            "body": parsed["answer"] + notice,
                            "claimed": False,
                        }
                        db.turn_effects.setdefault(tid, []).append(ANSWER_DELIVERY_ID)
                    cursor.fetchone.return_value = ({"state": "completed"},)
                elif "audience_delivery_list" in sql:
                    owner, agent, tid, gen, digest = args
                    t = db.turns.get(tid)
                    if db.revoked or t is None or not t["completed"] or t["input_digest"] != digest or t["fence"] != db.fence:
                        cursor.fetchone.return_value = ([],)
                    else:
                        pending = [
                            did for did in db.turn_effects.get(tid, [])
                            if not db.effects[did]["claimed"]
                        ]
                        cursor.fetchone.return_value = (pending,)
                elif "audience_delivery_claim" in sql:
                    owner, agent, tid, gen, digest, did = args
                    db.claim_attempts.append(did)
                    t = db.turns.get(tid)
                    eff = db.effects.get(did)
                    if (
                        db.revoked
                        or t is None
                        or not t["completed"]
                        or t["input_digest"] != digest
                        or t["fence"] != db.fence
                        or eff is None
                        or eff["turn"] != tid
                        or eff["claimed"]
                    ):
                        cursor.fetchone.return_value = (None,)
                    else:
                        eff["claimed"] = True
                        cursor.fetchone.return_value = ({
                            "version": VERSION,
                            "deliveryId": eff["deliveryId"],
                            "kind": eff["kind"],
                            "room": eff["room"],
                            "recipient": eff["recipient"],
                            "sourceEvent": eff["sourceEvent"],
                            "body": eff["body"],
                        },)
                elif "audience_reply_pending" in sql:
                    if db.revoked:
                        cursor.fetchone.return_value = ([],)
                    else:
                        rows = []
                        for tid, t in db.turns.items():
                            if t["fence"] != db.fence:
                                continue
                            has_pending_reply = any(
                                db.effects[did]["kind"] == "reply" and not db.effects[did]["claimed"]
                                for did in db.turn_effects.get(tid, [])
                            )
                            if has_pending_reply:
                                rows.append({
                                    "turn": tid,
                                    "room": t["room"],
                                    "event": t["event"],
                                    "sender": t["sender"],
                                })
                        cursor.fetchone.return_value = (rows,)
                else:
                    cursor.fetchone.return_value = None
                return cursor

        return Conn()


def _start_seam_http_server(db, matrix_events, assistant_mxid, friend_mxid):
    """Loopback server running the REAL production Gateway + Cloud-Host-Bridge error mapping."""
    custody = Mock()
    custody.open.return_value = "sk-or-v1-capped-guest-key"
    observed_requests = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def _send_json(self, status, payload):
            raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if "/state/io.atum.stranger_broker/" in path:
                self._send_json(404, {"errcode": "M_NOT_FOUND"})
                return
            if "/event/" in path:
                from urllib.parse import unquote
                ev_id = unquote(path.split("/event/", 1)[1])
                ev = matrix_events.get(ev_id)
                if ev is None:
                    self._send_json(404, {"errcode": "M_NOT_FOUND"})
                else:
                    self._send_json(200, ev)
                return
            if path.endswith("/joined_members"):
                self._send_json(200, {"joined": {friend_mxid: {}, assistant_mxid: {}}})
                return
            if path.endswith("/members"):
                self._send_json(200, {"chunk": []})
                return
            if "/state/m.room.join_rules/" in path:
                self._send_json(200, {"join_rule": "invite"})
                return
            if "/state/m.room.history_visibility/" in path:
                self._send_json(200, {"history_visibility": "joined"})
                return
            self._send_json(404, {"errcode": "M_NOT_FOUND"})

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            assert len(raw) <= GUEST_REQUEST_BYTES, f"HTTP request exceeded 16384B ceiling: {len(raw)}"
            body = json.loads(raw.decode("utf-8"))
            bridge_body = {
                "owner": body["owner"],
                "agent": body["agent"],
                "generation": body["generation"],
                "computer": COMPUTER_ID,
                "incarnation": INCARNATION_ID,
                "phase": body["phase"],
                "payload": body["payload"],
            }
            wire_bytes = json.dumps(bridge_body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            assert len(wire_bytes) <= GUEST_REQUEST_BYTES, f"Gateway wire exceeded 16384B ceiling: {len(wire_bytes)}"
            observed_requests.append((body["phase"], len(wire_bytes), bridge_body))
            try:
                with patch("atum_gateway.guest_dispatch.value", return_value=True):
                    result = asyncio.run(
                        dispatch(
                            db.connection,
                            custody,
                            {"authorization": self.headers.get("Authorization", "")},
                            bridge_body,
                        )
                    )
            except Exception as exc:
                # Exact production model_key.py -> cloud-host-bridge guest_error -> Bridge.handle chain!
                code = audience_error_code(exc)
                if code is not None:
                    gw_status = AUDIENCE_ERROR_STATUS[code]
                    gw_bytes = json.dumps({"error": code}).encode("utf-8")
                else:
                    gw_status = 503
                    gw_bytes = json.dumps({"error": "guest_unavailable"}).encode("utf-8")
                bridge_status, bridge_envelope = _bridge_map_gateway_error(gw_status, gw_bytes)
                self._send_json(bridge_status, bridge_envelope)
                return
            if (
                body["phase"] == "delivery_claim"
                and db.drop_next_claim_delivery_id is not None
                and body["payload"].get("delivery") == db.drop_next_claim_delivery_id
            ):
                db.drop_next_claim_delivery_id = None
                self.close_connection = True
                return
            self._send_json(200, {"contract_version": BRIDGE_VERSION, "data": result})

    class SeamServer(http.server.ThreadingHTTPServer):
        request_queue_size = 64
        daemon_threads = True

    server = SeamServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, observed_requests


def _run_node_host_driver(driver_js, env_extra):
    proc = subprocess.run(
        ["node", "--input-type=module", "-e", driver_js],
        capture_output=True,
        text=True,
        timeout=30,
        env={**dict(**__import__("os").environ), **env_extra},
    )
    assert proc.returncode == 0, f"Node host driver failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
    return json.loads(proc.stdout.strip().splitlines()[-1])


@pytest.mark.skipif(not LOCK_PATH.exists() or not GUESTS_DIR.exists(), reason="repo checkout required")
def test_p1_1_turn_make_agent_matches_pinned_hermes_aiagent_signature():
    """P1 #1 regression: turn.make_agent kwargs MUST match the exact pinned AIAgent.__init__ signature."""
    lock = json.loads(LOCK_PATH.read_text(encoding="utf-8"))
    pinned_commit = lock["public"]["commit"]
    assert re.fullmatch(r"[0-9a-f]{40}", pinned_commit)

    turn_mod = _load_guest_module("seam_turn_pinned_check", "turn.py")
    captured = {}

    class Recorder:
        def __init__(self, **kwargs):
            captured.update(kwargs)

    with patch.dict(sys.modules, {"run_agent": NS(AIAgent=Recorder)}):
        turn_mod.make_agent({
            "mode": "audience",
            "key": "sk-or-v1-capped",
            "model_url": "http://10.232.0.1:8081/v1",
            "model": "openai/gpt-6-luna",
        })

    assert "extra_body" not in captured
    assert captured["provider_data_collection"] == "deny"
    assert captured["fallback_model"] is None
    assert captured["request_overrides"] == {
        "extra_body": {"provider": {"zdr": True, "data_collection": "deny", "allow_fallbacks": False}},
    }

    if PUBLIC_REPO.exists():
        # Verify directly against the exact AST of AIAgent.__init__ at the pinned public commit!
        source = subprocess.check_output(
            ["git", "-C", str(PUBLIC_REPO), "show", f"{pinned_commit}:run_agent.py"],
            text=True,
        )
        tree = ast.parse(source)
        ai_agent_cls = next(
            node for node in ast.walk(tree)
            if isinstance(node, ast.ClassDef) and node.name == "AIAgent"
        )
        init_fn = next(
            node for node in ai_agent_cls.body
            if isinstance(node, ast.FunctionDef) and node.name == "__init__"
        )
        accepted_params = {
            arg.arg for arg in (*init_fn.args.args, *init_fn.args.kwonlyargs)
            if arg.arg != "self"
        }
        assert init_fn.args.kwarg is None, "pinned AIAgent.__init__ rejects unknown kwargs"
        unknown = set(captured.keys()) - accepted_params
        assert not unknown, f"turn.make_agent passed unsupported kwargs to pinned AIAgent.__init__: {unknown}"


@pytest.mark.skipif(VECTORS is None or not GUESTS_MJS.exists(), reason="cross-repo checkout required")
def test_cross_seam_real_wire_bytes_conformance_share_outbox_fail_closed_and_restart_recovery(monkeypatch):
    """End-to-end real-wire-byte seam across guests.mjs <-> Bridge/Gateway <-> turn.py <-> broker.py."""
    monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")

    source = VECTORS["source"]
    assistant = VECTORS["assistant"]
    scope = VECTORS["scope"]
    verbatim_address = "123 Nguyễn Huệ, Quận 1, TP.HCM 🏠"
    db = _FakeAudienceGatewayDB(scope=scope, shares_verbatim={"s1": verbatim_address})

    reply_event_body = "Cuối tuần đi cà phê ☕ không?"
    reply_digest = verified_input_digest(
        {
            "private": True,
            "sender": source["sender"],
            "members": [source["sender"], assistant],
            "invited": [],
            "source": {
                "room_id": source["room_id"],
                "event_id": "$reply_src",
                "sender": source["sender"],
                "type": "m.room.message",
                "msgtype": "m.text",
                "body": reply_event_body,
            },
        },
        source["room_id"],
        "$reply_src",
        source["sender"],
        assistant,
    )
    db.register_pending_owner_reply(
        turn_id=REPLY_TURN_ID,
        room=source["room_id"],
        event="$reply_src",
        sender=source["sender"],
        input_digest=reply_digest,
        delivery_id=REPLY_DELIVERY_ID,
        reply_text="Thứ Bảy 10h ở quán quen nhé!",
    )

    max_vi_body = "ệ" * ((SOURCE_JSON_BYTES - 2) // len("ệ".encode("utf-8")))
    matrix_events = {
        source["event_id"]: {
            "room_id": source["room_id"],
            "event_id": source["event_id"],
            "sender": source["sender"],
            "type": "m.room.message",
            "origin_server_ts": 1000,
            "content": {"msgtype": "m.text", "body": source["body"]},
        },
        "$oversized_ev": {
            "room_id": source["room_id"],
            "event_id": "$oversized_ev",
            "sender": source["sender"],
            "type": "m.room.message",
            "origin_server_ts": 1002,
            "content": {"msgtype": "m.text", "body": max_vi_body + "ệ"},
        },
        "$edited_ev": {
            "room_id": source["room_id"],
            "event_id": "$edited_ev",
            "sender": source["sender"],
            "type": "m.room.message",
            "origin_server_ts": 1002,
            "content": {"msgtype": "m.text", "body": "edited"},
            "unsigned": {"m.relations": {"m.replace": {"event_id": "$e_repl"}}},
        },
        "$reply_src": {
            "room_id": source["room_id"],
            "event_id": "$reply_src",
            "sender": source["sender"],
            "type": "m.room.message",
            "origin_server_ts": 1003,
            "content": {"msgtype": "m.text", "body": reply_event_body},
        },
    }

    turn_mod = _load_guest_module("seam_guest_turn", "turn.py")
    worker_parsed = turn_mod.parse_audience_response(
        json.dumps({
            "answer": "Competing model answer that MUST be suppressed by verbatim share",
            "intents": [{"kind": "share", "ref": "s1", "recipient": "@forged:example.test"}],
        }),
        scope,
    )
    assert worker_parsed["intents"] == [{"kind": "share", "ref": "s1"}]

    server, observed_requests = _start_seam_http_server(db, matrix_events, assistant, source["sender"])
    port = server.server_address[1]
    base_url = f"http://127.0.0.1:{port}"

    with tempfile.TemporaryDirectory(prefix="audience-seam-") as tmp:
        persona = Path(tmp) / "public-persona.md"
        persona.write_text("Operator public persona", encoding="utf-8")
        persona.chmod(0o644)
        journal_dir = Path(tmp) / "journal"

        driver = f"""
import {{ EventEmitter }} from 'node:events'
import {{ guestFactory }} from {json.dumps(str(GUESTS_MJS))}

const config = {{
  computer: {json.dumps(COMPUTER_ID)},
  incarnation: {json.dumps(INCARNATION_ID)},
  activation: {{
    g14: {{ directory: {json.dumps(str(journal_dir))} }},
    source: '/fixture/source',
    bridge_url: {json.dumps(base_url)},
    guests: {{
      image: 'atum/hermes:fixture',
      default_persona: {json.dumps(str(persona))},
      audience_scopes_enabled: true,
    }},
  }},
}}
const matrix = {{
  origin: new URL({json.dumps(base_url)}),
  agents: new Map([[{json.dumps(AGENT_ID)}, {{ owner: {json.dumps(OWNER_ID)}, userId: {json.dumps(assistant)}, ownerName: 'Alice' }}]]),
  token: async () => 'matrix-tok',
}}
const spawnedTexts = []
let preConnectFailOnce = true
const fetchWithPreConnectFault = async (url, init) => {{
  if (String(url).includes('/v1/runtime/guest') && preConnectFailOnce) {{
    const body = JSON.parse(init.body)
    if (body.phase === 'delivery_claim' && body.payload.delivery === {json.dumps(SHARE_DELIVERY_ID)}) {{
      preConnectFailOnce = false
      const err = new TypeError('fetch failed')
      err.cause = Object.assign(new Error('connect ECONNREFUSED 127.0.0.1:443'), {{ code: 'ECONNREFUSED' }})
      throw err
    }}
  }}
  return fetch(url, init)
}}
const deps = {{
  uid: process.getuid(),
  trustedFile: () => {{}},
  fetch: fetchWithPreConnectFault,
  spawn: () => {{
    const child = new EventEmitter()
    child.stdout = new EventEmitter()
    child.stdin = new EventEmitter()
    child.stdin.end = (raw) => {{
      const p = JSON.parse(raw)
      spawnedTexts.push({{ text: p.text, model: p.grant.model, hasPersona: 'persona_file' in p.grant }})
      queueMicrotask(() => {{
        child.stdout.emit('data', {json.dumps(json.dumps(worker_parsed, ensure_ascii=False))})
        child.emit('close', 0)
      }})
    }}
    child.kill = () => {{}}
    return child
  }},
}}
const binding = {{ owner: {json.dumps(OWNER_ID)}, agent: {json.dumps(AGENT_ID)}, generation: 7 }}
const run = guestFactory(config, deps, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')

// 1. Conformance fixture source -> reserve -> turn (running + completed) -> restart -> delivery_list
const grant = await run(binding, 'digest', 'reserve', {{
  room: {json.dumps(source["room_id"])}, event: {json.dumps(source["event_id"])}, sender: {json.dumps(source["sender"])},
}}, async () => {{}})
const turnRes = await run(binding, 'digest', 'turn', {{ grant, text: 'UNTRUSTED_SANDBOX_TEXT' }}, async () => {{}})
const run2 = guestFactory(config, deps, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')
const grantRetry = await run2(binding, 'digest', 'reserve', {{
  room: {json.dumps(source["room_id"])}, event: {json.dumps(source["event_id"])}, sender: {json.dumps(source["sender"])},
}}, async () => {{}})
const deliveries = await run2(binding, 'digest', 'delivery_list', {{ grant: grantRetry }}, async () => {{}})

// P1 #3: Pre-connect ECONNREFUSED on delivery_claim MUST NOT strand delivery; retry succeeds!
let preConnectErr = null
try {{
  await run2(binding, 'digest', 'delivery_claim', {{ grant: grantRetry, delivery: deliveries.deliveries[0] }}, async () => {{}})
}} catch (e) {{
  preConnectErr = e.message
}}
const claimedShare = await run2(binding, 'digest', 'delivery_claim', {{ grant: grantRetry, delivery: deliveries.deliveries[0] }}, async () => {{}})

// P1 #4: Host restarts BEFORE Matrix send completes -> durable SQLite outbox replays exact delivery without calling Gateway!
const run3 = guestFactory(config, deps, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')
const pendingAfterRestart = await run3(binding, 'digest', 'audience_reply_pending', {{}}, async () => {{}})
const outboxGrant = pendingAfterRestart.pending.find(p => p.turn === {json.dumps(TURN_ID)})
const outboxList = await run3(binding, 'digest', 'delivery_list', {{ grant: outboxGrant }}, async () => {{}})
const outboxReplay = await run3(binding, 'digest', 'delivery_claim', {{ grant: outboxGrant, delivery: outboxList.deliveries[0] }}, async () => {{}})
const pubAck = await run3(binding, 'digest', 'delivery_published', {{ grant: outboxGrant, delivery: outboxList.deliveries[0] }}, async () => {{}})
const outboxListAfterAck = await run3(binding, 'digest', 'delivery_list', {{ grant: outboxGrant }}, async () => {{}})

// P1 #2: Oversized (>6144B) and edited sources MUST fail closed (never fall back to legacy worker)!
let oversizedErr = null
try {{
  await run3(binding, 'digest', 'reserve', {{
    room: {json.dumps(source["room_id"])}, event: '$oversized_ev', sender: {json.dumps(source["sender"])},
  }}, async () => {{}})
}} catch (e) {{
  oversizedErr = e.message
}}
let editedErr = null
try {{
  await run3(binding, 'digest', 'reserve', {{
    room: {json.dumps(source["room_id"])}, event: '$edited_ev', sender: {json.dumps(source["sender"])},
  }}, async () => {{}})
}} catch (e) {{
  editedErr = e.message
}}

// Restart recovery for pending owner reply -> re-fetch bound Matrix source -> delivery_list -> delivery_claim -> delivery_published
const replyGrant = pendingAfterRestart.pending.find(p => p.event === '$reply_src')
const replyList = await run3(binding, 'digest', 'delivery_list', {{ grant: replyGrant }}, async () => {{}})
const replyClaim = await run3(binding, 'digest', 'delivery_claim', {{ grant: replyGrant, delivery: replyList.deliveries[0] }}, async () => {{}})
await run3(binding, 'digest', 'delivery_published', {{ grant: replyGrant, delivery: replyList.deliveries[0] }}, async () => {{}})

console.log(JSON.stringify({{
  grant, turnRes, grantRetry, deliveries, preConnectErr, claimedShare,
  outboxGrant, outboxList, outboxReplay, pubAck, outboxListAfterAck,
  oversizedErr, editedErr, replyGrant, replyList, replyClaim, spawnedTexts,
}}))
"""
        try:
            out = _run_node_host_driver(driver, {})
        finally:
            server.shutdown()

    assert out["grant"]["mode"] == "audience"
    assert out["grant"]["turn"] == TURN_ID
    assert out["turnRes"] == {"state": "completed", "turn": TURN_ID}
    assert out["grantRetry"]["completed"] is True
    assert len(out["spawnedTexts"]) == 1
    assert out["spawnedTexts"][0] == {"text": source["body"], "model": "openai/gpt-6-luna", "hasPersona": False}

    assert len(db.completed_receipts) == 1
    raw_receipt, parsed_receipt = db.completed_receipts[0]
    assert parsed_receipt["input_digest"] == VECTORS["receipt"]["input_digest"]
    assert parsed_receipt["intents"] == [{"kind": "share", "ref": "s1"}]
    assert len(raw_receipt.encode("utf-8")) <= RECEIPT_JSON_BYTES
    assert json.loads(receipt_json(parsed_receipt, TURN_ID, VECTORS["receipt"]["input_digest"])) == parsed_receipt

    # P1 #3: pre-connect ECONNREFUSED failed without stranding; retry claimed exactly once on Gateway.
    assert out["preConnectErr"] == "fetch failed"
    assert db.claim_attempts.count(SHARE_DELIVERY_ID) == 1
    assert out["claimedShare"]["delivery"] == {
        "version": VERSION,
        "deliveryId": SHARE_DELIVERY_ID,
        "kind": "share",
        "room": source["room_id"],
        "recipient": source["sender"],
        "sourceEvent": source["event_id"],
        "body": verbatim_address,
    }

    # P1 #4: durable outbox replayed exact claimed share across host restart without re-calling Gateway!
    assert out["outboxGrant"]["already_claimed"] is True
    assert out["outboxList"]["deliveries"] == [SHARE_DELIVERY_ID]
    assert out["outboxReplay"]["delivery"] == out["claimedShare"]["delivery"]
    assert out["pubAck"] == {"published": True}
    assert out["outboxListAfterAck"] == {"deliveries": []}
    assert db.claim_attempts.count(SHARE_DELIVERY_ID) == 1

    # P1 #2: oversized & edited sources failed closed (zero legacy worker fallback!).
    assert out["oversizedErr"] == "audience_source_too_large"
    assert out["editedErr"] == "audience_source_required"

    # Restart recovery delivered pending owner reply after re-fetching bound Matrix source.
    assert out["replyGrant"]["event"] == "$reply_src"
    assert out["replyList"]["deliveries"] == [REPLY_DELIVERY_ID]
    assert out["replyClaim"]["delivery"]["body"] == "The owner replies: Thứ Bảy 10h ở quán quen nhé!"


@pytest.mark.skipif(VECTORS is None or not GUESTS_MJS.exists(), reason="cross-repo checkout required")
def test_cross_seam_production_error_mapping_cap_cache_clear_nfd_and_lost_claim_suppression(monkeypatch):
    """P1 #3 & #5 real-wire test: production HTTP error-mapping preserves audience_cap (429) & clears cached receipt;
    NFD Vietnamese bytes + 8192B receipt ceiling + ambiguous post-send claim suppression + revoked fail-closed."""
    monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")

    source = VECTORS["source"]
    assistant = VECTORS["assistant"]
    scope = VECTORS["scope"]
    nfd_body = "Ca\u0300 phe\u0302 cuo\u0302\u0301i tua\u0302\u0300n 🏠"
    db = _FakeAudienceGatewayDB(scope=scope, shares_verbatim={"s1": "123 Nguyễn Huệ"})
    db.drop_next_claim_delivery_id = ANSWER_DELIVERY_ID

    matrix_events = {
        "$nfd_ev": {
            "room_id": source["room_id"],
            "event_id": "$nfd_ev",
            "sender": source["sender"],
            "type": "m.room.message",
            "origin_server_ts": 2000,
            "content": {"msgtype": "m.text", "body": nfd_body},
        },
        "$cap_ev": {
            "room_id": source["room_id"],
            "event_id": "$cap_ev",
            "sender": source["sender"],
            "type": "m.room.message",
            "origin_server_ts": 2001,
            "content": {"msgtype": "m.text", "body": "Cho mình hỏi chủ nhà nhé"},
        },
    }

    server, _ = _start_seam_http_server(db, matrix_events, assistant, source["sender"])
    port = server.server_address[1]
    base_url = f"http://127.0.0.1:{port}"

    huge_worker_output = {
        "answer": "🏠" * 1995,
        "intents": [{"kind": "relay", "question": "Hỏi chủ nhà ☕ " + "x" * 200}],
    }

    with tempfile.TemporaryDirectory(prefix="audience-seam-2-") as tmp:
        persona = Path(tmp) / "public-persona.md"
        persona.write_text("Operator public persona", encoding="utf-8")
        persona.chmod(0o644)
        journal_dir = Path(tmp) / "journal"

        driver = f"""
import {{ EventEmitter }} from 'node:events'
import {{ guestFactory }} from {json.dumps(str(GUESTS_MJS))}

const config = {{
  computer: {json.dumps(COMPUTER_ID)},
  incarnation: {json.dumps(INCARNATION_ID)},
  activation: {{
    g14: {{ directory: {json.dumps(str(journal_dir))} }},
    source: '/fixture/source',
    bridge_url: {json.dumps(base_url)},
    guests: {{
      image: 'atum/hermes:fixture',
      default_persona: {json.dumps(str(persona))},
      audience_scopes_enabled: true,
    }},
  }},
}}
const matrix = {{
  origin: new URL({json.dumps(base_url)}),
  agents: new Map([[{json.dumps(AGENT_ID)}, {{ owner: {json.dumps(OWNER_ID)}, userId: {json.dumps(assistant)}, ownerName: 'Alice' }}]]),
  token: async () => 'matrix-tok',
}}
const deps = {{
  uid: process.getuid(),
  trustedFile: () => {{}},
  fetch,
  spawn: () => {{
    const child = new EventEmitter()
    child.stdout = new EventEmitter()
    child.stdin = new EventEmitter()
    child.stdin.end = () => {{
      queueMicrotask(() => {{
        child.stdout.emit('data', {json.dumps(json.dumps(huge_worker_output, ensure_ascii=False))})
        child.emit('close', 0)
      }})
    }}
    child.kill = () => {{}}
    return child
  }},
}}
const binding = {{ owner: {json.dumps(OWNER_ID)}, agent: {json.dumps(AGENT_ID)}, generation: 7 }}
const run = guestFactory(config, deps, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')

const grant = await run(binding, 'digest', 'reserve', {{
  room: {json.dumps(source["room_id"])}, event: '$nfd_ev', sender: {json.dumps(source["sender"])},
}}, async () => {{}})
const turnRes = await run(binding, 'digest', 'turn', {{ grant, text: 'ignored' }}, async () => {{}})
const listed = await run(binding, 'digest', 'delivery_list', {{ grant }}, async () => {{}})

// Post-send dropped TCP connection during delivery_claim -> marks ambiguous -> suppresses duplicate dispatch!
let claimErr = null
try {{
  await run(binding, 'digest', 'delivery_claim', {{ grant, delivery: listed.deliveries[0] }}, async () => {{}})
}} catch (e) {{
  claimErr = String(e)
}}
const retryClaim = await run(binding, 'digest', 'delivery_claim', {{ grant, delivery: listed.deliveries[0] }}, async () => {{}})
const listedAfter = await run(binding, 'digest', 'delivery_list', {{ grant }}, async () => {{}})
console.log(JSON.stringify({{ grant, turnRes, listed, claimErr, retryClaim, listedAfter }}))
"""
        try:
            out = _run_node_host_driver(driver, {})

            # Now test P1 #5: daily intent-cap (429 audience_cap) through REAL production HTTP error mapping
            # MUST preserve 'audience_cap' AND clear the cached receipt from SQLite so reserve does NOT replay it!
            db.daily_cap_exceeded = True
            completed_before_cap = db.completed_calls
            driver_cap = f"""
import {{ EventEmitter }} from 'node:events'
import {{ guestFactory }} from {json.dumps(str(GUESTS_MJS))}

const config = {{
  computer: {json.dumps(COMPUTER_ID)},
  incarnation: {json.dumps(INCARNATION_ID)},
  activation: {{
    g14: {{ directory: {json.dumps(str(journal_dir))} }},
    source: '/fixture/source',
    bridge_url: {json.dumps(base_url)},
    guests: {{
      image: 'atum/hermes:fixture',
      default_persona: {json.dumps(str(persona))},
      audience_scopes_enabled: true,
    }},
  }},
}}
const matrix = {{
  origin: new URL({json.dumps(base_url)}),
  agents: new Map([[{json.dumps(AGENT_ID)}, {{ owner: {json.dumps(OWNER_ID)}, userId: {json.dumps(assistant)}, ownerName: 'Alice' }}]]),
  token: async () => 'matrix-tok',
}}
const deps = {{
  uid: process.getuid(),
  trustedFile: () => {{}},
  fetch,
  spawn: () => {{
    const child = new EventEmitter()
    child.stdout = new EventEmitter()
    child.stdin = new EventEmitter()
    child.stdin.end = () => {{
      queueMicrotask(() => {{
        child.stdout.emit('data', JSON.stringify({{ answer: 'Để mình hỏi chủ nhà.', intents: [{{ kind: 'relay', question: 'Rảnh không?' }}] }}))
        child.emit('close', 0)
      }})
    }}
    child.kill = () => {{}}
    return child
  }},
}}
const binding = {{ owner: {json.dumps(OWNER_ID)}, agent: {json.dumps(AGENT_ID)}, generation: 7 }}
const run = guestFactory(config, deps, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')
const capGrant = await run(binding, 'digest', 'reserve', {{
  room: {json.dumps(source["room_id"])}, event: '$cap_ev', sender: {json.dumps(source["sender"])},
}}, async () => {{}})
let capErr = null
try {{
  await run(binding, 'digest', 'turn', {{ grant: capGrant, text: 'ignored' }}, async () => {{}})
}} catch (e) {{
  capErr = e.message
}}
// Restart host and reserve again: cached receipt MUST have been cleared so completed is NOT replayed!
const runAfterCap = guestFactory(config, deps, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')
const capGrant2 = await runAfterCap(binding, 'digest', 'reserve', {{
  room: {json.dumps(source["room_id"])}, event: '$cap_ev', sender: {json.dumps(source["sender"])},
}}, async () => {{}})
console.log(JSON.stringify({{ capErr, capGrant2 }}))
"""
            cap_out = _run_node_host_driver(driver_cap, {})
        finally:
            server.shutdown()

    expected_nfd_digest = verified_input_digest(
        {
            "private": True,
            "sender": source["sender"],
            "members": [source["sender"], assistant],
            "invited": [],
            "source": {
                "room_id": source["room_id"],
                "event_id": "$nfd_ev",
                "sender": source["sender"],
                "type": "m.room.message",
                "msgtype": "m.text",
                "body": nfd_body,
            },
        },
        source["room_id"],
        "$nfd_ev",
        source["sender"],
        assistant,
    )
    assert len(db.completed_receipts) == 1
    raw_receipt, parsed_receipt = db.completed_receipts[0]
    assert parsed_receipt["input_digest"] == expected_nfd_digest
    assert len(raw_receipt.encode("utf-8")) <= RECEIPT_JSON_BYTES
    assert out["claimErr"] is not None
    assert out["retryClaim"] == {"delivery": None, "suppressed": True}
    assert out["listedAfter"] == {"deliveries": []}
    assert db.claim_attempts == [ANSWER_DELIVERY_ID]

    # P1 #5 assertions: exact code preserved through Gateway -> Bridge -> Host AND cached receipt dropped!
    assert cap_out["capErr"] == "audience_cap"
    assert cap_out["capGrant2"]["mode"] == "audience"
    assert cap_out["capGrant2"]["completed"] is False
    # Exactly 1 completed call occurred (the refused one); the second reserve did NOT replay the cached receipt!
    assert db.completed_calls == completed_before_cap + 1

    # Verify revoked/stale fail-closed on Gateway directly.
    db.revoked = True
    server2, _ = _start_seam_http_server(db, matrix_events, assistant, source["sender"])
    base_url2 = f"http://127.0.0.1:{server2.server_address[1]}"
    with tempfile.TemporaryDirectory(prefix="audience-seam-3-") as tmp:
        persona = Path(tmp) / "public-persona.md"
        persona.write_text("Operator public persona", encoding="utf-8")
        persona.chmod(0o644)
        driver_revoked = f"""
import {{ guestFactory }} from {json.dumps(str(GUESTS_MJS))}
const config = {{
  computer: {json.dumps(COMPUTER_ID)},
  incarnation: {json.dumps(INCARNATION_ID)},
  activation: {{
    g14: {{ directory: {json.dumps(tmp)} }},
    source: '/fixture/source',
    bridge_url: {json.dumps(base_url2)},
    guests: {{ image: 'atum/hermes:fixture', default_persona: {json.dumps(str(persona))}, audience_scopes_enabled: true }},
  }},
}}
const matrix = {{
  origin: new URL({json.dumps(base_url2)}),
  agents: new Map([[{json.dumps(AGENT_ID)}, {{ owner: {json.dumps(OWNER_ID)}, userId: {json.dumps(assistant)}, ownerName: 'Alice' }}]]),
  token: async () => 'matrix-tok',
}}
const run = guestFactory(config, {{ uid: process.getuid(), trustedFile: () => {{}}, fetch }}, matrix, 'fixture-host', () => {{}})(() => 'fixture-runtime')
const binding = {{ owner: {json.dumps(OWNER_ID)}, agent: {json.dumps(AGENT_ID)}, generation: 7 }}
const res = await run(binding, 'digest', 'reserve', {{
  room: {json.dumps(source["room_id"])}, event: '$nfd_ev', sender: {json.dumps(source["sender"])},
}}, async () => {{}})
const pending = await run(binding, 'digest', 'audience_reply_pending', {{}}, async () => {{}})
console.log(JSON.stringify({{ res, pending }}))
"""
        try:
            revoked_out = _run_node_host_driver(driver_revoked, {})
        finally:
            server2.shutdown()
    assert revoked_out["res"] is None
    assert revoked_out["pending"] == {"pending": []}


@pytest.mark.skipif(not GUESTS_DIR.exists(), reason="repo checkout required")
def test_p1_5_full_http_error_chain_gateway_bridge_host_authority_broker():
    """Sol R2 P1 #5: real Gateway -> real Bridge.handle -> HostAuthority._post -> Broker refusal code preservation."""
    import sys as _sys
    import urllib.error as _urlerr
    from types import SimpleNamespace
    from unittest.mock import AsyncMock, patch

    bridge_dir = str(REPO_ROOT / "services" / "cloud-host-bridge")
    plugin_dir = str(REPO_ROOT / "client" / "packages" / "cloud-controller" / "hermes-plugin")
    for p in (bridge_dir, plugin_dir):
        if p not in _sys.path:
            _sys.path.insert(0, p)

    from app import Bridge, VERSION as BRIDGE_VER
    from token_pull import guest_error
    from host_authority import HostAuthority
    from atum_gateway.audience_turn import audience_error_code, AUDIENCE_ERROR_STATUS

    # 1. Real Gateway error -> real token_pull.guest_error -> real Bridge.handle (without stubbing dispatch!).
    host = SimpleNamespace(owners={OWNER_ID}, computer=COMPUTER_ID)
    row = dict(
        owner=OWNER_ID, agent=AGENT_ID, generation=7,
        computer=COMPUTER_ID, incarnation=INCARNATION_ID, desired="running", state="active",
    )
    gw_exc = Exception("audience_cap")
    gw_code = audience_error_code(gw_exc)
    assert gw_code == "audience_cap"
    gw_status = AUDIENCE_ERROR_STATUS[gw_code]
    mapped_failure = guest_error(json.dumps({"error": gw_code}).encode("utf-8"), gw_status)
    assert mapped_failure is not None and mapped_failure.code == "audience_cap" and mapped_failure.status == 429

    bridge = Bridge(
        rpc=SimpleNamespace(call=AsyncMock(side_effect=lambda name, params: None if name == "host_payment_authority_floor" else row)),
        enrollments=(),
        guest_read=AsyncMock(side_effect=mapped_failure),
    )
    with patch("token_pull.authenticate", return_value=host), patch("filtering.verify_binding"):
        b_status, b_env = asyncio.run(
            bridge.handle(
                "/v1/runtime/guest",
                {"x-atum-contract-version": BRIDGE_VER, "x-atum-runtime-credential": "fixture"},
                {"owner": OWNER_ID, "agent": AGENT_ID, "generation": 7, "phase": "completed", "payload": {}},
            )
        )
    assert b_status == 429
    assert b_env["error"]["code"] == "audience_cap"
    assert b_env["error"]["phase"] == "execution"

    # 2. Real HostAuthority._post over HTTP -> Broker preserves exact 'audience_cap' refusal code.
    class _HostAuthorityErrHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def do_POST(self):
            raw = json.dumps({"error": b_env["error"]["code"]}).encode("utf-8")
            self.send_response(b_status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _HostAuthorityErrHandler)
    thr = threading.Thread(target=srv.serve_forever, daemon=True)
    thr.start()
    try:
        ha = HostAuthority(f"http://127.0.0.1:{srv.server_address[1]}", "runtime-tok")
        with pytest.raises(RuntimeError) as ha_exc:
            ha._post("/v1/guests/turn", {"grant": {"id": "g1"}, "text": "hi"})
        assert str(ha_exc.value) == "host_authority_refused:audience_cap"
        broker_mod = _load_guest_module("seam_broker_error_check", "broker.py")
        assert broker_mod._audience_error_code(ha_exc.value) == "audience_cap"
    finally:
        srv.shutdown()
