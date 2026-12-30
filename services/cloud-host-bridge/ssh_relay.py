"""One forced-command OpenSSH call inside the existing admission lease. No replay."""
import asyncio
import hashlib
import json
import os
from pathlib import Path
import signal
import stat
import struct
import tempfile
from auth import canonical_uuid
from errors import Failure
from chatgpt_relay import MAX_RELAY_REQUEST_BYTES, MAX_RELAY_RESPONSE_BYTES
from native_mac import dispatch as native_dispatch

READY = b'ATUM_RELAY_SSH_READY\n'
REMOTE_COMMAND = 'atum-chatgpt-relay'


def custody_name(owner, agent):
    canonical_uuid(owner)
    canonical_uuid(agent)
    return 'agent-' + hashlib.sha256(json.dumps([owner, agent], separators=(',', ':')).encode()).hexdigest()


def relay_limit():
    return min(MAX_RELAY_REQUEST_BYTES, MAX_RELAY_RESPONSE_BYTES,
               max(1, int(os.environ.get('ATUM_RELAY_MAX_BYTES', str(MAX_RELAY_REQUEST_BYTES)))))


def open_identity(root, owner, agent):
    # openat pins the exact binding directory and file, including across rename races.
    relay_gid = int(os.environ['ATUM_RELAY_GID'])
    if relay_gid <= 0:
        raise OSError('invalid relay group')
    # Walk the absolute root too, so ancestor symlinks cannot redirect custody.
    root = Path(root)
    if not root.is_absolute() or '..' in root.parts:
        raise OSError('invalid custody root')
    directory = os.open('/', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for component in root.parts[1:]:
            child = os.open(component, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = child
    except BaseException:
        os.close(directory)
        raise
    try:
        info = os.fstat(directory)
        if info.st_uid != 0 or stat.S_IMODE(info.st_mode) & 0o022:
            raise OSError('unsafe custody root')
        binding = os.open(custody_name(owner, agent), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
    finally:
        os.close(directory)
    try:
        info = os.fstat(binding)
        if info.st_uid != 0 or info.st_gid != relay_gid or stat.S_IMODE(info.st_mode) & ~0o750:
            raise OSError('unsafe custody directory')
        key = os.open('mac-relay-key', os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=binding)
        info = os.fstat(key)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_gid != relay_gid or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) & ~0o640:
            os.close(key)
            raise OSError('unsafe relay key')
        return key
    finally:
        os.close(binding)


async def relay(bridge, headers, body, payload):
    phase = 'admission'
    process = None
    identity = None
    try:
        if any(payload.get(k) != body[k] for k in ('owner','agent','generation')):
            raise Failure('binding_denied')
        limit = relay_limit()
        data = json.dumps(payload, ensure_ascii=False, separators=(',', ':')).encode()
        if len(data) > limit:
            raise Failure('subscription_request_too_large', 413)
        routes = (await native_dispatch(bridge, headers, {k: body[k] for k in ('owner','agent','generation')}))['deviceServices']
        routes = [r for r in routes if 'nativeSsh' in r]
        routes = [r for r in routes if r['deviceServiceId'] == payload.get('device_service_id')]
        if len(routes) != 1:
            raise OSError('no unambiguous current route')
        route = routes[0]['nativeSsh']
        identity = open_identity(os.environ['ATUM_RELAY_CREDENTIALS_ROOT'], body['owner'], body['agent'])
        environment = {'PATH': os.environ.get('PATH', '/usr/local/bin:/usr/bin:/bin'), 'LANG': 'C'}
        for name, filename in (('TUNNEL_SERVICE_TOKEN_ID','mac-access-id'), ('TUNNEL_SERVICE_TOKEN_SECRET','mac-access-secret')):
            value = Path('/etc/atum-bridge', filename).read_text().strip()
            if not value: raise OSError('missing Access credential')
            environment[name] = value
        with tempfile.TemporaryDirectory(prefix='atum-relay-', ignore_cleanup_errors=True) as directory:
            environment['HOME'] = directory
            known = Path(directory, 'known_hosts')
            known.write_text(route['host'] + ' ' + route['knownHost'] + '\n')
            config = Path(directory, 'config')
            # Copy only the opened relay key into the private transient config directory.
            # OpenSSH requires a bridge-owned 0600 copy of the group-readable key.
            key = Path(directory, 'identity')
            with os.fdopen(identity, 'rb') as source:
                identity = None
                with os.fdopen(os.open(key, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600), 'wb') as target:
                    data_key = source.read(16385)
                    if len(data_key) > 16384: raise OSError('oversize relay key')
                    target.write(data_key)
            config.write_text(f'''Host atum-relay
 HostName {route['host']}
 User {route['user']}
 IdentityFile {key}
 UserKnownHostsFile {known}
 GlobalKnownHostsFile /dev/null
 StrictHostKeyChecking yes
 BatchMode yes
 IdentitiesOnly yes
 IdentityAgent none
 ForwardAgent no
 ForwardX11 no
 Tunnel no
 ForwardX11Trusted no
 ClearAllForwardings yes
 RequestTTY no
 ControlMaster no
 ControlPath none
 ConnectTimeout 10
 ConnectionAttempts 1
 EscapeChar none
 LogLevel ERROR
 ProxyCommand cloudflared access ssh --hostname %h
 PermitLocalCommand yes
 LocalCommand printf 'ATUM_RELAY_SSH_READY\\n' >&2
''')
            try:
                process = await asyncio.create_subprocess_exec('ssh', '-T', '-F', str(config), 'atum-relay', REMOTE_COMMAND,
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                    env=environment, start_new_session=True, limit=limit + 4)
                async def ready():
                    # LocalCommand is run by OpenSSH only after authentication. Never send a prompt before it.
                    while True:
                        line = await process.stderr.readline()
                        if not line: raise OSError('ssh did not authenticate')
                        if line == READY: return
                await asyncio.wait_for(ready(), 10)
                async def drain_errors():
                    while await process.stderr.read(4096): pass
                drain = asyncio.create_task(drain_errors())
                try:
                    phase = 'execution'
                    process.stdin.write(struct.pack('!I', len(data)) + data)
                    await process.stdin.drain()
                    size = struct.unpack('!I', await process.stdout.readexactly(4))[0]
                    if not 1 <= size <= limit: raise Failure('subscription_response_too_large',502)
                    return json.loads(await process.stdout.readexactly(size))
                finally:
                    drain.cancel()
                    await asyncio.gather(drain, return_exceptions=True)
            finally:
                if process is not None:
                    process.stdin.close()
                    if process.returncode is None:
                        try: os.killpg(process.pid, signal.SIGKILL)
                        except PermissionError:
                            # macOS can reject killpg after the group leader has exited.
                            try: process.kill()
                            except ProcessLookupError: pass
                        except ProcessLookupError: pass
                    await process.wait()
    except Failure as exc:
        exc.phase = phase
        exc.retryable = phase == 'admission' and exc.code == 'subscription_relay_unavailable'
        raise
    except (OSError, KeyError, ValueError, asyncio.IncompleteReadError, TimeoutError):
        failure = Failure('subscription_relay_unavailable' if phase == 'admission' else 'subscription_relay_expired',503)
        failure.phase = phase
        failure.retryable = phase == 'admission'
        raise failure from None
    finally:
        if identity is not None: os.close(identity)
