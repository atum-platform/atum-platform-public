"""Public SSH registry over the drive-token host binding/recheck pattern."""
import base64
import re
from auth import authenticate, canonical_uuid
from errors import Failure
from filtering import rows_for_owner
from rpc import PAYMENT_AUTHORITY_PROFILE


def public_key(value):
    return (isinstance(value, str) and re.fullmatch(r'ssh-ed25519 [A-Za-z0-9+/]{68}', value) is not None
            and base64.b64decode(value[12:], validate=True).startswith(bytes.fromhex('0000000b7373682d6564323535313900000020')))


def validate(result, body, publish):
    try:
        if publish:
            if (not isinstance(result, dict) or set(result) != {'agentId', 'publicKey', 'updatedAt'}
                    or result['agentId'] != body['agent'] or result['publicKey'] != body['publicKey']
                    or type(result['updatedAt']) is not int or result['updatedAt'] < 0):
                raise ValueError()
        else:
            fields = {'deviceServiceId','displayName','identityKey','identityKeyId','approvalKeyId',
                      'matrixDeviceId','matrixFingerprint','enrollmentEpoch','scopes','pinnedControllerKeys','state','revokeSeq'}
            if not isinstance(result, dict) or set(result) != {'deviceServices'} or not isinstance(result['deviceServices'], list) or len(result['deviceServices']) > 64:
                raise ValueError()
            for row in result['deviceServices']:
                if not isinstance(row, dict) or set(row) not in (fields, fields | {'nativeSsh'}, fields | {'lastSeenAt'}, fields | {'nativeSsh','lastSeenAt'}): raise ValueError()
                canonical_uuid(row['deviceServiceId'])
                if row.get('lastSeenAt') is not None and (type(row['lastSeenAt']) is not int or row['lastSeenAt'] < 0): raise ValueError()
                if (row['state'] != 'active' or type(row['enrollmentEpoch']) is not int or row['enrollmentEpoch'] < 1
                        or type(row['revokeSeq']) is not int or row['revokeSeq'] < 0
                        or any(not isinstance(row[k], str) or not row[k] for k in fields - {'deviceServiceId','enrollmentEpoch','scopes','pinnedControllerKeys','state','revokeSeq'})
                        or not isinstance(row['scopes'], list) or not 1 <= len(row['scopes']) <= 5
                        or len(set(row['scopes'])) != len(row['scopes']) or not all(x in ('terminal','files','computer','send_file','apple_pim') for x in row['scopes'])
                        or not isinstance(row['pinnedControllerKeys'], list) or not all(isinstance(x,str) for x in row['pinnedControllerKeys'])): raise ValueError()
                if 'nativeSsh' in row:
                    ssh = row['nativeSsh']
                    # SQL applies the configured hostname policy. Validate DNS syntax while relaying it.
                    if (not isinstance(ssh, dict) or set(ssh) != {'host','user','knownHost','epoch'}
                            or not isinstance(ssh['host'], str) or len(ssh['host']) > 253
                            or not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?'
                                                r'(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+', ssh['host'])
                            or not isinstance(ssh['user'], str) or not re.fullmatch(r'[A-Za-z_][A-Za-z0-9_-]{0,31}', ssh['user'])
                            or not public_key(ssh['knownHost']) or type(ssh['epoch']) is not int or ssh['epoch'] != row['enrollmentEpoch']
                            or 'terminal' not in row['scopes']): raise ValueError()
    except (ValueError, TypeError, KeyError, Failure):
        raise Failure('authority_unavailable', 503) from None
    return result


SNAPSHOT = 'agent_runtime_host_snapshot'


