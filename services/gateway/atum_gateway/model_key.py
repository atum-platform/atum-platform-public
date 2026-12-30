"""Gateway-only AES-GCM custody and mTLS host pull endpoint."""
import base64
from contextlib import asynccontextmanager
import hashlib
import os
import re
import ssl
import asyncio
import threading
from pathlib import Path

VERSION = 'atum.s2.host-bridge/1.0.0'
PAYMENT_AUTHORITY_PROFILE = 'atum.payment-authority/1'
# Bounded pooled PostgreSQL connections with libpq TCP keepalives + statement timeout
# (matching ledger.py). Avoids per-call TLS+Supavisor logins on /v1/runtime/model-key
# and /v1/runtime/guest while bounding half-open sockets and hung queries.
CONNECTION = {
    'autocommit': True,
    'prepare_threshold': None,
    'connect_timeout': 5,
    'keepalives': 1,
    'keepalives_idle': 30,
    'keepalives_interval': 10,
    'keepalives_count': 3,
    'options': '-c statement_timeout=4500',
}
NEGOTIATED_REFUSAL_CODES = frozenset((
    'binding_denied',
    'payer_stopped',
    'payment_authority_denied',
    'payment_authority_changed',
    'key_not_provisioned',
    'key_disabled',
    'key_cap_unconfirmed',
))
BINDING_SQL_ERRORS = frozenset((
    'runtime_binding_invalid',
    'runtime_host_denied',
    'runtime_unregistered',
))


def encode(value):
    return base64.urlsafe_b64encode(value).decode().rstrip('=')


def decode(value):
    return base64.urlsafe_b64decode(value + '=' * (-len(value) % 4))


class Custody:
    def __init__(self, key):
        from cryptography.hazmat.primitives.ciphers.aead import AESGCM
        if len(key) != 32:
            raise ValueError('invalid sealing key')
        self.cipher = AESGCM(key)

    def aad(self, owner, key_hash):
        return ('atum.model-key/1\0' + owner + '\0' + key_hash).encode()

    def seal(self, plaintext, owner, key_hash):
        if not re.fullmatch(r'sk-or-[A-Za-z0-9_-]{16,256}', plaintext):
            raise ValueError('invalid model credential')
        nonce = os.urandom(12)
        encrypted = self.cipher.encrypt(nonce, plaintext.encode(), self.aad(owner, key_hash))
        return '.'.join(('v1', encode(nonce), encode(encrypted[-16:]), encode(encrypted[:-16])))

    def open(self, envelope, owner, key_hash):
        version, nonce, tag, encrypted = envelope.split('.')
        if version != 'v1':
            raise ValueError('unknown sealing version')
        return self.cipher.decrypt(decode(nonce), decode(encrypted) + decode(tag),
                                   self.aad(owner, key_hash)).decode()


class MediaProtectedRefused(ValueError):
    pass


class VideoConsentRequired(ValueError):
    pass


class InvalidAuthority(ValueError):
    pass


class ModelKeyRefused(ValueError):
    def __init__(self, code):
        if code not in NEGOTIATED_REFUSAL_CODES:
            raise ValueError('unknown refusal code')
        self.code = code
        super().__init__(code)


def _is_binding_sql_error(exc):
    sqlstate = getattr(exc, 'sqlstate', None)
    diag = getattr(exc, 'diag', None)
    primary = (getattr(diag, 'message_primary', None) or '').split(':', 1)[0]
    return sqlstate == 'P0001' and primary in BINDING_SQL_ERRORS


# One predicate for "this sealed key may be released now". It is evaluated before custody
# opens and again as the last read before the plaintext leaves this function (S1, 2026-12-12):
# same payer/purpose/audience scope, not final, sealed, provider-enabled, no disable reason,
# provider cap confirmed (applied_rev>=0), and no operator payer stop. A payer stop wins over
# a key's own healthy state. Parameters: (payer, purpose, agent).
RELEASABLE_KEY = """select key_hash,sealed_key from atum_private.hermes_usage_keys
        where payer=%s and purpose=%s and (audience_type='owner' or (audience_type='company' and agent=%s))
        and (state->>'final')::boolean is not true
        and sealed_key is not null and (state->>'provider_disabled')::boolean is false
        and state->>'disable_reason' is null and (state->>'applied_rev')::bigint>=0
        and not exists(select 1 from atum_private.hermes_payer_stops s where s.payer=hermes_usage_keys.payer)"""

