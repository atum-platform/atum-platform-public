"""Unit tests for Strangers-to-Bot v1 billing pool, 0604 isolation, and turn authority."""
import asyncio
from contextlib import contextmanager, nullcontext
from dataclasses import asdict
from datetime import datetime, timezone
import os
from unittest.mock import Mock, patch
import pytest

from atum_gateway import guest_billing, usage_billing as b, chat_key_policy
from atum_gateway.guest_authority import GuestAuthority, StrangerPublicBioRuntimeRequired
from atum_gateway.guest_dispatch import dispatch
from atum_gateway.settlement import State


def test_stranger_pool_provision_requires_funded_anyone_mode_and_positive_cap():
    conn = Mock()
    conn.transaction.side_effect = lambda: nullcontext()
    conn.execute.return_value.fetchone.return_value = None
    provider = Mock()
    provider.owner_keys.return_value = []
    provider.create.return_value = {'data': {'hash': 'b' * 64}, 'key': 'sk-or-stranger'}
    custody = Mock()
    custody.seal.return_value = 'sealed-stranger'

    # Refuses when agent_public_access is not funded anyone_requests/anyone_front_desk (0604).
    with patch.object(b, 'locked', return_value=nullcontext()), patch.object(b, 'value', return_value=False) as val_mock:
        with pytest.raises(ValueError, match='stranger pool unavailable'):
            guest_billing.provision_stranger_pool(
                conn, 'owner-1', 'agent-1', provider, custody, 'openai/gpt-6-luna', ['openai/gpt-6-luna']
            )
        sql_checked = val_mock.call_args.args[1]
        assert "audience_mode in ('anyone_requests','anyone_front_desk')" in sql_checked
        assert 'stranger_monthly_micro_usd>0' in sql_checked
    provider.create.assert_not_called()

    # Provisions cumulative zero-limit key with audience_type='stranger_pool' and audience_scope_id=agent.
    with patch.object(b, 'locked', return_value=nullcontext()), \
         patch.object(b, 'value', return_value=True), \
         patch.object(b, 'provision_budget'), \
         patch.object(b, 'enroll') as enroll, \
         patch.object(b, 'tick') as tick:
        key = guest_billing.provision_stranger_pool(
            conn, 'owner-1', 'agent-1', provider, custody, 'openai/gpt-6-luna', ['openai/gpt-6-luna']
        )
    assert key == 'b' * 64
    provider.create.assert_called_once_with('atum-stranger-agent-1')
    provider.guard.assert_called_once_with('b' * 64, ['openai/gpt-6-luna'], None)
    custody.seal.assert_called_once_with('sk-or-stranger', 'owner-1', 'b' * 64)
    assert enroll.call_args.kwargs == dict(audience_type='stranger_pool', audience_scope_id='agent-1')
    tick.assert_called_once()
    assert any('stranger_key_months' in str(c.args[0]) for c in conn.execute.call_args_list)


def test_stranger_pool_reconcile_month_never_forgives_late_boundary_reading():
    for when, expected_baseline in [
        (datetime(2026, 11, 30, tzinfo=timezone.utc), 1200),
        (datetime(2026, 12, 2, tzinfo=timezone.utc), 300),
        (None, 300),
    ]:
        conn = Mock()
        conn.execute.return_value.fetchone.side_effect = [None, (1200, when)]
        with patch.object(b, 'value', return_value=300):
            guest_billing.reconcile_month(conn, 'skey', datetime(2026, 12, 3, tzinfo=timezone.utc).timestamp())
        sql, params = conn.execute.call_args.args
        assert 'stranger_key_months' in sql
        assert 'on conflict do nothing' in sql
        assert params == ('skey', datetime(2026, 12, 1).date(), expected_baseline)


def test_stranger_allowance_caps_against_stranger_usage_ceiling():
    conn = Mock()
    with patch.object(b, 'value', return_value=500_000):
        assert b.stranger_allowance(conn, 'owner-1', 'agent-1', 'k' * 64, 100_000, 1_000_000) == 400_000
    with patch.object(b, 'value', return_value=None):
        assert b.stranger_allowance(conn, 'owner-1', 'agent-1', 'k' * 64, 0, 1_000_000) == 0


