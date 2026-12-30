"""Host admission lease with selectable controller socket or native SSH relay I/O."""
import asyncio
import json
import os
from auth import authenticate, canonical_uuid
from errors import Failure, REFUSALS
from filtering import verify_binding

# Buffer whole JSON frames only up to DeviceHub's real WebSocket maxPayload,
# DEVICE_HUB_MAX_PAYLOAD_BYTES = 16 * 1024 * 1024 in packages/device-protocol/messages.ts
# (public desktop atum-platform/atum-desktop#65; atum-app feat/chatgpt-relay-assembly-r3).
# Larger buffers cannot traverse that transport; these are memory bounds, not model/context policy.
DEVICE_HUB_MAX_PAYLOAD_BYTES = 16 * 1024 ** 2
MAX_RELAY_REQUEST_BYTES = DEVICE_HUB_MAX_PAYLOAD_BYTES
MAX_RELAY_RESPONSE_BYTES = DEVICE_HUB_MAX_PAYLOAD_BYTES

RELAY_STATUSES = {code: status for code, (_, status) in REFUSALS.items()
                  if code.startswith('subscription_')}
RELAY_REQUEST_KEYS = frozenset((
    'owner', 'agent', 'generation', 'invocation_id', 'connection_id',
    'relay_revision', 'google_latched', 'chatgpt_google_revision', 'request',
))
# Bounded progressive poll backoff during in-flight relay execution: 1s -> 2s -> 4s -> 5s cap.
# Well inside the 75s SQL lease TTL and 58s bridge timeout, while post-completion `check`
# still fences revocation/revision before any response is returned or committed.
RELAY_POLL_INITIAL_SECONDS = 1.0
RELAY_POLL_BACKOFF_FACTOR = 2.0
RELAY_POLL_MAX_SECONDS = 5.0

async def dispatch(bridge, headers, body):
    credential = headers.get('x-atum-runtime-credential')
    transport = None
    revision = None

    def validate_request(_host):
        nonlocal transport, revision
        if not isinstance(body, dict) or set(body) != RELAY_REQUEST_KEYS or not isinstance(body['request'], dict) or type(body['google_latched']) is not bool:
            raise Failure('invalid_request', 400)
        for key in ('owner', 'agent', 'invocation_id', 'connection_id'):
            canonical_uuid(body[key])
        for key in ('generation', 'relay_revision'):
            if type(body[key]) is not int or not (0 if key == 'generation' else 1) <= body[key] <= 9007199254740990:
                raise Failure('invalid_request', 400)
        revision = body['chatgpt_google_revision']
        if revision is not None and (type(revision) is not int or not 1 <= revision <= 9007199254740991):
            raise Failure('invalid_request', 400)
        # DeviceHub maxPayload / whole-message memory bound, shared with HTTP/socket.
        if len(json.dumps(body, ensure_ascii=False, separators=(',', ':')).encode()) > MAX_RELAY_REQUEST_BYTES:
            raise Failure('subscription_request_too_large', 413)
        transport = os.environ.get('ATUM_RELAY_TRANSPORT', 'socket')
        if transport not in ('socket', 'ssh') or (transport == 'socket' and bridge.chatgpt_relay is None):
            raise Failure('subscription_relay_unavailable', 503)
        if not credential:
            raise Failure('credential_denied', 401)

    shared = callable(getattr(bridge, 'shares_host_login', None)) and bridge.shares_host_login(headers)
    if shared:
        host, initial_row = await bridge.host_read(
            headers, 'agent_runtime_credential_check', check=validate_request, credential=credential,
        )
    else:
        host = authenticate(headers, await bridge.hosts())
        if hasattr(bridge, 'require_host_profile'):
            await bridge.require_host_profile(headers, host)
        validate_request(host)
        initial_row = None

    admitted_params = None
    async def authority(action, *, prefetched_row=None):
        nonlocal admitted_params
        if action == 'release':
            return await bridge.rpc.call('host_chatgpt_relay', {**admitted_params, 'p_action':'release'})
        # Body fields are expectations only. Every authority value comes from the authenticated process.
        row = (prefetched_row if prefetched_row is not None
               else await bridge.rpc.call('agent_runtime_credential_check', {'p_credential': credential}))
        verify_binding(row,host,body)
        if row['owner'] not in host.owners or row['desired'] != 'running' or row['state'] != 'active':
            raise Failure('binding_denied')
        params = dict(p_computer=host.computer,p_incarnation=host.incarnation,p_digest=host.digest,
                      p_owner=row['owner'],p_agent=row['agent'],p_generation=row['generation'],
                      p_invocation=body['invocation_id'],p_connection=body['connection_id'],
                      p_revision=body['relay_revision'],p_google=body['google_latched'],
                      p_confirmation=revision,p_action=action)
        if action == 'admit': admitted_params = params
        try:
            return await bridge.rpc.call('host_chatgpt_relay',params)
        except Failure:
            raise
        except Exception as exc:
            # RPC adapter errors expose only a bounded code; never forward arbitrary bodies.
            code = str(exc)
            safe, status = REFUSALS.get(code,('subscription_relay_unavailable',503))
            raise Failure(safe,status) from None

    admitted = await authority('admit', prefetched_row=initial_row)
    task = None
    completed = False
    phase = "admission"
    try:
        async with asyncio.timeout(58):
            request = {**body['request'],'model':admitted['model'],'stream':False}
            # No caller credentials are forwarded to the controller transport.
            phase = "execution"  # From dispatch onward the controller may have run it.
            if transport == 'ssh':
                from ssh_relay import relay
                task = asyncio.create_task(relay(bridge, headers, body, {**admitted,'request':request}))
            else:
                task = asyncio.create_task(bridge.chatgpt_relay({**admitted,'request':request}))
            poll_interval = RELAY_POLL_INITIAL_SECONDS
            while not task.done():
                await asyncio.wait({task}, timeout=poll_interval)
                if not task.done():
                    await authority('check')
                    poll_interval = min(poll_interval * RELAY_POLL_BACKOFF_FACTOR, RELAY_POLL_MAX_SECONDS)
            result = await task
            await authority('check')
            if not isinstance(result,dict) or set(result) != {'status','json'}:
                raise Failure('subscription_relay_failed',503)
            if result['status'] != 200:
                code = result['json'].get('error') if isinstance(result['json'],dict) else None
                raise Failure(code if code in RELAY_STATUSES else 'subscription_relay_failed',
                              RELAY_STATUSES.get(code,503))
            response = result['json']
            # DeviceHub maxPayload / whole-response memory bound; no model policy cap.
            if len(json.dumps(response,ensure_ascii=False,separators=(',',':')).encode()) > MAX_RELAY_RESPONSE_BYTES:
                raise Failure('subscription_response_too_large',502)
            # Whitelist OpenAI completion fields. Credential/error bodies never cross this seam.
            if not isinstance(response,dict) or not isinstance(response.get('choices'),list):
                raise Failure('subscription_relay_failed',503)
            response = {k:v for k,v in response.items() if k in ('id','object','created','model','choices','usage')}
            value = {k:admitted[k] for k in ('connection_id','relay_revision','chatgpt_google_revision')} | {'response':response}
            # The HTTP contract and binding fields share the complete envelope budget.
            from app import VERSION
            envelope = {'contract_version': VERSION, 'data': value}
            if len(json.dumps(envelope,ensure_ascii=False,separators=(',',':')).encode()) > MAX_RELAY_RESPONSE_BYTES:
                raise Failure('subscription_response_too_large',502)
            await authority('complete')
            completed = True
            return value
    except Failure as exc:
        exc.phase = getattr(exc, "phase", phase)
        raise
    except Exception as exc:
        failure = Failure('subscription_relay_expired' if isinstance(exc, TimeoutError) else 'authority_unavailable',503)
        failure.phase = phase
        raise failure from None
    finally:
        if task is not None and not task.done():
            task.cancel()
            # A transport may translate cancellation into a socket/SSH error.
            # Preserve the authority refusal and still release the admission.
            await asyncio.gather(task, return_exceptions=True)
        # Failure to release retains the bounded lease, so revocation cannot report false drain.
        if not completed:
            try: await authority('release')
            except Exception: pass

