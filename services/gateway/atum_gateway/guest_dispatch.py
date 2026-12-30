"""Guest and peer-bot DB/custody adapter for the existing mTLS model-key service.

Only an enrolled host can call this seam. Its proof is freshly read with the
agent's native Matrix custody on that host, never accepted from a guest client.
"""
from contextlib import nullcontext
from .guest_authority import GuestAuthority
from .audience_turn import VERSION, check_host_wire
from .usage_billing import value
import hashlib
import os

def _stranger_public_bio_enforced(headers, payload):
    if os.environ.get('ATUM_STRANGER_RUNTIME_PUBLIC_BIO_ENFORCED', '').strip().lower() == 'true':
        return True
    if isinstance(headers, dict):
        for key, val in headers.items():
            if isinstance(key, str) and key.lower() == 'x-atum-stranger-public-bio-enforced':
                if str(val).strip().lower() == 'true':
                    return True
    elif hasattr(headers, 'get'):
        for key in ('x-atum-stranger-public-bio-enforced', 'X-Atum-Stranger-Public-Bio-Enforced'):
            if str(headers.get(key, '')).strip().lower() == 'true':
                return True
    return isinstance(payload, dict) and payload.get('public_bio_enforced') is True


async def dispatch(connect, custody, headers, body):
    if set(body) != {'owner','agent','generation','computer','incarnation','phase','payload'}:
        raise ValueError('invalid binding')
    owner, agent = body['owner'],body['agent']
    authorization = headers.get('authorization','')
    if not authorization.startswith('Bearer '): raise ValueError('host required')
    args=(body['computer'],body['incarnation'],hashlib.sha256(authorization[7:].encode()).hexdigest(),owner,agent,body['generation'])
    def host_check(conn):
        if value(conn,'select atum.host_model_key_check(%s,%s,%s,%s,%s,%s)',args) is not True:
            raise ValueError('binding denied')
    # One pooled checkout spans the entire dispatch (leading host_check,
    # GuestAuthority SQL + enroll key lookup, and trailing host_check). verify()
    # here is purely in-memory, so no network I/O runs while holding conn and
    # nested simultaneous pool checkouts are impossible.
    with connect() as shared_conn:
        host_check(shared_conn)
        reuse_connect = lambda: nullcontext(shared_conn)
        p=body['payload']; proof=p.get('proof') if isinstance(p.get('proof'), dict) else {}
        async def verify(room,event):
            if room != p['room'] or event != p.get('event'): return {}
            return proof
        async def enroll(contact, *, conn=None):
            active_conn = shared_conn if conn is None else conn
            # Each owner pays their own bot in peer_bot mode: pull calling owner's
            # existing audience_type='owner', purpose='chat' key (never a guest key
            # and never the other owner's key).
            if contact is None:
                row=active_conn.execute("""select key_hash,sealed_key,guest_model from atum_private.hermes_usage_keys
                    where payer=%s and purpose='chat' and audience_type='owner'
                    and (state->>'final')::boolean is not true and sealed_key is not null
                    and (state->>'provider_disabled')::boolean is false
                    and state->>'disable_reason' is null and (state->>'applied_rev')::bigint>=0""",(owner,)).fetchall()
                if len(row)!=1: raise ValueError('owner key unavailable')
                key,sealed,row_model=row[0]
                model=os.environ.get('ATUM_PEER_BOT_MODEL') or os.environ.get('ATUM_GUEST_MODEL') or row_model
                if not model: raise ValueError('peer bot model unavailable')
                return dict(key_hash=key,key=custody.open(sealed,str(owner),key),model=model)
            if isinstance(contact, tuple) and len(contact) == 2 and contact[0] == 'stranger_pool':
                # Strict 0604 isolation: stranger turns pull ONLY the assistant's
                # audience_type='stranger_pool' key, never the owner's chat or subscription key.
                row=active_conn.execute("""select key_hash,sealed_key,guest_model from atum_private.hermes_usage_keys
                    where payer=%s and agent=%s and audience_type='stranger_pool' and audience_scope_id=%s
                    and (state->>'final')::boolean is not true and sealed_key is not null""",(owner,agent,contact[1])).fetchall()
                if len(row)!=1 or not row[0][2]: raise ValueError('stranger pool key unavailable')
                key,sealed,model=row[0]
                return dict(key_hash=key,key=custody.open(sealed,str(owner),key),model=model)
            row=active_conn.execute("""select key_hash,sealed_key,guest_model from atum_private.hermes_usage_keys
                where payer=%s and agent=%s and audience_type='guest' and audience_scope_id=%s
                and (state->>'final')::boolean is not true and sealed_key is not null""",(owner,agent,contact)).fetchall()
            if len(row)!=1 or not row[0][2]: raise ValueError('guest key unavailable')
            key,sealed,model=row[0]
            return dict(key_hash=key,key=custody.open(sealed,str(owner),key),model=model)
        phase=body['phase']
        audience_enabled = os.environ.get("ATUM_AUDIENCE_SCOPES_ENABLED") == "true"
        extra_auth = {}
        if _stranger_public_bio_enforced(headers, p):
            extra_auth['stranger_public_bio_enforced'] = True
        if audience_enabled:
            extra_auth['audience_scopes_enabled'] = True
        authority=GuestAuthority(reuse_connect,verify,enroll,owner=owner,agent=agent,assistant_mxid=p['assistant'],**extra_auth)
        if phase in ("delivery_list", "delivery_claim", "audience_reply_pending") or (
            isinstance(p.get("grant"), dict) and p["grant"].get("mode") == "audience"
        ):
            if not audience_enabled or p.get("audience_version") != VERSION:
                raise ValueError("audience_version_required")
            check_host_wire(body)
            # The in-transaction check serializes host authority with SQL effects.
            # Do not mask a committed one-shot claim with a later, separate check.
            return await authority.audience_progress(phase, p, body["generation"], host_check)
        if "receipt" in p:
            raise ValueError("audience_receipt_invalid")
        if "audience_version" in p:
            if not audience_enabled or p.get("audience_version") != VERSION or phase != "reserve":
                raise ValueError("audience_version_required")
            check_host_wire(body)
            return await authority.reserve(p["room"], p["sender"], p["event"],
                                           audience_generation=body["generation"], host_check=host_check)
        if phase=='classify': result={'peer_bot':await authority.classify(p['room'])}
        elif phase=='reserve': result=await authority.reserve(p['room'],p['sender'],p['event'])
        elif phase=='current': result={'current':await authority.current(p['grant'])}
        elif phase in ('running','completed','delivered'):
            extra = {}
            if 'published_event' in p: extra['published_event'] = p['published_event']
            if 'done' in p: extra['done'] = p['done']
            if 'published_proof' in p: extra['published_proof'] = p['published_proof']
            result=await authority.progress(p['grant'],phase,p.get('answer'),p.get('publication'),**extra)
        elif phase=='decline': result={'first':await authority.decline_once(p['room'],p['sender'])}
        else: raise ValueError('phase refused')
        host_check(shared_conn)
        return result
