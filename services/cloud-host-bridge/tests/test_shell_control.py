"""Async receipt boundaries; SQL/ASGI integration lives in test_database.py."""
import hashlib
import sys
import unittest
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from app import Bridge, VERSION
from test_http import ROW, OWNER, AGENT, COMPUTER, INC, KEY, TOKEN
from auth import Enrollment

class RPC:
    def __init__(self): self.row=dict(ROW);self.receipts={};self.calls=[]
    async def call(self,name,p):
        self.calls.append(name)
        if name=='agent_runtime_host_snapshot': return [dict(self.row)]
        if name=='host_payment_authority_floor': return None
        if name=='host_drain_request':
            return self.receipts.setdefault(p['p_request'],dict(requestId=p['p_request'],state='pending',resume_requested=False,targets=p['p_targets']))
        if name=='host_drain_status':
            row=self.receipts[p['p_request']]
            if p['p_action']=='resume': row['resume_requested']=True
            if p['p_action']=='timeout': row.update(state='timed_out',resume_requested=True)
            return dict(row)
        raise AssertionError(name)

class Tests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc=RPC()
        self.host=Enrollment(COMPUTER,INC,hashlib.sha256(TOKEN.encode()).hexdigest(),frozenset([OWNER]))
        self.headers={'x-atum-contract-version':VERSION,'authorization':'Bearer shell-test-credential'}
        self.bridge=Bridge(self.rpc,[self.host],shell_digest=hashlib.sha256(b'shell-test-credential').hexdigest())
        self.body=dict(owner=OWNER,requestId=KEY)
    async def test_drain_returns_durable_pending_receipt_without_inline_stop(self):
        status,result=await self.bridge.handle('/v1/shell/drain',self.headers,self.body)
        self.assertEqual(status,200);self.assertEqual(result['data']['state'],'pending')
        self.assertEqual((await self.bridge.handle('/v1/shell/drain',self.headers,self.body))[1],result)
    async def test_partial_silent_timeout_is_terminal_and_requests_resume(self):
        await self.bridge.handle('/v1/shell/drain',self.headers,self.body)
        for _ in range(2):
            self.assertEqual((await self.bridge.handle('/v1/shell/drain/status',self.headers,self.body))[1]['data']['state'],'pending')
        status,result=await self.bridge.handle('/v1/shell/drain/timeout',self.headers,self.body)
        self.assertEqual(status,200);self.assertEqual(result['data']['state'],'timed_out')
        self.assertTrue(result['data']['resume_requested'])
    async def test_resume_uses_durable_record_without_snapshot_even_after_move(self):
        await self.bridge.handle('/v1/shell/drain',self.headers,self.body)
        original=self.rpc.call
        async def changed(name,p):
            if name=='agent_runtime_host_snapshot': raise AssertionError('snapshot must not gate release')
            return await original(name,p)
        self.rpc.call=changed
        status,result=await self.bridge.handle('/v1/supervisor/resume',self.headers,self.body)
        self.assertEqual(status,200);self.assertTrue(result['data']['resume_requested'])
    async def test_foreign_owner_and_host_bearer_cannot_create_shell_drain(self):
        self.assertEqual((await self.bridge.handle('/v1/shell/drain',self.headers,dict(self.body,owner=AGENT)))[0],403)
        self.assertEqual((await self.bridge.handle('/v1/shell/drain',{**self.headers,'authorization':'Bearer '+TOKEN},self.body))[0],403)
        self.assertEqual(self.rpc.receipts,{})
    async def test_push_writer_is_removed(self):
        self.assertEqual((await self.bridge.handle('/v1/shell/write',self.headers,{}))[0],400)

    def test_legacy_supervisor_control_config_key_is_silently_ignored_at_boot(self):
        import json
        import tempfile
        from unittest.mock import patch
        from main import application

        digest = hashlib.sha256(b'shell-test-credential').hexdigest()
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / 'bridge.json'
            config.write_text(json.dumps({
                'enrollments': [],
                'shell_digest': digest,
                'supervisor_control': {
                    'ca_file': '/nonexistent/peer-ca.pem',
                    'cert_file': '/nonexistent/peer-cert.pem',
                    'key_file': '/nonexistent/peer-key.pem',
                    'peers': [],
                },
            }))
            with patch.dict('os.environ', {'ATUM_HOST_BRIDGE_CONFIG': str(config), 'DATABASE_URL': 'unused'}), \
                 patch('main.SQLRPC', side_effect=lambda dsn, **kwargs: (dsn, kwargs)), \
                 patch('main.create_app', side_effect=lambda bridge: bridge):
                bridge = application()
            self.assertEqual(bridge.shell_digest, digest)
            self.assertFalse(hasattr(bridge, 'control'))