async def dispatch(bridge, headers, body, *, publish=False):
    op_name = 'host_native_mac_publish_key' if publish else 'host_native_mac_list'
    op_extra = ({'p_device': body['deviceServiceId'], 'p_epoch': body['enrollmentEpoch'],
                 'p_purpose': body.get('purpose', 'shell'), 'p_public_key': body['publicKey']}
                if publish and isinstance(body, dict) and {'deviceServiceId', 'enrollmentEpoch', 'publicKey'} <= set(body)
                else {})

    def gate(host, *, first=False):
        if first:
            check_body(body, publish)  # host refusal first, matching fallback order
        if body['owner'] not in host.owners:
            raise Failure('binding_denied')

    if callable(getattr(bridge, 'shares_host_login', None)) and bridge.shares_host_login(headers) is True:
        # Both direct and pooled modes fold enrollments -> snapshot -> op into one
        # checked-out login/session (3 separate committed transactions), followed by
        # a fresh post-RPC enrollment + snapshot check to preserve race detection.
        first_params = {}
        def op_followup(host, rows):
            params = binding(host, rows, body)
            first_params['value'] = params
            return op_name, {
                **params, 'p_owner': body['owner'], 'p_agent': body['agent'], 'p_generation': body['generation'],
                **({'p_device': body['deviceServiceId'], 'p_epoch': body['enrollmentEpoch'],
                    'p_purpose': body.get('purpose', 'shell'), 'p_public_key': body['publicKey']} if publish else {})}
        _, result = await bridge.host_rpc(
            headers, SNAPSHOT, check=lambda h: gate(h, first=True), followup=op_followup, shared=True)
        post_host, post_rows = await bridge.host_rpc(headers, SNAPSHOT, check=gate, shared=True)
        if binding(post_host, post_rows, body) != first_params['value']:
            raise Failure('binding_denied')
    else:
        host = authenticate(headers, await bridge.hosts())
        # A dynamic host sending the exact profile awaits no I/O between this
        # enrollment read and the first binding check, so that check reuses this
        # request's authenticated host. Headerless, static and legacy bridges
        # re-read after the floor check. Never kept beyond this request.
        entry = host if callable(getattr(bridge, 'exact_profile', None)) and bridge.exact_profile(headers) else None
        if hasattr(bridge, 'require_host_profile'):
            await bridge.require_host_profile(headers, host)
        check_body(body, publish)
        async def current(entry=None):
            h = entry if entry is not None else authenticate(headers, await bridge.hosts())
            if hasattr(bridge, 'require_host_profile'):
                await bridge.require_host_profile(headers, h)
            gate(h)
            params = dict(p_computer=h.computer, p_incarnation=h.incarnation, p_digest=h.digest)
            return binding(h, await bridge.rpc.call(SNAPSHOT, params), body)
        params = await current(entry)
        result = await bridge.rpc.call(op_name, {
            **params, 'p_owner': body['owner'], 'p_agent': body['agent'], 'p_generation': body['generation'],
            **op_extra})
        if await current() != params:
            raise Failure('binding_denied')
    return validate(result, body, publish)


def binding(host, rows, body):
    """The bridge's own check of this request's snapshot rows. Returns the host parameters."""
    rows = rows_for_owner(rows, host, body['owner'])
    row = next((r for r in rows if r['agent'] == body['agent'] and r['generation'] == body['generation']), None)
    if row is None or row['state'] != 'active' or row['desired'] != 'running' or row['runtime'] != 'hermes' or row['audience'] != 'owner':
        raise Failure('binding_denied')
    return dict(p_computer=host.computer,p_incarnation=host.incarnation,p_digest=host.digest)


def check_body(body, publish):
    if not isinstance(body, dict) or set(body) not in (({'owner','agent','generation','publicKey','deviceServiceId','enrollmentEpoch'}, {'owner','agent','generation','publicKey','purpose','deviceServiceId','enrollmentEpoch'}) if publish else ({'owner','agent','generation'},)):
        raise Failure('invalid_request', 400)
    if publish and body.get('purpose','shell') not in ('shell','relay'): raise Failure('invalid_request',400)
    if publish:
        canonical_uuid(body['deviceServiceId'])
        if type(body['enrollmentEpoch']) is not int or not 1 <= body['enrollmentEpoch'] <= 2147483647:
            raise Failure('invalid_request',400)
    for key in ('owner','agent'): canonical_uuid(body[key])
    if type(body['generation']) is not int or not 0 <= body['generation'] <= 9007199254740990 or publish and not public_key(body['publicKey']):
        raise Failure('invalid_request', 400)