def test_chat_key_policy_sweeper_includes_stranger_pool_keys():
    conn = Mock()
    conn.execute.return_value.fetchall.return_value = [('c' * 64,)]
    conn.execute.return_value.fetchone.return_value = ('openai/gpt-6-luna',)
    with patch.object(b, 'value', return_value=True), \
         patch.object(chat_key_policy, 'assignments', return_value=[]), \
         patch.object(chat_key_policy, 'attest') as attest:
        chat_key_policy.sweep(conn, Mock(), ['owner/model'])
    assert attest.call_args.args[3] == ['openai/gpt-6-luna']
    select_sql = conn.execute.call_args_list[0].args[0]
    assert "'stranger_pool'" in select_sql


def test_stranger_dispatch_uses_only_stranger_pool_key_and_public_bio():
    queries = []

    class FakeCursor:
        def __init__(self, rows):
            self._rows = rows

        def fetchall(self):
            return self._rows

        def fetchone(self):
            return self._rows[0] if self._rows else None

    class FakeConn:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def transaction(self):
            return nullcontext()

        def execute(self, sql, params=()):
            queries.append((sql, params))
            if 'guest_contact_lock_for_turn' in sql:
                return FakeCursor([])
            if 'stranger_turn_admit' in sql:
                return FakeCursor([({
                    'mode': 'stranger', 'status': 'admitted', 'session': 'sess-1',
                    'revision': 3, 'room': '!stranger:test', 'event': '$ev1',
                    'sender': '@visitor:test', 'state': 'reserved', 'answer': None,
                    'publication': None, 'duplicate': False,
                    'public_bio': 'Public front desk info ONLY',
                    'owner_name': 'Alice', 'daily_turns_limit': 5, 'daily_turns_used': 1,
                },)])
            if "audience_type='stranger_pool'" in sql and 'sealed_key' in sql:
                assert params == ('owner-a', 'agent-a', 'agent-a')
                return FakeCursor([('stranger-key-hash', 'sealed-stranger-key', 'openai/gpt-6-luna')])
            if 'stranger_usage_ceiling' in sql and 'hermes_usage_keys' in sql:
                return FakeCursor([({'final': False, 'applied_limit': 500_000, 'settled': 10_000}, 1_000_000)])
            if 'stranger_usage_ceiling' in sql:
                return FakeCursor([(1_000_000,)])
            if "audience_type='stranger_pool'" in sql and 'for share' in sql:
                return FakeCursor([({'final': False, 'applied_limit': 500_000, 'settled': 10_000},)])
            if 'stranger_turn_check' in sql:
                return FakeCursor([(True,)])
            if 'stranger_turn_complete' in sql:
                return FakeCursor([({'state': params[5], 'answer': params[6], 'publication': None},)])
            raise AssertionError(f'unexpected sql: {sql}')

    custody = Mock()
    custody.open = Mock(return_value='sk-or-stranger-pool-key')

    reserve_body = dict(
        owner='owner-a', agent='agent-a', computer='comp', incarnation='inc', generation=7,
        phase='reserve',
        payload=dict(
            room='!stranger:test', sender='@visitor:test', event='$ev1', assistant='@agent-a:test',
            public_bio_enforced=True,
            proof={'private': True, 'sender': '@visitor:test', 'members': ['@visitor:test', '@agent-a:test'], 'invited': []},
        ),
    )
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        grant = asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer tok'}, reserve_body))

    assert grant['mode'] == 'stranger'
    assert grant['status'] == 'admitted'
    assert grant['key'] == 'sk-or-stranger-pool-key'
    assert grant['key_hash'] == 'stranger-key-hash'
    assert grant['model'] == 'openai/gpt-6-luna'
    assert grant['public_bio'] == 'Public front desk info ONLY'
    assert not any("audience_type='owner'" in sql for sql, _ in queries)

    complete_body = dict(
        owner='owner-a', agent='agent-a', computer='comp', incarnation='inc', generation=7,
        phase='completed',
        payload=dict(
            room='!stranger:test', sender='@visitor:test', event='$ev1', assistant='@agent-a:test',
            public_bio_enforced=True,
            proof={'private': True, 'sender': '@visitor:test', 'members': ['@visitor:test', '@agent-a:test'], 'invited': []},
            grant=grant,
            answer='Hello from front desk',
        ),
    )
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        completed = asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer tok'}, complete_body))
    assert completed == {'state': 'completed', 'answer': 'Hello from front desk', 'publication': None}


