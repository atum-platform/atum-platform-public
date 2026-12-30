"""FastAPI factory with an independently testable request adapter."""
import asyncio
import json
import logging
import os
import re
from datetime import datetime
from time import monotonic
from auth import Enrollment, authenticate, bearer, canonical_uuid
from chatgpt_relay import MAX_RELAY_REQUEST_BYTES
from errors import Failure, notice_refusal
from filtering import rows_for_owner, verify_binding, runtime_row, timestamp
from rpc import CALLER, DROPPABLE as NO_DEADLINE

SOUL_WRITE = '/v1/runtime/account/instructions'
SOUL_BYTES = 65_536
SOUL_REQUEST_BYTES = SOUL_BYTES * 6 + 1024  # JSON escape expansion plus the scoped envelope.
HEALTH_V2_REQUEST_BYTES = 5 * 1024 * 1024  # Match Shell health ingress for both complete 4096-room lists.
ROUTE_BODY_LIMITS = {
    'runtime/chatgpt-relay': MAX_RELAY_REQUEST_BYTES,
    'runtime/company-health': HEALTH_V2_REQUEST_BYTES,
    SOUL_WRITE[4:]: SOUL_REQUEST_BYTES,
}
UNIQUE_HEADERS = (
    'authorization', 'x-atum-contract-version', 'x-atum-computer',
    'x-atum-incarnation', 'idempotency-key', 'x-atum-host-profile',
)
CREDENTIAL_ROUTES = {
    '/v1/runtime/credential/check': 'agent_runtime_credential_check',
    '/v1/runtime/credential/renew': 'agent_runtime_credential_renew',
}

VERSION = 'atum.s2.host-bridge/1.0.0'
PAYMENT_AUTHORITY_PROFILE = 'atum.payment-authority/1'
# Host calls whose work is dropped once the host has stopped waiting: a late
# renewal never saves a credential and a late decision is read by nobody. Stop
# and the host commit are deliberately not here.
DROPPABLE = frozenset(('runtime/credential/renew', 'runtime/payment-authority'))
DEADLINE_HEADER = 'x-atum-deadline-ms'  # optional: the host's remaining wait, 1..15000
NOTICE_BATCH = '/v1/host/owner-notice/batch'
SNAPSHOT_RPCS = {
    NOTICE_BATCH: 'host_owner_notice',
    '/v1/host/owner-notice': 'host_owner_notice',
    '/v1/host/owner-notice/ack': 'host_owner_notice_ack',
    '/v1/runtime/account': 'agent_runtime_host_account',
    '/v1/runtime/payment-authority': 'host_payment_authority',
    '/v1/runtime/model-selection': 'host_model_selection',
    '/v1/host/alert': 'host_alert_record',
    '/v1/runtime/company-hire-ready': 'company_hire_host_ready',
    SOUL_WRITE: 'host_write_card_soul',
    '/v1/runtime/start': 'host_bridge_start',
    '/v1/runtime/stop': 'host_bridge_stop',
    '/v1/runtime/upgrade': 'host_bridge_upgrade',
    **{f'/v1/runtime/lease/{action}': 'host_bridge_lease' for action in ('acquire', 'renew', 'release')},
}
ROUTE_FIELDS = {
    '/v1/host/drain/poll': frozenset(('owner',)),
    '/v1/host/drain/ack': frozenset(('owner', 'requestId', 'phase', 'agents', 'overall')),
    '/v1/host/owner-notice': frozenset(('owner', 'agent', 'failure_reason')),
    NOTICE_BATCH: frozenset(('owner', 'agents')),
    '/v1/host/owner-notice/ack': frozenset(('owner', 'agent', 'episode', 'published_event')),
    '/v1/runtime/snapshot': frozenset(('owner',)),
    '/v1/runtime/model-selection': frozenset(('owner', 'agent', 'generation')),
    '/v1/runtime/payment-authority': frozenset(('owner', 'agent', 'generation')),
    '/v1/runtime/check': frozenset(('owner', 'agent', 'generation')),
    '/v1/runtime/account': frozenset(('owner', 'agent', 'generation')),
    '/v1/runtime/company-hire-ready': frozenset(('owner', 'agent', 'generation')),
    SOUL_WRITE: frozenset(('owner', 'agent', 'generation', 'expectedDefinitionRevision', 'expectedIdentityRevision', 'soul')),
    '/v1/runtime/start': frozenset(('owner', 'agent', 'generation', 'audience')),
    '/v1/runtime/stop': frozenset(('owner', 'agent', 'generation')),
    '/v1/runtime/upgrade': frozenset(('owner', 'agent', 'generation', 'image')),
    '/v1/host/alert': frozenset(('owner', 'agent', 'code', 'since', 'resolved')),
    **{f'/v1/runtime/lease/{action}': frozenset(('owner', 'agent', 'generation', 'lease_id'))
       for action in ('acquire', 'renew', 'release')},
}
MODEL_SELECTION_MEDIA_FIELDS = ROUTE_FIELDS['/v1/runtime/model-selection'] | {'media'}
PAYMENT_AUTHORITY_KEYS = frozenset((
    'profile', 'binding', 'route', 'decision', 'reason', 'provenance',
    'selectionRevision', 'grant', 'managedKey', 'selection',
    'cleanupArmed', 'ttlSeconds', 'grantKey', 'decisionId',
))
PAYMENT_AUTHORITY_ROUTES = frozenset(('plan', 'free', 'managed', 'unsupported'))
PAYMENT_AUTHORITY_REASONS = frozenset((
    'plan_unavailable', 'payer_stopped', 'managed_ineligible',
    'provenance_unknown', 'selection_withdrawn', 'selection_required',
    'route_unsupported',
))
PAYMENT_AUTHORITY_PROVENANCES = frozenset(('n/a', 'affirmed', 'unknown', 'withdrawn', 'none'))
PAYMENT_AUTHORITY_MATRIX = frozenset((
    ('plan', 'authorized', None, 'n/a', 'plan', False),
    ('plan', 'denied', 'plan_unavailable', 'n/a', None, False),
    ('free', 'authorized', None, 'n/a', 'free', False),
    ('free', 'denied', 'plan_unavailable', 'n/a', None, False),
    ('managed', 'authorized', None, 'affirmed', 'managed_selection', True),
    ('managed', 'denied', 'payer_stopped', 'affirmed', 'managed_selection', False),
    ('managed', 'denied', 'managed_ineligible', 'affirmed', 'managed_selection', False),
    ('managed', 'denied', 'provenance_unknown', 'unknown', None, False),
    ('managed', 'denied', 'selection_withdrawn', 'withdrawn', None, False),
    ('managed', 'denied', 'selection_required', 'none', None, False),
    ('unsupported', 'denied', 'route_unsupported', 'n/a', None, False),
))
HEX64 = re.compile(r'^[a-f0-9]{64}$')
IMAGE_REF = re.compile(r'atum/cloud-computer(?::(?:[a-f0-9]{40}|[a-f0-9]{64})|@sha256:[a-f0-9]{64})')
PUBLISHED_EVENT = re.compile(r'\$[!-~]{1,1023}')
ALERT_CODE = re.compile(r'[a-z][a-z0-9_]{0,63}')
ALERT_SINCE = re.compile(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|\+00:00)')
DEADLINE_MS = re.compile(r'[1-9][0-9]{0,4}')
log = logging.getLogger('atum_cloud_host_bridge')


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError()
        result[key] = value
    return result


