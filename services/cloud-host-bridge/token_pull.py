"""Supervisor pull of Shell-custodied tokens; never a host push."""
import asyncio
import hashlib
import importlib.util
from http.cookiejar import CookieJar, DefaultCookiePolicy
import json
import re
import ssl
import threading
import uuid
from urllib.parse import urlsplit
from weakref import WeakKeyDictionary
import httpx
from auth import authenticate, canonical_uuid
from errors import Failure
import filtering
from rpc import PAYMENT_AUTHORITY_PROFILE

_HTTP2_AVAILABLE = importlib.util.find_spec('h2') is not None
_STALE_CONNECTION_ERRORS = (
    httpx.RemoteProtocolError, httpx.ReadError, httpx.WriteError, httpx.CloseError,
)
PAYMENT_AUTHORITY_REFUSAL_CODES = frozenset((
    'binding_denied', 'payer_stopped', 'payment_authority_denied', 'payment_authority_changed',
    'key_not_provisioned', 'key_disabled', 'key_cap_unconfirmed',
))
HEX64 = re.compile(r'^[a-f0-9]{64}$')
ROOM_ID = re.compile(r'^![^\s]{2,511}$')
EVENT_ID = re.compile(r'^\$[^\s]{1,511}$')
PLUGIN_REVISION = re.compile(r'^[A-Za-z0-9._:@/-]{1,200}$')
UTC_ISO = re.compile(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|\+00:00)$')
FORBIDDEN_TURN_RECEIPT_KEYS = frozenset((
    'capability', 'capabilityDigest', 'hold', 'reservation', 'balance', 'amount', 'payer', 'operationId',
    'credentialRef', 'credential_ref', 'rawCredential', 'raw_credential', 'grantToken', 'grant_token',
))
_HEALTH_REPORT_ORDER = (
    'schemaVersion', 'healthy', 'pluginRevision', 'imageLabel', 'joinedRooms', 'pendingInvites', 'containerStartedAt',
)
_HEALTH_REPORT_V2_ORDER = (
    'schemaVersion', 'complete', 'healthy', 'pluginRevision', 'imageLabel',
    'joinedRooms', 'pendingInvites', 'containerStartedAt',
)
HEALTH_REPORT_KEYS = frozenset(_HEALTH_REPORT_ORDER)
HEALTH_REPORT_V2_KEYS = frozenset(_HEALTH_REPORT_V2_ORDER)
HEALTH_V1_MAX_ROOMS = 255  # Existing v1 reporters truncate at 256; require v2 completeness at the boundary.
HEALTH_V2_MAX_ROOMS = 4096
HEALTH_RECEIPT_KEYS = frozenset(('schemaVersion', 'recorded', 'restartPending', 'outsidePartition'))
AUDIENCE_ERROR_STATUS = {
    **{c: 503 for c in ('audience_binding_invalid', 'audience_source_required', 'audience_source_too_large',
                        'audience_id_invalid', 'audience_receipt_invalid', 'audience_version_required',
                        'audience_model_unavailable')},
    **{c: 403 for c in ('audience_revoked', 'audience_denied', 'audience_phase_refused')},
    **{c: 409 for c in ('audience_stale', 'audience_turn_running', 'audience_receipt_required')},
    'audience_cap': 429,
}

def _shares_host_login(bridge, headers):
    shares = getattr(bridge, 'shares_host_login', None)
    return callable(shares) and shares(headers) is True

def _validate_envelope(body, uuid_keys=('owner', 'agent')):
    for key in uuid_keys:
        canonical_uuid(body[key])
    if type(body['generation']) is not int or not 0 <= body['generation'] <= 9007199254740990:
        raise Failure('invalid_request', 400)

def _json_error(data):
    try:
        doc = json.loads(data)
        return doc.get('error') if isinstance(doc, dict) else None
    except (ValueError, AttributeError):
        return None

async def _host_rpc(bridge, headers, shared, name, *, check=None, followup=None, credential=None, host=None):
    """Run one host-authenticated SQL read/follow-up, delegating to Bridge.host_rpc when present."""
    if callable(getattr(bridge, 'host_rpc', None)):
        return await bridge.host_rpc(
            headers, name, check=check, followup=followup, credential=credential,
            host=host, shared=shared, authenticate_fn=authenticate,
        )
    if host is None:
        host = authenticate(headers, await bridge.hosts())
        if hasattr(bridge, 'require_host_profile'):
            await bridge.require_host_profile(headers, host)
        if check is not None:
            check(host)
    params = ({'p_credential': credential} if name == 'agent_runtime_credential_check'
              else {'p_computer': host.computer, 'p_incarnation': host.incarnation, 'p_digest': host.digest})
    result = await bridge.rpc.call(name, params)
    if followup is not None:
        step, step_params = followup(host, result)
        result = await bridge.rpc.call(step, step_params)
    return host, result

