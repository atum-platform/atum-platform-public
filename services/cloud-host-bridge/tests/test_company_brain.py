"""Closed wire contracts, including owner checks before the brain RPC."""
import hashlib
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from app import Bridge, VERSION, PAYMENT_AUTHORITY_PROFILE
from company_brain import FIXTURES, HOST_LEVEL, MAINTENANCE, OPS, RESULTS, BINDING
from errors import sql_failure

PATH = '/v1/host/company-brain'
COMPANY = RESULTS['site']['company']
HEADERS = {'x-atum-contract-version': VERSION, 'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE,
           'x-atum-computer': BINDING['computer'], 'x-atum-incarnation': BINDING['incarnation'],
           'authorization': 'Bearer d0-host-secret'}
HIT = {k: RESULTS['plan']['files'][0][k] for k in ('fileId', 'revision', 'sha256', 'indexRevision')}
POLL = dict(agent=BINDING['agent'], generation=1)
REPORT = dict(**POLL, contextEpoch=1, evidence={})
INPUTS = dict(context_reset_poll=POLL, context_reset_report=REPORT, retired_reset_poll={}, retired_reset_report=REPORT,
              obligations=dict(after=None), site={}, ready=dict(bindingGeneration=1, ports=RESULTS['site']['ports']),
              plan=dict(after=None), grant=dict(fileId=HIT['fileId'], revision=1),
              index_commit={**HIT, 'bindingGeneration': 1}, check=dict(binding=BINDING, fileIds=[HIT['fileId']]),
              record_retrieval=dict(binding=BINDING, bindingGeneration=1, request=COMPANY, restrictionEpoch=0, hits=[HIT]),
              withdraw_ack=dict(step='inaccessible', evidence={}))
del INPUTS['index_commit']['indexRevision']


def request(op, data=None, company=COMPANY):
    return dict(op=op, company=None if op in HOST_LEVEL else company, input=INPUTS[op] if data is None else data)


class Contract(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.host = dict(computer=BINDING['computer'], incarnation=BINDING['incarnation'],
                         digest=hashlib.sha256(b'd0-host-secret').hexdigest(), owners=[COMPANY])
        self.bridge = Bridge(AsyncMock(), [], dynamic=True, company_s2_enabled=True)

    async def call(self, body, reply=None, headers=HEADERS):
        self.bridge.rpc.call.reset_mock()
        self.bridge.rpc.call.side_effect = [[self.host], reply]
        status, response = await self.bridge.handle(PATH, headers, body)
        self.calls = [c for c in self.bridge.rpc.call.call_args_list if c.args[0] == 'host_company_brain']
        return status, response

    async def test_ops(self):
        self.assertEqual(HOST_LEVEL, {'obligations'})
        self.assertEqual(MAINTENANCE, {'obligations', 'retired_reset_poll', 'retired_reset_report', 'withdraw_ack'})
        self.assertEqual(INPUTS.keys(), OPS.keys())
        for op, result in RESULTS.items():
            with self.subTest(op=op):
                body = request(op)
                self.assertEqual(await self.call(body, result), (200, dict(contract_version=VERSION, data=result)))
                self.assertEqual(len(self.calls), 1)
                for malformed in ({**body, 'owner': COMPANY}, {**body, 'input': {**INPUTS[op], 'extra': 1}},
                                  {**body, 'company': COMPANY if op in HOST_LEVEL else None}):
                    self.assertEqual((await self.call(malformed))[0], 400)
                    self.assertFalse(self.calls)
                for key in INPUTS[op]:
                    self.assertEqual((await self.call(request(op, {k: v for k, v in INPUTS[op].items() if k != key})))[0], 400)
                for bad in ({**result, 'extra': 0}, dict(list(result.items())[1:])):
                    with self.assertLogs('atum_cloud_host_bridge', 'ERROR') as logs:
                        self.assertEqual((await self.call(body, bad))[0], 503)
                    self.assertIn('company_brain_result_contract', logs.output[0])
                self.host['owners'] = []
                self.assertEqual((await self.call(body, result))[0], 200 if op in MAINTENANCE else 403)
                self.assertEqual(len(self.calls), int(op in MAINTENANCE))
                self.host['owners'] = [COMPANY]
                self.assertEqual((await self.call(body, result, {**HEADERS, 'authorization': 'Bearer wrong'}))[0], 403)
                self.assertFalse(self.calls)

    async def test_witnesses(self):
        op = 'record_retrieval'
        for override in (dict(binding=None), dict(binding={**BINDING, 'generation': True}), dict(request=None),
                         dict(binding={**BINDING, 'membershipIncarnation': COMPANY}), dict(hits=[HIT, HIT]),
                         dict(hits=[{**HIT, 'indexRevision': None}]), dict(hits=[{**HIT, 'sha256': 'A'*64}]),
                         dict(restrictionEpoch=-1), dict(bindingGeneration=9007199254740991)):
            self.assertEqual((await self.call(request(op, {**INPUTS[op], **override})))[0], 400)
            self.assertFalse(self.calls)
        for released in ([COMPANY], [HIT['fileId']] * 2, [None]):
            with self.assertLogs('atum_cloud_host_bridge'):
                self.assertEqual((await self.call(request(op), dict(released=released)))[0], 503)
        self.bridge._company_s2_enabled = False
        self.assertEqual((await self.call(request('obligations')))[0], 503)
        self.assertFalse(self.calls)

    async def test_shared_login_folds_company_brain_into_single_checkout(self):
        class SharedBrainRPC:
            host_reads = True

            def __init__(self, host_row):
                self.host_row = host_row
                self.logins = []

            async def call(self, name, params):
                raise AssertionError(f'unexpected separate call {name}')

            async def host_read(self, name, admit):
                login = ['agent_runtime_host_enrollments']
                self.logins.append(login)
                host, params = admit([self.host_row])
                login.append(name)
                return host, RESULTS[params['p_op']]

        rpc = SharedBrainRPC(dict(self.host))
        bridge = Bridge(rpc, [], dynamic=True, company_s2_enabled=True)
        status, response = await bridge.handle(PATH, HEADERS, request('site'))
        self.assertEqual((status, response), (200, dict(contract_version=VERSION, data=RESULTS['site'])))
        self.assertEqual(rpc.logins, [['agent_runtime_host_enrollments', 'host_company_brain']])

        # Unauthorized company stops at admit() before dispatching host_company_brain.
        rpc.logins.clear()
        rpc.host_row = dict(self.host, owners=[])
        status, _ = await bridge.handle(PATH, HEADERS, request('site'))
        self.assertEqual(status, 403)
        self.assertEqual(rpc.logins, [['agent_runtime_host_enrollments']])

        # Maintenance ops still succeed on a single shared checkout even when owners is empty.
        rpc.logins.clear()
        status, _ = await bridge.handle(PATH, HEADERS, request('obligations'))
        self.assertEqual(status, 200)
        self.assertEqual(rpc.logins, [['agent_runtime_host_enrollments', 'host_company_brain']])

    def test_shared_fixtures(self):
        for message, expected in json.loads((FIXTURES/'refusals.json').read_text()).items():
            err = sql_failure('P0001', message)
            self.assertEqual(dict(status=err.status, code=err.code), expected)
        for name, expected in json.loads((FIXTURES/'text/expected.json').read_text()).items():
            try:
                valid = '\x00' not in (FIXTURES/'text'/name).read_bytes().decode('utf8')
            except UnicodeDecodeError:
                valid = False
            self.assertEqual(valid, expected, name)