def _drain_ack_params(body):
    # As in the original plain route, only validate report contents after
    # authentication, the profile floor and the owner gate have succeeded.
    if (body['phase'] not in ('drain', 'resume') or not isinstance(body['agents'], list)
            or body['overall'] not in ('pending', 'drained', 'failed', 'resumed')):
        raise Failure('invalid_request', 400)
    allowed = ('pending', 'drained', 'failed', 'stale') if body['phase'] == 'drain' else ('pending', 'resumed', 'failed', 'stale')
    seen = set()
    for entry in body['agents']:
        if (not isinstance(entry, dict) or set(entry) != {'agent', 'generation', 'state'}
                or type(entry['generation']) is not int or not 0 <= entry['generation'] <= 9007199254740990
                or entry['state'] not in allowed):
            raise Failure('invalid_request', 400)
        canonical_uuid(entry['agent'])
        if entry['agent'] in seen:
            raise Failure('invalid_request', 400)
        seen.add(entry['agent'])
    return dict(p_request=body['requestId'], p_phase=body['phase'],
                p_agents=body['agents'], p_overall=body['overall'])


def validate_payment_authority_commit(result):
    if (not isinstance(result, dict)
            or set(result) != {'profile', 'cleanupArmed'}
            or result['profile'] != PAYMENT_AUTHORITY_PROFILE
            or type(result['cleanupArmed']) is not bool):
        raise Failure('authority_unavailable', 503)
    return result


