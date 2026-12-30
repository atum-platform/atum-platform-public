import asyncio
from unittest.mock import Mock, AsyncMock, patch
from atum_gateway.guest_dispatch import dispatch
import pytest

def test_host_fence_and_scope_are_bound_before_and_after_reservation():
    conn=Mock(); conn.__enter__=Mock(return_value=conn);conn.__exit__=Mock(return_value=False)
    connect=Mock(return_value=conn)
    body=dict(owner='owner',agent='agent',computer='computer',incarnation='incarnation',generation=7,phase='reserve',payload=dict(room='!r:test',sender='@g:test',event='$e',assistant='@a:test',proof={'private':True}))
    authority=Mock();authority.reserve=AsyncMock(return_value={'contact':'c'})
    with patch('atum_gateway.guest_dispatch.value',return_value=True) as check,patch('atum_gateway.guest_dispatch.GuestAuthority',return_value=authority) as factory:
        assert asyncio.run(dispatch(connect,Mock(),{'authorization':'Bearer fixture'},body))=={'contact':'c'}
        assert check.call_count==2
        assert factory.call_args.kwargs==dict(owner='owner',agent='agent',assistant_mxid='@a:test')
        authority.reserve.assert_awaited_once_with('!r:test','@g:test','$e')
    with patch('atum_gateway.guest_dispatch.value',return_value=False),patch('atum_gateway.guest_dispatch.GuestAuthority') as factory:
        with pytest.raises(ValueError):asyncio.run(dispatch(connect,Mock(),{'authorization':'Bearer fixture'},body))
        factory.assert_not_called()


def test_peer_bot_pulls_calling_owners_own_chat_key_and_propagates_published_event(monkeypatch):
    import hashlib
    monkeypatch.setenv('ATUM_PEER_BOT_MODEL', 'openai/gpt-6-luna')
    queries = []
    class FakeCursor:
        def __init__(self, rows): self._rows = rows
        def fetchall(self): return self._rows
        def fetchone(self): return self._rows[0] if self._rows else None
    class FakeConn:
        def __enter__(self): return self
        def __exit__(self, *args): return False
        def transaction(self):
            from contextlib import nullcontext
            return nullcontext()
        def execute(self, sql, params=()):
            queries.append((sql, params))
            if 'peer_bot_room_classify' in sql:
                return FakeCursor([(params[2] == '!peer:test',)])
            if 'peer_bot_turn_admit' in sql:
                return FakeCursor([({
                    'mode': 'peer_bot', 'room': '!peer:test', 'event': '$e1', 'sender': '@alice:test',
                    'revision': 2, 'depth': 0, 'origin': '$e1', 'max_depth': 3, 'remaining_hops': 3,
                    'initiator_mxid': '@alice:test', 'peer_mxid': '@bob:test',
                    'initiator_agent_mxid': '@agent-a:test', 'peer_agent_mxid': '@agent-b:test',
                    'other_agent_mxid': '@agent-b:test', 'state': 'reserved', 'duplicate': False,
                },)])
            if 'select exists(' in sql and 'hermes_usage_keys' in sql:
                assert params == ('owner-key-hash', 'owner-a', True)
                return FakeCursor([(True,)])
            if 'hermes_usage_keys' in sql and "audience_type='owner'" in sql:
                # Strictly calling owner's own key (guest_model=None), never guest key or peer owner's key.
                assert params == ('owner-a',)
                return FakeCursor([('owner-key-hash', 'sealed-owner-key', None)])
            if 'peer_bot_turn_check' in sql:
                return FakeCursor([(True,)])
            if 'peer_bot_turn_complete' in sql:
                return FakeCursor([({'state': 'delivered', 'published_event': params[8], 'done': params[9]},)])
            raise AssertionError(f'unexpected sql: {sql}')

    custody = Mock()
    custody.open = Mock(return_value='sk-or-owner-a-plaintext')

    # Classify phase works without event/proof.
    classify_body = dict(
        owner='owner-a', agent='agent-a', computer='computer', incarnation='incarnation', generation=7,
        phase='classify',
        payload=dict(room='!peer:test', assistant='@agent-a:test'),
    )
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        assert asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer fixture'}, classify_body)) == {'peer_bot': True}

    reserve_body = dict(
        owner='owner-a', agent='agent-a', computer='computer', incarnation='incarnation', generation=7,
        phase='reserve',
        payload=dict(
            room='!peer:test', sender='@alice:test', event='$e1', assistant='@agent-a:test',
            proof={
                'private': True, 'sender': '@alice:test',
                'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
                'invited': [],
            },
        ),
    )
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        grant = asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer fixture'}, reserve_body))
    assert grant['mode'] == 'peer_bot'
    assert grant['key'] == 'sk-or-owner-a-plaintext'
    assert grant['key_hash'] == 'owner-key-hash'
    assert grant['model'] == 'openai/gpt-6-luna'
    custody.open.assert_called_once_with('sealed-owner-key', 'owner-a', 'owner-key-hash')
    assert any("audience_type='owner'" in sql and "purpose='chat'" in sql for sql, _ in queries)
    assert not any("audience_type='guest'" in sql for sql, _ in queries)

    body_sha = hashlib.sha256(b'reply').hexdigest()
    deliver_body = dict(
        owner='owner-a', agent='agent-a', computer='computer', incarnation='incarnation', generation=7,
        phase='delivered',
        payload=dict(
            room='!peer:test', sender='@alice:test', event='$e1', assistant='@agent-a:test',
            proof={
                'private': True, 'sender': '@alice:test',
                'members': ['@alice:test', '@bob:test', '@agent-a:test', '@agent-b:test'],
                'invited': [],
            },
            grant=grant,
            published_event='$sent123',
            done=True,
            published_proof={
                'event_id': '$sent123', 'room_id': '!peer:test', 'sender': '@agent-a:test',
                'source_event': '$e1', 'body_sha256': body_sha,
            },
        ),
    )
    with patch('atum_gateway.guest_dispatch.value', return_value=True):
        delivered = asyncio.run(dispatch(lambda: FakeConn(), custody, {'authorization': 'Bearer fixture'}, deliver_body))
    assert delivered == {'state': 'delivered', 'published_event': '$sent123', 'done': True}