async def _fenced_pull(
    current, reader, headers, payload_fn, *,
    recheck_on_error=False, skip_post_check=False, execution_phase=False, validate_result=None,
):
    """Recheck authority before and after outbound HTTP I/O; never hold a DB session across I/O."""
    before = await current()
    if reader is None:
        raise Failure('authority_unavailable', 503)
    try:
        result = await reader(headers, payload_fn(before))
    except Exception as exc:
        if recheck_on_error:
            # A confirmed revocation supersedes the failed read; an inconclusive
            # recheck must not turn an outage into a permanent denial.
            try:
                await current()
            except Failure as recheck:
                if recheck.status == 403:
                    raise recheck from None
            except Exception:
                pass
        if execution_phase:
            if isinstance(exc, Failure):
                exc.phase = 'execution'
                raise
            err = Failure('authority_unavailable', 503)
            err.phase = 'execution'
            raise err from exc
        raise
    if not skip_post_check and await current() != before:
        err = Failure('binding_denied')
        if execution_phase:
            err.phase = 'execution'
        raise err
    return validate_result(result) if validate_result is not None else result

def _process_identity(row):
    identity = {k: row[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation', 'audience')}
    if row['audience'] in ('company', 'member'):
        # Include membership incarnation and authority revisions even for a same-placement refresh.
        identity['company_binding'] = json.dumps(row['company_binding'], sort_keys=True, separators=(',', ':'))
    return identity

async def _fenced_credential_pull(
    bridge, headers, body, *, reader_attr, payload_fn,
    allow_member=False, require_company=False, allow_company=True, include_audience=True,
    skip_post_check=False, credential_first=True, execution_phase=False, validate_result=None,
):
    """Before/after process-bearer fencing with pooled host_read support."""
    credential = headers.get('x-atum-runtime-credential')
    if credential_first and not credential:
        raise Failure('credential_denied', 401)
    shared = _shares_host_login(bridge, headers)
    scope = {k: body[k] for k in ('owner', 'agent', 'generation')}

    def require_credential(_host):
        if not credential:
            raise Failure('credential_denied', 401)

    async def current():
        host, row = await _host_rpc(
            bridge, headers, shared, 'agent_runtime_credential_check',
            check=None if credential_first else require_credential, credential=credential)
        filtering.verify_binding(row, host, scope, allow_member=allow_member)
        if ((require_company and row['audience'] not in ('company', 'member'))
                or (not allow_company and row['audience'] in ('company', 'member'))
                or row['desired'] != 'running' or row['state'] != 'active' or body['owner'] not in host.owners):
            raise Failure('binding_denied')
        return _process_identity(row) if include_audience else {
            k: row[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}

    return await _fenced_pull(
        current, getattr(bridge, reader_attr, None), headers, lambda before: payload_fn(before, credential),
        skip_post_check=skip_post_check, execution_phase=execution_phase, validate_result=validate_result)

async def read(bridge, headers, body, *, model=False, opencode=False, openrouter_free=False):
    if not isinstance(body, dict):
        raise Failure('invalid_request', 400)
    has_purpose, purpose = 'purpose' in body, body.get('purpose')
    if has_purpose and (not model or purpose != 'video'):
        raise Failure('invalid_request', 400)
    has_authority, authority = 'authority' in body, None
    if has_authority:
        raw = body['authority']
        if (not model or has_purpose or not isinstance(raw, dict) or set(raw) != {'profile', 'decisionId'}
                or raw['profile'] != PAYMENT_AUTHORITY_PROFILE
                or not isinstance(raw['decisionId'], str) or not HEX64.fullmatch(raw['decisionId'])):
            raise Failure('invalid_request', 400)
        authority = {'profile': raw['profile'], 'decisionId': raw['decisionId']}
    body = {k: v for k, v in body.items() if k not in ('purpose', 'authority')} if (has_purpose or has_authority) else body
    if set(body) != {'owner', 'agent', 'computer', 'incarnation', 'generation'}:
        raise Failure('invalid_request', 400)
    reader = (bridge.openrouter_free_read if openrouter_free else bridge.model_read if model
              else bridge.opencode_read if opencode else bridge.token_read)
    if reader is None:
        raise Failure('authority_unavailable', 503)

    def check_target(host):
        _validate_envelope(body, ('owner', 'agent', 'computer', 'incarnation'))
        if body['owner'] not in host.owners or body['computer'] != host.computer or body['incarnation'] != host.incarnation:
            raise Failure('binding_denied')

    shared, host = _shares_host_login(bridge, headers), None

    async def current():
        nonlocal host
        def validate_row(h, rows):
            filtered = filtering.rows_for_owner(rows, h, body['owner'])
            row = next((r for r in filtered if all(r[k] == body[k] for k in body)), None)
            if row is None or row['desired'] not in (('running',) if model or openrouter_free else ('running', 'draining')):
                raise Failure('binding_denied')
            if (model or openrouter_free) and (row['state'] != 'active' or row['runtime'] != 'hermes'):
                raise Failure('binding_denied')
            return row

        if model or openrouter_free:
            matched = {}
            def key_check_followup(h, rows):
                matched['row'] = validate_row(h, rows)
                return 'host_model_key_check', dict(
                    p_computer=h.computer, p_incarnation=h.incarnation, p_digest=h.digest,
                    p_owner=body['owner'], p_agent=body['agent'], p_generation=body['generation'])
            host, allowed = await _host_rpc(
                bridge, headers, shared, 'agent_runtime_host_snapshot',
                check=check_target, followup=key_check_followup, host=host)
            if allowed is False:
                raise Failure('binding_denied')
            if allowed is not True:
                raise Failure('authority_unavailable', 503)
            row = matched['row']
        else:
            host, rows = await _host_rpc(bridge, headers, shared, 'agent_runtime_host_snapshot', check=check_target, host=host)
            row = validate_row(host, rows)
        return {k: row[k] for k in body}

    def validate(result):
        if opencode:
            return opencode_only(result)
        if openrouter_free and not (result == {'state': 'disconnected'} or isinstance(result, dict)
                and set(result) == {'api_key'} and isinstance(result['api_key'], str) and result['api_key']):
            raise Failure('authority_unavailable', 503)
        return result

    return await _fenced_pull(
        current, reader, headers,
        lambda binding: ({**binding, 'purpose': 'video'} if purpose == 'video'
                         else {**binding, 'authority': authority} if authority is not None else binding),
        recheck_on_error=True, validate_result=validate)

def opencode_only(result):
    """The OpenCode-only mint answers {state:'disconnected', opencode_go?} and nothing else. Anything that could be a Codex/ChatGPT credential,
    or any shape this endpoint does not own, is refused whole: the credential never crosses the bridge by this route, whatever Shell sent."""
    if (not isinstance(result, dict) or not set(result) <= {'state', 'opencode_go'} or result.get('state') != 'disconnected'
            or ('opencode_go' in result and not isinstance(result['opencode_go'], dict))):
        raise Failure('authority_unavailable', 503)
    return result

class ShellTokenReader:
    # httpcore evicts returning sockets while the total pool exceeds the
    # keepalive limit. Retain one full eight-request wave for reuse.
    MAX_IDLE_CONNECTIONS = 8
    IDLE_TTL_SECONDS = 30.0
    TIMEOUT_SECONDS = 45
    MAX_RESPONSE_BYTES = 16384

    def __init__(self, config):
        url = urlsplit(config['url'])
        if url.scheme != 'https' or not url.hostname or url.username or url.password or url.query or url.fragment:
            raise ValueError('invalid Shell token endpoint')
        self.scheme, self.host, self.port, self.path = 'https', url.hostname, url.port or 443, url.path
        self.context = ssl.create_default_context(cafile=config['ca_file'])
        self.context.load_cert_chain(config['cert_file'], config['key_file'])
        self._client_lock = threading.Lock()
        self._sync_client = None
        self._async_clients = WeakKeyDictionary()
        self._closed = False

    def _client_kwargs(self, transport=None):
        verify = self.context if getattr(self, 'context', None) is not None else True
        kwargs = {
            'http2': _HTTP2_AVAILABLE,
            'verify': verify,
            'limits': httpx.Limits(
                # Keep max_connections equal to max_keepalive_connections so httpcore
                # reuses returning mTLS sockets for queued burst callers instead of
                # evicting and re-handshaking every socket above the keepalive cap.
                max_keepalive_connections=self.MAX_IDLE_CONNECTIONS,
                max_connections=self.MAX_IDLE_CONNECTIONS,
                keepalive_expiry=self.IDLE_TTL_SECONDS,
            ),
            'timeout': httpx.Timeout(self.TIMEOUT_SECONDS),
            'follow_redirects': False,
            'trust_env': False,
            'cookies': CookieJar(policy=DefaultCookiePolicy(allowed_domains=())),
        }
        if transport is not None:
            kwargs['transport'] = transport
        return kwargs

    def _url(self):
        return f'{getattr(self, "scheme", "https")}://{self.host}:{self.port}{self.path}'

    def _get_async_client(self):
        loop = asyncio.get_running_loop()
        clients = getattr(self, '_async_clients', None)
        if clients is None:
            clients = WeakKeyDictionary()
            self._async_clients = clients
        client = clients.get(loop)
        if client is None or client.is_closed:
            client = httpx.AsyncClient(**self._client_kwargs(getattr(self, '_async_transport', None)))
            clients[loop] = client
        return client

    def _get_sync_client(self):
        lock = getattr(self, '_client_lock', None)
        if lock is None:
            lock = threading.Lock()
            self._client_lock = lock
        with lock:
            client = getattr(self, '_sync_client', None)
            if client is None or client.is_closed:
                client = httpx.Client(**self._client_kwargs(getattr(self, '_sync_transport', None)))
                self._sync_client = client
            return client

    @staticmethod
    def _idle_count(client):
        pool = getattr(getattr(client, '_transport', None), '_pool', None)
        conns = getattr(pool, 'connections', None)
        if not conns:
            return 0
        return sum(1 for conn in conns if getattr(conn, 'is_idle', lambda: False)())

    def idle_connection_count(self):
        total = 0
        sync_client = getattr(self, '_sync_client', None)
        if sync_client is not None and not sync_client.is_closed:
            total += self._idle_count(sync_client)
        for client in list(getattr(self, '_async_clients', {}).values()):
            if not client.is_closed:
                total += self._idle_count(client)
        return total

    @staticmethod
    def _reply_connection(reply):
        hc_stream = getattr(getattr(getattr(reply, 'stream', None), '_stream', None), '_httpcore_stream', None)
        pool_req = getattr(hc_stream, '_pool_request', None)
        conn = getattr(pool_req, 'connection', None)
        if conn is not None:
            return conn
        return getattr(getattr(hc_stream, '_stream', None), '_connection', None)

    @classmethod
    def _drop_reply_connection(cls, reply):
        conn = cls._reply_connection(reply)
        close = getattr(conn, 'close', None)
        if callable(close):
            try:
                close()
            except Exception:
                pass

    @classmethod
    async def _adrop_reply_connection(cls, reply):
        conn = cls._reply_connection(reply)
        aclose = getattr(conn, 'aclose', None)
        if callable(aclose):
            try:
                await aclose()
            except Exception:
                pass

    def close(self):
        self._closed = True
        lock = getattr(self, '_client_lock', None)
        if lock is not None:
            with lock:
                sync_client, self._sync_client = getattr(self, '_sync_client', None), None
        else:
            sync_client, self._sync_client = getattr(self, '_sync_client', None), None
        if sync_client is not None and not sync_client.is_closed:
            sync_client.close()

    async def aclose(self):
        self.close()
        clients = getattr(self, '_async_clients', None)
        if clients is not None:
            for client in list(clients.values()):
                if not client.is_closed:
                    await client.aclose()
            clients.clear()

    def _prepare_request(self, headers, binding):
        from app import VERSION
        allowed = {'authorization', 'x-atum-runtime-credential', 'x-atum-computer',
                   'x-atum-incarnation', 'x-atum-stranger-public-bio-enforced'}
        forward = {k.lower(): v for k, v in headers.items() if k.lower() in allowed}
        if self.path.endswith(('/company/turn', '/company/health')):
            forward['x-atum-company-host'] = '1'
        forward.update({'X-Atum-Host-Bridge-Contract': VERSION, 'Content-Type': 'application/json',
                        'Idempotency-Key': str(uuid.uuid4())})
        payload = json.dumps(binding, ensure_ascii=False, separators=(',', ':')).encode('utf-8')
        return forward, payload, VERSION

    def _handle_response(self, status_code, resp_headers, data, binding, version):
        if len(data) > self.MAX_RESPONSE_BYTES or resp_headers.get('X-Atum-Host-Bridge-Contract') != version:
            raise Failure('authority_unavailable', 503)
        if binding.get('purpose') == 'video' and model_error(data, status_code):
            raise Failure('video_consent_required', 403)
        if 'authority' in binding:
            refused = payment_authority_model_error(data, status_code)
            if refused is not None:
                raise Failure(refused, 403)
        if self.path == '/v1/runtime/guest' and status_code != 200:
            stranger_failure = guest_error(data, status_code)
            if stranger_failure is not None:
                raise stranger_failure
        if self.path.endswith(('/company/turn', '/company/health')) and status_code == 403:
            raise Failure('matrix_denied', 403)
        if status_code != 200:
            raise Failure('authority_unavailable', 503)
        return json.loads(data)

    @classmethod
    def _content_length_exceeds_cap(cls, resp_headers):
        raw = resp_headers.get('content-length')
        if raw is None:
            return False
        try:
            return int(raw.strip()) > cls.MAX_RESPONSE_BYTES
        except ValueError:
            return False

    async def __call__(self, headers, binding):
        forward, payload, version = self._prepare_request(headers, binding)
        client = self._get_async_client()
        url = self._url()
        for attempt in range(2):
            had_idle = self._idle_count(client) > 0
            got_response = False
            try:
                async with client.stream('POST', url, content=payload, headers=forward) as reply:
                    got_response = True
                    if self._content_length_exceeds_cap(reply.headers):
                        await self._adrop_reply_connection(reply)
                        raise Failure('authority_unavailable', 503)
                    chunks = bytearray()
                    async for chunk in reply.aiter_bytes():
                        chunks.extend(chunk)
                        if len(chunks) > self.MAX_RESPONSE_BYTES:
                            await self._adrop_reply_connection(reply)
                            raise Failure('authority_unavailable', 503)
                    data = bytes(chunks)
                    if reply.status_code >= 500 or reply.headers.get('X-Atum-Host-Bridge-Contract') != version:
                        await self._adrop_reply_connection(reply)
                    return self._handle_response(reply.status_code, reply.headers, data, binding, version)
            except _STALE_CONNECTION_ERRORS:
                if got_response:
                    raise Failure('authority_unavailable', 503) from None
                # Only the read-only model-key endpoint is replayable on a stale pooled socket.
                if had_idle and attempt == 0 and self.path == '/v1/runtime/model-key':
                    continue
                raise

    def post(self, headers, binding):
        forward, payload, version = self._prepare_request(headers, binding)
        client = self._get_sync_client()
        url = self._url()
        for attempt in range(2):
            had_idle = self._idle_count(client) > 0
            got_response = False
            try:
                with client.stream('POST', url, content=payload, headers=forward) as reply:
                    got_response = True
                    if self._content_length_exceeds_cap(reply.headers):
                        self._drop_reply_connection(reply)
                        raise Failure('authority_unavailable', 503)
                    chunks = bytearray()
                    for chunk in reply.iter_bytes():
                        chunks.extend(chunk)
                        if len(chunks) > self.MAX_RESPONSE_BYTES:
                            self._drop_reply_connection(reply)
                            raise Failure('authority_unavailable', 503)
                    data = bytes(chunks)
                    if reply.status_code >= 500 or reply.headers.get('X-Atum-Host-Bridge-Contract') != version:
                        self._drop_reply_connection(reply)
                    return self._handle_response(reply.status_code, reply.headers, data, binding, version)
            except _STALE_CONNECTION_ERRORS:
                if got_response:
                    raise Failure('authority_unavailable', 503) from None
                if had_idle and attempt == 0 and self.path == '/v1/runtime/model-key':
                    continue
                raise

async def matrix_read(bridge, headers, body):
    """The process bearer is independently rechecked before and after Shell/MAS I/O."""
    if set(body) != {'owner', 'agent', 'generation'}:
        raise Failure('invalid_request', 400)
    _validate_envelope(body)
    s2 = bool(getattr(bridge, 'company_s2_enabled', False))
    return await _fenced_credential_pull(
        bridge, headers, body, reader_attr='matrix_read',
        payload_fn=lambda _before, cred: {
            **body, 'operationId': str(uuid.uuid4()),
            'processCredentialId': hashlib.sha256(cred.encode()).hexdigest()},
        allow_member=s2, allow_company=s2)

def _validate_company_turn_request(body):
    if set(body) != {'owner', 'agent', 'generation', 'room', 'event', 'phase', 'request'}:
        raise Failure('invalid_request', 400)
    _validate_envelope(body)
    room, event, phase, req = body['room'], body['event'], body['phase'], body['request']
    if (not isinstance(room, str) or not ROOM_ID.fullmatch(room)
            or not isinstance(event, str) or not EVENT_ID.fullmatch(event)
            or phase not in ('reserve', 'check', 'settle') or not isinstance(req, dict)
            or not isinstance(req.get('capabilityDigest'), str) or not HEX64.fullmatch(req['capabilityDigest'])):
        raise Failure('invalid_request', 400)
    if phase == 'reserve':
        if set(req) != {'capabilityDigest'}:
            raise Failure('invalid_request', 400)
    elif phase == 'check':
        if (set(req) != {'capabilityDigest', 'kind', 'chunkIndex', 'chunkCount', 'payloadDigest'}
                or not isinstance(req['payloadDigest'], str) or not HEX64.fullmatch(req['payloadDigest'])
                or type(req['chunkIndex']) is not int or type(req['chunkCount']) is not int):
            raise Failure('invalid_request', 400)
        if req['kind'] == 'reply':
            if not (0 <= req['chunkIndex'] <= 255 and 1 <= req['chunkCount'] <= 256 and req['chunkIndex'] < req['chunkCount']):
                raise Failure('invalid_request', 400)
        elif req['kind'] != 'notice' or req['chunkIndex'] != 0 or req['chunkCount'] != 1:
            raise Failure('invalid_request', 400)
    elif set(req) != {'capabilityDigest', 'answered'} or type(req['answered']) is not bool:
        raise Failure('invalid_request', 400)
    return {'room': room, 'event': event, 'phase': phase, 'request': req}

def _check_no_forbidden_receipt_keys(value):
    if isinstance(value, dict):
        for key, item in value.items():
            lower = str(key).lower()
            if (key in FORBIDDEN_TURN_RECEIPT_KEYS or 'token' in lower or 'secret' in lower or 'credential' in lower
                    or lower.replace('_', '') in ('authorization', 'cookie', 'password', 'apikey', 'privatekey')):
                raise Failure('authority_unavailable', 503)
            _check_no_forbidden_receipt_keys(item)
    elif isinstance(value, str) and re.search(r'cbmg?_[A-Za-z0-9_-]{43}', value):
        raise Failure('authority_unavailable', 503)
    elif isinstance(value, list):
        for item in value:
            _check_no_forbidden_receipt_keys(item)

def _validate_company_turn_receipt(result):
    if not isinstance(result, dict):
        raise Failure('authority_unavailable', 503)
    _check_no_forbidden_receipt_keys(result)
    return result

async def company_turn_read(bridge, headers, body):
    """Proxy atum.company-turn/2 to Shell with default-OFF flag and before/after process checks."""
    if not getattr(bridge, 'company_s2_enabled', False):
        raise Failure('authority_unavailable', 503)
    turn_payload = _validate_company_turn_request(body)
    return await _fenced_credential_pull(
        bridge, headers, body, reader_attr='company_turn_read', payload_fn=lambda _before, _cred: turn_payload,
        allow_member=True, require_company=True, validate_result=_validate_company_turn_receipt)

def _validate_room_list(value, *, max_rooms):
    if not isinstance(value, list):
        raise Failure('invalid_request', 400)
    if len(value) > max_rooms:
        raise Failure('health_room_overflow', 400)
    if (any(not isinstance(item, str) or not ROOM_ID.fullmatch(item) for item in value)
            or len(set(value)) != len(value)):
        raise Failure('invalid_request', 400)

def _validate_company_health_request(body):
    """The host's process envelope plus 0655 v1 (<256 rooms) or 0672 S1 v2 complete (<=4096 rooms) p_report."""
    version = body.get('schemaVersion')
    if type(version) is not int or version not in (1, 2):
        raise Failure('invalid_request', 400)
    if version == 1:
        if set(body) != {'owner', 'agent', 'generation'} | HEALTH_REPORT_KEYS:
            raise Failure('invalid_request', 400)
        max_rooms = HEALTH_V1_MAX_ROOMS
        key_order = _HEALTH_REPORT_ORDER
    else:
        if set(body) != {'owner', 'agent', 'generation'} | HEALTH_REPORT_V2_KEYS:
            raise Failure('invalid_request', 400)
        if body['complete'] is False:
            raise Failure('health_room_overflow', 400)
        if body['complete'] is not True:
            raise Failure('invalid_request', 400)
        max_rooms = HEALTH_V2_MAX_ROOMS
        key_order = _HEALTH_REPORT_V2_ORDER
    _validate_envelope(body)
    if (type(body['healthy']) is not bool or type(body['imageLabel']) is not bool
            or not isinstance(body['pluginRevision'], str) or not PLUGIN_REVISION.fullmatch(body['pluginRevision'])
            or not isinstance(body['containerStartedAt'], str) or not UTC_ISO.fullmatch(body['containerStartedAt'])):
        raise Failure('invalid_request', 400)
    _validate_room_list(body['joinedRooms'], max_rooms=max_rooms)
    _validate_room_list(body['pendingInvites'], max_rooms=max_rooms)
    if set(body['joinedRooms']) & set(body['pendingInvites']):
        raise Failure('invalid_request', 400)
    try:
        filtering.timestamp(body['containerStartedAt'])
    except Failure:
        raise Failure('invalid_request', 400) from None
    return {k: list(body[k]) if k in ('joinedRooms', 'pendingInvites') else body[k] for k in key_order}

def _validate_company_health_receipt(result):
    """Shell answers {profile, health}; health is exactly 0655's receipt."""
    health = result.get('health') if isinstance(result, dict) else None
    if (not isinstance(health, dict) or set(health) != HEALTH_RECEIPT_KEYS
            or type(health['schemaVersion']) is not int or health['schemaVersion'] != 1
            or health['recorded'] is not True
            or type(health['restartPending']) is not bool or type(health['outsidePartition']) is not bool):
        raise Failure('authority_unavailable', 503)
    return result

async def company_health_read(bridge, headers, body):
    """Proxy §4.7 cohort host health report to Shell with default-OFF flag and before/after checks."""
    if not getattr(bridge, 'company_s2_enabled', False):
        raise Failure('authority_unavailable', 503)
    health_payload = _validate_company_health_request(body)
    return await _fenced_credential_pull(
        bridge, headers, body, reader_attr='company_health_read', payload_fn=lambda _before, _cred: health_payload,
        allow_member=True, require_company=True, validate_result=_validate_company_health_receipt)

def model_error(data, status):
    err = _json_error(data) if status == 403 else None
    return isinstance(err, dict) and err.get('code') == 'video_consent_required'

def payment_authority_model_error(data, status):
    err = _json_error(data) if status == 403 else None
    if (isinstance(err, dict) and err.get('kind') == 'refused' and err.get('retryable') is False
            and isinstance(err.get('code'), str) and err['code'] in PAYMENT_AUTHORITY_REFUSAL_CODES):
        return err['code']
    return None

def guest_error(data, status):
    err = _json_error(data)
    code = err if isinstance(err, str) else err.get('code') if isinstance(err, dict) and isinstance(err.get('code'), str) else None
    if code in AUDIENCE_ERROR_STATUS:
        return Failure(code, status if status in (400, 403, 409, 429, 503) else AUDIENCE_ERROR_STATUS[code])
    if code == 'stranger_public_bio_runtime_required':
        return Failure('stranger_public_bio_runtime_required', 503)
    if status == 402 or code == 'stranger_pool_exhausted':
        return Failure('stranger_pool_exhausted', 402)
    if status == 403 or code == 'stranger_authority_refused':
        return Failure('stranger_authority_refused', 403)
    return None

async def guest_read(bridge, headers, body):
    """Same host enrollment + runtime fence as Matrix custody pulls."""
    if bridge.guest_read is None or set(body) != {'owner', 'agent', 'generation', 'phase', 'payload'}:
        raise Failure('invalid_request', 400)
    # Gateway serializes host_model_key_check inside the SQL transaction for one-shot
    # delivery_claim; do not mask a committed claim with a later, separate check.
    return await _fenced_credential_pull(
        bridge, headers, body, reader_attr='guest_read',
        payload_fn=lambda before, _cred: {**before, 'phase': body['phase'], 'payload': body['payload']},
        allow_member=False, allow_company=True, include_audience=False,
        skip_post_check=(body['phase'] == 'delivery_claim'), credential_first=False, execution_phase=True)
