import hashlib
import unittest
import test_http as base
from test_http import OWNER, AGENT, COMPUTER, INC, TOKEN, FOREIGN, ROW

class CompanyHireReadyTests(unittest.IsolatedAsyncioTestCase):
    setUp = base.Tests.setUp
    post = base.Tests.post

    async def test_authenticated_digest_and_exact_signature(self):
        body = dict(owner=OWNER, agent=AGENT, generation=1)
        status, result = await self.post('runtime/company-hire-ready', body)
        self.assertEqual((status,result['data']), (200,None))
        self.assertEqual(self.rpc.calls[-1], ('company_hire_host_ready',dict(
            p_computer=COMPUTER,p_incarnation=INC,p_digest=hashlib.sha256(TOKEN.encode()).hexdigest(),
            p_owner=OWNER,p_agent=AGENT,p_generation=1)))

    async def test_forged_or_stale_bindings_never_record_ready(self):
        body = dict(owner=OWNER,agent=AGENT,generation=1)
        for changed in ({'digest':'f'*64},{'computer':FOREIGN},{'owner':FOREIGN},{'generation':2},{'generation':True}):
            self.rpc.calls.clear()
            self.assertIn((await self.post('runtime/company-hire-ready',{**body,**changed}))[0],(400,403))
            self.assertNotIn('company_hire_host_ready',[name for name,_ in self.rpc.calls])
        for change in ({'state':'moving'},{'desired':'stopped'}):
            self.rpc.rows=[dict(ROW,**change)]
            self.assertEqual((await self.post('runtime/company-hire-ready',body))[0],403)
        self.assertEqual((await self.post('runtime/company-hire-ready',body,{**self.headers,'authorization':'Bearer wrong'}))[0],403)
