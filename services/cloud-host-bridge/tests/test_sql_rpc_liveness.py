"""SQLRPC liveness: native libpq TCP timeouts and a bounded, timed SQL executor.

Regression for the 2026-12-19 prod incident: half-open Supavisor sockets parked
every default-executor thread in recv() forever and wedged all bridge RPCs.
"""
import asyncio
import hashlib
import sys
import threading
import types
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from app import Bridge, PAYMENT_AUTHORITY_PROFILE, VERSION  # noqa: E402
from auth import Enrollment  # noqa: E402
from errors import Failure  # noqa: E402
from rpc import CONNECT_KWARGS, SQLRPC  # noqa: E402

DSN = 'postgresql://atum_host_bridge:dsn-secret-never-logged@db.invalid:5432/postgres'
EXPECTED_CONNECT = {
    'connect_timeout': 5,
    'keepalives': 1,
    'keepalives_idle': 15,
    'keepalives_interval': 5,
    'keepalives_count': 3,
    'tcp_user_timeout': 10000,
    'options': ('-c statement_timeout=4500 -c lock_timeout=4000 '
                '-c idle_in_transaction_session_timeout=5000 -c timezone=UTC'),
}
COMPUTER = '00000000-0000-0000-0000-000000000004'
INC = '00000000-0000-0000-0000-000000000005'
OWNER = '00000000-0000-0000-0000-000000000001'
TOKEN = 'random-host-secret-with-at-least-32-bytes'


def fake_psycopg():
    """Minimal psycopg stand-in whose connect records its arguments then fails."""
    module = types.ModuleType('psycopg')

    class Error(Exception):
        sqlstate = None
        diag = types.SimpleNamespace(message_primary='')

    module.Error = Error
    module.calls = []

    def connect(*args, **kwargs):
        module.calls.append((args, kwargs))
        raise Error('synthetic connect failure')

    module.connect = connect
    module.sql = MagicMock(name='psycopg.sql')
    return module


class ConnectKwargsTests(unittest.TestCase):
    def setUp(self):
        self.rpc = SQLRPC(DSN)
        self.addCleanup(self.rpc.close)
        self.psycopg = fake_psycopg()
        self.rpc._connection_class = self.psycopg
        modules = patch.dict(sys.modules, {'psycopg': self.psycopg, 'psycopg.sql': self.psycopg.sql})
        modules.start()
        self.addCleanup(modules.stop)

    def assert_native_liveness(self):
        self.assertEqual(len(self.psycopg.calls), 1)
        args, kwargs = self.psycopg.calls[0]
        self.assertEqual(args, (DSN,))  # caller DSN passed through untouched
        self.assertEqual(kwargs, EXPECTED_CONNECT)

    def test_shared_constant_is_exact(self):
        self.assertEqual(CONNECT_KWARGS, EXPECTED_CONNECT)

    def test_call_passes_native_tcp_liveness(self):
        with self.assertRaises(Failure) as caught:
            self.rpc._call('agent_runtime_host_discovery', {'p_computer': COMPUTER})
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertTrue(caught.exception.retryable)
        self.assert_native_liveness()

    def test_headerless_renew_passes_native_tcp_liveness(self):
        with self.assertRaises(Failure) as caught:
            self.rpc._headerless_credential_renew('opaque-credential')
        self.assertEqual((caught.exception.code, caught.exception.status), ('authority_unavailable', 503))
        self.assertTrue(caught.exception.retryable)
        self.assert_native_liveness()


class RealLibpqConninfoTests(unittest.TestCase):
    def test_libpq_accepts_every_connect_parameter(self):
        try:
            from psycopg import conninfo
        except ImportError:
            self.skipTest('psycopg not installed')
        # make_conninfo validates through libpq PQconninfoParse: an unknown or
        # misspelled keyword raises ProgrammingError without any network I/O.
        parsed = conninfo.conninfo_to_dict(conninfo.make_conninfo(DSN, **CONNECT_KWARGS))
        for key, value in EXPECTED_CONNECT.items():
            self.assertEqual(parsed[key], str(value))
        self.assertEqual(parsed['password'], 'dsn-secret-never-logged')


class StuckSQLRPC(SQLRPC):
    """Blocks named RPCs like a half-open socket; everything else is instant."""

    def __init__(self, *args, stuck=(), **kwargs):
        super().__init__(*args, **kwargs)
        self.stuck = frozenset(stuck)
        self.release = threading.Event()
        self.threads = set()

    def _call(self, name, params):
        self.threads.add(threading.current_thread().name)
        if name in self.stuck:
            self.release.wait(30)
        return {'name': name, **params}

    def _headerless_credential_renew(self, credential, *, allow_member=False, **_):
        self.threads.add(threading.current_thread().name)
        if 'headerless_credential_renew' in self.stuck:
            self.release.wait(30)
        return {'credential': credential}