RELEASABLE_COMPANY_KEY = """select key_hash,sealed_key from atum_private.hermes_usage_keys
        where payer=%s and purpose=%s and audience_type='company' and agent=%s
        and (state->>'final')::boolean is not true
        and sealed_key is not null and (state->>'provider_disabled')::boolean is false
        and state->>'disable_reason' is null and (state->>'applied_rev')::bigint>=0
        and not exists(select 1 from atum_private.hermes_payer_stops s where s.payer=hermes_usage_keys.payer)"""

MANAGED_SEALED_KEY = """select key_hash,sealed_key from atum_private.hermes_usage_keys
        where key_hash=%s and payer=%s and purpose='chat' and audience_type='owner'
        and (state->>'final')::boolean is not true and sealed_key is not null"""


def _parse_authority(binding):
    if not isinstance(binding, dict) or 'authority' not in binding:
        return None
    has_purpose = 'purpose' in binding
    purpose = binding.get('purpose', 'chat')
    if has_purpose or purpose != 'chat':
        raise InvalidAuthority('invalid authority')
    authority = binding['authority']
    if (not isinstance(authority, dict)
            or set(authority) != {'profile', 'decisionId'}
            or authority['profile'] != PAYMENT_AUTHORITY_PROFILE
            or not isinstance(authority['decisionId'], str)
            or not re.fullmatch(r'[a-f0-9]{64}', authority['decisionId'])):
        raise InvalidAuthority('invalid authority')
    return authority['decisionId']