def validate_payment_authority(result, body):
    if not isinstance(result, dict) or set(result) != PAYMENT_AUTHORITY_KEYS:
        raise Failure('authority_unavailable', 503)
    if result['profile'] != PAYMENT_AUTHORITY_PROFILE:
        raise Failure('authority_unavailable', 503)
    binding = result['binding']
    if (not isinstance(binding, dict)
            or set(binding) != {'owner', 'agent', 'generation'}
            or binding['owner'] != body['owner']
            or binding['agent'] != body['agent']
            or type(binding['generation']) is not int
            or binding['generation'] != body['generation']):
        raise Failure('authority_unavailable', 503)
    route = result['route']
    decision = result['decision']
    reason = result['reason']
    provenance = result['provenance']
    if route not in PAYMENT_AUTHORITY_ROUTES or decision not in ('authorized', 'denied'):
        raise Failure('authority_unavailable', 503)
    if decision == 'authorized':
        if reason is not None:
            raise Failure('authority_unavailable', 503)
    elif reason not in PAYMENT_AUTHORITY_REASONS:
        raise Failure('authority_unavailable', 503)
    if provenance not in PAYMENT_AUTHORITY_PROVENANCES:
        raise Failure('authority_unavailable', 503)
    selection_revision = result['selectionRevision']
    if type(selection_revision) is not int or not 0 <= selection_revision <= 9007199254740991:
        raise Failure('authority_unavailable', 503)
    managed_key = result['managedKey']
    if type(managed_key) is not bool:
        raise Failure('authority_unavailable', 503)
    if managed_key != (route == 'managed' and decision == 'authorized'):
        raise Failure('authority_unavailable', 503)
    if managed_key and provenance != 'affirmed':
        raise Failure('authority_unavailable', 503)
    grant = result['grant']
    grant_kind = None
    if grant is not None:
        if not isinstance(grant, dict):
            raise Failure('authority_unavailable', 503)
        kind = grant.get('kind')
        if kind == 'plan':
            if (set(grant) != {'kind', 'revision', 'epoch'}
                    or type(grant['revision']) is not int or grant['revision'] < 1
                    or type(grant['epoch']) is not int or grant['epoch'] <= 0):
                raise Failure('authority_unavailable', 503)
        elif kind == 'free':
            if (set(grant) != {'kind', 'revision', 'epoch', 'credentialDigest'}
                    or type(grant['revision']) is not int or grant['revision'] < 1
                    or type(grant['epoch']) is not int or grant['epoch'] <= 0
                    or not isinstance(grant['credentialDigest'], str)
                    or not HEX64.fullmatch(grant['credentialDigest'])):
                raise Failure('authority_unavailable', 503)
        elif kind == 'managed_selection':
            if (set(grant) != {'kind', 'revision'}
                    or type(grant['revision']) is not int or grant['revision'] < 1):
                raise Failure('authority_unavailable', 503)
        else:
            raise Failure('authority_unavailable', 503)
        grant_kind = kind
    if (route, decision, reason, provenance, grant_kind, managed_key) not in PAYMENT_AUTHORITY_MATRIX:
        raise Failure('authority_unavailable', 503)
    selection = result['selection']
    if (not isinstance(selection, dict)
            or not all(isinstance(selection.get(k), str) and selection.get(k) for k in ('provider', 'model', 'effort'))):
        raise Failure('authority_unavailable', 503)
    if type(result['cleanupArmed']) is not bool:
        raise Failure('authority_unavailable', 503)
    if type(result['ttlSeconds']) is not int or not 1 <= result['ttlSeconds'] <= 3600:
        raise Failure('authority_unavailable', 503)
    if (not isinstance(result['grantKey'], str) or not HEX64.fullmatch(result['grantKey'])
            or not isinstance(result['decisionId'], str) or not HEX64.fullmatch(result['decisionId'])):
        raise Failure('authority_unavailable', 503)
    return result

