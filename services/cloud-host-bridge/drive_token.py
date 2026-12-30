"""Owner mount issuance through the existing host bridge and SQL authority."""
import os
import re
import time
from urllib.parse import urlsplit
from auth import authenticate, canonical_uuid
from errors import Failure
from filtering import rows_for_owner
from rpc import PAYMENT_AUTHORITY_PROFILE

SNAPSHOT = 'agent_runtime_host_snapshot'


def _check_body(body):
    if not isinstance(body, dict) or set(body) != {'owner', 'agent', 'generation', 'computer', 'incarnation'}:
        raise Failure('invalid_request', 400)
    for key in ('owner', 'agent', 'computer', 'incarnation'):
        canonical_uuid(body[key])
    if type(body['generation']) is not int or not 0 <= body['generation'] <= 9007199254740990:
        raise Failure('invalid_request', 400)


def _binding(host, rows, body):
    rows = rows_for_owner(rows, host, body['owner'])
    row = next((r for r in rows if all(r[k] == body[k] for k in body)), None)
    if (row is None or row['runtime'] != 'hermes' or row['state'] != 'active'
            or row['desired'] != 'running' or row['audience'] != 'owner'):
        raise Failure('binding_denied')
    return dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest)


async def read(bridge, headers, body):
    def gate(host, *, first=False):
        if first:
            _check_body(body)  # host refusal first, matching fallback order
        if (body['owner'] not in host.owners or body['computer'] != host.computer
                or body['incarnation'] != host.incarnation):
            raise Failure('binding_denied')

    def mint_followup(host, rows):
        params = _binding(host, rows, body)
        return 'host_drive_token_mint', {
            **params, 'p_owner': body['owner'], 'p_agent': body['agent'], 'p_generation': body['generation']}

    if callable(getattr(bridge, 'shares_host_login', None)) and bridge.shares_host_login(headers) is True:
        # Both direct and pooled modes fold enrollments -> snapshot -> mint into one
        # checked-out login/session (3 separate committed transactions), followed by
        # a fresh post-RPC enrollment + snapshot check to preserve race detection.
        _, result = await bridge.host_rpc(
            headers, SNAPSHOT, check=lambda h: gate(h, first=True), followup=mint_followup, shared=True)
        post_host, post_rows = await bridge.host_rpc(headers, SNAPSHOT, check=gate, shared=True)
        _binding(post_host, post_rows, body)
    else:
        host = authenticate(headers, await bridge.hosts())
        # A dynamic host sending the exact profile awaits no I/O between this
        # enrollment read and the first binding check, so that check reuses this
        # request's authenticated host. Headerless, static and legacy bridges
        # re-read after the floor check. Never kept beyond this request.
        entry = host if callable(getattr(bridge, 'exact_profile', None)) and bridge.exact_profile(headers) else None
        if hasattr(bridge, 'require_host_profile'):
            await bridge.require_host_profile(headers, host)
        _check_body(body)
        async def current(entry=None):
            h = entry if entry is not None else authenticate(headers, await bridge.hosts())
            if hasattr(bridge, 'require_host_profile'):
                await bridge.require_host_profile(headers, h)
            gate(h)
            params = dict(p_computer=h.computer, p_incarnation=h.incarnation, p_digest=h.digest)
            return _binding(h, await bridge.rpc.call(SNAPSHOT, params), body)
        params = await current(entry)
        result = await bridge.rpc.call('host_drive_token_mint', {
            **params, 'p_owner': body['owner'], 'p_agent': body['agent'], 'p_generation': body['generation']})
        await current()
    if not isinstance(result, dict) or set(result) != {'owner', 'url', 'token', 'expires_at'}:
        raise Failure('authority_unavailable', 503)
    url = urlsplit(result.get('url', ''))
    if (result['owner'] != body['owner'] or url.scheme != 'https'
            or url.netloc != urlsplit(os.environ.get('ATUM_DRIVE_ORIGIN', 'https://drive.atumplatform.com')).netloc or url.username or url.password
            or url.query or url.fragment or not re.fullmatch(r'/dav/spaces/[A-Za-z0-9$._:-]+/', url.path)
            or not isinstance(result['token'], str) or not re.fullmatch(r'atd1_[a-f0-9]{64}', result['token'])
            or type(result['expires_at']) not in (int, float)
            or not 60 <= result['expires_at'] - time.time() <= 3630):
        raise Failure('authority_unavailable', 503)
    return result
