from atum_gateway.guest_authority import funded
from atum_gateway.settlement import State
from dataclasses import asdict, replace


def test_native_billing_writes_do_not_revoke_a_funded_turn():
    state = State('owner','guest','contact','key',1000000)
    state = replace(state,applied_limit=100,settled=1,allowance_micro_usd=200)
    for phase in ('idle','in_flight','unknown'):
        assert funded(dict(asdict(state),write_state=phase,sent_limit=150),200)
    for field,value in [('final',True),('provider_disabled',True),('disable_reason','policy'),('sent_disabled',True),('settled',100),('sent_limit',201)]:
        assert not funded(dict(asdict(state),**{field:value}),200)


def test_completed_paid_result_can_publish_after_exhaustion_but_not_quarantine():
    exhausted=dict(applied_limit=100,settled=100)
    assert not funded(exhausted,100)
    assert funded(exhausted,100,completed=True)
    assert not funded(dict(exhausted,disable_reason='chat_key_policy_violated'),100,completed=True)
    assert not funded(dict(exhausted,final=True),100,completed=True)


def test_completion_commit_failure_remains_retryable_and_answer_is_immutable():
    """Run the real receipt transition with a failed transaction commit."""
    import asyncio
    from contextlib import contextmanager
    from atum_gateway.guest_authority import GuestAuthority

    class Connection:
        state, result, intent, leased = 'running', None, None, False
        fail = True

        def __enter__(self): return self
        def __exit__(self, *args): pass

        @contextmanager
        def transaction(self):
            before = self.state, self.result, self.intent
            try:
                yield
                if self.fail: raise OSError('injected commit failure')
            except BaseException:
                self.state, self.result, self.intent = before
                raise

        def execute(self, sql, args):
            if sql.startswith('select state,result'):
                return self
            if "set state='completed'" in sql:
                import json
                self.state, self.result, self.intent = 'completed', args[0], json.loads(args[1])
            else:
                raise AssertionError(sql)
            return self

        def fetchone(self): return self.state, self.result, self.intent, self.leased

    async def run():
        conn = Connection()
        authority = GuestAuthority(lambda: conn, None, None, owner='owner',agent='agent',assistant_mxid='assistant')
        async def current(*args, **kwargs): return True
        authority.current = current
        grant = dict(room='room',event='event',contact='contact',revision=1)
        try:
            await authority.progress(grant,'completed','PAID ANSWER',{'kind':'reply'})
        except OSError: pass
        else: raise AssertionError('failed commit reported success')
        assert conn.state == 'running' and conn.result is None
        conn.fail = False
        saved = await authority.progress(grant,'completed','PAID ANSWER',{'kind':'reply'})
        assert saved['state'] == 'completed' and saved['answer'] == 'PAID ANSWER'
        replay = await authority.progress(grant,'completed','replacement',{'kind':'other'})
        assert replay['answer'] == 'PAID ANSWER' and replay['publication'] == {'kind':'reply'}
    asyncio.run(run())


