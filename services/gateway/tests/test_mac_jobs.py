import base64
import hashlib
import json
import time
from types import SimpleNamespace

import pytest
from fastapi import HTTPException
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils
from starlette.requests import Request

from atum_gateway.mac_jobs import mac_headers, check_grant
from atum_gateway.cloud import cloud_headers, reserve_model_call, charge_model_call

ID = "11111111-1111-4111-8111-111111111111"
TOKEN = "g"*43
b64 = lambda b: base64.urlsafe_b64encode(b).decode().rstrip("=")

class Conn:
    def __init__(self, values): self.values, self.calls = list(values), []
    async def execute(self, sql, args):
        self.calls.append((sql,args))
        value = self.values.pop(0)
        async def fetchone(): return (value,)
        return SimpleNamespace(fetchone=fetchone)

def signed(**overrides):
    key = ec.generate_private_key(ec.SECP256R1())
    der = key.public_key().public_bytes(serialization.Encoding.DER,serialization.PublicFormat.SubjectPublicKeyInfo)
    now = int(time.time()*1000)
    frame = {"meta":{"requestId":ID,"commandId":ID,"signer":"mac_executor","signerKeyId":b64(hashlib.sha256(der).digest()),
                      "deviceServiceId":ID,"sequence":1,"issuedAt":now-1000,"expiresAt":now+60000,"nonce":"a"*43},
             "home":{"ownerUserId":"@owner:test","agentPrincipal":ID,"homeId":ID,"homeEpoch":1,"executorTerm":1,"leaseId":ID,"leaseExpiresAtPlatform":now+60000},
             "request":{"method":"POST","path":"/v1/chat/completions","grantDigest":hashlib.sha256(TOKEN.encode()).hexdigest()}}
    frame["meta"].update(overrides)
    raw = ("atum.agent-home/2.1\0MacJobModel\0"+json.dumps(frame,sort_keys=True,separators=(",",":"))).encode()
    r,s = utils.decode_dss_signature(key.sign(raw,ec.ECDSA(hashes.SHA256())))
    frame["meta"]["signature"] = b64(r.to_bytes(32,"big")+s.to_bytes(32,"big"))
    h = {"authorization":"Bearer mas-owner","x-atum-model-grant":TOKEN,"x-atum-mac-job-signature":b64(json.dumps(frame).encode())}
    req = Request({"type":"http","method":"POST","path":"/v1/chat/completions","query_string":b"","headers":[(k.encode(),v.encode()) for k,v in h.items()]})
    req.state.atum_mac_job_owner = ID
    context = {"assistantId":ID,"key":{"status":"active","keyId":frame["meta"]["signerKeyId"],"deviceServiceId":ID,"publicKey":b64(der)}}
    return req,context

@pytest.mark.asyncio
async def test_signed_mac_uses_same_reservation_and_charge_per_admission(caplog):
    req,ctx = signed()
    grant = {"state":"active","owner":ID,"reservationId":ID,"aliases":["default"],"ceilingMicroProtons":100}
    conn = Conn([ctx,"accepted",grant,{"state":"reserved","reservationId":ID},{"state":"charged"}])
    result = await reserve_model_call(conn,cloud_headers(req),"default","medium",1,1,10,"call-one")
    await charge_model_call(conn,result.reservation,"call-one",5)
    assert len([c for c in conn.calls if 'model_reserve' in c[0]]) == 1
    assert len([c for c in conn.calls if 'admission_charge' in c[0]]) == 1
    assert 'matrix_agent_job_model_grant_check' in conn.calls[2][0]
    assert TOKEN not in str(conn.calls) and TOKEN not in caplog.text
    assert TOKEN not in repr(cloud_headers(req)) and 'mas-owner' not in repr(cloud_headers(req))


@pytest.mark.asyncio
async def test_signed_mac_google_grant_uses_the_same_protected_projection():
    req,ctx = signed()
    grant = {"state":"active","owner":ID,"reservationId":ID,"aliases":["google-protected"],
             "ceilingMicroProtons":100,"alias":"google-protected","model":"google-protected",
             "googlePolicy":"limited_use_v1","latchState":"latched","contextBudget":1032192,
             "outputBudget":16384,"maxTurnMicroProtons":100}
    conn = Conn([ctx,"accepted",grant,{"state":"reserved","reservationId":ID}])
    result = await reserve_model_call(
        conn,cloud_headers(req),"google-protected",None,1,1,10,"call-google")
    assert result.alias == result.model == "google-protected"
    assert result.google_policy == "limited_use_v1" and result.latch_state == "latched"
    assert conn.calls[-1][1] == (ID,"call-google","google-protected",10)

@pytest.mark.asyncio
@pytest.mark.parametrize('result',[{"state":"revoked"},{"code":"lease_lost","profile":"atum.mac-job-fire/1"}])
async def test_refused_grant_never_reserves(result):
    req,ctx=signed(); conn=Conn([ctx,"accepted",result])
    with pytest.raises(HTTPException):
        await reserve_model_call(conn,mac_headers(req),"default","medium",1,1,10,"call")
    assert not any('model_reserve' in c[0] for c in conn.calls)

@pytest.mark.asyncio
async def test_replay_and_bad_signature_refused():
    req,ctx=signed(); conn=Conn([ctx,"replayed"])
    with pytest.raises(HTTPException) as e: await check_grant(conn,mac_headers(req))
    assert e.value.status_code == 409
    req,ctx=signed(); ctx['key']['publicKey']='a'*122
    with pytest.raises(HTTPException): await check_grant(Conn([ctx]),mac_headers(req))

