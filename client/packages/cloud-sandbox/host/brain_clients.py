"""Host-only native GBrain client custody; agents receive Drive+Notes read credentials only.

`gbrain` OAuth stays strictly `federatedRead: ['drive-brain', 'default', 'notes']`.
Google (`gdrive`), native Notes write (`notes`), and Matrix (`matrix`) each use isolated,
host-custodied (`0600`, `O_NOFOLLOW`) native GBrain OAuth clients (`tokenTtl: 60`) so
`revokeMatrixOAuthClients()` revokes ONLY Matrix on `0259 off`/`forgotten` without ever
touching Drive, Google, or Notes.
"""
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import urllib.error
import urllib.request
from http.cookies import SimpleCookie

DEFAULT_SOURCE = 'drive-brain'
NATIVE_NOTES_SOURCE = 'notes'
MATRIX_SOURCE = 'matrix'
FEDERATED_READ_SOURCES = ('drive-brain', 'default', NATIVE_NOTES_SOURCE)
# Exact G2-A zero-leak qualified read-only allowlist (15 zero-LLM graph/memory tools).
ALLOWED_OPERATIONS = (
    'search', 'query', 'get_page', 'search_exact', 'find_pages',
    'list_pages', 'get_links', 'get_backlinks', 'traverse_graph',
    'rank_entities', 'wanted_pages', 'entity', 'context_pack', 'recall', 'delta',
)
GOOGLE_SERVER = 'atum-google-brain'
GOOGLE_SOURCE = 'gdrive'
GOOGLE_FEDERATED_READ_SOURCES = ('gdrive',)
GOOGLE_ALLOWED_OPERATIONS = ALLOWED_OPERATIONS
GOOGLE_CLIENT_ID_ENV = 'ATUM_GOOGLE_BRAIN_CLIENT_ID'
GOOGLE_CLIENT_SECRET_ENV = 'ATUM_GOOGLE_BRAIN_CLIENT_SECRET'
GOOGLE_ENABLED_ENV = 'ATUM_GOOGLE_BRAIN_ENABLED'
GOOGLE_TOKEN_TTL = 60

MATRIX_SERVER = 'atum-matrix-brain'
MATRIX_FEDERATED_READ_SOURCES = (MATRIX_SOURCE,)
MATRIX_ALLOWED_OPERATIONS = ALLOWED_OPERATIONS
MATRIX_CLIENT_ID_ENV = 'ATUM_MATRIX_BRAIN_CLIENT_ID'
MATRIX_CLIENT_SECRET_ENV = 'ATUM_MATRIX_BRAIN_CLIENT_SECRET'
MATRIX_TOKEN_TTL = 60

NOTES_WRITE_SERVER = 'atum-notes-write'
NOTES_WRITE_OPERATIONS = (
    'capture', 'remember', 'forget', 'add_timeline_entry', 'append_page',
    'edit_page', 'put_page', 'add_tag', 'add_link', 'delete_page',
)
NOTES_WRITE_CLIENT_ID_ENV = 'ATUM_NOTES_WRITE_CLIENT_ID'
NOTES_WRITE_CLIENT_SECRET_ENV = 'ATUM_NOTES_WRITE_CLIENT_SECRET'

_GOOGLE_ONLY_SOURCES = frozenset({'gdrive', 'notes-g'})
_ISOLATED_NATIVE_FORBIDDEN_SOURCES = frozenset({'matrix'})
POLICY_FIELDS = (
    'scope', 'source', 'federatedRead', 'read_shared', 'surface',
    'allowedOperations', 'grantTypes', 'tokenEndpointAuthMethod', 'tokenTtl',
)
_SOURCE_RE = re.compile(r'^[a-z0-9][a-z0-9_-]{0,63}$')


def admin_request(base, bootstrap, path, body=None):
    # Native admin cookies are Secure when the public issuer is HTTPS; carry the
    # cookie explicitly over loopback HTTP.
    cookie = ''
    opener = urllib.request.build_opener()

    def call(req_path, req_body):
        nonlocal cookie
        request = urllib.request.Request(
            base + req_path,
            json.dumps(req_body).encode() if req_body is not None else None,
            {'Content-Type': 'application/json', **({'Cookie': cookie} if cookie else {})},
        )
        with opener.open(request, timeout=10) as response:
            if response.headers.get('Set-Cookie'):
                parsed = SimpleCookie(response.headers['Set-Cookie'])
                cookie = '; '.join(f'{k}={v.value}' for k, v in parsed.items())
            return json.load(response)

    try:
        call('/admin/login', {'token': bootstrap})
    except urllib.error.HTTPError as error:
        raise RuntimeError(f'brain_admin_login_http_{error.code}') from error
    if not cookie:
        raise RuntimeError('brain_admin_login_cookie_missing')
    return call(path, body)


def admin_post(base, bootstrap, path, body):
    return admin_request(base, bootstrap, path, body)


def _validate_client_name(name):
    if not isinstance(name, str) or not name or any(c.isspace() for c in name):
        raise ValueError('brain_client_name_required')


def _validate_token_ttl(token_ttl):
    if type(token_ttl) is not int or token_ttl < 60 or token_ttl > 86400:
        raise ValueError('brain_token_ttl_invalid')