def test_guest_authority_reserve_and_progress_under_actual_billing_role_on_pg17():
    """Real PG17 proof: GuestAuthority.reserve/current/progress/decline_once run as atum_gateway_billing."""
    import asyncio
    import os
    from pathlib import Path
    import re
    import shutil
    import subprocess
    import sys
    import tempfile
    import pytest

    psycopg = pytest.importorskip('psycopg')
    pg = Path('/opt/homebrew/opt/postgresql@17/bin')
    if not pg.exists() and shutil.which('initdb'):
        pg = Path(shutil.which('initdb')).parent
    if not (pg / 'initdb').exists():
        pytest.skip('PostgreSQL 17 binaries required')

    root = Path(__file__).resolve().parents[3]
    billing_sql = (root / 'deploy/gateway/billing-login.sql').read_text()
    block = re.search(r'wanted text\[\] := array\[(.*?)\]', billing_sql, re.S)[1]
    sigs = re.findall(r"'([^']+)'", block)
    sigs.extend(re.findall(r"array_append\(wanted,\s*'([^']+)'\)", billing_sql))

    owner = '00000000-0000-4000-8000-000000000001'
    agent = '00000000-0000-4000-8000-000000000002'
    contact = '00000000-0000-4000-8000-000000000003'
    key_hash = 'e' * 64
    sender = '@bob:atumplatform.com'
    assistant_mxid = '@agent-0123456789abcdef0123:atumplatform.com'
    room = '!guest:atumplatform.com'
    event_id = '$evt1'

    with tempfile.TemporaryDirectory(prefix='atum-guest-pg17-', dir='/tmp') as tmp:
        base = Path(tmp)
        env = {**os.environ, 'LC_ALL': 'en_US.UTF-8'}
        subprocess.run([str(pg / 'initdb'), '-D', str(base / 'data'), '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8'],
                       check=True, capture_output=True, env=env)
        subprocess.run([str(pg / 'pg_ctl'), '-D', str(base / 'data'), '-l', str(base / 'log'),
                        '-o', f"-h '' -k {base} -p 55483", '-w', 'start'], check=True, capture_output=True, env=env)
        try:
            dsn = f'postgresql://postgres@/postgres?host={base}&port=55483'
            with psycopg.connect(dsn, autocommit=True) as conn:
                conn.execute('create schema atum; create schema atum_private; create schema ledger;')
                conn.execute('create table atum.principals(id uuid primary key, kind text, state text);')
                # Create real guest tables + minimal billing tables required by billing-login.sql.
                conn.execute('''
                    create table atum_private.guest_contacts (
                        id uuid primary key default gen_random_uuid(), owner uuid not null, agent uuid not null,
                        mxid text not null, room text not null, enabled boolean not null default false,
                        monthly_micro_usd bigint not null, revision bigint not null default 1,
                        intro_event text, intro_sent_at timestamptz,
                        unique(agent, mxid), unique(agent, room)
                    );
                    create table atum_private.agent_runtime (
                        owner uuid not null, agent uuid not null, runtime text not null, state text not null
                    );
                    create table atum_private.guest_events (
                        agent uuid not null, room text not null, event text not null,
                        contact uuid not null references atum_private.guest_contacts(id),
                        revision bigint not null, state text not null default 'reserved',
                        result text, publication jsonb, lease_until timestamptz,
                        created_at timestamptz not null default clock_timestamp(),
                        primary key(agent, room, event)
                    );
                    create table atum_private.guest_declines (
                        agent uuid not null, room text not null, sender text not null,
                        primary key(agent, room, sender)
                    );
                    create table atum_private.hermes_usage_keys (
                        key_hash text primary key, payer uuid not null, agent uuid not null,
                        audience_type text not null, audience_scope_id uuid not null,
                        state jsonb not null, guest_model text
                    );
                    create table atum_private.guest_key_months (
                        key_hash text not null references atum_private.hermes_usage_keys(key_hash),
                        month date not null, baseline bigint not null, primary key(key_hash, month)
                    );
                    create table atum_private.hermes_cap_outbox (
                        key_hash text primary key references atum_private.hermes_usage_keys(key_hash),
                        payer uuid not null, audience_type text not null, audience_scope_id uuid not null,
                        revision bigint not null default 1, delivered bigint not null default 0
                    );
                ''')
                existing_tables = {'atum_private.guest_contacts', 'atum_private.guest_events',
                                   'atum_private.guest_declines', 'atum_private.hermes_usage_keys',
                                   'atum_private.guest_key_months', 'atum_private.hermes_cap_outbox',
                                   'atum_private.agent_runtime'}
                for table in re.findall(r'grant [a-z, ]+ on table (\w+\.\w+) to atum_gateway_billing;', billing_sql):
                    if table not in existing_tables:
                        conn.execute(f'create table {table}(x int)')
                    conn.execute(f'alter table {table} enable row level security')
                # Load the exact guest_contact_bind_intro and guest_contact_lock_for_turn definitions from 0601.
                migration_0601 = (root / 'supabase/migrations/0601_guest_outbound_readiness.sql').read_text()
                bind_intro_sql = re.search(
                    r'create function atum\.guest_contact_bind_intro\(.*?end \$\$;',
                    migration_0601, re.S,
                )[0]
                conn.execute(bind_intro_sql)
                conn.execute('revoke all on function atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint) from public')
                conn.execute('''
                    create function atum.guest_contact_lock_for_turn(p_owner uuid, p_agent uuid, p_sender text, p_room text)
                    returns table(id uuid, revision bigint)
                    language sql security definer set search_path = pg_catalog, pg_temp as $$
                        select gc.id, gc.revision
                          from atum_private.guest_contacts gc
                         where gc.owner = p_owner and gc.agent = p_agent
                           and gc.mxid = p_sender and gc.room = p_room and gc.enabled
                           for share
                    $$;
                    revoke all on function atum.guest_contact_lock_for_turn(uuid, uuid, text, text) from public;
                    create function atum.guest_usage_ceiling(p_owner uuid, p_agent uuid, p_contact uuid, p_key text)
                    returns bigint language sql security definer set search_path = pg_catalog, pg_temp as $$
                        select 1000000::bigint
                    $$;
                    revoke all on function atum.guest_usage_ceiling(uuid, uuid, uuid, text) from public;
                ''')
                for sig in sigs:
                    if sig.startswith(('atum.guest_contact_lock_for_turn(', 'atum.guest_usage_ceiling(')):
                        continue
                    conn.execute(f'create function {sig} returns int language sql security definer set search_path=pg_catalog,pg_temp as $$ select 1 $$; revoke all on function {sig} from public;')
                rendered = base / 'billing.sql'
                subprocess.run([sys.executable, str(root / 'deploy/activation/bridge-password.py'),
                                '--login', 'billing', '--sql-output', str(rendered)],
                               check=True, capture_output=True, env={**env, 'BILLING_PW': 'p' * 48})
                conn.execute(rendered.read_text())
                conn.execute("insert into atum_private.agent_runtime values (%s,%s,'hermes','active')", (owner, agent))
                conn.execute('insert into atum_private.guest_contacts(id,owner,agent,mxid,room,enabled,monthly_micro_usd,revision) values (%s,%s,%s,%s,%s,true,1000000,1)',
                             (contact, owner, agent, sender, room))
                conn.execute("insert into atum_private.hermes_usage_keys values (%s,%s,%s,'guest',%s,%s,'test/model')",
                             (key_hash, owner, agent, contact, '{"final":false,"applied_limit":500000,"settled":0}'))

            def connect_as_billing():
                c = psycopg.connect(dsn, autocommit=True)
                c.execute('set role atum_gateway_billing')
                return c

            # Confirm raw FOR SHARE on guest_contacts is indeed denied for atum_gateway_billing (P1-2 proof).
            with connect_as_billing() as c:
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    c.execute('select id from atum_private.guest_contacts for share')

            from atum_gateway.guest_authority import GuestAuthority

            async def verify(r, e):
                return {'sender': sender, 'private': True, 'members': [sender, assistant_mxid], 'invited': []}

            async def enroll(cid):
                return {'key_hash': key_hash, 'key': 'sk-or-test', 'model': 'test/model'}

            async def exercise():
                auth = GuestAuthority(connect_as_billing, verify, enroll,
                                      owner=owner, agent=agent, assistant_mxid=assistant_mxid)
                grant = await auth.reserve(room, sender, event_id)
                assert grant is not None and grant['contact'] == contact and grant['state'] == 'reserved' and grant['revision'] == 1
                assert await auth.current(grant) is True
                # P1-3 proof: exact retry of guest_contact_bind_intro keeps revision=1 so in-flight turn stays current.
                with psycopg.connect(dsn, autocommit=True) as admin_conn:
                    retried = admin_conn.execute(
                        'select atum.guest_contact_bind_intro(%s,%s,%s,%s,%s)',
                        (owner, agent, sender, room, 1000000),
                    ).fetchone()[0]
                    assert retried['revision'] == 1 and retried['room'] == room
                assert await auth.current(grant) is True
                running = await auth.progress(grant, 'running')
                assert running['state'] == 'running'
                completed = await auth.progress(grant, 'completed', 'Hello from assistant', {'kind': 'reply', 'room': room, 'event': event_id})
                assert completed['state'] == 'completed'
                delivered = await auth.progress(grant, 'delivered')
                assert delivered['state'] == 'delivered'
                assert await auth.decline_once(room, '@stranger:atumplatform.com') is True
                assert await auth.decline_once(room, '@stranger:atumplatform.com') is False

            asyncio.run(exercise())
        finally:
            subprocess.run([str(pg / 'pg_ctl'), '-D', str(base / 'data'), '-m', 'fast', '-w', 'stop'],
                           capture_output=True, env=env)


