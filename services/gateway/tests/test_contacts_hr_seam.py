"""Cross-language real-wire seam tests for Wave H-R + G-R (§6.6, HR-1..HR-7).

Drives the REAL Node 24 host (`client/packages/cloud-sandbox/host/activation/guests.mjs`),
the REAL Cloud Host Bridge error mapper (`services/cloud-host-bridge/token_pull.py` + `app.py`),
and the REAL FastAPI ASGI Gateway (`atum_gateway.model_key.application` -> `guest_dispatch.dispatch`
-> `guest_authority.GuestAuthority` -> `audience_turn`) over real HTTP headers and compact UTF-8 JSON bytes.
"""
import asyncio
from contextlib import nullcontext
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
from types import SimpleNamespace
from unittest.mock import Mock, patch
from urllib.parse import unquote

import httpx
import pytest

from atum_gateway.audience_turn import VERSION as AUDIENCE_VERSION
from atum_gateway.model_key import VERSION as BRIDGE_VERSION, application


_PARENTS = Path(__file__).resolve().parents
REPO_ROOT = _PARENTS[3] if len(_PARENTS) > 3 else Path("/")
GUESTS_MJS = REPO_ROOT / "client/packages/cloud-sandbox/host/activation/guests.mjs"
BRIDGE_DIR = REPO_ROOT / "services/cloud-host-bridge"
HAS_CROSS_REPO_NODE = GUESTS_MJS.is_file() and BRIDGE_DIR.is_dir() and (
    Path("/opt/homebrew/Cellar/node@24/24.21.0/bin/node").is_file() or shutil.which("node") is not None
)

OWNER_ID = "06430000-0000-4000-8000-000000000001"
AGENT_ID = "06430000-0000-4000-8000-000000000002"
COMPUTER_ID = "06430000-0000-4000-8000-000000000003"
INCARNATION_ID = "06430000-0000-4000-8000-000000000004"
ASSISTANT_MXID = "@agent:seam.test"
ALLOWED_FORWARD_HEADERS = {
    "authorization",
    "x-atum-runtime-credential",
    "x-atum-computer",
    "x-atum-incarnation",
    "x-atum-stranger-public-bio-enforced",
}


def _find_node24() -> str:
    preferred = Path("/opt/homebrew/Cellar/node@24/24.21.0/bin/node")
    if preferred.is_file():
        return str(preferred)
    node = shutil.which("node")
    assert node, "node binary is required for HR cross-boundary seam test"
    return node


def _bridge_map_gateway_error(gw_status: int, gw_body_bytes: bytes):
    if str(BRIDGE_DIR) not in sys.path:
        sys.path.insert(0, str(BRIDGE_DIR))
    from app import Bridge
    from errors import Failure
    from token_pull import guest_error

    failure = guest_error(gw_body_bytes, gw_status) or Failure("authority_unavailable", 503)
    bridge = Bridge(rpc=SimpleNamespace(), enrollments=())

    async def _run():
        with patch.object(bridge, "dispatch", side_effect=failure):
            return await bridge.handle("/v1/runtime/guest", {"x-atum-contract-version": BRIDGE_VERSION}, {})

    return asyncio.run(_run())