class Bridge:
    def __init__(self, rpc, enrollments, *, shell_digest=None, token_read=None, opencode_read=None, openrouter_free_read=None, model_read=None, matrix_read=None, guest_read=None, google_route=None, chatgpt_relay=None, company_turn_read=None, company_health_read=None, company_s2_enabled=None, dynamic=False, drain_timeout_seconds=900):

        if type(drain_timeout_seconds) is not int or not 30 <= drain_timeout_seconds <= 3600:
            raise ValueError('invalid drain timeout')
        self.drain_timeout_seconds = drain_timeout_seconds
        self.chatgpt_relay = chatgpt_relay
        self.token_read = token_read
        self.opencode_read = opencode_read
        self.openrouter_free_read = openrouter_free_read
        self.model_read = model_read
        self.matrix_read = matrix_read
        self.guest_read = guest_read
        self.company_turn_read = company_turn_read
        self.company_health_read = company_health_read
        self._company_s2_enabled = company_s2_enabled
        self.dynamic = dynamic

        self.google_route = google_route
        self.rpc = rpc
        self.shell_digest = shell_digest
        self.enrollments = tuple(enrollments)

    @property
    def company_s2_enabled(self):
        if self._company_s2_enabled is not None:
            return self._company_s2_enabled is True
        return os.environ.get('ATUM_COMPANY_S2_RUNTIME_ENABLED') == 'true'

    async def hosts(self):
        if not self.dynamic:
            return self.enrollments
        return self.enrollment_rows(await self.rpc.call("agent_runtime_host_enrollments", {}))

    @staticmethod
    def enrollment_rows(rows):
        if not isinstance(rows, list):
            raise Failure("authority_unavailable", 503)
        return tuple(Enrollment(r["computer"], r["incarnation"], r["digest"], frozenset(r["owners"])) for r in rows)

    def shares_login(self, headers):
        """Enrollments and the next host call may share a login/session: profiled dynamic host.

        Without the profile header the floor read sits between the two, so it
        keeps the plain calls. Works in both direct and pooled modes.
        """
        return (self.dynamic and headers.get('x-atum-host-profile') == PAYMENT_AUTHORITY_PROFILE
                and getattr(self.rpc, 'host_reads', False) is True)

    def exact_profile(self, headers):
        """Strict profiled dynamic host check (exact bool dynamic is True)."""
        return self.dynamic is True and headers.get('x-atum-host-profile') == PAYMENT_AUTHORITY_PROFILE

    def shares_host_login(self, headers):
        """Strict profiled dynamic host with shared-login host_read support."""
        return self.exact_profile(headers) and self.shares_login(headers) is True

    async def host_read(self, headers, name, owner=None, *, check=None, followup=None, credential=None, extra_params=None):
        """authenticate_host, the owner gate and one host call, on this request's fresh enrollment rows.

        The call may write (the snapshot expires moves; the drain poll also
        moves its cursor and times out drains). rpc.host_read sends it only
        after admit() passed in this request. check(host), when given, runs
        after the host is authenticated and before the owner gate, so a
        route can keep host refusal ahead of its own body validation.
        A callable extra_params builds parameters after the owner gate.
        """
        def admit(rows):
            host = authenticate(headers, self.enrollment_rows(rows))
            if check is not None:
                check(host)
            if owner is not None and owner not in host.owners:
                raise Failure('binding_denied')
            if name == 'agent_runtime_credential_check':
                if not credential:
                    raise Failure('credential_denied', 401)
                return host, {'p_credential': credential}
            params = dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest)
            if name in ('host_drain_poll', 'host_drain_ack'):
                params['p_owner'] = owner  # the owner the gate above just admitted
            if extra_params is not None:
                params.update(extra_params() if callable(extra_params) else extra_params)
            return host, params
        if followup is not None:
            return await self.rpc.host_read(name, admit, followup=followup)
        return await self.rpc.host_read(name, admit)

    async def host_rpc(self, headers, name, owner=None, *, check=None, followup=None,
                       credential=None, host=None, extra_params=None, shared=None, authenticate_fn=None):
        """Run one host-authenticated SQL read/follow-up, sharing the enrollment login/session when eligible."""
        if shared is None:
            shared = self.shares_host_login(headers)
        if shared:
            return await self.host_read(
                headers, name, owner, check=check, followup=followup,
                credential=credential, extra_params=extra_params,
            )
        if host is None:
            if authenticate_fn is not None:
                host = authenticate_fn(headers, await self.hosts())
                await self.require_host_profile(headers, host)
            else:
                host = await self.authenticate_host(headers)
            if check is not None:
                check(host)
            if owner is not None and owner not in host.owners:
                raise Failure('binding_denied')
        if name == 'agent_runtime_credential_check':
            params = {'p_credential': credential}
        else:
            params = dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest)
            if extra_params is not None:
                params.update(extra_params() if callable(extra_params) else extra_params)
        result = await self.rpc.call(name, params)
        if followup is not None:
            step, step_params = followup(host, result)
            result = await self.rpc.call(step, step_params)
        return host, result

    async def require_host_profile(self, headers, host):
        if headers.get('x-atum-host-profile') != PAYMENT_AUTHORITY_PROFILE:
            floor = await self.rpc.call('host_payment_authority_floor', {'p_computer': host.computer})
            if floor is not None:
                raise Failure('authority_unavailable', 503)

    async def authenticate_host(self, headers):
        host = authenticate(headers, await self.hosts())
        await self.require_host_profile(headers, host)
        return host

    async def handle(self, path, headers, body):
        try:
            if headers.get('x-atum-contract-version') != VERSION:
                raise Failure('contract_mismatch', 409)
            # Relay authenticates the host before validating its body.
            if not isinstance(body, dict) and path != '/v1/runtime/chatgpt-relay':
                raise Failure('invalid_request', 400)
            result = await self.dispatch(path, headers, body)
            return 200, {'contract_version': VERSION, 'data': result}
        except Failure as exc:
            is_audience_refusal = exc.code.startswith('audience_') and exc.code != 'audience_turn_running'
            return exc.status, {'contract_version': VERSION, 'error': {
                'kind': 'unavailable' if exc.status == 503 and not exc.code.startswith('subscription_') and not is_audience_refusal else 'refused',
                **({'phase': getattr(exc, 'phase', 'admission')} if path in ('/v1/runtime/chatgpt-relay', '/v1/runtime/guest') else {}),
                'code': exc.code, 'retryable': (
                    (exc.status == 503 and not is_audience_refusal and (not exc.code.startswith('subscription_') or getattr(exc, 'retryable', False))) or exc.code == 'audience_turn_running'
                )}}
        except Exception:
            # Do not log exception strings, headers, SQL params or secret results.
            log.warning('bridge_authority_unavailable')
            return 503, {'contract_version': VERSION, 'error': {
                'kind': 'unavailable', 'code': 'authority_unavailable', 'retryable': True,
                **({'phase': 'admission'} if path in ('/v1/runtime/chatgpt-relay', '/v1/runtime/guest') else {})}}

    async def dispatch(self, path, headers, body):
        if path == '/v1/runtime/chatgpt-relay':
            from chatgpt_relay import dispatch
            return await dispatch(self,headers,body)
        if path in {'/v1/runtime/google-route/publish', '/v1/runtime/google-route/check'}:
            if self.google_route is None:
                raise Failure('authority_unavailable',503)
            return await self.google_route.dispatch(self, headers, body, publish=path.endswith('/publish'))
        if path in ('/v1/native-mac/list', '/v1/native-mac/publish-key'):
            from native_mac import dispatch
            return await dispatch(self, headers, body, publish=path.endswith('/publish-key'))
        if path == '/v1/runtime/drive-token':
            from drive_token import read
            return await read(self, headers, body)
        if path == '/v1/runtime/guest':
            from token_pull import guest_read
            return await guest_read(self, headers, body)
        if path == '/v1/runtime/model-key':
            from token_pull import read
            return await read(self,headers,body,model=True)
        if path == '/v1/runtime/matrix-token':
            from token_pull import matrix_read
            return await matrix_read(self, headers, body)
        if path == '/v1/runtime/company-turn':
            from token_pull import company_turn_read
            return await company_turn_read(self, headers, body)
        if path == '/v1/runtime/company-health':
            from token_pull import company_health_read
            return await company_health_read(self, headers, body)
        if path == '/v1/host/company-brain':
            from company_brain import dispatch
            return await dispatch(self, headers, body)
        if path == '/v1/host/discovery':
            if body: raise Failure('invalid_request', 400)
            if self.shares_login(headers):
                return (await self.host_read(headers, 'agent_runtime_host_discovery'))[1]
            host = await self.authenticate_host(headers)
            return await self.rpc.call('agent_runtime_host_discovery', dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest))
        if path == '/v1/host/payment-authority/commit':
            if body: raise Failure('invalid_request', 400)
            if self.shares_login(headers):
                result = (await self.host_read(headers, 'host_payment_authority_commit'))[1]
            else:
                host = await self.authenticate_host(headers)
                result = await self.rpc.call('host_payment_authority_commit', dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest))
            return validate_payment_authority_commit(result)

        if path == '/v1/runtime/account/mint':
            from token_pull import read
            return await read(self,headers,body)
        if path == '/v1/runtime/account/openrouter-free/mint':
            from token_pull import read
            return await read(self, headers, body, openrouter_free=True)
        if path == '/v1/runtime/account/opencode-go/mint':
            # Never a Codex/ChatGPT credential (plan 2026-11-21-self-work §12): its own Shell route, its own reader, a sanitized answer.
            from token_pull import read
            return await read(self,headers,body,opencode=True)
        if path == '/v1/shell/write':
            raise Failure('invalid_request',400)
        if path.startswith('/v1/shell/') or path == '/v1/supervisor/resume':
            from shell_control import dispatch
            return await dispatch(self,path,headers,body)
        if path in CREDENTIAL_ROUTES:
            if body:
                raise Failure('invalid_request', 400)
            cred = bearer(headers)
            if headers.get('x-atum-host-profile') != PAYMENT_AUTHORITY_PROFILE:
                if path == '/v1/runtime/credential/renew' and hasattr(self.rpc, 'headerless_credential_renew'):
                    return await self.rpc.headerless_credential_renew(cred, allow_member=self.company_s2_enabled)
                checked = await self.rpc.call('agent_runtime_credential_check', {'p_credential': cred})
                runtime_row(checked, allow_member=self.company_s2_enabled)
                floor = await self.rpc.call('host_payment_authority_floor', {'p_computer': checked['computer']})
                if floor is not None:
                    if floor == PAYMENT_AUTHORITY_PROFILE:
                        raise Failure('credential_denied', 403)
                    raise Failure('authority_unavailable', 503)
                if path == '/v1/runtime/credential/check':
                    return checked
            data = await self.rpc.call(CREDENTIAL_ROUTES[path], {'p_credential': cred})
            row = data.get('binding') if path.endswith('/renew') and isinstance(data, dict) else data
            runtime_row(row, allow_member=self.company_s2_enabled)
            if path.endswith('/renew'):
                if set(data) != {'expires_at','binding'}:
                    raise Failure('authority_unavailable',503)
                timestamp(data['expires_at'])
            return data
        expected_fields = ROUTE_FIELDS.get(path)
        if expected_fields is None:
            raise Failure('invalid_request', 400)
        if path == '/v1/runtime/model-selection' and 'media' in body:
            if body['media'] not in ('image', 'video', 'video_generate'):
                raise Failure('invalid_request', 400)
            expected_fields = MODEL_SELECTION_MEDIA_FIELDS
        if set(body) != expected_fields:
            raise Failure('invalid_request', 400)
        for key in ('owner','agent','lease_id','episode','requestId'):
            if key in body:
                canonical_uuid(body[key])
        if path == NOTICE_BATCH:
            agents = body['agents']
            if not isinstance(agents, list) or not 1 <= len(agents) <= 64:
                raise Failure('invalid_request', 400)
            requested = {canonical_uuid(agent) for agent in agents}
            if len(requested) != len(agents):
                raise Failure('invalid_request', 400)
        if 'generation' in body and (type(body['generation']) is not int or not 0 <= body['generation'] <= 9007199254740990):
            raise Failure('invalid_request', 400)
        if path == SOUL_WRITE:
            definition, identity, soul = (body[key] for key in ('expectedDefinitionRevision', 'expectedIdentityRevision', 'soul'))
            try:
                valid_soul = (isinstance(soul, str) and soul.replace('\ufeff', '').strip()
                              and '\0' not in soul and len(soul.encode('utf-8')) <= SOUL_BYTES)
            except UnicodeError:
                valid_soul = False
            if (type(definition) is not int or not 0 <= definition <= 9007199254740990
                    or type(identity) is not int or not 1 <= identity <= 9007199254740991 or not valid_soul):
                raise Failure('invalid_request', 400)
        if 'image' in body and (not isinstance(body['image'], str) or not IMAGE_REF.fullmatch(body['image'])):
            raise Failure('invalid_request',400)
        allowed_start_audiences = ('owner', 'company', 'member') if self.company_s2_enabled else ('owner', 'company')
        if 'audience' in body and body['audience'] not in allowed_start_audiences:
            raise Failure('invalid_request', 400)
        if path == '/v1/host/owner-notice' and body['failure_reason'] not in (None,'allowance_exhausted'):
            raise Failure('invalid_request',400)
        if path == '/v1/host/owner-notice/ack' and (not isinstance(body['published_event'], str) or not PUBLISHED_EVENT.fullmatch(body['published_event'])):
            raise Failure('invalid_request',400)
        if path.endswith('/alert'):
            if (not isinstance(body['code'], str) or not ALERT_CODE.fullmatch(body['code'])
                    or type(body['resolved']) is not bool or not isinstance(body['since'], str)):
                raise Failure('invalid_request',400)
            try:
                if not ALERT_SINCE.fullmatch(body['since']) or datetime.fromisoformat(body['since'].replace('Z','+00:00')).utcoffset().total_seconds() != 0:
                    raise ValueError()
            except ValueError:
                raise Failure('invalid_request',400) from None
        if path == '/v1/host/drain/poll':
            if self.shares_login(headers):
                return (await self.host_read(headers, 'host_drain_poll', body['owner']))[1]
            host = await self.authenticate_host(headers)
            if body['owner'] not in host.owners:
                raise Failure('binding_denied')
            return await self.rpc.call('host_drain_poll', dict(
                p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest, p_owner=body['owner']))
        if path == '/v1/host/drain/ack':
            if self.shares_login(headers):
                return (await self.host_read(
                    headers, 'host_drain_ack', body['owner'], extra_params=lambda: _drain_ack_params(body)))[1]
            host = await self.authenticate_host(headers)
            if body['owner'] not in host.owners:
                raise Failure('binding_denied')
            return await self.rpc.call('host_drain_ack', dict(
                p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest,
                p_owner=body['owner'], **_drain_ack_params(body)))

        def checked_row(host, snapshot):
            rows = rows_for_owner(snapshot, host, body['owner'], allow_member=self.company_s2_enabled)
            if 'agent' in body and any(row.get('agent') == body['agent'] and row.get('owner') != body['owner'] for row in snapshot):
                raise Failure('binding_denied')
            if path.endswith('/snapshot'):
                return rows
            return next((row for row in rows if row.get('agent') == body['agent']), None)

        def followup(host, snapshot):
            if path == NOTICE_BATCH:
                rows = rows_for_owner(snapshot, host, body['owner'], allow_member=self.company_s2_enabled)
                if any(row['agent'] in requested and row['owner'] != body['owner'] for row in snapshot):
                    raise Failure('binding_denied')
                eligible = {row['agent'] for row in rows}
                return 'host_owner_notice', [
                    dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest,
                         p_owner=body['owner'], p_agent=agent, p_failure_reason=None)
                    for agent in agents if agent in eligible]
            row = checked_row(host, snapshot)
            params = dict(p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest)
            if path == '/v1/runtime/account':
                verify_binding(row, host, body, allow_member=self.company_s2_enabled)
            elif path == '/v1/runtime/company-hire-ready':
                verify_binding(row, host, body, allow_member=self.company_s2_enabled)
                if row['state'] != 'active' or row['desired'] != 'running':
                    raise Failure('binding_denied')
            elif path == SOUL_WRITE:
                if row is None:
                    raise Failure('binding_denied')
                verify_binding(row, host, body, allow_member=self.company_s2_enabled)
                if row['state'] != 'active' or row['desired'] != 'running':
                    raise Failure('runtime_stale')
                params.update(
                    p_owner=body['owner'], p_agent=body['agent'], p_generation=body['generation'],
                    p_expected_definition_revision=body['expectedDefinitionRevision'],
                    p_expected_identity_revision=body['expectedIdentityRevision'], p_soul=body['soul'])
                return 'host_write_card_soul', params
            elif row is None:
                raise Failure('binding_denied')
            params.update({f'p_{key}': value for key, value in body.items()})
            if path == '/v1/runtime/start':
                verify_binding(row, host, body, allow_member=self.company_s2_enabled)
                if row['audience'] != body['audience']:
                    raise Failure('binding_denied')
                params['p_key'] = canonical_uuid(headers.get('idempotency-key'))
            elif '/lease/' in path:
                params['p_action'] = path.rsplit('/', 1)[1]
            return SNAPSHOT_RPCS[path], params

        if path in SNAPSHOT_RPCS and self.shares_login(headers):
            host, result = await self.host_read(headers, 'agent_runtime_host_snapshot', body['owner'], followup=followup)
            return self.followup_result(path, host, body, result)
        shared = path in ('/v1/runtime/snapshot', '/v1/runtime/check') and self.shares_login(headers)
        if shared:
            host, snapshot = await self.host_read(headers, 'agent_runtime_host_snapshot', body['owner'])
        else:
            host = await self.authenticate_host(headers)
            if body['owner'] not in host.owners:
                raise Failure('binding_denied')
            snapshot = await self.rpc.call('agent_runtime_host_snapshot', dict(
                p_computer=host.computer, p_incarnation=host.incarnation, p_digest=host.digest))
        if path == NOTICE_BATCH:
            name, calls = followup(host, snapshot)
            results = {}
            for call in calls:
                try:
                    data = await self.rpc.call(name, call)
                    results[call['p_agent']] = {'ok': True, 'data': data}
                except Failure as exc:
                    results[call['p_agent']] = notice_refusal(exc)
            return self.followup_result(path, host, body, results)
        if path in SNAPSHOT_RPCS:
            return self.followup_result(path, host, body, await self.rpc.call(*followup(host, snapshot)))
        return checked_row(host, snapshot)

    def followup_result(self, path, host, body, result):
        if path == NOTICE_BATCH:
            return {'results': {agent: result[agent] if agent in result else notice_refusal(Failure('binding_denied'))
                                for agent in body['agents']}}
        if path == '/v1/runtime/company-hire-ready':
            return None
        if path == SOUL_WRITE:
            definition = body['expectedDefinitionRevision']
            if (not isinstance(result, dict) or set(result) != {'definitionRevision'}
                    or type(result['definitionRevision']) is not int
                    or result['definitionRevision'] not in (definition, definition + 1)):
                raise Failure('authority_unavailable', 503)
            return result
        if path == '/v1/runtime/start':
            if (not isinstance(result, dict) or not isinstance(result.get('credential'), str)
                    or not isinstance(result.get('expires_at'), str)):
                raise Failure('authority_unavailable', 503)
            if set(result) != {'credential', 'expires_at', 'binding'} or not result['credential']:
                raise Failure('authority_unavailable', 503)
            timestamp(result['expires_at'])
            verify_binding(result.get('binding'), host, body, allow_member=self.company_s2_enabled)
            if result['binding']['audience'] != body['audience']:
                raise Failure('binding_denied')
            return result
        if path == '/v1/runtime/upgrade':
            verify_binding(result, host, {**body, 'generation': body['generation'] + 1}, allow_member=self.company_s2_enabled)
            if result['image'] != body['image'] or result['desired'] != 'running' or result['state'] != 'active':
                raise Failure('authority_unavailable', 503)
            return result
        if path == '/v1/runtime/payment-authority':
            return validate_payment_authority(result, body)
        if path == '/v1/runtime/model-selection':
            if isinstance(result, dict) and result.get('native_protected') is True:
                if (result.get('provider') != 'openrouter' or result.get('google_latched') is not True
                    or result.get('providerRouting') != {'zdr': True, 'data_collection': 'deny'}
                    or type(result['providerRouting'].get('zdr')) is not bool
                    or any(key in result for key in ('protected', 'google_witness_refresh',
                                                    'subscription_fallback', 'chatgpt_relay', 'chatgpt_google'))):
                    raise Failure('authority_unavailable', 503)
            if 'media' in body:
                # Empty/partial authority is unavailable, never a funded fallback.
                policy = result.get('mediaPolicy') if isinstance(result, dict) else None
                if (not isinstance(policy, dict) or policy.get('profile') != 'atum.managed-media-policy/1'
                    or policy.get('mediaModels') not in (
                        {'image': 'image', 'video': 'gemini'},
                        {'image': 'image', 'video': 'gemini', 'video_generate': 'video-gen'})
                    or body['media'] not in policy['mediaModels']
                    or result.get('mediaModels') != policy['mediaModels']
                    or not isinstance(policy.get('models'), list)):
                    raise Failure('authority_unavailable', 503)
                alias = policy['mediaModels'][body['media']]
                selected = next((row for row in policy['models'] if isinstance(row, dict) and row.get('alias') == alias), None)
                if (not selected or result.get('provider') != 'openrouter' or result.get('model') != alias
                    or any(result.get(key) != selected.get(key) or selected.get(key) is None
                           for key in ('providerModel', 'inputModalities', 'outputModalities'))):
                    raise Failure('authority_unavailable', 503)
                protected = result.get('protected') is True or result.get('google_latched') is True
                if result.get('native_protected') is True:
                    # Native protected route (0511): Hermes calls OpenRouter itself with ZDR and
                    # no data collection, like protected chat; no provider pin, no legacy flag.
                    if (result.get('google_latched') is not True or 'protected' in result
                        or result.get('providerRouting') != {'zdr': True, 'data_collection': 'deny'}
                        or type(result['providerRouting'].get('zdr')) is not bool
                        or selected.get('providerModel') != {'image': 'google/gemini-3.1-flash-image',
                            'gemini': 'google/gemini-3.8-flash'}.get(alias)):
                        raise Failure('authority_unavailable', 503)
                elif (protected or 'providerRouting' in result or 'protected' in result
                    or 'google_latched' in result or 'protectedRouting' in policy):
                    # Match one complete rollout version; never mix policy and routing.
                    fallback = policy.get('policyVersion') == '2026-11-17.3'
                    slugs = ['google-vertex/global', 'google-vertex/us'] if fallback else ['google-vertex/global']
                    expected_slugs = {'image': slugs, 'gemini': slugs}
                    routing = {'zdr': True, 'data_collection': 'deny', 'allow_fallbacks': fallback,
                               'only': expected_slugs.get(alias)}
                    if (policy.get('policyVersion') not in ('2026-11-17.2', '2026-11-17.3')
                        or result.get('protected') is not True or result.get('google_latched') is not True
                        or alias not in expected_slugs or policy.get('protectedRouting') != expected_slugs
                        or selected.get('providerModel') != {'image': 'google/gemini-3.1-flash-image',
                            'gemini': 'google/gemini-3.8-flash'}.get(alias)
                        or result.get('providerRouting') != routing
                        or type(result['providerRouting'].get('zdr')) is not bool
                        or type(result['providerRouting'].get('allow_fallbacks')) is not bool):
                        raise Failure('authority_unavailable', 503)
                if body['media'] == 'video_generate' and (
                    result.get('keyPurpose') != 'video'
                    or selected.get('providerModel') != 'minimax/hailuo-3-max'
                    or selected.get('inputModalities') != ['text', 'image']
                    or selected.get('outputModalities') != ['video']):
                    raise Failure('authority_unavailable', 503)
        return result