def test_peer_bot_4_member_invariant_rejects_5th_member_and_rolls_back():
    import asyncio
    from contextlib import contextmanager
    from atum_gateway.guest_authority import GuestAuthority

    rolled_back = False

    class FakeConn:
        def __enter__(self): return self
        def __exit__(self, *args): return False
        @contextmanager
        def transaction(self):
            nonlocal rolled_back
            try:
                yield
            except BaseException:
                rolled_back = True
                raise
        def execute(self, sql, params=()):
            class Cursor:
                def fetchone(self):
                    return ({
                        'mode': 'peer_bot', 'room': '!peer:test', 'event': '$e1', 'sender': '@alice:test',
                        'revision': 2, 'depth': 0, 'origin': '$e1', 'max_depth': 3, 'remaining_hops': 3,
                        'initiator_mxid': '@alice:test', 'peer_mxid': '@bob:test',
                        'initiator_agent_mxid': '@agent-a:test', 'peer_agent_mxid': '@agent-b:test',
                        'other_agent_mxid': '@agent-b:test', 'state': 'reserved', 'duplicate': False,
                    },)
            return Cursor()

    async def verify_5th(room, event):
        return {
            'sender': '@alice:test', 'private': True,
            'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test', '@eve:test'],
            'invited': [],
        }

    enroll_called = False
    async def enroll(contact):
        nonlocal enroll_called
        enroll_called = True
        return {'key_hash': 'h', 'key': 'k', 'model': 'm'}

    auth = GuestAuthority(lambda: FakeConn(), verify_5th, enroll,
                          owner='owner-a', agent='agent-a', assistant_mxid='@agent-a:test')
    result = asyncio.run(auth.reserve('!peer:test', '@alice:test', '$e1'))
    assert result is None
    assert rolled_back is True
    assert enroll_called is False

    # Outsider in `invited` or missing `invited` field also fails closed and rolls back.
    for bad_proof in (
        {
            'sender': '@alice:test', 'private': True,
            'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
            'invited': ['@eve:test'],
        },
        {
            'sender': '@alice:test', 'private': True,
            'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
        },
    ):
        rolled_back = False
        enroll_called = False
        async def verify_bad(room, event, p=bad_proof):
            return p
        auth2 = GuestAuthority(lambda: FakeConn(), verify_bad, enroll,
                               owner='owner-a', agent='agent-a', assistant_mxid='@agent-a:test')
        assert asyncio.run(auth2.reserve('!peer:test', '@alice:test', '$e1')) is None
        assert enroll_called is False