class _HRSeamDB:
    """In-memory SQL adapter faithfully modeling guest_contacts, audience_scope_compile, and stranger_sessions."""

    def __init__(self):
        self.guest_rooms = {
            ("!reach:seam.test", "@reach:seam.test"): ("contact-reach", 1),
            ("!promoted:seam.test", "@promoted:seam.test"): ("contact-promoted", 2),
            ("!plain:seam.test", "@plain:seam.test"): ("contact-plain", 1),
        }
        self.stranger_sessions = {
            ("!stranger:seam.test", "@stranger:seam.test"): {
                "session": "sess-stranger-1",
                "revision": 1,
                "state": "active",
                "public_bio": "Public bio only",
            },
            ("!stranger-pending:seam.test", "@pending:seam.test"): {
                "session": "sess-stranger-pending",
                "revision": 1,
                "state": "pending_approval",
                "public_bio": "Public bio only",
                "public_greeting": "Waiting for owner approval",
            },
            # Old promoted room still carries historical broker state and promoted_guest session row.
            ("!promoted:seam.test", "@promoted:seam.test"): {
                "session": "sess-promoted-old",
                "revision": 1,
                "state": "promoted_guest",
                "public_bio": "Stale stranger bio that must never be used",
            },
        }
        self.owner_has_friends_scope = True
        self.guest_events = {}
        self.audience_turns = {}
        self.queries = []
        self.turn_counter = 0

    def reset_trace(self):
        self.queries.clear()

    def connect(self):
        db = self

        class Conn:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def transaction(self):
                return nullcontext()

            def execute(self, sql, params=()):
                db.queries.append((sql, params))

                class Cursor:
                    def __init__(self, rows):
                        self._rows = rows

                    def fetchone(self):
                        return self._rows[0] if self._rows else None

                    def fetchall(self):
                        return self._rows

                if "host_model_key_check" in sql:
                    return Cursor([(True,)])
                if "pg_advisory_xact_lock_shared" in sql:
                    return Cursor([(None,)])
                if "guest_contact_lock_for_turn" in sql:
                    _owner, _agent, sender, room = params
                    found = db.guest_rooms.get((room, sender))
                    return Cursor([found] if found else [])
                if "select key_hash,sealed_key,guest_model" in sql:
                    if "audience_type='stranger_pool'" in sql:
                        return Cursor([("stranger-key-hash", "sealed-stranger-key", "openai/gpt-6-luna")])
                    if "audience_type='guest'" in sql:
                        return Cursor([("guest-key-hash", "sealed-guest-key", "openai/gpt-6-luna")])
                    raise AssertionError(f"unexpected key lookup: {sql}")
                if "select state,atum.guest_usage_ceiling" in sql or "select state,atum.stranger_usage_ceiling" in sql:
                    return Cursor([({"final": False, "applied_limit": 500_000, "settled": 0}, 1_000_000)])
                if "guest_usage_ceiling" in sql:
                    return Cursor([(1_000_000,)])
                if "stranger_usage_ceiling" in sql:
                    return Cursor([(1_000_000,)])
                if "from atum_private.hermes_usage_keys" in sql:
                    return Cursor([({"final": False, "applied_limit": 500_000, "settled": 0},)])
                if "select state from atum_private.guest_events" in sql:
                    row = db.guest_events.get(params)
                    return Cursor([(row["state"],)] if row else [])
                if "insert into atum_private.guest_events" in sql:
                    if params not in db.guest_events:
                        db.guest_events[params] = {"state": "reserved", "result": None, "publication": None}
                    return Cursor([(params[2],)])
                if "select state,result,publication from atum_private.guest_events" in sql:
                    row = db.guest_events.get(params)
                    return Cursor([(row["state"], row["result"], row["publication"])] if row else [])
                if "select state,result,publication,lease_until > clock_timestamp()" in sql:
                    row = db.guest_events.get(params)
                    return Cursor([(row["state"], row["result"], row["publication"], False)] if row else [])
                if "update atum_private.guest_events set state='running'" in sql:
                    db.guest_events[params]["state"] = "running"
                    return Cursor([])
                if "update atum_private.guest_events set state='completed'" in sql:
                    answer, pub_json, *key = params
                    db.guest_events[tuple(key)].update(state="completed", result=answer, publication=json.loads(pub_json))
                    return Cursor([])
                if "select exists(select 1 from atum_private.guest_contacts" in sql:
                    contact_id, _owner, _agent, revision, room, sender = params
                    ok = db.guest_rooms.get((room, sender)) == (contact_id, revision)
                    return Cursor([(ok,)])
                if "audience_scope_compile" in sql:
                    if not db.owner_has_friends_scope:
                        return Cursor([(None,)])
                    _owner, _agent, room, event, sender, _assistant, _gen, _kh, digest = params
                    db.turn_counter += 1
                    tid = f"06430000-0000-4000-8000-{db.turn_counter:012d}"
                    db.audience_turns[tid] = {"digest": digest, "state": "reserved"}
                    return Cursor([(
                        {
                            "turn": tid,
                            "input_digest": digest,
                            "completed": False,
                            "owner_name": "Alice",
                            "scope": {
                                "version": AUDIENCE_VERSION,
                                "audience": "friends",
                                "scope_revision": 1,
                                "scope_fence": 3,
                                "public_card": "Alice public card",
                                "friends_context": "Friends-only context",
                                "shares": [],
                                "skills": ["relay"],
                            },
                        },
                    )])
                if "audience_turn_running" in sql:
                    return Cursor([({"state": "running"},)])
                if "audience_turn_check" in sql:
                    return Cursor([(True,)])
                if "audience_turn_complete" in sql:
                    return Cursor([({"state": "completed"},)])
                if "stranger_turn_admit" in sql:
                    _owner, _agent, room, sender, event = params
                    sess = db.stranger_sessions.get((room, sender))
                    if not sess or sess["state"] == "promoted_guest":
                        return Cursor([(None,)])
                    if sess["state"] == "pending_approval":
                        return Cursor([(
                            {
                                "mode": "stranger",
                                "status": "pending_approval",
                                "session": sess["session"],
                                "revision": sess["revision"],
                                "room": room,
                                "event": event,
                                "sender": sender,
                                "owner_name": "Alice",
                                "public_greeting": sess["public_greeting"],
                            },
                        )])
                    return Cursor([(
                        {
                            "mode": "stranger",
                            "status": "admitted",
                            "session": sess["session"],
                            "revision": sess["revision"],
                            "room": room,
                            "event": event,
                            "sender": sender,
                            "state": "reserved",
                            "duplicate": False,
                            "public_bio": sess["public_bio"],
                            "owner_name": "Alice",
                            "daily_turns_limit": 5,
                            "daily_turns_used": 1,
                        },
                    )])
                if "stranger_turn_check" in sql:
                    return Cursor([(True,)])
                if "stranger_turn_complete" in sql:
                    phase = params[5]
                    return Cursor([({"state": phase, "answer": params[6]},)])
                raise AssertionError(f"unexpected SQL in HR seam DB: {sql}")

        return Conn()