def test_stranger_pending_approval_and_unfunded_pool_never_fall_back_to_owner_key():
    rolled_back = False

    class FakeConn:
        def __init__(self, admit_result, pool_funded=True):
            self.admit_result = admit_result
            self.pool_funded = pool_funded

        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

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
                def __init__(self, row):
                    self._row = row

                def fetchone(self):
                    return self._row

            if 'guest_contact_lock_for_turn' in sql:
                return Cursor(None)
            if 'stranger_turn_admit' in sql:
                return Cursor((self.admit_result,))
            if 'stranger_usage_ceiling' in sql:
                return Cursor((100_000 if self.pool_funded else None,))
            if "audience_type='stranger_pool'" in sql:
                return Cursor(({'final': False, 'applied_limit': 100_000, 'settled': 100_000},))
            raise AssertionError(sql)

    async def verify(room, event):
        return {'private': True, 'sender': '@visitor:test', 'members': ['@visitor:test', '@agent-a:test'], 'invited': []}

    enroll_calls = []

    async def enroll_ok(target):
        enroll_calls.append(target)
        return {'key_hash': 'skh', 'key': 'sk', 'model': 'openai/gpt-6-luna'}

    # 1. pending_approval returns zero-LLM status without touching enroll() once runtime asserts public_bio enforcement.
    pending = {'mode': 'stranger', 'status': 'pending_approval', 'session': 's1', 'revision': 1, 'owner_name': 'Alice'}
    auth_pending = GuestAuthority(lambda: FakeConn(pending), verify, enroll_ok,
                                  owner='owner-a', agent='agent-a', assistant_mxid='@agent-a:test',
                                  stranger_public_bio_enforced=True)
    res_pending = asyncio.run(auth_pending.reserve('!r:test', '@visitor:test', '$e1'))
    assert res_pending['status'] == 'pending_approval'
    assert enroll_calls == []

    # 2. Exhausted pool rolls back reservation and returns pool_cap_exceeded (never falls back to owner key).
    admitted = {'mode': 'stranger', 'status': 'admitted', 'session': 's1', 'revision': 1, 'state': 'reserved', 'owner_name': 'Alice'}
    auth_empty = GuestAuthority(lambda: FakeConn(admitted, pool_funded=False), verify, enroll_ok,
                                owner='owner-a', agent='agent-a', assistant_mxid='@agent-a:test',
                                stranger_public_bio_enforced=True)
    res_empty = asyncio.run(auth_empty.reserve('!r:test', '@visitor:test', '$e2'))
    assert res_empty['status'] == 'pool_cap_exceeded'
    assert rolled_back is True
    assert enroll_calls == [('stranger_pool', 'agent-a')]

    # 3. Missing stranger_pool key (enroll raises ValueError) also rolls back and returns pool_cap_exceeded.
    rolled_back = False

    async def enroll_missing(target):
        raise ValueError('stranger pool key unavailable')

    auth_missing = GuestAuthority(lambda: FakeConn(admitted), verify, enroll_missing,
                                  owner='owner-a', agent='agent-a', assistant_mxid='@agent-a:test',
                                  stranger_public_bio_enforced=True)
    res_missing = asyncio.run(auth_missing.reserve('!r:test', '@visitor:test', '$e3'))
    assert res_missing['status'] == 'pool_cap_exceeded'
    assert rolled_back is True