class ControllerRelay:
    """Length-prefixed JSON over a dedicated, permission-restricted controller Unix socket.

    Closing this socket MUST abort the controller's relay signal. No retries.
    """
    def __init__(self, config):
        import os
        self.path = config['socket_path']
        self.expected_uid = config.get('expected_uid', os.getuid())
        if type(self.expected_uid) is not int or self.expected_uid < 0:
            raise ValueError('invalid controller relay UID')
        if not isinstance(self.path,str) or not os.path.isabs(self.path):
            raise ValueError('invalid controller relay socket')

    def verify_peer(self, writer):
        import os
        import socket
        import stat
        import struct
        info = os.stat(self.path)
        parent = os.stat(os.path.dirname(self.path))
        if not stat.S_ISSOCK(info.st_mode) or parent.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
            raise Failure('subscription_relay_unavailable',503)
        peer = writer.get_extra_info('socket')
        if hasattr(socket, 'SO_PEERCRED'):
            _, uid, _ = struct.unpack('3i',peer.getsockopt(socket.SOL_SOCKET,socket.SO_PEERCRED,12))
        else:
            # macOS LOCAL_PEERCRED exposes xucred: version, uid, ngroups, groups.
            version, uid = struct.unpack_from('=II',peer.getsockopt(0,1,76))
            if version != 0: raise Failure('subscription_relay_unavailable',503)
        if uid != self.expected_uid:
            raise Failure('subscription_relay_unavailable',503)

    async def __call__(self, payload):
        import struct
        writer = None
        phase = "admission"
        try:
            reader, writer = await asyncio.open_unix_connection(self.path,limit=MAX_RELAY_RESPONSE_BYTES)
            self.verify_peer(writer)
            data = json.dumps(payload,ensure_ascii=False,separators=(',',':')).encode()
            # A whole socket frame cannot usefully exceed DeviceHub maxPayload.
            if len(data)>MAX_RELAY_REQUEST_BYTES: raise Failure('subscription_request_too_large',413)
            phase = 'execution'
            writer.write(struct.pack('!I',len(data))+data)
            await writer.drain()
            size = struct.unpack('!I',await reader.readexactly(4))[0]
            # Bound response allocation to DeviceHub maxPayload before readexactly.
            if not 1 <= size <= MAX_RELAY_RESPONSE_BYTES: raise Failure('subscription_response_too_large',502)
            return json.loads(await reader.readexactly(size))
        except Failure as exc:
            exc.phase = phase
            raise
        except (OSError,ValueError,asyncio.IncompleteReadError):
            failure = Failure('subscription_relay_unavailable',503)
            failure.phase = phase
            raise failure from None
        finally:
            if writer is not None:
                writer.close()
                try: await writer.wait_closed()
                except OSError: pass