def _start_hr_seam_server(db: _HRSeamDB, custody: Mock, rooms: dict, events: dict):
    gw_app = application("postgresql://seam-fixture", custody)
    observed = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            return

        def _send_json(self, status: int, obj):
            body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            path = self.path.split("?", 1)[0]
            if path.startswith("/_matrix/client/v3/rooms/"):
                rest = path[len("/_matrix/client/v3/rooms/"):]
                room_enc, tail = rest.split("/", 1)
                room_id = unquote(room_enc)
                meta = rooms[room_id]
                if tail == "state/io.atum.stranger_broker/":
                    if meta["broker"]:
                        return self._send_json(
                            200,
                            {
                                "room_id": room_id,
                                "agent": ASSISTANT_MXID,
                                "visitor": meta["sender"],
                                "sig": "broker-sig-valid",
                            },
                        )
                    return self._send_json(404, {"errcode": "M_NOT_FOUND"})
                if tail == "joined_members":
                    return self._send_json(200, {"joined": {meta["sender"]: {}, ASSISTANT_MXID: {}}})
                if tail == "members":
                    return self._send_json(200, {"chunk": []})
                if tail == "state/m.room.join_rules/":
                    return self._send_json(200, {"join_rule": "invite"})
                if tail == "state/m.room.history_visibility/":
                    return self._send_json(200, {"history_visibility": "joined"})
                if tail == "messages":
                    return self._send_json(200, {"chunk": []})
                if tail.startswith("event/"):
                    ev_id = unquote(tail[len("event/"):])
                    return self._send_json(200, events[ev_id])
            self._send_json(404, {"error": f"unexpected_get:{path}"})

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length)
            req_json = json.loads(raw.decode("utf-8"))
            if self.path == "/v1/runtime/guest":
                assert self.headers.get("X-Atum-Contract-Version") == BRIDGE_VERSION
                assert self.headers.get("X-Atum-Host-Profile") == "atum.payment-authority/1"
                gw_body = dict(
                    req_json,
                    computer=self.headers.get("X-Atum-Computer", COMPUTER_ID),
                    incarnation=self.headers.get("X-Atum-Incarnation", INCARNATION_ID),
                )
                gw_headers = {
                    k.lower(): v for k, v in self.headers.items() if k.lower() in ALLOWED_FORWARD_HEADERS
                }
                gw_headers["x-atum-host-bridge-contract"] = BRIDGE_VERSION
                gw_headers["content-type"] = "application/json"

                async def _call_gateway():
                    transport = httpx.ASGITransport(app=gw_app)
                    async with httpx.AsyncClient(transport=transport, base_url="http://gateway.seam") as client:
                        return await client.post(
                            "/v1/runtime/guest",
                            headers=gw_headers,
                            content=json.dumps(gw_body, ensure_ascii=False, separators=(",", ":")).encode("utf-8"),
                        )

                gw_resp = asyncio.run(_call_gateway())
                observed.append(
                    {
                        "phase": req_json.get("phase"),
                        "headers": dict(gw_headers),
                        "payload": req_json.get("payload"),
                        "gw_status": gw_resp.status_code,
                    }
                )
                if gw_resp.status_code == 200:
                    return self._send_json(200, {"contract_version": BRIDGE_VERSION, "data": gw_resp.json()})
                status, mapped = _bridge_map_gateway_error(gw_resp.status_code, gw_resp.content)
                return self._send_json(status, mapped)
            if self.path == "/_control":
                if "owner_has_friends_scope" in req_json:
                    db.owner_has_friends_scope = bool(req_json["owner_has_friends_scope"])
                if "gateway_scopes_enabled" in req_json:
                    if req_json["gateway_scopes_enabled"]:
                        os.environ["ATUM_AUDIENCE_SCOPES_ENABLED"] = "true"
                    else:
                        os.environ.pop("ATUM_AUDIENCE_SCOPES_ENABLED", None)
                if req_json.get("reset_trace"):
                    db.reset_trace()
                    custody.open.reset_mock()
                if req_json.get("snapshot_trace"):
                    return self._send_json(
                        200,
                        {
                            "ok": True,
                            "custody_calls": custody.open.call_count,
                            "stranger_admit_calls": sum(1 for sql, _ in db.queries if "stranger_turn_admit" in sql),
                            "guest_event_writes": sum(1 for sql, _ in db.queries if "insert into atum_private.guest_events" in sql),
                        },
                    )
                return self._send_json(200, {"ok": True})
            self._send_json(404, {"error": f"unexpected_post:{self.path}"})

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    return server, gw_app, observed