def test_expiry_and_method_path_digest_binding():
    req,_=signed(expiresAt=0)
    with pytest.raises(HTTPException): mac_headers(req)
    for field,value in [('method','GET'),('path','/chat/completions'),('query_string',b'x=1')]:
        req,_=signed(); req.scope[field]=value
        with pytest.raises(HTTPException): mac_headers(req)

def test_cloud_form_unchanged():
    req=SimpleNamespace(headers={'authorization':'Bearer '+'c'*43,'x-atum-controller':ID,'x-atum-model-grant':TOKEN})
    assert cloud_headers(req).controller == ID

@pytest.mark.asyncio
async def test_admission_rechecks_grant_after_store_committed_replay():
    req,ctx=signed()
    conn=Conn([ctx,{"state":"revoked"}])
    headers=mac_headers(req)
    headers.replay_admitted=True  # only set by Ledger after its Store transaction commits
    assert await check_grant(conn,headers) == {"state":"revoked"}
    assert not any('replay_admit' in c[0] for c in conn.calls)

@pytest.mark.asyncio
async def test_cloud_reservation_stays_on_controller_rpc():
    req=SimpleNamespace(headers={'authorization':'Bearer '+'c'*43,'x-atum-controller':ID,'x-atum-model-grant':TOKEN})
    conn=Conn([{'state':'active','owner':ID,'reservationId':ID,'aliases':['default'],'ceilingMicroProtons':100},
               {'state':'reserved','reservationId':ID}])
    await reserve_model_call(conn,cloud_headers(req),'default','medium',1,1,10,'cloud-call')
    assert 'atum.cloud_model_grant_check(' in conn.calls[0][0]
    assert conn.calls[0][1] == (hashlib.sha256(TOKEN.encode()).hexdigest(),ID,hashlib.sha256(('c'*43).encode()).hexdigest())

@pytest.mark.parametrize('header,value', [('x-atum-controller',ID),('cookie','session=bad'),('origin','https://browser.test'),
                                         ('x-atum-principal',ID),('x-atum-model-grant','f'*43)])
def test_mixed_auth_and_foreign_token_substitution_refused(header,value):
    req,_=signed()
    req.scope['headers']=[(k,v) for k,v in req.scope['headers'] if k.decode()!=header]+[(header.encode(),value.encode())]
    with pytest.raises(HTTPException): cloud_headers(req)

@pytest.mark.asyncio
@pytest.mark.parametrize('status,expected',[(409,409),(401,403),(503,503)])
async def test_store_lookup_keeps_the_macs_typed_refusal(status,expected):
    # lease_lost / replay (409) must reach the Mac as itself; a 503 would read as retryable.
    from atum_gateway.store import protected_prefix
    req,_=signed()
    detail={"profile":"atum.mac-job-fire/1","code":"lease_lost"} if status==409 else "x"
    class Refusing:
        async def store_cloud_binding(self,cloud): raise HTTPException(status,detail)
    with pytest.raises(HTTPException) as refused:
        await protected_prefix(ID,req,Refusing(),SimpleNamespace(store_origin="https://store.test",store_key="k"),mac_headers(req))
    assert refused.value.status_code == expected
    if status == 409: assert refused.value.detail == detail

@pytest.mark.asyncio
async def test_store_binding_denial_is_a_denial_and_burns_no_marker():
    pytest.importorskip("psycopg")
    from psycopg import errors
    from atum_gateway.ledger import Ledger
    req,ctx=signed()
    grant={"state":"active","owner":ID,"reservationId":ID,"aliases":["default"],"ceilingMicroProtons":100}
    class Denying(Conn):
        async def execute(self,sql,args):
            if 'store_binding' in sql: raise errors.InsufficientPrivilege("matrix_denied")
            return await super().execute(sql,args)
    conn=Denying([ctx,"accepted",grant])
    class Tx:
        async def __aenter__(self): return None
        async def __aexit__(self,*exc): return False
    conn.transaction=lambda: Tx()
    class Pool:
        def connection(self):
            class C:
                async def __aenter__(self_inner): return conn
                async def __aexit__(self_inner,*exc): return False
            return C()
    ledger=Ledger.__new__(Ledger); ledger._pool=Pool()
    headers=mac_headers(req)
    with pytest.raises(HTTPException) as denied:
        await ledger.store_cloud_binding(headers)
    assert denied.value.status_code == 403 and headers.replay_admitted is False

@pytest.mark.asyncio
async def test_store_binding_success_marks_the_replay_admitted_and_returns_the_binding():
    # The Mac form must not fall through to the controller RPC (MacHeaders has no controller),
    # and the nonce it burned here must not be admitted twice by reserve_model_call.
    pytest.importorskip("psycopg")
    from atum_gateway.ledger import Ledger
    req,ctx=signed()
    grant={"state":"active","owner":ID,"reservationId":ID,"aliases":["default"],"ceilingMicroProtons":100}
    binding={"owner":ID,"assistantId":ID,"conversationId":"!room:test"}
    conn=Conn([ctx,"accepted",grant,binding])
    class Tx:
        async def __aenter__(self): return None
        async def __aexit__(self,*exc): return False
    conn.transaction=lambda: Tx()
    class Pool:
        def connection(self):
            class C:
                async def __aenter__(self_inner): return conn
                async def __aexit__(self_inner,*exc): return False
            return C()
    ledger=Ledger.__new__(Ledger); ledger._pool=Pool()
    headers=mac_headers(req)
    assert await ledger.store_cloud_binding(headers) == binding
    assert headers.replay_admitted is True
    assert not any('matrix_store_cloud_model_binding' in c[0] for c in conn.calls)
