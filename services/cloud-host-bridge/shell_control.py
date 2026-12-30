"""Shell queues durable physical drains. Supervisors poll/ack; no stop HTTP waits."""
import hashlib
import hmac
from auth import bearer, canonical_uuid
from errors import Failure
from filtering import rows_for_owner

FIELDS=('owner','agent','computer','incarnation','generation')
def binding(row): return {key:row[key] for key in FIELDS}

async def dispatch(bridge,path,headers,body):
    if not bridge.shell_digest: raise Failure('authority_unavailable',503)
    if not hmac.compare_digest(hashlib.sha256(bearer(headers).encode()).hexdigest(),bridge.shell_digest):
        raise Failure('shell_denied')
    actions={'/v1/shell/drain':'drain','/v1/shell/drain/status':'status',
             '/v1/shell/drain/timeout':'timeout','/v1/supervisor/resume':'resume'}
    if path not in actions or set(body)!={'owner','requestId'}: raise Failure('invalid_request',400)
    owner=canonical_uuid(body['owner']);request=canonical_uuid(body['requestId'])
    hosts=[h for h in await bridge.hosts() if owner in h.owners]
    if not hosts: raise Failure('binding_denied')
    if actions[path]!='drain':
        # Release reads ONLY the frozen durable owner/request record. No snapshot
        # dependency, no G12 desired update and no start/token authority granted.
        return await bridge.rpc.call('host_drain_status',dict(p_owner=owner,p_request=request,p_action=actions[path]))
    targets=[]
    for host in hosts:
        data=await bridge.rpc.call('agent_runtime_host_snapshot',{
            'p_computer':host.computer,'p_incarnation':host.incarnation,'p_digest':host.digest})
        rows=rows_for_owner(data,host,owner)
        targets.append(dict(owner=owner,computer=host.computer,incarnation=host.incarnation,
            bindings=[dict(binding(row),desired=row['desired']) for row in rows]))
    return await bridge.rpc.call('host_drain_request',dict(p_owner=owner,p_request=request,
        p_targets=targets,p_timeout_seconds=bridge.drain_timeout_seconds))