@pytest.mark.skipif(not HAS_CROSS_REPO_NODE, reason="cross-repo checkout with Node required")
def test_contacts_hr1_through_hr7_real_guests_mjs_to_gateway_asgi_seam(monkeypatch):
    """Real cross-boundary HR-1..HR-7 verification: Node 24 guests.mjs <-> Bridge <-> FastAPI model_key/guest_authority."""
    db = _HRSeamDB()
    custody = Mock()
    custody.open = Mock(side_effect=lambda sealed, owner, key_hash: f"plaintext:{sealed}")
    monkeypatch.setitem(sys.modules, "psycopg", SimpleNamespace(connect=lambda *a, **kw: db.connect()))
    monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")

    rooms = {
        "!reach:seam.test": {"broker": True, "sender": "@reach:seam.test"},
        "!promoted:seam.test": {"broker": True, "sender": "@promoted:seam.test"},
        "!stranger:seam.test": {"broker": True, "sender": "@stranger:seam.test"},
        "!stranger-pending:seam.test": {"broker": True, "sender": "@pending:seam.test"},
        "!plain:seam.test": {"broker": False, "sender": "@plain:seam.test"},
    }
    events = {
        "$hr1": {
            "room_id": "!reach:seam.test", "event_id": "$hr1", "sender": "@reach:seam.test",
            "type": "m.room.message", "origin_server_ts": 1000,
            "content": {"msgtype": "m.text", "body": "Hi from new brokered reach room"},
        },
        "$hr2_brokered": {
            "room_id": "!reach:seam.test", "event_id": "$hr2_brokered", "sender": "@reach:seam.test",
            "type": "m.room.message", "origin_server_ts": 1001,
            "content": {"msgtype": "m.text", "body": "Hi reach room without Friends scope"},
        },
        "$hr2_plain": {
            "room_id": "!plain:seam.test", "event_id": "$hr2_plain", "sender": "@plain:seam.test",
            "type": "m.room.message", "origin_server_ts": 1002,
            "content": {"msgtype": "m.text", "body": "Hi non-brokered friend room"},
        },
        "$hr3_scoped": {
            "room_id": "!promoted:seam.test", "event_id": "$hr3_scoped", "sender": "@promoted:seam.test",
            "type": "m.room.message", "origin_server_ts": 1003,
            "content": {"msgtype": "m.text", "body": "Hi after stranger promotion (scoped)"},
        },
        "$hr3_legacy": {
            "room_id": "!promoted:seam.test", "event_id": "$hr3_legacy", "sender": "@promoted:seam.test",
            "type": "m.room.message", "origin_server_ts": 1004,
            "content": {"msgtype": "m.text", "body": "Hi after stranger promotion (no scope)"},
        },
        "$hr4_valid": {
            "room_id": "!stranger:seam.test", "event_id": "$hr4_valid", "sender": "@stranger:seam.test",
            "type": "m.room.message", "origin_server_ts": 1005,
            "content": {"msgtype": "m.text", "body": "Hi genuine stranger"},
        },
        "$hr4_pending": {
            "room_id": "!stranger-pending:seam.test", "event_id": "$hr4_pending", "sender": "@pending:seam.test",
            "type": "m.room.message", "origin_server_ts": 1006,
            "content": {"msgtype": "m.text", "body": "Pending stranger hello"},
        },
        "$hr4_edited": {
            "room_id": "!stranger:seam.test", "event_id": "$hr4_edited", "sender": "@stranger:seam.test",
            "type": "m.room.message", "origin_server_ts": 1007,
            "content": {"msgtype": "m.text", "body": "Edited stranger message"},
            "unsigned": {"m.relations": {"m.replace": {"event_id": "$edit_stranger"}}},
        },
        "$hr5_edited": {
            "room_id": "!reach:seam.test", "event_id": "$hr5_edited", "sender": "@reach:seam.test",
            "type": "m.room.message", "origin_server_ts": 1008,
            "content": {"msgtype": "m.text", "body": "Edited friend message"},
            "unsigned": {"m.relations": {"m.replace": {"event_id": "$edit_friend"}}},
        },
        "$hr5_nontext": {
            "room_id": "!reach:seam.test", "event_id": "$hr5_nontext", "sender": "@reach:seam.test",
            "type": "m.room.message", "origin_server_ts": 1009,
            "content": {"msgtype": "m.image", "body": "pic.jpg"},
        },
        "$hr5_oversized": {
            "room_id": "!reach:seam.test", "event_id": "$hr5_oversized", "sender": "@reach:seam.test",
            "type": "m.room.message", "origin_server_ts": 1010,
            "content": {"msgtype": "m.text", "body": "ệ" * 3000},
        },
        "$hr7_plain": {
            "room_id": "!plain:seam.test", "event_id": "$hr7_plain", "sender": "@plain:seam.test",
            "type": "m.room.message", "origin_server_ts": 1011,
            "content": {"msgtype": "m.text", "body": "Scopes off plain friend"},
        },
        "$hr7_brokered_friend": {
            "room_id": "!reach:seam.test", "event_id": "$hr7_brokered_friend", "sender": "@reach:seam.test",
            "type": "m.room.message", "origin_server_ts": 1012,
            "content": {"msgtype": "m.text", "body": "Scopes off brokered friend"},
            "unsigned": {"m.relations": {"m.replace": {"event_id": "$edit_hr7"}}},
        },
        "$hr7_stranger": {
            "room_id": "!stranger:seam.test", "event_id": "$hr7_stranger", "sender": "@stranger:seam.test",
            "type": "m.room.message", "origin_server_ts": 1013,
            "content": {"msgtype": "m.text", "body": "Scopes off genuine stranger"},
        },
    }

    server, gw_app, observed = _start_hr_seam_server(db, custody, rooms, events)
    base_url = f"http://127.0.0.1:{server.server_address[1]}"

    try:
        with tempfile.TemporaryDirectory(prefix="atum-hr-seam-") as tmp:
            tmp_path = Path(tmp)
            persona = tmp_path / "public-persona.md"
            persona.write_text("Operator public persona", encoding="utf-8")
            persona.chmod(0o644)
            driver_path = tmp_path / "driver.mjs"
            driver_path.write_text(
                f"""
import {{ EventEmitter }} from 'node:events'
import {{ guestFactory }} from {json.dumps(str(GUESTS_MJS))}

const baseUrl = {json.dumps(base_url)}
const control = async (body) => {{
  const res = await fetch(baseUrl + '/_control', {{
    method: 'POST', headers: {{ 'Content-Type': 'application/json' }}, body: JSON.stringify(body),
  }})
  if (!res.ok) throw Error('control_failed')
  return res.json()
}}

const spawned = []
const spawnImpl = () => {{
  const child = new EventEmitter()
  child.stdout = new EventEmitter()
  child.stdin = new EventEmitter()
  child.stdin.end = (raw) => {{
    const p = JSON.parse(raw)
    spawned.push({{
      mode: p.grant.mode ?? null,
      hasPersona: typeof p.grant.persona_file === 'string',
      hasPublicBio: typeof p.grant.public_bio === 'string',
      key: p.grant.key,
    }})
    queueMicrotask(() => {{
      child.stdout.emit('data', JSON.stringify({{ answer: 'Seam worker answer', intents: [] }}))
      child.emit('close', 0)
    }})
  }}
  child.kill = () => {{}}
  return child
}}

const makeRun = (audienceEnabled, suffix) => {{
  const config = {{
    computer: {json.dumps(COMPUTER_ID)},
    incarnation: {json.dumps(INCARNATION_ID)},
    activation: {{
      g14: {{ directory: {json.dumps(str(tmp_path))} + '/journal-' + suffix }},
      source: '/fixture/source',
      bridge_url: baseUrl,
      guests: {{
        image: 'atum/hermes:fixture',
        default_persona: {json.dumps(str(persona))},
        audience_scopes_enabled: audienceEnabled,
      }},
    }},
  }}
  const matrix = {{
    origin: new URL(baseUrl),
    agents: new Map([[{json.dumps(AGENT_ID)}, {{ owner: {json.dumps(OWNER_ID)}, userId: {json.dumps(ASSISTANT_MXID)}, ownerName: 'Alice' }}]]),
    token: async () => 'matrix-tok',
  }}
  return guestFactory(config, {{ uid: process.getuid(), trustedFile: () => {{}}, fetch, spawn: spawnImpl }}, matrix, 'host-cred', () => {{}})(() => 'runtime-cred')
}}

const binding = {{ owner: {json.dumps(OWNER_ID)}, agent: {json.dumps(AGENT_ID)}, generation: 7 }}
const runOn = makeRun(true, 'on')
const runOff = makeRun(false, 'off')
const out = {{}}

// HR-1: New brokered reach room, scopes on, owner has Friends scope -> audience grant, no persona worker.
await control({{ owner_has_friends_scope: true, gateway_scopes_enabled: true, reset_trace: true }})
const hr1Grant = await runOn(binding, 'd', 'reserve', {{ room: '!reach:seam.test', event: '$hr1', sender: '@reach:seam.test' }}, async () => {{}})
const hr1Turn = await runOn(binding, 'd', 'turn', {{ grant: hr1Grant, text: 'ignored' }}, async () => {{}})
out.hr1 = {{ grant: hr1Grant, turn: hr1Turn, worker: spawned.at(-1), trace: await control({{ snapshot_trace: true }}) }}

// HR-2: New brokered reach room, scopes on, owner has NO Friends scope -> legacy friend grant identical to non-brokered friend room.
await control({{ owner_has_friends_scope: false, gateway_scopes_enabled: true, reset_trace: true }})
const hr2Brokered = await runOn(binding, 'd', 'reserve', {{ room: '!reach:seam.test', event: '$hr2_brokered', sender: '@reach:seam.test' }}, async () => {{}})
const hr2Plain = await runOn(binding, 'd', 'reserve', {{ room: '!plain:seam.test', event: '$hr2_plain', sender: '@plain:seam.test' }}, async () => {{}})
await runOn(binding, 'd', 'turn', {{ grant: hr2Brokered, text: 'Hi reach room without Friends scope' }}, async () => {{}})
const hr2BrokeredWorker = spawned.at(-1)
await runOn(binding, 'd', 'turn', {{ grant: hr2Plain, text: 'Hi non-brokered friend room' }}, async () => {{}})
const hr2PlainWorker = spawned.at(-1)
out.hr2 = {{
  brokeredKeys: Object.keys(hr2Brokered).sort(),
  plainKeys: Object.keys(hr2Plain).sort(),
  brokeredMode: hr2Brokered.mode ?? null,
  brokeredWorker: hr2BrokeredWorker,
  plainWorker: hr2PlainWorker,
  trace: await control({{ snapshot_trace: true }}),
}}

// HR-3: Stranger promoted to friend on old room with broker state -> HR-1 (scoped) and HR-2 (unscoped), never stranger bypass.
await control({{ owner_has_friends_scope: true, gateway_scopes_enabled: true, reset_trace: true }})
const hr3Scoped = await runOn(binding, 'd', 'reserve', {{ room: '!promoted:seam.test', event: '$hr3_scoped', sender: '@promoted:seam.test' }}, async () => {{}})
await runOn(binding, 'd', 'turn', {{ grant: hr3Scoped, text: 'ignored' }}, async () => {{}})
const hr3ScopedWorker = spawned.at(-1)
await control({{ owner_has_friends_scope: false, gateway_scopes_enabled: true }})
const hr3Legacy = await runOn(binding, 'd', 'reserve', {{ room: '!promoted:seam.test', event: '$hr3_legacy', sender: '@promoted:seam.test' }}, async () => {{}})
await runOn(binding, 'd', 'turn', {{ grant: hr3Legacy, text: 'Hi after stranger promotion (no scope)' }}, async () => {{}})
const hr3LegacyWorker = spawned.at(-1)
out.hr3 = {{
  scopedMode: hr3Scoped.mode ?? null,
  scopedWorker: hr3ScopedWorker,
  legacyMode: hr3Legacy.mode ?? null,
  legacyWorker: hr3LegacyWorker,
  trace: await control({{ snapshot_trace: true }}),
}}

// HR-4: Genuine stranger room, scopes on -> stranger grant (public bio only), pending zero-LLM, and invalid-source fallback.
await control({{ owner_has_friends_scope: true, gateway_scopes_enabled: true }})
const hr4Grant = await runOn(binding, 'd', 'reserve', {{ room: '!stranger:seam.test', event: '$hr4_valid', sender: '@stranger:seam.test' }}, async () => {{}})
await runOn(binding, 'd', 'turn', {{ grant: hr4Grant, text: 'Hi genuine stranger' }}, async () => {{}})
const hr4Worker = spawned.at(-1)
const spawnedBeforePending = spawned.length
const hr4Pending = await runOn(binding, 'd', 'reserve', {{ room: '!stranger-pending:seam.test', event: '$hr4_pending', sender: '@pending:seam.test' }}, async () => {{}})
const hr4Edited = await runOn(binding, 'd', 'reserve', {{ room: '!stranger:seam.test', event: '$hr4_edited', sender: '@stranger:seam.test' }}, async () => {{}})
out.hr4 = {{
  grant: hr4Grant,
  worker: hr4Worker,
  pending: hr4Pending,
  pendingSpawnedDelta: spawned.length - spawnedBeforePending,
  editedFallback: hr4Edited,
}}

// HR-5: Brokered room, invalid source proof (edited / non-text / oversized), row is a friend -> throws audience_source_required; zero workers.
await control({{ owner_has_friends_scope: true, gateway_scopes_enabled: true, reset_trace: true }})
const spawnedBeforeHr5 = spawned.length
const hr5Errors = {{}}
for (const evId of ['$hr5_edited', '$hr5_nontext', '$hr5_oversized']) {{
  try {{
    await runOn(binding, 'd', 'reserve', {{ room: '!reach:seam.test', event: evId, sender: '@reach:seam.test' }}, async () => {{}})
    hr5Errors[evId] = 'UNEXPECTED_SUCCESS'
  }} catch (err) {{
    hr5Errors[evId] = err.message
  }}
}}
out.hr5 = {{ errors: hr5Errors, spawnedDelta: spawned.length - spawnedBeforeHr5, trace: await control({{ snapshot_trace: true }}) }}

// HR-7: Scopes off at BOTH host and gateway -> today's behaviour for every room.
await control({{ owner_has_friends_scope: true, gateway_scopes_enabled: false }})
const hr7Plain = await runOff(binding, 'd', 'reserve', {{ room: '!plain:seam.test', event: '$hr7_plain', sender: '@plain:seam.test' }}, async () => {{}})
const hr7BrokeredFriend = await runOff(binding, 'd', 'reserve', {{ room: '!reach:seam.test', event: '$hr7_brokered_friend', sender: '@reach:seam.test' }}, async () => {{}})
const hr7Stranger = await runOff(binding, 'd', 'reserve', {{ room: '!stranger:seam.test', event: '$hr7_stranger', sender: '@stranger:seam.test' }}, async () => {{}})
out.hr7 = {{
  plainMode: hr7Plain.mode ?? null,
  brokeredFriendMode: hr7BrokeredFriend.mode ?? null,
  strangerMode: hr7Stranger.mode ?? null,
  strangerStatus: hr7Stranger.status ?? null,
}}

console.log(JSON.stringify(out))
""",
                encoding="utf-8",
            )

            proc = subprocess.run(
                [_find_node24(), str(driver_path)],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            assert proc.returncode == 0, f"Node driver failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
            res = json.loads(proc.stdout.strip().splitlines()[-1])

        # Assert HR-1
        assert res["hr1"]["grant"]["mode"] == "audience"
        assert res["hr1"]["trace"]["stranger_admit_calls"] == 0
        assert res["hr1"]["worker"] == {
            "mode": "audience",
            "hasPersona": False,
            "hasPublicBio": False,
            "key": "plaintext:sealed-guest-key",
        }
        hr1_req = next(r for r in observed if r["phase"] == "reserve" and r["payload"]["event"] == "$hr1")
        assert hr1_req["payload"]["audience_version"] == AUDIENCE_VERSION
        assert hr1_req["headers"].get("x-atum-stranger-public-bio-enforced") == "true"

        # Assert HR-2
        assert res["hr2"]["brokeredMode"] is None
        assert res["hr2"]["trace"]["stranger_admit_calls"] == 0
        assert res["hr2"]["brokeredKeys"] == res["hr2"]["plainKeys"]
        assert res["hr2"]["brokeredWorker"] == res["hr2"]["plainWorker"] == {
            "mode": None,
            "hasPersona": True,
            "hasPublicBio": False,
            "key": "plaintext:sealed-guest-key",
        }

        # Assert HR-3
        assert res["hr3"]["trace"]["stranger_admit_calls"] == 0
        assert res["hr3"]["scopedMode"] == "audience"
        assert res["hr3"]["scopedWorker"] == {
            "mode": "audience",
            "hasPersona": False,
            "hasPublicBio": False,
            "key": "plaintext:sealed-guest-key",
        }
        assert res["hr3"]["legacyMode"] is None
        assert res["hr3"]["legacyWorker"] == {
            "mode": None,
            "hasPersona": True,
            "hasPublicBio": False,
            "key": "plaintext:sealed-guest-key",
        }

        # Assert HR-4
        assert res["hr4"]["grant"]["mode"] == "stranger"
        assert res["hr4"]["grant"]["status"] == "admitted"
        assert res["hr4"]["worker"] == {
            "mode": "stranger",
            "hasPersona": False,
            "hasPublicBio": True,
            "key": "plaintext:sealed-stranger-key",
        }
        assert res["hr4"]["pending"]["mode"] == "stranger"
        assert res["hr4"]["pending"]["status"] == "pending_approval"
        assert res["hr4"]["pendingSpawnedDelta"] == 0
        assert res["hr4"]["editedFallback"]["mode"] == "stranger"
        assert res["hr4"]["editedFallback"]["status"] == "admitted"

        # Assert HR-5: real G-R fence rejected with 503 audience_version_required -> host threw audience_source_required, 0 workers.
        assert res["hr5"]["errors"] == {
            "$hr5_edited": "audience_source_required",
            "$hr5_nontext": "audience_source_required",
            "$hr5_oversized": "audience_source_required",
        }
        assert res["hr5"]["spawnedDelta"] == 0
        assert res["hr5"]["trace"] == {
            "ok": True,
            "custody_calls": 0,
            "stranger_admit_calls": 0,
            "guest_event_writes": 0,
        }
        for ev_id in ("$hr5_edited", "$hr5_nontext", "$hr5_oversized"):
            req = next(r for r in observed if r["phase"] == "reserve" and r["payload"]["event"] == ev_id)
            assert "audience_version" not in req["payload"]
            assert req["headers"].get("x-atum-stranger-public-bio-enforced") == "true"
            assert req["gw_status"] == 503

        # Assert HR-6: Old host kit (unversioned reserve + public-bio header), scopes on, brokered friend room -> gateway refuses 503.
        monkeypatch.setenv("ATUM_AUDIENCE_SCOPES_ENABLED", "true")
        db.reset_trace()
        custody.open.reset_mock()

        async def _run_hr6_old_host():
            transport = httpx.ASGITransport(app=gw_app)
            async with httpx.AsyncClient(transport=transport, base_url="http://gateway.seam") as client:
                return await client.post(
                    "/v1/runtime/guest",
                    headers={
                        "authorization": "Bearer host-cred",
                        "x-atum-host-bridge-contract": BRIDGE_VERSION,
                        "x-atum-stranger-public-bio-enforced": "true",
                    },
                    json={
                        "owner": OWNER_ID,
                        "agent": AGENT_ID,
                        "computer": COMPUTER_ID,
                        "incarnation": INCARNATION_ID,
                        "generation": 7,
                        "phase": "reserve",
                        "payload": {
                            "room": "!reach:seam.test",
                            "sender": "@reach:seam.test",
                            "event": "$hr6_old_host",
                            "assistant": ASSISTANT_MXID,
                            "public_bio_enforced": True,
                            "proof": {
                                "private": True,
                                "sender": "@reach:seam.test",
                                "members": ["@reach:seam.test", ASSISTANT_MXID],
                                "invited": [],
                            },
                        },
                    },
                )

        hr6_resp = asyncio.run(_run_hr6_old_host())
        assert hr6_resp.status_code == 503
        assert hr6_resp.json() == {"error": "audience_version_required"}
        custody.open.assert_not_called()
        assert not any("guest_events" in sql for sql, _ in db.queries)
        assert not any("stranger_turn_admit" in sql for sql, _ in db.queries)

        # Assert HR-7: Scopes off at both host and gateway -> today's behaviour for every room.
        assert res["hr7"] == {
            "plainMode": None,
            "brokeredFriendMode": None,
            "strangerMode": "stranger",
            "strangerStatus": "admitted",
        }
        for ev_id in ("$hr7_plain", "$hr7_brokered_friend", "$hr7_stranger"):
            req = next(r for r in observed if r["phase"] == "reserve" and r["payload"]["event"] == ev_id)
            assert "audience_version" not in req["payload"]
            assert "source" not in req["payload"]["proof"]
    finally:
        server.shutdown()
        server.server_close()