def _policy_digest(payload):
    canonical = {field: payload[field] for field in POLICY_FIELDS if field in payload}
    return hashlib.sha256(json.dumps(canonical, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def registration_payload(
    name,
    *,
    source=DEFAULT_SOURCE,
    federated_read=FEDERATED_READ_SOURCES,
    allowed_operations=ALLOWED_OPERATIONS,
    token_ttl=None,
):
    _validate_client_name(name)
    if not isinstance(source, str) or not _SOURCE_RE.fullmatch(source):
        raise ValueError('brain_source_invalid')
    if source in _GOOGLE_ONLY_SOURCES:
        raise ValueError('native_brain_google_source_forbidden')
    if source in _ISOLATED_NATIVE_FORBIDDEN_SOURCES:
        raise ValueError('native_brain_matrix_source_isolated')
    sources = list(federated_read)
    if not sources or any(not isinstance(item, str) or not _SOURCE_RE.fullmatch(item) for item in sources):
        raise ValueError('brain_federated_read_invalid')
    if any(item in _GOOGLE_ONLY_SOURCES for item in sources):
        raise ValueError('native_brain_google_source_forbidden')
    if any(item in _ISOLATED_NATIVE_FORBIDDEN_SOURCES for item in sources):
        raise ValueError('native_brain_matrix_source_isolated')
    if source not in FEDERATED_READ_SOURCES or not set(sources).issubset(FEDERATED_READ_SOURCES):
        raise ValueError('brain_federated_read_invalid')
    ops = list(allowed_operations)
    if not ops or any(op not in ALLOWED_OPERATIONS for op in ops):
        raise ValueError('brain_operations_invalid')
    payload = {
        'name': name,
        'scope': 'read',
        'source': source,
        'federatedRead': sources,
        'read_shared': False,
        'surface': 'full',
        'allowedOperations': ops,
        'grantTypes': ['client_credentials'],
        'tokenEndpointAuthMethod': 'client_secret_post',
    }
    if token_ttl is not None:
        _validate_token_ttl(token_ttl)
        payload['tokenTtl'] = token_ttl
    return payload


def registration_policy_digest(
    *,
    source=DEFAULT_SOURCE,
    federated_read=FEDERATED_READ_SOURCES,
    allowed_operations=ALLOWED_OPERATIONS,
    token_ttl=None,
):
    return _policy_digest(registration_payload(
        'policy-canonical',
        source=source,
        federated_read=federated_read,
        allowed_operations=allowed_operations,
        token_ttl=token_ttl,
    ))


def _isolated_read_registration_payload(
    name,
    *,
    expected_source,
    source,
    federated_read,
    allowed_operations,
    allowed_set,
    token_ttl,
    err_prefix,
):
    _validate_client_name(name)
    if source != expected_source:
        raise ValueError(f'{err_prefix}_source_invalid')
    if tuple(federated_read) != (expected_source,):
        raise ValueError(f'{err_prefix}_federated_read_invalid')
    ops = list(allowed_operations)
    if not ops or any(op not in allowed_set for op in ops):
        raise ValueError(f'{err_prefix}_operations_invalid')
    payload = {
        'name': name,
        'scope': 'read',
        'source': expected_source,
        'federatedRead': [expected_source],
        'read_shared': False,
        'surface': 'full',
        'allowedOperations': ops,
        'grantTypes': ['client_credentials'],
        'tokenEndpointAuthMethod': 'client_secret_post',
    }
    if token_ttl is not None:
        _validate_token_ttl(token_ttl)
        payload['tokenTtl'] = token_ttl
    return payload


def google_registration_payload(
    name,
    *,
    source=GOOGLE_SOURCE,
    federated_read=GOOGLE_FEDERATED_READ_SOURCES,
    allowed_operations=GOOGLE_ALLOWED_OPERATIONS,
    token_ttl=GOOGLE_TOKEN_TTL,
):
    """Strictly gdrive-bound, read-only OAuth registration (credentials stay host-only)."""
    return _isolated_read_registration_payload(
        name,
        expected_source=GOOGLE_SOURCE,
        source=source,
        federated_read=federated_read,
        allowed_operations=allowed_operations,
        allowed_set=GOOGLE_ALLOWED_OPERATIONS,
        token_ttl=token_ttl,
        err_prefix='google_brain',
    )


def google_registration_policy_digest(
    *,
    source=GOOGLE_SOURCE,
    federated_read=GOOGLE_FEDERATED_READ_SOURCES,
    allowed_operations=GOOGLE_ALLOWED_OPERATIONS,
    token_ttl=GOOGLE_TOKEN_TTL,
):
    return _policy_digest(google_registration_payload(
        'google-policy-canonical',
        source=source,
        federated_read=federated_read,
        allowed_operations=allowed_operations,
        token_ttl=token_ttl,
    ))


def matrix_registration_payload(
    name,
    *,
    source=MATRIX_SOURCE,
    federated_read=MATRIX_FEDERATED_READ_SOURCES,
    allowed_operations=MATRIX_ALLOWED_OPERATIONS,
    token_ttl=MATRIX_TOKEN_TTL,
):
    """Strictly matrix-only native OAuth registration (tokenTtl=60) so 0259 off/forgotten
    revokes ONLY Matrix without touching Drive, Google, or Notes."""
    if token_ttl != MATRIX_TOKEN_TTL:
        raise ValueError('brain_token_ttl_invalid')
    return _isolated_read_registration_payload(
        name,
        expected_source=MATRIX_SOURCE,
        source=source,
        federated_read=federated_read,
        allowed_operations=allowed_operations,
        allowed_set=MATRIX_ALLOWED_OPERATIONS,
        token_ttl=token_ttl,
        err_prefix='matrix_brain',
    )


def matrix_registration_policy_digest(
    *,
    source=MATRIX_SOURCE,
    federated_read=MATRIX_FEDERATED_READ_SOURCES,
    allowed_operations=MATRIX_ALLOWED_OPERATIONS,
    token_ttl=MATRIX_TOKEN_TTL,
):
    return _policy_digest(matrix_registration_payload(
        'matrix-policy-canonical',
        source=source,
        federated_read=federated_read,
        allowed_operations=allowed_operations,
        token_ttl=token_ttl,
    ))


def notes_write_registration_payload(
    name,
    *,
    source=NATIVE_NOTES_SOURCE,
    allowed_operations=NOTES_WRITE_OPERATIONS,
    token_ttl=GOOGLE_TOKEN_TTL,
):
    """Host-only write-scoped OAuth registration strictly bound to native `notes`."""
    _validate_client_name(name)
    if source != NATIVE_NOTES_SOURCE:
        raise ValueError('native_notes_write_source_invalid')
    ops = list(allowed_operations)
    if not ops or any(op not in NOTES_WRITE_OPERATIONS for op in ops):
        raise ValueError('notes_write_operations_invalid')
    _validate_token_ttl(token_ttl)
    return {
        'name': name,
        'scope': 'write',
        'source': NATIVE_NOTES_SOURCE,
        'federatedRead': [NATIVE_NOTES_SOURCE],
        'read_shared': False,
        'surface': 'full',
        'allowedOperations': ops,
        'grantTypes': ['client_credentials'],
        'tokenEndpointAuthMethod': 'client_secret_post',
        'tokenTtl': token_ttl,
    }


def notes_write_policy_digest(*, allowed_operations=NOTES_WRITE_OPERATIONS, token_ttl=GOOGLE_TOKEN_TTL):
    return _policy_digest(notes_write_registration_payload(
        'notes-write-policy-canonical', allowed_operations=allowed_operations, token_ttl=token_ttl,
    ))


def register_client(base, bootstrap, name, *, source=DEFAULT_SOURCE, federated_read=FEDERATED_READ_SOURCES, token_ttl=None):
    row = admin_post(base, bootstrap, '/admin/api/register-client',
                     registration_payload(name, source=source, federated_read=federated_read, token_ttl=token_ttl))
    return {'ATUM_BRAIN_CLIENT_ID': row['clientId'], 'ATUM_BRAIN_CLIENT_SECRET': row['clientSecret']}


def register_google_client(base, bootstrap, name, *, token_ttl=GOOGLE_TOKEN_TTL):
    row = admin_post(base, bootstrap, '/admin/api/register-client',
                     google_registration_payload(name, token_ttl=token_ttl))
    return {GOOGLE_CLIENT_ID_ENV: row['clientId'], GOOGLE_CLIENT_SECRET_ENV: row['clientSecret']}


def register_matrix_client(base, bootstrap, name, *, token_ttl=MATRIX_TOKEN_TTL):
    row = admin_post(base, bootstrap, '/admin/api/register-client',
                     matrix_registration_payload(name, token_ttl=token_ttl))
    return {MATRIX_CLIENT_ID_ENV: row['clientId'], MATRIX_CLIENT_SECRET_ENV: row['clientSecret']}


def register_notes_write_client(base, bootstrap, name, *, token_ttl=GOOGLE_TOKEN_TTL):
    row = admin_post(base, bootstrap, '/admin/api/register-client',
                     notes_write_registration_payload(name, token_ttl=token_ttl))
    return {NOTES_WRITE_CLIENT_ID_ENV: row['clientId'], NOTES_WRITE_CLIENT_SECRET_ENV: row['clientSecret']}


def exchange_client_credentials_token(base, client_id, client_secret, *, scope='read'):
    """Host-only loopback OAuth client_credentials exchange returning a short-lived access token."""
    from urllib.parse import urlencode

    body = urlencode({
        'grant_type': 'client_credentials',
        'client_id': client_id,
        'client_secret': client_secret,
        'scope': scope,
    }).encode('ascii')
    request = urllib.request.Request(
        base.rstrip('/') + '/token',
        body,
        {'Content-Type': 'application/x-www-form-urlencoded'},
        method='POST',
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        payload = json.load(response)
    token = payload.get('access_token') if isinstance(payload, dict) else None
    if not isinstance(token, str) or not token or any(c.isspace() for c in token):
        raise ValueError('google_brain_access_token_invalid')
    return token


def list_registered_clients(base, bootstrap):
    response = admin_request(base, bootstrap, '/admin/api/clients')
    if isinstance(response, list) and all(isinstance(row, dict) for row in response):
        return response
    if (
        isinstance(response, dict)
        and isinstance(response.get('clients'), list)
        and all(isinstance(row, dict) for row in response['clients'])
    ):
        return response['clients']
    raise ValueError('brain_client_list_invalid')


def revoke_client(base, bootstrap, client_id):
    return admin_post(base, bootstrap, '/admin/api/revoke-client', {'clientId': client_id})


def matrix_enabled_in_service_config(row, owner):
    """True only when the owner's service config explicitly enables `matrix` for this exact owner."""
    if not isinstance(row, dict):
        return False
    matrix = row.get('matrix')
    if not isinstance(matrix, dict) or matrix.get('enabled') is not True:
        return False
    cfg_owner = matrix.get('owner')
    if cfg_owner != owner:
        return False
    # An off/forgotten client must not be reissued on the next supervisor reconcile.
    # Only the locked Matrix CLI writes this private, durable control receipt.
    state_dir = matrix.get('stateDir') or (Path(row['root']) / 'matrix-state' if row.get('root') else None)
    if not state_dir:
        return False
    try:
        path = Path(state_dir) / 'matrix-control-state.json'
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, 'r', encoding='utf-8') as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o077:
                return False
            state = json.load(stream)
    except (OSError, ValueError):
        return False
    return (isinstance(state, dict) and state.get('schema') == 'atum.drive-brain.matrix-control/1'
            and state.get('owner') == owner and state.get('sourceId') == MATRIX_SOURCE
            and state.get('state') == 'on' and state.get('terminalForgotten') is False)


def _client_is_active(clients, client_id):
    for row in clients or ():
        if not isinstance(row, dict):
            continue
        if (row.get('client_id') or row.get('clientId')) != client_id:
            continue
        if row.get('status', 'active') != 'active':
            continue
        grant = row.get('grant')
        if (isinstance(grant, dict) and grant.get('revoked') is True) or row.get('revoked') is True:
            continue
        return True
    return False


def _confirm_revoked_or_absent(call_revoke, list_clients_fn, base, bootstrap, client_id):
    from urllib.parse import urlsplit

    try:
        result = call_revoke()
    except urllib.error.HTTPError as error:
        if error.code != 404 or urlsplit(error.url or '').path != '/admin/api/revoke-client':
            raise
        if list_clients_fn is None:
            raise ValueError('brain_client_revocation_unconfirmed') from error
        live_clients = list_clients_fn(base, bootstrap)
        if not (isinstance(live_clients, list) and all(isinstance(row, dict) for row in live_clients)):
            raise ValueError('brain_client_revocation_unconfirmed') from error
        if _client_is_active(live_clients, client_id):
            raise ValueError('brain_client_revocation_unconfirmed') from error
        return
    if not (isinstance(result, dict) and result.get('revoked') is True):
        raise ValueError('brain_client_revocation_unconfirmed')


def _best_effort_revoke(revoke_fn, base, bootstrap, client_id, *, list_clients_fn=None):
    _confirm_revoked_or_absent(
        lambda: revoke_fn(base, bootstrap, client_id), list_clients_fn, base, bootstrap, client_id,
    )


def _normalize_pending_revocations(raw, *, exclude_id=None):
    if not isinstance(raw, list):
        return []
    seen = set()
    result = []
    for item in raw:
        if isinstance(item, str) and item and item != exclude_id and item not in seen:
            seen.add(item)
            result.append(item)
    return sorted(result)


def _stored_policy_scope(stored):
    if not isinstance(stored, dict):
        return None
    sources = stored.get('policy_sources')
    operations = stored.get('policy_operations')
    if (
        isinstance(sources, list) and sources and all(isinstance(item, str) and item for item in sources)
        and isinstance(operations, list) and operations and all(isinstance(item, str) and item for item in operations)
    ):
        return (frozenset(sources), frozenset(operations))
    digest = stored.get('policy_digest')
    if not isinstance(digest, str) or not digest:
        return None
    known = (
        (registration_policy_digest(), FEDERATED_READ_SOURCES, ALLOWED_OPERATIONS),
        (google_registration_policy_digest(), GOOGLE_FEDERATED_READ_SOURCES, GOOGLE_ALLOWED_OPERATIONS),
        (matrix_registration_policy_digest(), MATRIX_FEDERATED_READ_SOURCES, MATRIX_ALLOWED_OPERATIONS),
        (notes_write_policy_digest(), (NATIVE_NOTES_SOURCE,), NOTES_WRITE_OPERATIONS),
    )
    for known_digest, known_sources, known_ops in known:
        if digest == known_digest:
            return (frozenset(known_sources), frozenset(known_ops))
    return None


def _is_strict_scope_upgrade(stored, desired_sources, desired_operations):
    if stored is None or desired_sources is None or desired_operations is None:
        return False
    prev = _stored_policy_scope(stored)
    if prev is None:
        return False
    prev_sources, prev_ops = prev
    next_sources, next_ops = frozenset(desired_sources), frozenset(desired_operations)
    return (
        prev_sources.issubset(next_sources)
        and prev_ops.issubset(next_ops)
        and (prev_sources != next_sources or prev_ops != next_ops)
    )


def _drain_pending_revocations(revoke_fn, base, bootstrap, pending_ids, *, list_clients_fn=None):
    if revoke_fn is None or not pending_ids:
        return (list(pending_ids), False)
    remaining = []
    changed = False
    for cid in pending_ids:
        try:
            _best_effort_revoke(revoke_fn, base, bootstrap, cid, list_clients_fn=list_clients_fn)
        except Exception:
            remaining.append(cid)
        else:
            changed = True
    return (remaining, changed)


def _read_private_text(path, error_code):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError as error:
        if error.errno in (errno.ELOOP, getattr(errno, 'EMLINK', -1)):
            raise ValueError(error_code) from None
        raise
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise ValueError(error_code)
        with os.fdopen(fd, 'r', encoding='utf-8') as stream:
            fd = None
            return stream.read()
    finally:
        if fd is not None:
            os.close(fd)


def _atomic_replace_private(path, data, mode=0o600):
    tmp = path.parent / f'.{path.name}.{secrets.token_hex(8)}.tmp'
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, mode)
    try:
        with os.fdopen(fd, 'wb') as stream:
            fd = None
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    except BaseException:
        if fd is not None:
            os.close(fd)
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    directory_fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(directory_fd)
    finally:
        os.close(directory_fd)


def _scoped_key(parts):
    return hashlib.sha256(json.dumps(parts, separators=(',', ':')).encode()).hexdigest()


def client_key(binding):
    return _scoped_key([binding.owner, binding.scope.agent, binding.scope.audience_type, binding.scope.audience_id])


def google_client_key(binding):
    return _scoped_key([GOOGLE_SERVER, binding.owner, binding.scope.agent, binding.scope.audience_type, binding.scope.audience_id])


def matrix_client_key(binding):
    return _scoped_key([MATRIX_SERVER, binding.owner, binding.scope.agent, binding.scope.audience_type, binding.scope.audience_id])


def notes_write_client_key(binding):
    return _scoped_key([NOTES_WRITE_SERVER, binding.owner, binding.scope.agent, binding.scope.audience_type, binding.scope.audience_id])


def is_google_brain_approved(binding, account=None, *, brain_config=None):
    """True ONLY for the Google-approved interactive owner agent of a connected account."""
    if binding is None or getattr(getattr(binding, 'scope', None), 'audience_type', None) != 'owner':
        return False
    if not isinstance(account, dict) or account.get('isMain') is not True or account.get('googleConnected') is not True:
        return False
    if 'googleProtectedOnly' in account and account.get('googleProtectedOnly') is not True:
        return False
    if 'googleBrainApproved' in account and account.get('googleBrainApproved') is not True:
        return False
    if isinstance(brain_config, dict):
        if brain_config.get('google_brain_enabled') is False:
            return False
        approved_owners = brain_config.get('google_brain_owners')
        if approved_owners is not None:
            if not isinstance(approved_owners, (list, tuple, set, frozenset)) or binding.owner not in approved_owners:
                return False
    return True


class BrainClients:
    def __init__(
        self,
        registry,
        *,
        register=register_client,
        register_google=None,
        register_matrix=None,
        register_notes_write=None,
        list_clients=None,
        revoke=None,
        google_approved=None,
        exchange_token=exchange_client_credentials_token,
    ):
        self.registry = Path(registry)
        self.register = register
        default_admin = register is register_client
        self.register_google = register_google_client if (register_google is None and default_admin) else register_google
        self.register_matrix = register_matrix_client if (register_matrix is None and default_admin) else register_matrix
        self.register_notes_write = register_notes_write_client if (register_notes_write is None and default_admin) else register_notes_write
        self.list_clients = list_registered_clients if (list_clients is None and default_admin) else list_clients
        self.revoke = revoke_client if (revoke is None and default_admin) else revoke
        self.google_approved = google_approved
        self.exchange_token = exchange_token

    def _resolve_google_approved(self, binding, google_approved):
        if google_approved is not None:
            return google_approved is True
        return callable(self.google_approved) and self.google_approved(binding) is True

    def _google_client_path(self, binding):
        return self.registry / 'clients' / binding.owner / (google_client_key(binding) + '.google-client.json')

    def _matrix_client_path(self, binding):
        return self.registry / 'clients' / binding.owner / (matrix_client_key(binding) + '.matrix-client.json')

    def _notes_write_client_path(self, binding):
        return self.registry / 'clients' / binding.owner / (notes_write_client_key(binding) + '.notes-write-client.json')

    def _ensure_client(
        self,
        binding,
        *,
        path,
        client_name,
        id_key,
        secret_key,
        expected_digest,
        register_fn,
        retired_error,
        desired_sources=None,
        desired_operations=None,
    ):
        from owner_storage import write_once

        row = json.loads((self.registry / (binding.owner + '.json')).read_text())
        base = f"http://127.0.0.1:{row['port']}"
        if path.with_suffix('.revoked').exists():
            raise ValueError(retired_error)
        bootstrap = self.registry / (binding.owner + '.bootstrap')
        token = None
        stored = None
        exists_on_disk = False
        pending = []
        revoke_after_id = None
        live_active = False
        stored_id = None
        stored_secret = None
        policy_matches = False
        if path.exists() or path.is_symlink():
            exists_on_disk = True
            stored = json.loads(_read_private_text(path, 'private_brain_client_required'))
            stored_id = stored.get(id_key)
            stored_secret = stored.get(secret_key)
            pending = _normalize_pending_revocations(stored.get('pending_revocations'))
            has_valid_creds = (
                isinstance(stored_id, str) and bool(stored_id)
                and isinstance(stored_secret, str) and bool(stored_secret)
            )
            policy_matches = has_valid_creds and stored.get('policy_digest') == expected_digest
            if self.list_clients is not None:
                token = _read_private_text(bootstrap, 'private_brain_bootstrap_required').strip()
                live = self.list_clients(base, token)
                live_active = has_valid_creds and _client_is_active(live, stored_id)
                if policy_matches and live_active:
                    # The local digest cannot vouch for grants changed in the native admin UI.
                    current = next(row for row in live if (row.get('client_id') or row.get('clientId')) == stored_id)
                    grant = current.get('grant')
                    if isinstance(grant, dict) and 'sourceId' in grant and (
                        grant['sourceId'] != desired_sources[0]
                        or set(grant.get('federatedRead') or ()) != set(desired_sources)
                        or set(grant.get('allowedOperations') or ()) != set(desired_operations)
                        or (id_key == MATRIX_CLIENT_ID_ENV and grant.get('tokenTtlSeconds') != MATRIX_TOKEN_TTL)
                    ):
                        policy_matches = False
                if policy_matches and live_active:
                    if pending and self.revoke is not None:
                        remaining, changed = _drain_pending_revocations(
                            self.revoke, base, token, pending, list_clients_fn=self.list_clients,
                        )
                        if changed:
                            updated = dict(stored)
                            if remaining:
                                updated['pending_revocations'] = remaining
                            else:
                                updated.pop('pending_revocations', None)
                            _atomic_replace_private(path, json.dumps(updated, sort_keys=True).encode())
                    return {id_key: stored_id, secret_key: stored_secret}
            elif policy_matches:
                if pending and self.revoke is not None:
                    token = _read_private_text(bootstrap, 'private_brain_bootstrap_required').strip()
                    remaining, changed = _drain_pending_revocations(self.revoke, base, token, pending)
                    if changed:
                        updated = dict(stored)
                        if remaining:
                            updated['pending_revocations'] = remaining
                        else:
                            updated.pop('pending_revocations', None)
                        _atomic_replace_private(path, json.dumps(updated, sort_keys=True).encode())
                return {id_key: stored_id, secret_key: stored_secret}

        if token is None:
            token = _read_private_text(bootstrap, 'private_brain_bootstrap_required').strip()

        # Drain any durable pending revocations before proceeding; NEVER register a replacement
        # while a prior pending revocation remains unconfirmed.
        if pending and self.revoke is not None:
            remaining, changed = _drain_pending_revocations(
                self.revoke, base, token, pending, list_clients_fn=self.list_clients,
            )
            if changed:
                pending = remaining
                if exists_on_disk and isinstance(stored, dict):
                    updated = dict(stored)
                    if pending:
                        updated['pending_revocations'] = pending
                    else:
                        updated.pop('pending_revocations', None)
                    if updated:
                        _atomic_replace_private(path, json.dumps(updated, sort_keys=True).encode())
                        stored = updated
                    else:
                        path.unlink()
                        exists_on_disk = False
                        stored = None
        if pending:
            raise RuntimeError('brain_client_pending_revocation_unconfirmed')

        should_revoke_old = bool(
            isinstance(stored_id, str)
            and stored_id
            and self.revoke is not None
            and (live_active or not policy_matches or self.list_clients is None)
        )
        if should_revoke_old:
            if _is_strict_scope_upgrade(stored, desired_sources, desired_operations):
                revoke_after_id = stored_id
            else:
                # Scope reduction / downgrade / unknown legacy policy: revoke IMMEDIATELY BEFORE replacement.
                try:
                    _best_effort_revoke(self.revoke, base, token, stored_id, list_clients_fn=self.list_clients)
                except Exception:
                    pending = _normalize_pending_revocations([*pending, stored_id])
                    _atomic_replace_private(path, json.dumps({'pending_revocations': pending}, sort_keys=True).encode())
                    raise
                if pending:
                    _atomic_replace_private(path, json.dumps({'pending_revocations': pending}, sort_keys=True).encode())
                elif exists_on_disk:
                    path.unlink()
                    exists_on_disk = False

        if register_fn is None:
            raise ValueError('brain_client_registrar_required')
        credentials = register_fn(base, token, client_name)
        public_credentials = {id_key: credentials[id_key], secret_key: credentials[secret_key]}
        record_dict = {**public_credentials, 'policy_digest': expected_digest}
        if desired_sources is not None:
            record_dict['policy_sources'] = sorted(set(desired_sources))
        if desired_operations is not None:
            record_dict['policy_operations'] = sorted(set(desired_operations))
        queued_revocations = _normalize_pending_revocations(
            [*pending, *([revoke_after_id] if revoke_after_id else [])],
            exclude_id=public_credentials[id_key],
        )
        if queued_revocations:
            record_dict['pending_revocations'] = queued_revocations
        record = json.dumps(record_dict, sort_keys=True).encode()
        if not exists_on_disk:
            write_once(path, record)
        else:
            _atomic_replace_private(path, record)
        if queued_revocations and self.revoke is not None:
            remaining, changed = _drain_pending_revocations(
                self.revoke, base, token, queued_revocations, list_clients_fn=self.list_clients,
            )
            if changed:
                if remaining:
                    record_dict['pending_revocations'] = remaining
                else:
                    record_dict.pop('pending_revocations', None)
                _atomic_replace_private(path, json.dumps(record_dict, sort_keys=True).encode())
        return public_credentials

    def google_client(self, binding, *, google_approved=None):
        """Host-only custody for the separate gdrive-only OAuth client."""
        from activation_ports import canonical_uuid
        from owner_storage import private_directory

        canonical_uuid(binding.owner)
        if binding.scope.audience_type != 'owner':
            raise ValueError('personal_brain_only')
        if not self._resolve_google_approved(binding, google_approved):
            self.retire_google(binding, permanent=False)
            return {}
        directory = private_directory(self.registry / 'clients' / binding.owner)
        name = google_client_key(binding)
        return self._ensure_client(
            binding,
            path=directory / (name + '.google-client.json'),
            client_name='google-agent-' + name,
            id_key=GOOGLE_CLIENT_ID_ENV,
            secret_key=GOOGLE_CLIENT_SECRET_ENV,
            expected_digest=google_registration_policy_digest(),
            register_fn=self.register_google,
            retired_error='google_brain_client_retired',
            desired_sources=GOOGLE_FEDERATED_READ_SOURCES,
            desired_operations=GOOGLE_ALLOWED_OPERATIONS,
        )

    def matrix_client(self, binding):
        """Host-only custody for the isolated `matrix`-only native OAuth client (`tokenTtl=60`).

        NEVER bundle `matrix` into `gbrain` so `revokeMatrixOAuthClients()` revokes ONLY
        Matrix on 0259 off/forgotten without touching Drive, Google, or Notes.
        """
        from activation_ports import canonical_uuid
        from owner_storage import private_directory

        canonical_uuid(binding.owner)
        if binding.scope.audience_type != 'owner':
            raise ValueError('personal_brain_only')
        row = json.loads((self.registry / (binding.owner + '.json')).read_text())
        if not matrix_enabled_in_service_config(row, binding.owner):
            self.retire_matrix(binding, permanent=False)
            return {}
        directory = private_directory(self.registry / 'clients' / binding.owner)
        name = matrix_client_key(binding)
        return self._ensure_client(
            binding,
            path=directory / (name + '.matrix-client.json'),
            client_name='matrix-agent-' + name,
            id_key=MATRIX_CLIENT_ID_ENV,
            secret_key=MATRIX_CLIENT_SECRET_ENV,
            expected_digest=matrix_registration_policy_digest(),
            register_fn=self.register_matrix,
            retired_error='matrix_brain_client_retired',
            desired_sources=MATRIX_FEDERATED_READ_SOURCES,
            desired_operations=MATRIX_ALLOWED_OPERATIONS,
        )

    def notes_write_client(self, binding):
        """Host-only custody for the native `notes` write OAuth client."""
        from activation_ports import canonical_uuid
        from owner_storage import private_directory

        canonical_uuid(binding.owner)
        if binding.scope.audience_type != 'owner':
            raise ValueError('personal_brain_only')
        directory = private_directory(self.registry / 'clients' / binding.owner)
        name = notes_write_client_key(binding)
        return self._ensure_client(
            binding,
            path=directory / (name + '.notes-write-client.json'),
            client_name='notes-write-agent-' + name,
            id_key=NOTES_WRITE_CLIENT_ID_ENV,
            secret_key=NOTES_WRITE_CLIENT_SECRET_ENV,
            expected_digest=notes_write_policy_digest(),
            register_fn=self.register_notes_write,
            retired_error='notes_write_client_retired',
            desired_sources=(NATIVE_NOTES_SOURCE,),
            desired_operations=NOTES_WRITE_OPERATIONS,
        )

    def mint_google_access_token(self, binding, *, google_approved=None):
        """Host-authority seam: exchange host-custodied client_secret for a short-lived bearer."""
        creds = self.google_client(binding, google_approved=google_approved)
        if not creds:
            raise PermissionError('google_brain_not_approved')
        row = json.loads((self.registry / (binding.owner + '.json')).read_text())
        return self.exchange_token(
            f"http://127.0.0.1:{row['port']}",
            creds[GOOGLE_CLIENT_ID_ENV],
            creds[GOOGLE_CLIENT_SECRET_ENV],
            scope='read',
        )

    def __call__(self, binding, *, google_approved=None):
        from activation_ports import canonical_uuid
        from owner_storage import private_directory

        canonical_uuid(binding.owner)
        if binding.scope.audience_type != 'owner':
            raise ValueError('personal_brain_only')
        row = json.loads((self.registry / (binding.owner + '.json')).read_text())
        directory = private_directory(self.registry / 'clients' / binding.owner)
        name = client_key(binding)
        # gbrain OAuth client is ALWAYS strictly Drive + Notes (NEVER 'matrix').
        credentials = self._ensure_client(
            binding,
            path=directory / (name + '.client.json'),
            client_name='agent-' + name,
            id_key='ATUM_BRAIN_CLIENT_ID',
            secret_key='ATUM_BRAIN_CLIENT_SECRET',
            expected_digest=registration_policy_digest(federated_read=FEDERATED_READ_SOURCES),
            register_fn=self.register,
            retired_error='brain_client_retired',
            desired_sources=FEDERATED_READ_SOURCES,
            desired_operations=ALLOWED_OPERATIONS,
        )
        # Register/verify host-only native `notes` write OAuth client (never enters container).
        if self.register_notes_write is not None:
            try:
                self.notes_write_client(binding)
            except urllib.error.HTTPError as exc:
                if exc.code != 400:
                    raise
        # Register/verify isolated native `matrix` OAuth client strictly host-side when enabled
        # (tolerate HTTP 400 before first matrix-ingest creates the `matrix` source row).
        if matrix_enabled_in_service_config(row, binding.owner):
            if self.register_matrix is not None:
                try:
                    self.matrix_client(binding)
                except urllib.error.HTTPError as exc:
                    if exc.code != 400:
                        raise
        elif self._matrix_client_path(binding).exists() or self._matrix_client_path(binding).is_symlink():
            self.retire_matrix(binding, permanent=False)
        if self._resolve_google_approved(binding, google_approved):
            self.google_client(binding, google_approved=True)
            credentials = {**credentials, GOOGLE_ENABLED_ENV: '1'}
        elif self._google_client_path(binding).exists() or self._google_client_path(binding).is_symlink():
            self.retire_google(binding, permanent=False)
        return credentials

    def _retire_path(self, binding, path, id_key, *, revoke=admin_post, permanent=True):
        if path.with_suffix('.revoked').exists():
            return False
        if not path.exists() and not path.is_symlink():
            return False
        credentials = json.loads(_read_private_text(path, 'private_brain_client_required'))
        row = json.loads((self.registry / (binding.owner + '.json')).read_text())
        bootstrap = self.registry / (binding.owner + '.bootstrap')
        token = _read_private_text(bootstrap, 'private_brain_bootstrap_required').strip()
        base = f"http://127.0.0.1:{row['port']}"
        list_fn = self.list_clients if self.list_clients is not None else (
            list_registered_clients if revoke is admin_post else None
        )
        active_id = credentials.get(id_key)
        if isinstance(active_id, str) and active_id:
            _confirm_revoked_or_absent(
                lambda: revoke(base, token, '/admin/api/revoke-client', {'clientId': active_id}),
                list_fn, base, token, active_id,
            )
        for pending_id in _normalize_pending_revocations(credentials.get('pending_revocations'), exclude_id=active_id):
            _confirm_revoked_or_absent(
                lambda cid=pending_id: revoke(base, token, '/admin/api/revoke-client', {'clientId': cid}),
                list_fn, base, token, pending_id,
            )
        if permanent:
            from owner_storage import write_once
            write_once(path.with_suffix('.revoked'), b'retired')
        path.unlink()
        return True

    def retire_google(self, binding, *, revoke=admin_post, permanent=False):
        if getattr(getattr(binding, 'scope', None), 'audience_type', None) != 'owner':
            if permanent:
                raise ValueError('personal_brain_only')
            return False
        from activation_ports import canonical_uuid
        canonical_uuid(binding.owner)
        return bool(self._retire_path(
            binding, self._google_client_path(binding), GOOGLE_CLIENT_ID_ENV, revoke=revoke, permanent=permanent,
        ))

    def retire_matrix(self, binding, *, revoke=admin_post, permanent=False):
        if getattr(getattr(binding, 'scope', None), 'audience_type', None) != 'owner':
            if permanent:
                raise ValueError('personal_brain_only')
            return False
        from activation_ports import canonical_uuid
        canonical_uuid(binding.owner)
        return bool(self._retire_path(
            binding, self._matrix_client_path(binding), MATRIX_CLIENT_ID_ENV, revoke=revoke, permanent=permanent,
        ))

    def retire(self, binding, *, revoke=admin_post):
        """Run under the same host lifecycle lock after retiring the agent."""
        from activation_ports import canonical_uuid
        canonical_uuid(binding.owner)
        if binding.scope.audience_type != 'owner':
            raise ValueError('personal_brain_only')
        base_path = self.registry / 'clients' / binding.owner / (client_key(binding) + '.client.json')
        self._retire_path(binding, base_path, 'ATUM_BRAIN_CLIENT_ID', revoke=revoke, permanent=True)
        self._retire_path(binding, self._notes_write_client_path(binding), NOTES_WRITE_CLIENT_ID_ENV, revoke=revoke, permanent=True)
        self._retire_path(binding, self._google_client_path(binding), GOOGLE_CLIENT_ID_ENV, revoke=revoke, permanent=True)
        self._retire_path(binding, self._matrix_client_path(binding), MATRIX_CLIENT_ID_ENV, revoke=revoke, permanent=True)


if __name__ == '__main__':
    import argparse
    from types import SimpleNamespace
    parser = argparse.ArgumentParser(description='Retire an agent read client after stopping its runtime; host lifecycle lock required.')
    parser.add_argument('control', type=Path, help='existing absolute host control directory')
    parser.add_argument('registry')
    parser.add_argument('owner')
    parser.add_argument('agent')
    parser.add_argument('audience_id')
    args = parser.parse_args()
    import fcntl
    if not args.control.is_absolute() or not args.control.is_dir():
        raise ValueError('host_control_required')
    with (args.control / 'supervisor.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        BrainClients(args.registry).retire(SimpleNamespace(owner=args.owner,
            scope=SimpleNamespace(agent=args.agent, audience_type='owner', audience_id=args.audience_id)))