class ExecutorTimeoutTests(unittest.IsolatedAsyncioTestCase):
    def make(self, stuck, **kwargs):
        sql_rpc = StuckSQLRPC(DSN, stuck=stuck, call_timeout_seconds=0.2, **kwargs)
        self.addCleanup(sql_rpc.close)
        self.addCleanup(sql_rpc.release.set)
        return sql_rpc

    def assert_retryable_unavailable(self, failure):
        self.assertIsInstance(failure, Failure)
        self.assertEqual((failure.code, failure.status), ('authority_unavailable', 503))
        self.assertIs(getattr(failure, 'retryable', None), True)

    def test_defaults(self):
        sql_rpc = SQLRPC(DSN)
        self.addCleanup(sql_rpc.close)
        self.assertEqual(sql_rpc.call_timeout_seconds, 15.0)
        self.assertEqual(sql_rpc._executor._max_workers, 10)
        oversized = SQLRPC(DSN, max_workers=32)
        self.addCleanup(oversized.close)
        self.assertEqual(oversized._executor._max_workers, 10)

    async def test_stuck_call_fails_fast_while_others_succeed_on_dedicated_pool(self):
        sql_rpc = self.make({'agent_runtime_host_discovery'})
        loop = asyncio.get_running_loop()
        started = loop.time()
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            results = await asyncio.gather(
                sql_rpc.call('agent_runtime_host_discovery', {'p_digest': 'host-secret-digest'}),
                *(sql_rpc.call('host_payment_authority_floor', {'p_computer': str(i)}) for i in range(10)),
                return_exceptions=True)
        self.assertLess(loop.time() - started, 5)
        self.assert_retryable_unavailable(results[0])
        self.assertEqual(results[1:], [{'name': 'host_payment_authority_floor', 'p_computer': str(i)}
                                       for i in range(10)])
        self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout '
                                       'name=agent_runtime_host_discovery'])
        self.assertNotIn('secret', ''.join(logs.output))
        self.assertTrue(sql_rpc.threads)
        self.assertTrue(all(name.startswith('bridge-sql') for name in sql_rpc.threads))

    async def test_stuck_headerless_renew_fails_fast(self):
        sql_rpc = self.make({'headerless_credential_renew'})
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            results = await asyncio.gather(
                sql_rpc.headerless_credential_renew('opaque-credential-secret'),
                sql_rpc.call('agent_runtime_credential_check', {'p_credential': 'x'}),
                return_exceptions=True)
        self.assert_retryable_unavailable(results[0])
        self.assertEqual(results[1], {'name': 'agent_runtime_credential_check', 'p_credential': 'x'})
        self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout '
                                       'name=headerless_credential_renew'])

    async def test_saturated_pool_fails_fast_instead_of_hanging(self):
        # Every worker wedged (the incident shape): queued calls still return
        # a retryable 503 within the timeout instead of waiting forever.
        sql_rpc = self.make({'agent_runtime_host_discovery'}, max_workers=2)
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING'):
            results = await asyncio.gather(
                *(sql_rpc.call('agent_runtime_host_discovery', {}) for _ in range(2)),
                sql_rpc.call('host_payment_authority_floor', {}),
                return_exceptions=True)
        for failure in results:
            self.assert_retryable_unavailable(failure)
        sql_rpc.release.set()
        self.assertEqual(await sql_rpc.call('host_payment_authority_floor', {}),
                         {'name': 'host_payment_authority_floor'})

    async def test_sql_does_not_consume_default_executor(self):
        sql_rpc = self.make({'agent_runtime_host_discovery'}, max_workers=4)
        stuck = [asyncio.ensure_future(sql_rpc.call('agent_runtime_host_discovery', {})) for _ in range(4)]
        # Peer/token HTTP paths use asyncio.to_thread; they stay responsive.
        self.assertEqual(await asyncio.wait_for(asyncio.to_thread(lambda: 'ok'), 1), 'ok')
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING'):
            results = await asyncio.gather(*stuck, return_exceptions=True)
        for failure in results:
            self.assert_retryable_unavailable(failure)

    async def test_http_contract_maps_timeout_to_retryable_503(self):
        sql_rpc = self.make({'agent_runtime_host_discovery'})
        bridge = Bridge(sql_rpc, [Enrollment(COMPUTER, INC, hashlib.sha256(TOKEN.encode()).hexdigest(),
                                             frozenset([OWNER]))])
        headers = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + TOKEN,
                   'x-atum-computer': COMPUTER, 'x-atum-incarnation': INC,
                   'x-atum-host-profile': PAYMENT_AUTHORITY_PROFILE}
        with self.assertLogs('atum_cloud_host_bridge', 'WARNING') as logs:
            status, result = await bridge.handle('/v1/host/discovery', headers, {})
        self.assertEqual(logs.output, ['WARNING:atum_cloud_host_bridge:sql_rpc_timeout '
                                       'name=agent_runtime_host_discovery'])
        self.assertEqual(status, 503)
        self.assertEqual(result['error'], {'kind': 'unavailable', 'code': 'authority_unavailable',
                                           'retryable': True})


if __name__ == '__main__':
    unittest.main()