def pull(conn, custody, headers, binding):
    from .usage_billing import value
    import uuid
    if not isinstance(binding, dict):
        raise ValueError('invalid binding')
    has_purpose = 'purpose' in binding
    purpose = binding.get('purpose', 'chat')
    if purpose not in ('chat', 'video') or (has_purpose and purpose != 'video'):
        raise ValueError('invalid purpose')
    decision_id = _parse_authority(binding)
    has_authority = decision_id is not None
    binding = {k: v for k, v in binding.items() if k not in ('purpose', 'authority')}
    fields = {'owner', 'agent', 'generation', 'computer', 'incarnation'}
    if set(binding) != fields:
        raise ValueError('invalid binding')
    for field in fields - {'generation'}:
        if not isinstance(binding[field], str) or str(uuid.UUID(binding[field])) != binding[field]:
            raise ValueError('invalid binding')
    if type(binding['generation']) is not int or not 0 <= binding['generation'] <= 9007199254740990:
        raise ValueError('invalid generation')
    authorization = headers.get('authorization', '')
    if not authorization.startswith('Bearer ') or len(authorization) > 1024:
        raise ValueError('invalid authorization')
    args = (binding['computer'], binding['incarnation'], hashlib.sha256(authorization[7:].encode()).hexdigest(),
            binding['owner'], binding['agent'], binding['generation'])

    def call_release():
        try:
            with conn.transaction():
                conn.execute('set transaction isolation level repeatable read')
                result = value(
                    conn,
                    'select atum.host_key_release(%s,%s,%s,%s,%s,%s,%s,%s)',
                    (*args, purpose, decision_id),
                )
        except Exception as exc:
            if _is_binding_sql_error(exc):
                if decision_id is not None:
                    raise ModelKeyRefused('binding_denied') from None
                raise ValueError('binding denied') from None
            raise
        if not isinstance(result, dict):
            raise ValueError('binding denied')
        # Company turns pay only via per-call admission, in either host mode.
        if result.get('scope') == 'company_turn':
            if decision_id is not None:
                raise ModelKeyRefused('binding_denied')
            raise ValueError('binding denied')
        return result

    if decision_id is not None:
        def parse_negotiated(res):
            if set(res) == {'code'}:
                code = res['code']
                if isinstance(code, str) and code in NEGOTIATED_REFUSAL_CODES:
                    raise ModelKeyRefused(code)
                raise ValueError('invalid release response')
            if (set(res) == {'scope', 'keyHash'}
                    and res['scope'] == 'managed'
                    and isinstance(res['keyHash'], str)
                    and re.fullmatch(r'[a-f0-9]{64}', res['keyHash'])):
                return res
            raise ValueError('invalid release response')

        r1 = parse_negotiated(call_release())
        row = conn.execute(MANAGED_SEALED_KEY, (r1['keyHash'], binding['owner'])).fetchone()
        if row is None:
            parse_negotiated(call_release())
            raise ValueError('model key unavailable')
        plaintext = custody.open(row[1], binding['owner'], row[0])
        r2 = parse_negotiated(call_release())
        if r2 != r1:
            raise ValueError('model key changed during pull')
        return {'api_key': plaintext, 'key_hash': row[0]}

    def check_unnegotiated():
        res = call_release()
        scope_val = res.get('scope') if set(res) == {'scope'} else None
        if purpose == 'video':
            if scope_val != 'video':
                raise ValueError('binding denied')
            if value(conn, 'select atum_private.video_consent_current(%s)', (binding['owner'],)) is not True:
                raise VideoConsentRequired('video_consent_required')
            if value(conn, 'select atum_private.host_media_allowed(%s,%s,%s,%s,%s,%s)', args) is not True:
                raise MediaProtectedRefused('media_protected_refused')
            return 'video'
        if scope_val not in ('legacy', 'company_only'):
            raise ValueError('binding denied')
        return scope_val

    release_scope = check_unnegotiated()
    query = RELEASABLE_COMPANY_KEY if release_scope == 'company_only' else RELEASABLE_KEY
    scope = (binding['owner'], purpose, binding['agent'])
    row = conn.execute(query, scope).fetchone()
    if row is None:
        raise ValueError('model key unavailable')
    plaintext = custody.open(row[1], binding['owner'], row[0])
    if check_unnegotiated() != release_scope:
        raise ValueError('model key changed during pull')
    # Last read before release: the same key must still be the releasable one. A payer stop,
    # disable, unconfirmed cap, finalization or rotation since the first read releases nothing.
    if conn.execute(query, scope).fetchone() != row:
        raise ValueError('model key changed during pull')
    return {'api_key': plaintext, 'key_hash': row[0]}