def test_stranger_turn_fails_closed_until_public_bio_runtime_enforced():
    """P1-1: Track B1 fails closed for stranger turns unless runtime asserts public_bio isolation."""
    rolled_back = False

    class FakeConn:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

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
                def __init__(self, rows):
                    self._rows = rows

                def fetchone(self):
                    return self._rows[0] if self._rows else None

                def fetchall(self):
                    return self._rows

            if 'guest_contact_lock_for_turn' in sql:
                return Cursor([])
            if 'stranger_turn_admit' in sql:
                return Cursor([({
                    'mode': 'stranger', 'status': 'admitted', 'session': 'sess-1',
                    'revision': 1, 'room': '!stranger:test', 'event': '$ev1',
                    'sender': '@visitor:test', 'state': 'reserved',
                    'public_bio': 'Public bio only', 'owner_name': 'Alice',
                },)])
            if "audience_type='stranger_pool'" in sql and 'sealed_key' in sql:
                return Cursor([('stranger-key-hash', 'sealed-stranger-key', 'openai/gpt-6-luna')])
            if 'stranger_usage_ceiling' in sql:
                return Cursor([(1_000_000,)])
            if "audience_type='stranger_pool'" in sql and 'for share' in sql:
                return Cursor([({'final': False, 'applied_limit': 500_000, 'settled': 10_000},)])
            raise AssertionError(sql)

    custody = Mock()
    custody.open = Mock(return_value='sk-or-stranger-pool-key')

    body_default = dict(
        owner='owner-a', agent='agent-a', computer='comp', incarnation='inc', generation=7,
        phase='reserve',
        payload=dict(
            room='!stranger:test', sender='@visitor:test', event='$ev1', assistant='@agent-a:test',
            proof={'private': True, 'sender': '@visitor:test', 'members': ['@visitor:test', '@agent-a:test'], 'invited': []},
        ),
    )
    with patch.dict(os.environ, {}, clear=False), patch('atum_gateway.guest_dispatch.value', return_value=True):
        os.environ.pop('ATUM_STRANGER_RUNTIME_PUBLIC_BIO_ENFORCED', None)
        with pytest.raises(StrangerPublicBioRuntimeRequired, match='stranger_public_bio_runtime_required'):
            asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer tok'}, body_default))
    assert rolled_back is True
    custody.open.assert_not_called()

    # Header opt-in admits cleanly.
    rolled_back = False
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        grant = asyncio.run(dispatch(
            lambda: FakeConn(), custody,
            {'authorization': 'Bearer tok', 'x-atum-stranger-public-bio-enforced': 'true'},
            body_default,
        ))
    assert grant['status'] == 'admitted'
    assert grant['public_bio'] == 'Public bio only'
    assert rolled_back is False

    # Env opt-in also admits cleanly.
    with patch.dict(os.environ, {'ATUM_STRANGER_RUNTIME_PUBLIC_BIO_ENFORCED': 'true'}), \
         patch('atum_gateway.guest_dispatch.value', return_value=True):
        grant_env = asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer tok'}, body_default))
    assert grant_env['status'] == 'admitted'


def test_stranger_http_endpoint_returns_503_stranger_public_bio_runtime_required():
    """P1-1 HTTP seam: /v1/runtime/guest returns deterministic 503 stranger_public_bio_runtime_required."""
    pytest.importorskip('fastapi')
    pytest.importorskip('httpx')
    from fastapi.testclient import TestClient
    from atum_gateway.model_key import VERSION, application

    app = application('postgresql://fixture', custody=object())
    client = TestClient(app)

    async def fail_closed(*args, **kwargs):
        raise StrangerPublicBioRuntimeRequired('stranger_public_bio_runtime_required')

    with patch('atum_gateway.guest_dispatch.dispatch', side_effect=fail_closed):
        res = client.post(
            '/v1/runtime/guest',
            headers={'authorization': 'Bearer tok', 'x-atum-host-bridge-contract': VERSION},
            json={'owner': 'o', 'agent': 'a', 'generation': 1, 'computer': 'c', 'incarnation': 'i', 'phase': 'reserve', 'payload': {}},
        )
    assert res.status_code == 503
    assert res.json() == {'error': 'stranger_public_bio_runtime_required'}