def test_peer_bot_parent_pending_and_classify_and_published_proof():
    import asyncio
    import hashlib
    from contextlib import contextmanager
    import pytest
    from atum_gateway.guest_authority import GuestAuthority

    class FakeConn:
        def __enter__(self): return self
        def __exit__(self, *args): return False
        @contextmanager
        def transaction(self):
            yield
        def execute(self, sql, params=()):
            class Cursor:
                def __init__(self, row): self._row = row
                def fetchone(self): return self._row
            if 'peer_bot_room_classify' in sql:
                return Cursor((params[2] == '!peer:test',))
            if 'peer_bot_turn_admit' in sql:
                return Cursor(({
                    'mode': 'peer_bot', 'status': 'parent_pending', 'retryable': True,
                    'initiator_mxid': '@alice:test', 'peer_mxid': '@bob:test',
                    'initiator_agent_mxid': '@agent-a:test', 'peer_agent_mxid': '@agent-b:test',
                },))
            if 'peer_bot_turn_check' in sql:
                return Cursor((True,))
            if 'peer_bot_turn_complete' in sql:
                return Cursor(({'state': 'delivered', 'published_event': params[8], 'done': params[9]},))
            raise AssertionError(sql)

    enroll_called = False
    async def enroll(contact):
        nonlocal enroll_called
        enroll_called = True
        return {'key_hash': 'h', 'key': 'k', 'model': 'm'}

    async def verify(room, event):
        return {
            'sender': '@agent-b:test', 'private': True,
            'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
            'invited': [],
        }

    auth = GuestAuthority(lambda: FakeConn(), verify, enroll,
                          owner='owner-a', agent='agent-a', assistant_mxid='@agent-a:test')
    assert asyncio.run(auth.classify('!peer:test')) is True
    assert asyncio.run(auth.classify('!other:test')) is False
    pending = asyncio.run(auth.reserve('!peer:test', '@agent-b:test', '$e2'))
    assert pending == {'mode': 'peer_bot', 'status': 'parent_pending', 'retryable': True}
    assert enroll_called is False

    grant = {
        'mode': 'peer_bot', 'room': '!peer:test', 'event': '$e2', 'sender': '@agent-b:test',
        'revision': 2, 'initiator_mxid': '@alice:test', 'peer_mxid': '@bob:test',
        'initiator_agent_mxid': '@agent-a:test', 'peer_agent_mxid': '@agent-b:test',
    }
    good_sha = hashlib.sha256(b'reply').hexdigest()
    # Missing or forged published_proof is rejected.
    with pytest.raises(ValueError, match='peer_bot_publication_unverified'):
        asyncio.run(auth.progress(grant, 'delivered', published_event='$pub2', done=True))
    with pytest.raises(ValueError, match='peer_bot_publication_unverified'):
        asyncio.run(auth.progress(
            grant, 'delivered', published_event='$e2', done=True,
            published_proof={'event_id': '$e2', 'room_id': '!peer:test', 'sender': '@agent-a:test',
                             'source_event': '$e2', 'body_sha256': good_sha},
        ))
    ok = asyncio.run(auth.progress(
        grant, 'delivered', published_event='$pub2', done=True,
        publication={'expected_body_sha256': good_sha},
        published_proof={'event_id': '$pub2', 'room_id': '!peer:test', 'sender': '@agent-a:test',
                         'source_event': '$e2', 'body_sha256': good_sha},
    ))
    assert ok == {'state': 'delivered', 'published_event': '$pub2', 'done': True}