def create_app(bridge):
    from fastapi import FastAPI, Request
    from fastapi.responses import JSONResponse, PlainTextResponse
    from contextlib import asynccontextmanager
    @asynccontextmanager
    async def lifespan(app):
        try:
            yield
        finally:
            # Release database sessions, reader keep-alive sockets and the SQL executor on shutdown.
            close = getattr(bridge.rpc, 'close', None)
            if close:
                close()
            for reader_attr in (
                'token_read', 'opencode_read', 'openrouter_free_read', 'model_read',
                'matrix_read', 'guest_read', 'company_turn_read', 'company_health_read',
            ):
                reader = getattr(bridge, reader_attr, None)
                aclose_reader = getattr(reader, 'aclose', None)
                if callable(aclose_reader):
                    await aclose_reader()
                else:
                    close_reader = getattr(reader, 'close', None)
                    if callable(close_reader):
                        close_reader()
    app = FastAPI(lifespan=lifespan, docs_url=None, redoc_url=None, openapi_url=None, redirect_slashes=False)
    # Keep ASGI receive direct. BaseHTTPMiddleware waits for a task group on
    # every receive, which can deliver a disconnect after the next SQL dispatch.
    def response_headers(app):
        from starlette.datastructures import MutableHeaders

        async def wrapped(scope, receive, send):
            async def send_headers(message):
                if message['type'] == 'http.response.start':
                    headers = MutableHeaders(scope=message)
                    headers['Cache-Control'] = 'no-store'
                    headers['X-Atum-Contract-Version'] = VERSION
                await send(message)
            await app(scope, receive, send_headers)
        return wrapped
    app.add_middleware(response_headers)

    # Starlette's outer ServerErrorMiddleware bypasses application middleware.
    @app.exception_handler(500)
    async def internal_error(request, exc):
        return PlainTextResponse('Internal Server Error', status_code=500, headers={
            'Cache-Control': 'no-store', 'X-Atum-Contract-Version': VERSION})

    @app.post('/v1/{route:path}')
    async def dispatch(route: str, request: Request):
        budget = None
        try:
            if request.url.query or request.headers.get('content-type','').split(';')[0] != 'application/json':
                raise ValueError()
            chunks = bytearray()
            limit = ROUTE_BODY_LIMITS.get(route, 16384)
            async for chunk in request.stream():
                # DeviceHub maxPayload bounds whole relay buffers; never copy an
                # oversized incoming chunk into the accumulated HTTP body.
                if len(chunks) + len(chunk) > limit:
                    if route == 'runtime/chatgpt-relay':
                        await bridge.authenticate_host(dict(request.headers))
                        raise Failure('subscription_request_too_large',413)
                    raise ValueError()
                chunks.extend(chunk)
            for header in UNIQUE_HEADERS:
                if len(request.headers.getlist(header)) > 1:
                    raise ValueError()
            body = json.loads(chunks, object_pairs_hook=_unique_object)
            if route in DROPPABLE:
                deadlines = request.headers.getlist(DEADLINE_HEADER)
                if deadlines:
                    budget, = deadlines  # duplicates are an admission error
                    if not DEADLINE_MS.fullmatch(budget) or int(budget) > 15000:
                        raise ValueError()
        except Failure as exc:
            return JSONResponse(status_code=exc.status, content={'contract_version': VERSION, 'error': {
                'kind': 'refused', 'code': exc.code, 'retryable': False, 'phase': 'admission'}})
        except (ValueError, UnicodeError):
            body = None
        if route == 'runtime/chatgpt-relay':
            task = asyncio.create_task(bridge.handle('/v1/'+route,dict(request.headers),body))
            try:
                while not task.done():
                    await asyncio.wait({task},timeout=0.1)
                    if await request.is_disconnected():
                        task.cancel()
                        try: await task
                        except asyncio.CancelledError: pass
                        return JSONResponse({},status_code=499)
                status,result = await task
            finally:
                if not task.done():
                    task.cancel()
                    try: await task
                    except asyncio.CancelledError: pass
        elif route in DROPPABLE and body is not None:
            # Set in this request's own context, which the task below copies.
            token = CALLER.set(NO_DEADLINE if budget is None else monotonic() + int(budget) / 1000)
            task = gone = None

            async def disconnected():
                if (await request.receive()).get('type') == 'http.disconnect' and not task.done():
                    task.cancel()
                    return True
                return False

            try:
                task = asyncio.create_task(bridge.handle('/v1/'+route,dict(request.headers),body))
                gone = asyncio.create_task(disconnected())
                await asyncio.wait((task,gone),return_when=asyncio.FIRST_COMPLETED)
                if gone.done() and gone.result():
                    return JSONResponse({},status_code=499)
                status,result = await task
            finally:
                CALLER.reset(token)
                pending = [t for t in (task,gone) if t is not None]
                for t in pending:
                    t.cancel()
                if pending:
                    await asyncio.gather(*pending,return_exceptions=True)
        else:
            status, result = await bridge.handle('/v1/'+route,dict(request.headers),body)
        return JSONResponse(result, status_code=status)
    return app