def test_stranger_pool_drain_sets_provider_disabled_true_on_mode_change_and_retirement():
    """P1-2: Leaving funded stranger mode OR retiring assistant writes disabled=True to provider."""
    key = 'd' * 64
    payer = '00000000-0000-4000-8000-000000000001'
    agent = '00000000-0000-4000-8000-000000000002'

    for scenario, runtime_active in [('mode_changed_to_only_me', True), ('assistant_retired', False)]:
        initial = State(
            payer=payer, audience_type='stranger_pool', audience_scope_id=agent,
            key_hash=key, wallet=5_000_000_000, allowance_micro_usd=2_000_000,
            settled=250_000, applied_limit=2_250_000, applied_rev=1, desired_rev=1,
            provider_disabled=False, disable_reason=None, last_write_at=995, clock=1000,
        )
        saved_states = []
        provider_writes = []

        class FakeConn:
            def __init__(self, doc):
                self.doc = doc

            def transaction(self):
                return nullcontext()

            def execute(self, sql, params=()):
                class Cur:
                    def __init__(self, rows):
                        self._rows = rows

                    def fetchone(self):
                        return self._rows[0] if self._rows else None

                    def fetchall(self):
                        return self._rows

                if 'hermes_wallet_lock' in sql:
                    return Cur([(payer, agent, 'stranger_pool', agent, 5_000_000_000)])
                if 'for update of k' in sql:
                    # ceiling is None because owner switched to only_me/friends, set cap=0, or retired assistant.
                    return Cur([(self.doc, 'chat', False, None, 1000, [], [], None)])
                if 'select coalesce(sum(u.micro_protons),0) from atum_private.usage_overruns' in sql:
                    return Cur([(0,)])
                if 'select exists(select 1 from atum_private.usage_overruns' in sql:
                    return Cur([(False,)])
                if 'usage_overruns' in sql:
                    return Cur([])
                if 'hermes_payer_stops' in sql:
                    return Cur([])
                if 'extract(epoch from clock_timestamp())' in sql:
                    return Cur([(1000,)])
                if 'from atum_private.agent_runtime' in sql:
                    return Cur([(runtime_active,)])
                if 'hermes_key_writes' in sql and 'select count' in sql:
                    return Cur([(0,)])
                if 'to_regclass' in sql:
                    return Cur([(False,)])
                if 'select revision from atum_private.hermes_cap_outbox' in sql:
                    return Cur([(2,)])
                if 'update atum_private.hermes_usage_keys set state=' in sql:
                    saved_states.append(params[0])
                    return Cur([])
                return Cur([(None,)])

        class FakeProvider:
            def write(self, key_hash, limit_micro_usd, disabled):
                provider_writes.append((key_hash, limit_micro_usd, disabled))
                return {'hash': key_hash, 'limit': limit_micro_usd / 1_000_000, 'disabled': disabled}

        conn = FakeConn(asdict(initial))
        with patch.object(b, 'locked', return_value=nullcontext()):
            req = b.drain(conn, key, FakeProvider(), at=1000)

        assert req is not None, f'{scenario}: expected immediate disable write'
        assert req['disabled'] is True, f'{scenario}: expected disabled=True in request'
        assert req['limit_micro_usd'] == 250_000, f'{scenario}: expected limit pinned to settled usage'
        assert provider_writes == [(key, 250_000, True)], f'{scenario}: provider.write must receive disabled=True'