import unittest


class ModelKeyGuestSizeLimitTest(unittest.TestCase):
    def test_6kb_peer_bot_completed_passes_model_key_16384_byte_limit(self):
        try:
            import fastapi  # noqa: F401
            from starlette.testclient import TestClient
        except ImportError:
            self.skipTest('fastapi/starlette not installed in this interpreter')
        import hashlib
        import json
        import sys
        import types
        from contextlib import nullcontext
        from unittest.mock import patch
        from atum_gateway.model_key import VERSION, application

        class FakeCursor:
            def __init__(self, row): self._row = row
            def fetchone(self): return self._row

        class FakeConn:
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def transaction(self): return nullcontext()
            def execute(self, sql, params=()):
                if 'host_model_key_check' in sql:
                    return FakeCursor((True,))
                if 'peer_bot_turn_check' in sql:
                    return FakeCursor((True,))
                if 'peer_bot_turn_complete' in sql:
                    return FakeCursor(({'state': 'completed', 'answer': params[6], 'done': params[9]},))
                raise AssertionError(sql)

        fake_psycopg = types.SimpleNamespace(connect=lambda *a, **kw: FakeConn())
        app = application('postgresql://fixture', custody=object())
        answer = 'A' * 6000
        summary = 'S' * 1000
        expected_sha = hashlib.sha256(f"I'm Alice's assistant.\n\n{answer}".encode()).hexdigest()
        body = {
            'owner': '00000000-0000-4000-8000-000000000001',
            'agent': '00000000-0000-4000-8000-000000000002',
            'generation': 1,
            'computer': '00000000-0000-4000-8000-000000000003',
            'incarnation': '00000000-0000-4000-8000-000000000004',
            'phase': 'completed',
            'payload': {
                'room': '!peer:test', 'sender': '@alice:test', 'event': '$e1', 'assistant': '@agent-a:test',
                'proof': {
                    'private': True, 'sender': '@alice:test',
                    'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
                    'invited': [],
                },
                'answer': answer,
                'done': True,
                'publication': {
                    'kind': 'peer_bot_reply', 'room': '!peer:test', 'event': '$e1',
                    'done': True, 'expected_body_sha256': expected_sha, 'owner_summary': summary,
                },
                'grant': {
                    'mode': 'peer_bot', 'revision': 2, 'room': '!peer:test', 'event': '$e1', 'sender': '@alice:test',
                    'initiator_mxid': '@alice:test', 'peer_mxid': '@bob:test',
                    'initiator_agent_mxid': '@agent-a:test', 'peer_agent_mxid': '@agent-b:test',
                },
            },
        }
        raw = json.dumps(body).encode('utf-8')
        self.assertLess(len(raw), 16384)
        headers = {
            'Authorization': 'Bearer host-secret',
            'Content-Type': 'application/json',
            'X-Atum-Host-Bridge-Contract': VERSION,
        }
        with patch.dict(sys.modules, {'psycopg': fake_psycopg}):
            client = TestClient(app)
            resp = client.post('/v1/runtime/guest', content=raw, headers=headers)
            self.assertEqual(resp.status_code, 200, resp.text)
            self.assertEqual(resp.json()['state'], 'completed')
            # Confirm > 16384 bytes is rejected with 503.
            oversize = json.dumps({**body, 'payload': {**body['payload'], 'answer': 'X' * 17000}}).encode('utf-8')
            self.assertGreater(len(oversize), 16384)
            resp_big = client.post('/v1/runtime/guest', content=oversize, headers=headers)
            self.assertEqual(resp_big.status_code, 503)

    def _vietnamese_10kb_peer_bot_case(self):
        """Build the 10,025-byte UTF-8 Vietnamese peer-bot completion fixture and app."""
        import hashlib
        import types
        from contextlib import nullcontext
        from atum_gateway.model_key import VERSION, application

        class FakeCursor:
            def __init__(self, row): self._row = row
            def fetchone(self): return self._row

        class FakeConn:
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def transaction(self): return nullcontext()
            def execute(self, sql, params=()):
                if 'host_model_key_check' in sql:
                    return FakeCursor((True,))
                if 'peer_bot_turn_check' in sql:
                    return FakeCursor((True,))
                if 'peer_bot_turn_complete' in sql:
                    return FakeCursor(({'state': 'completed', 'answer': params[6], 'done': params[9]},))
                raise AssertionError(sql)

        fake_psycopg = types.SimpleNamespace(connect=lambda *a, **kw: FakeConn())
        app = application('postgresql://fixture', custody=object())

        # Construct a 10,025-byte UTF-8 Vietnamese answer + Vietnamese owner_summary whose
        # default json.dumps(ensure_ascii=True) exceeds 16,384 bytes (P1-C).
        unit = 'Đề nghị xếp lịch trực tuyến ở địa điểm đặc biệt, cảm ơn rất nhiều nhé! '
        unit_bytes = len(unit.encode('utf-8'))
        answer = unit * (10025 // unit_bytes)
        while len(answer.encode('utf-8')) < 10025:
            answer += 'a'
        self.assertEqual(len(answer.encode('utf-8')), 10025)
        summary = 'Đã thống nhất lịch họp trực tuyến chiều thứ Sáu ở địa điểm đặc biệt với đối tác. ' * 12
        expected_sha = hashlib.sha256(f"I'm Alice's assistant.\n\n{answer}".encode('utf-8')).hexdigest()
        body = {
            'owner': '00000000-0000-4000-8000-000000000001',
            'agent': '00000000-0000-4000-8000-000000000002',
            'generation': 1,
            'computer': '00000000-0000-4000-8000-000000000003',
            'incarnation': '00000000-0000-4000-8000-000000000004',
            'phase': 'completed',
            'payload': {
                'room': '!peer:test', 'sender': '@alice:test', 'event': '$e1', 'assistant': '@agent-a:test',
                'proof': {
                    'private': True, 'sender': '@alice:test',
                    'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
                    'invited': [],
                },
                'answer': answer,
                'done': True,
                'publication': {
                    'kind': 'peer_bot_reply', 'room': '!peer:test', 'event': '$e1',
                    'done': True, 'expected_body_sha256': expected_sha, 'owner_summary': summary,
                },
                'grant': {
                    'mode': 'peer_bot', 'revision': 2, 'room': '!peer:test', 'event': '$e1', 'sender': '@alice:test',
                    'initiator_mxid': '@alice:test', 'peer_mxid': '@bob:test',
                    'initiator_agent_mxid': '@agent-a:test', 'peer_agent_mxid': '@agent-b:test',
                },
            },
        }
        return app, fake_psycopg, answer, body, VERSION

    def test_vietnamese_10kb_peer_bot_completed_compact_utf8_accepted_by_model_key(self):
        try:
            import fastapi  # noqa: F401
            from starlette.testclient import TestClient
        except ImportError:
            self.skipTest('fastapi/starlette not installed in this interpreter')
        import json
        import sys
        from unittest.mock import patch

        app, fake_psycopg, answer, body, version = self._vietnamese_10kb_peer_bot_case()
        legacy_raw = json.dumps(body).encode('utf-8')
        compact_raw = json.dumps(body, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        self.assertGreater(len(legacy_raw), 16384)
        self.assertLess(len(compact_raw), 16384)
        headers = {
            'Authorization': 'Bearer host-secret',
            'Content-Type': 'application/json',
            'X-Atum-Host-Bridge-Contract': version,
        }
        with patch.dict(sys.modules, {'psycopg': fake_psycopg}):
            client = TestClient(app)
            resp_legacy = client.post('/v1/runtime/guest', content=legacy_raw, headers=headers)
            self.assertEqual(resp_legacy.status_code, 503)
            resp_compact = client.post('/v1/runtime/guest', content=compact_raw, headers=headers)
            self.assertEqual(resp_compact.status_code, 200, resp_compact.text)
            payload = resp_compact.json()
            self.assertEqual(payload['state'], 'completed')
            self.assertEqual(payload['answer'], answer)
            self.assertIs(payload['done'], True)

    def test_vietnamese_10kb_peer_bot_completed_through_real_shell_token_reader_and_model_key(self):
        try:
            import fastapi  # noqa: F401
            from starlette.testclient import TestClient
        except ImportError:
            self.skipTest('fastapi/starlette not installed in this interpreter')
        import json
        import sys
        from pathlib import Path
        from unittest.mock import patch

        bridge_path = Path(__file__).resolve().parents[2] / 'cloud-host-bridge'
        # The gateway image archives only services/gateway; run the cross-service
        # ShellTokenReader seam when cloud-host-bridge is present in a repo checkout.
        if not (bridge_path / 'token_pull.py').is_file():
            self.skipTest('cloud-host-bridge is outside the gateway image')
        bridge_dir = str(bridge_path)

        app, fake_psycopg, answer, body, _ = self._vietnamese_10kb_peer_bot_case()
        # Prove legacy ensure_ascii=True expansion would blow past 16,384 bytes.
        self.assertGreater(len(json.dumps(body).encode('utf-8')), 16384)

        wire_capture = {}
        added_path = bridge_dir not in sys.path
        if added_path:
            sys.path.insert(0, bridge_dir)
        try:
            import httpx
            import token_pull as bridge_token_pull
            reader = object.__new__(bridge_token_pull.ShellTokenReader)
            reader.host, reader.port, reader.path, reader.context = 'gateway.invalid', 443, '/v1/runtime/guest', None

            with patch.dict(sys.modules, {'psycopg': fake_psycopg}):
                client = TestClient(app)

                def handler(request):
                    wire_capture['bytes'] = request.content
                    wire_capture['headers'] = dict(request.headers)
                    resp = client.request(request.method, request.url.path, content=request.content, headers=dict(request.headers))
                    return httpx.Response(resp.status_code, content=resp.content, headers=dict(resp.headers))

                reader._sync_transport = httpx.MockTransport(handler)
                result = reader.post({'authorization': 'Bearer host-secret'}, body)
            self.assertIsInstance(wire_capture['bytes'], bytes)
            self.assertLess(len(wire_capture['bytes']), 16384)
            self.assertEqual(result['state'], 'completed')
            self.assertEqual(result['answer'], answer)
            self.assertIs(result['done'], True)
        finally:
            if added_path and bridge_dir in sys.path:
                sys.path.remove(bridge_dir)


def test_reserve_releases_db_transaction_and_advisory_lock_across_concurrent_and_failing_enroll():
    """S6: GuestAuthority.reserve never holds a DB tx or PG advisory lock open across await _call_enroll."""
    import asyncio
    from contextlib import contextmanager
    from atum_gateway.guest_authority import GuestAuthority

    class TrackingConn:
        def __init__(self, mode):
            self.mode = mode
            self.in_tx = False
            self.advisory_locks_in_tx = 0

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        @contextmanager
        def transaction(self):
            assert not self.in_tx, "nested transaction opened"
            self.in_tx = True
            self.advisory_locks_in_tx = 0
            try:
                yield
            finally:
                self.in_tx = False
                self.advisory_locks_in_tx = 0

        def execute(self, sql, params=()):
            class Cursor:
                def __init__(self, row):
                    self._row = row
                def fetchone(self):
                    return self._row

            if 'pg_advisory_xact_lock' in sql:
                assert self.in_tx
                self.advisory_locks_in_tx += 1
                return Cursor((None,))
            if 'guest_contact_lock_for_turn' in sql:
                return Cursor(('contact-1', 1) if self.mode == 'guest' else None)
            if 'guest_usage_ceiling' in sql:
                return Cursor((500_000,))
            if 'hermes_usage_keys' in sql:
                return Cursor(({'applied_limit': 500_000, 'settled': 0},))
            if 'insert into atum_private.guest_events' in sql:
                return Cursor(('$e1',))
            if 'select state,result,publication' in sql:
                return Cursor(('reserved', None, None))
            if 'select state from atum_private.guest_events' in sql:
                return Cursor(('reserved',))
            if 'audience_scope_compile' in sql:
                return Cursor(({'scope': {'version': 'v1'}, 'turn': 't1', 'input_digest': 'd1', 'completed': False},))
            if 'stranger_turn_admit' in sql:
                return Cursor(({'mode': 'stranger', 'status': 'admitted', 'session': 's1', 'revision': 1,
                                'room': '!r:test', 'event': '$e1', 'sender': '@s:test', 'state': 'reserved'},))
            if 'stranger_usage_ceiling' in sql:
                return Cursor((500_000,))
            if 'peer_bot_turn_admit' in sql:
                return Cursor(({'mode': 'peer_bot', 'room': '!p:test', 'event': '$e1', 'sender': '@a:test',
                                'revision': 1, 'initiator_mxid': '@a:test', 'peer_mxid': '@b:test',
                                'initiator_agent_mxid': '@bot:test', 'peer_agent_mxid': '@bot2:test',
                                'state': 'reserved', 'duplicate': False},))
            raise AssertionError(sql)

    async def run():
        # 1. Guest DM with audience advisory lock + concurrent enrolls: tx & advisory lock are NOT held during enroll.
        gate = asyncio.Event()
        arrived = 0
        observed_tx_states = []

        def make_guest_case():
            conn = TrackingConn('guest')

            async def verify(room, event):
                return {
                    'private': True,
                    'sender': '@g:test',
                    'members': ['@g:test', '@bot:test'],
                    'invited': [],
                    'source': {
                        'room_id': room, 'event_id': event, 'sender': '@g:test',
                        'type': 'm.room.message', 'msgtype': 'm.text', 'body': 'hello',
                    },
                }

            async def enroll(contact, *, conn=None):
                nonlocal arrived
                observed_tx_states.append((conn.in_tx, conn.advisory_locks_in_tx))
                arrived += 1
                if arrived == 2:
                    gate.set()
                await gate.wait()
                return {'key_hash': 'kh', 'key': 'sk', 'model': 'openai/gpt-6-luna'}

            auth = GuestAuthority(lambda: conn, verify, enroll, owner='o', agent='a', assistant_mxid='@bot:test')
            return conn, auth

        c1, a1 = make_guest_case()
        c2, a2 = make_guest_case()
        g1, g2 = await asyncio.gather(
            a1.reserve('!r:test', '@g:test', '$e1', audience_generation=1, host_check=lambda _c: None),
            a2.reserve('!r:test', '@g:test', '$e2', audience_generation=1, host_check=lambda _c: None),
        )
        assert g1['mode'] == 'audience' and g2['mode'] == 'audience'
        assert observed_tx_states == [(False, 0), (False, 0)]
        assert not c1.in_tx and not c2.in_tx

        # 2. Failing enroll in guest DM leaves no open DB transaction or advisory lock.
        c_fail = TrackingConn('guest')

        async def verify_guest(room, event):
            return {
                'private': True,
                'sender': '@g:test',
                'members': ['@g:test', '@bot:test'],
                'invited': [],
                'source': {
                    'room_id': room, 'event_id': event, 'sender': '@g:test',
                    'type': 'm.room.message', 'msgtype': 'm.text', 'body': 'hello',
                },
            }

        async def enroll_fail(contact, *, conn=None):
            assert not c_fail.in_tx and c_fail.advisory_locks_in_tx == 0
            raise RuntimeError('enroll upstream failed')

        a_fail = GuestAuthority(lambda: c_fail, verify_guest, enroll_fail, owner='o', agent='a', assistant_mxid='@bot:test')
        try:
            await a_fail.reserve('!r:test', '@g:test', '$e3', audience_generation=1, host_check=lambda _c: None)
            raise AssertionError('expected RuntimeError')
        except RuntimeError:
            pass
        assert not c_fail.in_tx and c_fail.advisory_locks_in_tx == 0

        # 3. Peer-bot also runs enroll outside any DB transaction.
        c_peer = TrackingConn('peer_bot')

        async def verify_peer(room, event):
            return {'private': True, 'sender': '@a:test',
                    'members': ['@a:test', '@b:test', '@bot:test', '@bot2:test'], 'invited': []}

        async def enroll_peer(contact, *, conn=None):
            assert not c_peer.in_tx
            return {'key_hash': 'kh', 'key': 'sk', 'model': 'openai/gpt-6-luna'}

        a_peer = GuestAuthority(lambda: c_peer, verify_peer, enroll_peer, owner='o', agent='a', assistant_mxid='@bot:test')
        res_p = await a_peer.reserve('!p:test', '@a:test', '$e1')
        assert res_p['mode'] == 'peer_bot' and not c_peer.in_tx

    asyncio.run(run())