def application(dsn, custody, *, connect=None):
    from fastapi import FastAPI, Request
    from fastapi.responses import JSONResponse

    # guest_dispatch/guest_authority now execute all SQL and key lookup within a
    # single pooled checkout (zero nested checkouts), so all pool_size slots can
    # safely serve concurrent /v1/runtime/guest and /v1/runtime/model-key calls
    # without self-deadlock or blocking the ASGI event loop.
    pool_size = 4
    pool_lock = threading.Lock()
    closed = False

    def open_connection():
        if connect is not None:
            return connect()
        with pool_lock:
            if closed:
                raise RuntimeError('connection pool closed')
            pool = app.state.pool
        if pool is None:
            # ASGI callers without lifespan (e.g. bare TestClient) have no
            # shutdown hook. Retain per-call ownership instead of leaking workers.
            import psycopg
            return psycopg.connect(dsn, **CONNECTION)
        return pool.connection()

    @asynccontextmanager
    async def lifespan(_app):
        nonlocal closed
        if connect is not None:
            yield
            return
        from psycopg_pool import ConnectionPool
        with pool_lock:
            if app.state.pool is not None:
                raise RuntimeError('connection pool already running')
            pool = ConnectionPool(dsn, min_size=0, max_size=pool_size, open=False,
                                  timeout=5.0, kwargs=dict(CONNECTION))
            try:
                pool.open()
            except Exception:
                pool.close()
                raise
            app.state.pool = pool
            closed = False
        try:
            yield
        finally:
            with pool_lock:
                closed = True
                app.state.pool = None
                pool.close()

    app = FastAPI(lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None)
    app.state.pool = None

    @app.post('/v1/runtime/guest')
    async def guest(request: Request):
        import json
        from .guest_authority import StrangerPublicBioRuntimeRequired
        from .guest_dispatch import dispatch
        from .audience_turn import AUDIENCE_ERROR_STATUS, GUEST_REQUEST_BYTES, audience_error_code
        headers = {'Cache-Control':'no-store','X-Atum-Host-Bridge-Contract':VERSION}
        try:
            data = bytearray()
            async for chunk in request.stream():
                data.extend(chunk)
                if len(data)>GUEST_REQUEST_BYTES: raise ValueError('request too large')
            if request.headers.get('x-atum-host-bridge-contract') != VERSION or request.url.query:
                raise ValueError('contract mismatch')
            body = json.loads(data)
            request_headers = request.headers

            def run_guest():
                return asyncio.run(dispatch(open_connection, custody, request_headers, body))

            result = await asyncio.to_thread(run_guest)
            return JSONResponse(result,headers=headers)
        except StrangerPublicBioRuntimeRequired:
            return JSONResponse({'error':'stranger_public_bio_runtime_required'},status_code=503,headers=headers)
        except Exception as exc:
            code = audience_error_code(exc)
            if code is not None:
                return JSONResponse({'error': code}, status_code=AUDIENCE_ERROR_STATUS[code], headers=headers)
            return JSONResponse({'error':'guest_unavailable'},status_code=503,headers=headers)

    @app.post('/v1/runtime/model-key')
    async def read(request: Request):
        import json
        video_request = False
        headers = {'Cache-Control': 'no-store', 'X-Atum-Host-Bridge-Contract': VERSION}
        try:
            chunks = bytearray()
            async for chunk in request.stream():
                chunks.extend(chunk)
                if len(chunks) > 16384:
                    raise ValueError('request too large')
            if request.headers.get('x-atum-host-bridge-contract') != VERSION or request.url.query:
                raise ValueError('contract mismatch')
            binding = json.loads(chunks)
            _parse_authority(binding)
            video_request = isinstance(binding, dict) and binding.get("purpose") == "video"
            def fetch():
                with open_connection() as conn:
                    return pull(conn, custody, request.headers, binding)
            result = await asyncio.to_thread(fetch)
            return JSONResponse(result, headers=headers)
        except InvalidAuthority:
            return JSONResponse({'error':'model_key_unavailable'},status_code=503,headers=headers)
        except ModelKeyRefused as exc:
            return JSONResponse({'error':{'kind':'refused','code':exc.code,'retryable':False}},status_code=403,headers=headers)
        except MediaProtectedRefused:
            return JSONResponse({'error':{'kind':'refused','code':'media_protected_refused','retryable':False}},status_code=403,headers=headers)
        except VideoConsentRequired:
            return JSONResponse({'error':{'kind':'refused','code':'video_consent_required','retryable':False}},status_code=403,headers=headers)
        except Exception:
            body = {'error':{'kind':'unavailable','code':'authority_unavailable','retryable':True}} if video_request else {'error':'model_key_unavailable'}
            return JSONResponse(body,status_code=503,headers=headers)
    return app


def main():
    import uvicorn
    custody = Custody(Path(os.environ['ATUM_MODEL_SEALING_KEY_FILE']).read_bytes())
    uvicorn.run(application(os.environ['ATUM_BILLING_DSN'], custody), host='0.0.0.0', port=8444,
        ssl_keyfile=os.environ['ATUM_MODEL_TLS_KEY_FILE'], ssl_certfile=os.environ['ATUM_MODEL_TLS_CERT_FILE'],
        ssl_ca_certs=os.environ['ATUM_MODEL_TLS_CA_FILE'], ssl_cert_reqs=ssl.CERT_REQUIRED,
        access_log=False)


if __name__ == '__main__':
    main()