def test_gr_fence_refuses_unversioned_public_bio_reserve_matching_guest_row_when_scopes_enabled(monkeypatch):
    """G-R (§6.6, HR-6 / HR-7): unversioned reserve asserting public_bio on a guest row refuses with audience_version_required when scopes are on."""
    from atum_gateway.audience_turn import VERSION as AUDIENCE_VERSION

    rolled_back = False
    queries = []

    class FakeConn:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        @contextmanager
        def transaction(self):
            nonlocal rolled_back
            try:
                yield
            except BaseException:
                rolled_back = True
                raise

        def execute(self, sql, params=()):
            queries.append((sql, params))

            class Cursor:
                def __init__(self, rows):
                    self._rows = rows

                def fetchone(self):
                    return self._rows[0] if self._rows else None

                def fetchall(self):
                    return self._rows

            if 'host_model_key_check' in sql:
                return Cursor([(True,)])
            if 'guest_contact_lock_for_turn' in sql:
                return Cursor([('contact-1', 2)])
            if "audience_type='guest'" in sql and 'sealed_key' in sql:
                return Cursor([('guest-key-hash', 'sealed-guest-key', 'openai/gpt-6-luna')])
            if 'guest_usage_ceiling' in sql:
                return Cursor([(1_000_000,)])
            if "audience_type='guest'" in sql and 'for share' in sql:
                return Cursor([({'final': False, 'applied_limit': 500_000, 'settled': 0},)])
            if 'select state from atum_private.guest_events' in sql:
                return Cursor([])
            if 'insert into atum_private.guest_events' in sql:
                return Cursor([('$ev1',)])
            if 'select state,result,publication from atum_private.guest_events' in sql:
                return Cursor([('reserved', None, None)])
            raise AssertionError(f'unexpected sql: {sql}')

    custody = Mock()
    custody.open = Mock(return_value='sk-or-guest-key')

    base_payload = dict(
        room='!brokered:test', sender='@friend:test', event='$ev1', assistant='@agent-a:test',
        proof={'private': True, 'sender': '@friend:test', 'members': ['@friend:test', '@agent-a:test'], 'invited': []},
    )
    base_body = dict(
        owner='owner-a', agent='agent-a', computer='comp', incarnation='inc', generation=7,
        phase='reserve', payload=base_payload,
    )

    # HR-6: Scopes enabled + unversioned reserve asserting public bio (via header or payload) -> refused!
    monkeypatch.setenv('ATUM_AUDIENCE_SCOPES_ENABLED', 'true')
    for headers, payload_extra in [
        ({'authorization': 'Bearer tok', 'X-Atum-Stranger-Public-Bio-Enforced': 'true'}, {}),
        ({'authorization': 'Bearer tok', 'X-ATUM-STRANGER-PUBLIC-BIO-ENFORCED': 'true'}, {}),
        ({'authorization': 'Bearer tok'}, {'public_bio_enforced': True}),
    ]:
        rolled_back = False
        queries.clear()
        custody.open.reset_mock()
        body = dict(base_body, payload=dict(base_payload, **payload_extra))
        with patch('atum_gateway.guest_dispatch.value', return_value=True):
            with pytest.raises(ValueError, match='audience_version_required'):
                asyncio.run(dispatch(lambda: FakeConn(), custody, headers, body))
        assert rolled_back is True
        custody.open.assert_not_called()
        assert not any('guest_events' in sql for sql, _ in queries)
        assert not any('stranger_turn_admit' in sql for sql, _ in queries)

    # HTTP /v1/runtime/guest maps the G-R fence refusal to deterministic 503 audience_version_required.
    pytest.importorskip('fastapi')
    pytest.importorskip('httpx')
    from fastapi.testclient import TestClient
    from atum_gateway.model_key import VERSION as BRIDGE_VERSION, application

    custody.open.reset_mock()
    with TestClient(application('postgresql://fixture', custody, connect=FakeConn)) as client:
        res = client.post(
            '/v1/runtime/guest',
            headers={
                'authorization': 'Bearer tok',
                'x-atum-host-bridge-contract': BRIDGE_VERSION,
                'x-atum-stranger-public-bio-enforced': 'true',
            },
            json=base_body,
        )
    assert res.status_code == 503
    assert res.json() == {'error': 'audience_version_required'}
    custody.open.assert_not_called()

    # Non-brokered unversioned friend reserve (no public_bio asserted) still works when scopes are enabled.
    queries.clear()
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        legacy_grant = asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer tok'}, base_body))
    assert legacy_grant['contact'] == 'contact-1'
    assert 'mode' not in legacy_grant

    # HR-7: Scopes off -> unversioned reserve asserting public bio on a guest row preserves legacy friend grant.
    monkeypatch.delenv('ATUM_AUDIENCE_SCOPES_ENABLED', raising=False)
    queries.clear()
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        hr7_grant = asyncio.run(dispatch(
            lambda: FakeConn(), custody,
            {'authorization': 'Bearer tok', 'x-atum-stranger-public-bio-enforced': 'true'},
            base_body,
        ))
    assert hr7_grant['contact'] == 'contact-1'
    assert 'mode' not in hr7_grant
    assert AUDIENCE_VERSION == 'atum.audience-turn/1'


