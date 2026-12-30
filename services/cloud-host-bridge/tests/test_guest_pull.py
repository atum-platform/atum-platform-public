import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
import pytest
from token_pull import ShellTokenReader, guest_read
from errors import Failure


def test_guest_pull_fences_both_sides_of_custody():
    host=SimpleNamespace(owners={'owner'})
    row=dict(owner='owner',agent='agent',generation=1,computer='computer',incarnation='incarnation',desired='running',state='active')
    rpc=SimpleNamespace(call=AsyncMock(return_value=row))
    bridge=SimpleNamespace(hosts=AsyncMock(return_value=[host]),rpc=rpc,guest_read=AsyncMock(return_value={'current':True}))
    body=dict(owner='owner',agent='agent',generation=1,phase='current',payload={})
    with patch('auth.authenticate',return_value=host),patch('token_pull.authenticate',return_value=host),patch('filtering.verify_binding'):
        assert asyncio.run(guest_read(bridge,{'x-atum-runtime-credential':'fixture'},body))=={'current':True}
        assert rpc.call.await_count==2
        assert bridge.guest_read.call_args.args[1]['computer']=='computer'
        with pytest.raises(Failure): asyncio.run(guest_read(bridge,{},body))


def test_shell_token_reader_post_preserves_utf8_vietnamese_without_ascii_expansion():
    from app import VERSION

    reader = object.__new__(ShellTokenReader)
    reader.host, reader.port, reader.path, reader.context = 'gateway.invalid', 443, '/v1/runtime/guest', None
    # Construct a 10,025-byte UTF-8 Vietnamese answer that expands past 19,000 bytes under ensure_ascii=True.
    unit = 'Đề nghị xếp lịch trực tuyến ở địa điểm đặc biệt, cảm ơn rất nhiều nhé! '
    unit_bytes = len(unit.encode('utf-8'))
    answer = unit * (10025 // unit_bytes)
    while len(answer.encode('utf-8')) < 10025:
        answer += 'a'
    assert len(answer.encode('utf-8')) == 10025
    binding = {
        'owner': '00000000-0000-4000-8000-000000000001',
        'agent': '00000000-0000-4000-8000-000000000002',
        'generation': 1,
        'computer': '00000000-0000-4000-8000-000000000003',
        'incarnation': '00000000-0000-4000-8000-000000000004',
        'phase': 'completed',
        'payload': {
            'room': '!peer:test',
            'sender': '@alice:test',
            'event': '$e1',
            'assistant': '@agent-a:test',
            'answer': answer,
            'done': True,
            'publication': {
                'kind': 'peer_bot_reply',
                'room': '!peer:test',
                'event': '$e1',
                'done': True,
                'owner_summary': 'Đã thống nhất lịch họp trực tuyến chiều thứ Sáu ở địa điểm đặc biệt với đối tác. ' * 12,
            },
        },
    }
    # Confirm legacy json.dumps(ensure_ascii=True) would have exceeded 16,384 bytes on this payload.
    assert len(json.dumps(binding).encode('utf-8')) > 16384

    import httpx

    captured = {}

    def handler(request):
        captured['target'] = (request.url.host, request.url.port)
        captured['method'] = request.method
        captured['path'] = request.url.path
        captured['body'] = request.content
        captured['headers'] = dict(request.headers)
        return httpx.Response(
            200,
            content=json.dumps({'state': 'completed', 'done': True}).encode('utf-8'),
            headers={'X-Atum-Host-Bridge-Contract': VERSION},
        )

    reader._sync_transport = httpx.MockTransport(handler)
    result = reader.post({'authorization': 'Bearer host-secret'}, binding)
    assert result == {'state': 'completed', 'done': True}
    assert isinstance(captured['body'], bytes)
    assert len(captured['body']) < 16384
    assert b'\\u' not in captured['body']
    assert json.loads(captured['body'].decode('utf-8')) == binding


def test_shell_token_reader_forwards_stranger_header_and_preserves_terminal_errors():
    from app import Bridge, VERSION

    import httpx

    reader = object.__new__(ShellTokenReader)
    reader.host, reader.port, reader.path, reader.context = 'gateway.invalid', 443, '/v1/runtime/guest', None
    captured_headers = {}

    def run_case(status, body_obj):
        def handler(request):
            captured_headers.clear()
            captured_headers.update(dict(request.headers))
            return httpx.Response(
                status,
                content=json.dumps(body_obj).encode('utf-8'),
                headers={'X-Atum-Host-Bridge-Contract': VERSION},
            )

        reader.close()
        reader._sync_transport = httpx.MockTransport(handler)
        return reader.post(
            {
                'authorization': 'Bearer host-secret',
                'X-Atum-Stranger-Public-Bio-Enforced': 'true',
            },
            {'owner': 'o', 'agent': 'a', 'generation': 1, 'computer': 'c', 'incarnation': 'i', 'phase': 'reserve', 'payload': {}},
        )

    # 1. Success forwards X-Atum-Stranger-Public-Bio-Enforced header.
    assert run_case(200, {'mode': 'stranger', 'status': 'admitted'}) == {'mode': 'stranger', 'status': 'admitted'}
    assert captured_headers.get('x-atum-stranger-public-bio-enforced') == 'true'

    # 2. All 3 terminal stranger Gateway errors map to structured Failure (status + code) instead of generic 503.
    for http_status, payload, expected_code in (
        (503, {'error': 'stranger_public_bio_runtime_required'}, 'stranger_public_bio_runtime_required'),
        (402, {'error': 'stranger_pool_exhausted'}, 'stranger_pool_exhausted'),
        (403, {'error': 'forbidden'}, 'stranger_authority_refused'),
        (503, {'error': 'guest_unavailable'}, 'authority_unavailable'),
    ):
        with pytest.raises(Failure) as exc_info:
            run_case(http_status, payload)
        assert exc_info.value.status == http_status
        assert exc_info.value.code == expected_code

        # Bridge.handle preserves both HTTP status and error.code on the wire.
        bridge = Bridge(rpc=SimpleNamespace(), enrollments=())
        with patch.object(bridge, 'dispatch', AsyncMock(side_effect=exc_info.value)):
            wire_status, wire_body = asyncio.run(bridge.handle(
                '/v1/runtime/guest', {'x-atum-contract-version': VERSION}, {'phase': 'reserve'}
            ))
        assert wire_status == http_status
        assert wire_body['error']['code'] == expected_code


def test_shell_token_reader_and_bridge_preserve_audience_refusal_codes_and_unmasked_delivery_claim():
    from app import Bridge, VERSION

    import httpx

    reader = object.__new__(ShellTokenReader)
    reader.host, reader.port, reader.path, reader.context = 'gateway.invalid', 443, '/v1/runtime/guest', None

    for http_status, code, expected_retryable in (
        (429, 'audience_cap', False),
        (409, 'audience_stale', False),
        (409, 'audience_turn_running', True),
        (403, 'audience_revoked', False),
        (503, 'audience_source_too_large', False),
        (503, 'audience_receipt_invalid', False),
    ):
        reader.close()
        reader._sync_transport = httpx.MockTransport(
            lambda _req, _st=http_status, _c=code: httpx.Response(
                _st,
                content=json.dumps({'error': _c}).encode('utf-8'),
                headers={'X-Atum-Host-Bridge-Contract': VERSION},
            )
        )
        with pytest.raises(Failure) as exc_info:
            reader.post(
                {'authorization': 'Bearer host-secret'},
                {'owner': 'o', 'agent': 'a', 'generation': 1, 'computer': 'c', 'incarnation': 'i', 'phase': 'completed', 'payload': {}},
            )
        assert exc_info.value.status == http_status
        assert exc_info.value.code == code

        bridge = Bridge(rpc=SimpleNamespace(), enrollments=())
        with patch.object(bridge, 'dispatch', AsyncMock(side_effect=exc_info.value)):
            wire_status, wire_body = asyncio.run(bridge.handle(
                '/v1/runtime/guest', {'x-atum-contract-version': VERSION}, {'phase': 'completed'}
            ))
        assert wire_status == http_status
        assert wire_body['error']['code'] == code
        assert wire_body['error']['retryable'] is expected_retryable

    # delivery_claim MUST NOT mask a committed claim with a post-call runtime re-check.
    host = SimpleNamespace(owners={'owner'}, computer='computer')
    row = dict(owner='owner', agent='agent', generation=1, computer='computer', incarnation='incarnation', desired='running', state='active')
    rpc = SimpleNamespace(call=AsyncMock(return_value=row))
    bridge = SimpleNamespace(hosts=AsyncMock(return_value=[host]), rpc=rpc, guest_read=AsyncMock(return_value={'deliveryId': 'd1'}))
    body = dict(owner='owner', agent='agent', generation=1, phase='delivery_claim', payload={})
    with patch('auth.authenticate', return_value=host), patch('token_pull.authenticate', return_value=host), patch('filtering.verify_binding'):
        assert asyncio.run(guest_read(bridge, {'x-atum-runtime-credential': 'fixture'}, body)) == {'deliveryId': 'd1'}
        assert rpc.call.await_count == 1

    # Sol R2 P1 #3: Bridge distinguishes pre-dispatch admission 503 vs post-dispatch execution 503 on /v1/runtime/guest.
    rpc_down = SimpleNamespace(call=AsyncMock(side_effect=Failure('authority_unavailable', 503)))
    bridge_pre = Bridge(rpc=rpc_down, enrollments=(), guest_read=AsyncMock(return_value={}))
    with patch('token_pull.authenticate', return_value=host):
        st_pre, env_pre = asyncio.run(bridge_pre.handle(
            '/v1/runtime/guest',
            {'x-atum-contract-version': VERSION, 'x-atum-runtime-credential': 'fixture'},
            body,
        ))
    assert st_pre == 503
    assert env_pre['error']['code'] == 'authority_unavailable'
    assert env_pre['error']['phase'] == 'admission'

    bridge_exec = Bridge(
        rpc=SimpleNamespace(call=AsyncMock(side_effect=lambda name, params: None if name == 'host_payment_authority_floor' else row)),
        enrollments=(),
        guest_read=AsyncMock(side_effect=Failure('authority_unavailable', 503)),
    )
    with patch('token_pull.authenticate', return_value=host), patch('filtering.verify_binding'):
        st_exec, env_exec = asyncio.run(bridge_exec.handle(
            '/v1/runtime/guest',
            {'x-atum-contract-version': VERSION, 'x-atum-runtime-credential': 'fixture'},
            body,
        ))
    assert st_exec == 503
    assert env_exec['error']['code'] == 'authority_unavailable'
    assert env_exec['error']['phase'] == 'execution'