def test_gr_versioned_reserve_with_public_bio_routes_strictly_by_sql_authority(monkeypatch):
    """G-R (§6.6, HR-1..HR-5): SQL decides friend (scoped or legacy) vs genuine stranger regardless of broker public_bio header."""
    from atum_gateway.audience_turn import VERSION as AUDIENCE_VERSION, verified_input_digest

    monkeypatch.setenv('ATUM_AUDIENCE_SCOPES_ENABLED', 'true')
    turn_uuid = '06120000-0000-4000-8000-000000000001'
    source = {
        'room_id': '!brokered:test', 'event_id': '$ev1', 'sender': '@visitor:test',
        'type': 'm.room.message', 'msgtype': 'm.text', 'body': 'Hello from brokered room',
    }
    proof = {
        'private': True, 'sender': '@visitor:test',
        'members': ['@visitor:test', '@agent-a:test'], 'invited': [],
        'source': source,
    }
    digest = verified_input_digest(proof, '!brokered:test', '$ev1', '@visitor:test', '@agent-a:test')

    def run_reserve(*, has_guest_row: bool, compiled_scope, proof_override=None, include_version=True):
        queries = []

        class FakeConn:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def transaction(self):
                return nullcontext()

            def execute(self, sql, params=()):
                queries.append((sql, params))

                class Cursor:
                    def __init__(self, rows):
                        self._rows = rows

                    def fetchone(self):
                        return self._rows[0] if self._rows else None

                    def fetchall(self):
                        return self._rows

                if 'pg_advisory_xact_lock_shared' in sql:
                    return Cursor([(None,)])
                if 'guest_contact_lock_for_turn' in sql:
                    return Cursor([('contact-1', 2)] if has_guest_row else [])
                if "audience_type='guest'" in sql and 'sealed_key' in sql:
                    return Cursor([('guest-key-hash', 'sealed-guest', 'openai/gpt-6-luna')])
                if 'guest_usage_ceiling' in sql:
                    return Cursor([(1_000_000,)])
                if "audience_type='guest'" in sql and 'for share' in sql:
                    return Cursor([({'final': False, 'applied_limit': 500_000, 'settled': 0},)])
                if 'select state from atum_private.guest_events' in sql:
                    return Cursor([])
                if 'insert into atum_private.guest_events' in sql:
                    return Cursor([('$ev1',)])
                if 'select state,result,publication from atum_private.guest_events' in sql:
                    return Cursor([('reserved', None, None)])
                if 'audience_scope_compile' in sql:
                    return Cursor([(compiled_scope,)])
                if 'stranger_turn_admit' in sql:
                    return Cursor([({
                        'mode': 'stranger', 'status': 'admitted', 'session': 'sess-1',
                        'revision': 1, 'room': '!brokered:test', 'event': '$ev1',
                        'sender': '@visitor:test', 'state': 'reserved', 'duplicate': False,
                        'public_bio': 'Public bio only', 'owner_name': 'Alice',
                    },)])
                if "audience_type='stranger_pool'" in sql and 'sealed_key' in sql:
                    return Cursor([('stranger-key-hash', 'sealed-stranger', 'openai/gpt-6-luna')])
                if 'stranger_usage_ceiling' in sql:
                    return Cursor([(1_000_000,)])
                if "audience_type='stranger_pool'" in sql and 'for share' in sql:
                    return Cursor([({'final': False, 'applied_limit': 500_000, 'settled': 0},)])
                raise AssertionError(f'unexpected sql: {sql}')

        custody = Mock()
        custody.open = Mock(side_effect=lambda sealed, owner, key_hash: f'plaintext:{sealed}')
        payload = dict(
            room='!brokered:test', sender='@visitor:test', event='$ev1', assistant='@agent-a:test',
            proof=proof if proof_override is None else proof_override,
        )
        if include_version:
            payload['audience_version'] = AUDIENCE_VERSION
        body = dict(
            owner='owner-a', agent='agent-a', computer='comp', incarnation='inc', generation=7,
            phase='reserve', payload=payload,
        )
        headers = {'authorization': 'Bearer tok', 'x-atum-stranger-public-bio-enforced': 'true'}
        with patch('atum_gateway.guest_dispatch.value', return_value=True) as host_check_mock:
            result = asyncio.run(dispatch(lambda: FakeConn(), custody, headers, body))
        return result, queries, host_check_mock

    # HR-1 / HR-3: Brokered friend room + owner has Friends scope -> audience grant (never stranger).
    hr1, q1, _ = run_reserve(
        has_guest_row=True,
        compiled_scope={'turn': turn_uuid, 'scope': {'version': AUDIENCE_VERSION, 'audience': 'friends'}, 'input_digest': digest, 'completed': False},
    )
    assert hr1['mode'] == 'audience'
    assert hr1['scope'] == {'version': AUDIENCE_VERSION, 'audience': 'friends'}
    assert hr1['key'] == 'plaintext:sealed-guest'
    assert not any('stranger_turn_admit' in sql for sql, _ in q1)

    # HR-2 / HR-3: Brokered friend room + owner has NO Friends scope -> legacy friend grant (never stranger).
    hr2, q2, _ = run_reserve(has_guest_row=True, compiled_scope=None)
    assert hr2['contact'] == 'contact-1'
    assert hr2['key'] == 'plaintext:sealed-guest'
    assert 'mode' not in hr2
    assert not any('stranger_turn_admit' in sql for sql, _ in q2)

    # HR-4: Genuine stranger room (no guest row) with versioned reserve + public_bio header -> stranger grant + in-tx host check.
    hr4, q4, host_check_mock = run_reserve(has_guest_row=False, compiled_scope=None)
    assert hr4['mode'] == 'stranger'
    assert hr4['status'] == 'admitted'
    assert hr4['public_bio'] == 'Public bio only'
    assert hr4['key'] == 'plaintext:sealed-stranger'
    assert not any('audience_scope_compile' in sql for sql, _ in q4)
    # 1 initial check + 1 in-tx check in step 1b (step 1 read-only lookup defers host_check until commit tx).
    assert host_check_mock.call_count == 2

    # HR-5 (versioned invalid source proof on friend row) -> audience_source_required.
    bad_proof = dict(proof, source=dict(source, msgtype='m.notice'))
    with pytest.raises(ValueError, match='audience_source_required'):
        run_reserve(has_guest_row=True, compiled_scope=None, proof_override=bad_proof)

    # HR-5 fallback on genuine stranger (unversioned public_bio reserve, no guest row) -> still admits stranger cleanly.
    hr5_stranger, _, _ = run_reserve(
        has_guest_row=False,
        compiled_scope=None,
        proof_override={'private': True, 'sender': '@visitor:test', 'members': ['@visitor:test', '@agent-a:test'], 'invited': []},
        include_version=False,
    )
    assert hr5_stranger['mode'] == 'stranger'
    assert hr5_stranger['status'] == 'admitted'
