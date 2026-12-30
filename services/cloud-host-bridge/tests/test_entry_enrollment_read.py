"""Native Mac and Drive token: the first binding check reuses the entry enrollment read
only for an exact profiled dynamic request. Every other check, read and order is kept.

The fake RPC mirrors the SQL authority guards these routes rely on: every host snapshot
re-verifies (computer, incarnation, digest) and raises runtime_host_denied
(0455 agent_runtime_host_snapshot, kept by 0466/0495/0663), and list/publish/mint
re-verify the live binding through host_model_key_check -> host_bridge_binding
(0474, 0458, 0514, 0595, 0500).
"""
import ast
import hashlib
import json
import time
import unittest
from pathlib import Path
from test_http import COMPUTER, FOREIGN, INC, OWNER, ROW, TOKEN, KEY
from app import Bridge, PAYMENT_AUTHORITY_PROFILE as APP_PROFILE, VERSION
from errors import sql_failure
import drive_token
import native_mac

HERE = Path(__file__).parent
SRC = HERE.parent
DIGEST = hashlib.sha256(TOKEN.encode()).hexdigest()
OTHER_TOKEN = 'rotated-host-secret-with-at-least-32-bytes'
OTHER_DIGEST = hashlib.sha256(OTHER_TOKEN.encode()).hexdigest()
PROFILE = 'atum.payment-authority/1'
E, F, S = 'agent_runtime_host_enrollments', 'host_payment_authority_floor', 'agent_runtime_host_snapshot'
LIST = json.loads((HERE / 'fixtures/native-mac-list-positive.json').read_text())
PUBLISH = json.loads((HERE / 'fixtures/native-mac-publish-positive.json').read_text())
DRIVE_BODY = {k: ROW[k] for k in ('owner', 'agent', 'generation', 'computer', 'incarnation')}
DRIVE_SECRET = 'atd1_' + 'b' * 64


def drive_result():
    return dict(owner=OWNER, url='https://drive.atumplatform.com/dav/spaces/storage$personal/',
                token=DRIVE_SECRET, expires_at=int(time.time()) + 3599)


# (path, body, operation RPC, result factory)
ROUTES = (
    ('native-mac/list', LIST['body'], 'host_native_mac_list', lambda: LIST['result']),
    ('native-mac/publish-key', PUBLISH['body'], 'host_native_mac_publish_key', lambda: PUBLISH['result']),
    ('runtime/drive-token', DRIVE_BODY, 'host_drive_token_mint', drive_result),
)
OPERATIONS = {op: result for _, _, op, result in ROUTES}


class GuardedRPC:
    """Records every statement; host and binding guards behave like the SQL functions."""
    def __init__(self):
        self.calls = []
        self.enrollments = [dict(computer=COMPUTER, incarnation=INC, digest=DIGEST, owners=[OWNER])]
        self.rows = [ROW, dict(ROW, owner=FOREIGN, agent=FOREIGN)]
        self.floor = None
        self.hooks = {}

    @property
    def names(self):
        return [name for name, _ in self.calls]

    def host_current(self, params):
        return any((e['computer'], e['incarnation'], e['digest']) ==
                   (params['p_computer'], params['p_incarnation'], params['p_digest']) for e in self.enrollments)

    async def call(self, name, params):
        self.calls.append((name, params))
        result = self.statement(name, params)
        # A hook is a concurrent change committed right after this statement.
        pending = self.hooks.get(name)
        if pending:
            pending.pop(0)()
        return result

    def statement(self, name, params):
        if name == E:
            return [dict(e, owners=list(e['owners'])) for e in self.enrollments]
        if name == F:
            return self.floor
        if name == S:
            if not self.host_current(params):
                raise sql_failure('P0001', 'runtime_host_denied')
            return [dict(row) for row in self.rows]
        if name in OPERATIONS:
            binding = next((r for r in self.rows if r['owner'] == params['p_owner'] and r['agent'] == params['p_agent']), None)
            if (not self.host_current(params) or binding is None or binding['generation'] != params['p_generation']
                    or binding['state'] != 'active' or binding['desired'] != 'running'):
                raise sql_failure('P0001', 'runtime_binding_invalid')
            return OPERATIONS[name]()
        raise AssertionError('unexpected statement ' + name)


class EntryEnrollmentReadTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = GuardedRPC()
        self.bridge = Bridge(self.rpc, [], dynamic=True)
        self.headless = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + TOKEN,
                         'x-atum-computer': COMPUTER, 'x-atum-incarnation': INC, 'idempotency-key': KEY}
        self.profiled = {**self.headless, 'x-atum-host-profile': PROFILE}

    async def post(self, path, body, headers):
        self.rpc.calls.clear()
        return await self.bridge.handle('/v1/' + path, headers, body)

    def hook(self, name, *actions):
        self.rpc.hooks[name] = list(actions)

    def rotate(self):
        self.rpc.enrollments = [dict(self.rpc.enrollments[0], digest=OTHER_DIGEST)]

    def remove_host(self):
        self.rpc.enrollments = []

    def remove_owner(self):
        self.rpc.enrollments = [dict(self.rpc.enrollments[0], owners=[])]

    def later_generation(self):
        self.rpc.rows = [dict(ROW, generation=2)]

    def reset(self):
        self.setUp()

    async def test_profiled_dynamic_first_check_reuses_entry_read(self):
        for path, body, op, result in ROUTES:
            with self.subTest(path=path):
                self.reset()
                status, data = await self.post(path, body, self.profiled)
                self.assertEqual(status, 200, data)
                self.assertEqual(self.rpc.names, [E, S, op, E, S])
                expected = dict(p_computer=COMPUTER, p_incarnation=INC, p_digest=DIGEST)
                for name, params in self.rpc.calls:
                    if name in (S, op):
                        self.assertEqual({k: params[k] for k in expected}, expected)

    async def test_headerless_keeps_fresh_read_after_every_floor(self):
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path):
                self.reset()
                status, data = await self.post(path, body, self.headless)
                self.assertEqual(status, 200, data)
                self.assertEqual(self.rpc.names, [E, F, E, F, S, op, E, F, S])

    async def test_inexact_profile_is_treated_as_headerless(self):
        for value in ('atum.payment-authority/2', PROFILE.upper(), ' ' + PROFILE, PROFILE + '\n', ''):
            for path, body, op, _ in ROUTES:
                with self.subTest(value=value, path=path):
                    self.reset()
                    status, _ = await self.post(path, body, {**self.headless, 'x-atum-host-profile': value})
                    self.assertEqual(status, 200)
                    self.assertEqual(self.rpc.names, [E, F, E, F, S, op, E, F, S])

    async def test_static_and_non_boolean_dynamic_bridges_keep_three_reads(self):
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path, mode='static'):
                self.reset()
                from auth import Enrollment
                self.bridge = Bridge(self.rpc, [Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))])
                reads = []
                original = self.bridge.hosts
                async def hosts():
                    reads.append(1)
                    return await original()
                self.bridge.hosts = hosts
                status, _ = await self.post(path, body, self.profiled)
                self.assertEqual((status, len(reads), self.rpc.names), (200, 3, [S, op, S]))
            with self.subTest(path=path, mode='dynamic=1'):
                self.reset()
                self.bridge.dynamic = 1
                status, _ = await self.post(path, body, self.profiled)
                self.assertEqual((status, self.rpc.names), (200, [E, E, S, op, E, S]))

    async def test_legacy_bridge_without_profile_check_keeps_three_reads(self):
        from auth import Enrollment
        class Legacy:  # A dynamic bridge without require_host_profile.
            dynamic = True
            def __init__(self, rpc):
                self.rpc = rpc
            async def hosts(self):
                rows = await self.rpc.call(E, {})
                return tuple(Enrollment(r['computer'], r['incarnation'], r['digest'], frozenset(r['owners'])) for r in rows)
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path):
                self.reset()
                legacy = Legacy(self.rpc)
                if path.startswith('native-mac'):
                    await native_mac.dispatch(legacy, self.profiled, body, publish=path.endswith('publish-key'))
                else:
                    await drive_token.read(legacy, self.profiled, body)
                self.assertEqual(self.rpc.names, [E, E, S, op, E, S])

    async def test_entry_denials_and_malformed_bodies_keep_precedence_and_counts(self):
        bad_token = {**self.profiled, 'authorization': 'Bearer ' + OTHER_TOKEN}
        for path, body, op, _ in ROUTES:
            publish = path.endswith('publish-key')
            malformed = [{**body, 'extra': 1}, {**body, 'generation': True}, {**body, 'generation': -1},
                         {**body, 'generation': 9007199254740991}, {**body, 'owner': OWNER.replace('-', '')},
                         {k: v for k, v in body.items() if k != 'agent'}]
            if publish:
                malformed += [{**body, 'publicKey': 'ssh-rsa AAAA'}, {**body, 'enrollmentEpoch': 0},
                              {**body, 'purpose': 'video'}, {**body, 'deviceServiceId': 'x'}]
            if path == 'runtime/drive-token':
                malformed += [{**body, 'computer': 'not-a-uuid'}]
            for headers in (self.profiled, self.headless):
                with self.subTest(path=path, profiled='x-atum-host-profile' in headers):
                    self.reset()
                    # Host refusal precedes body validation, even for a malformed body.
                    for candidate in (body, malformed[0]):
                        status, data = await self.post(path, candidate, {**headers, 'authorization': bad_token['authorization']})
                        self.assertEqual((status, data['error']['code']), (403, 'host_denied'))
                        self.assertEqual(self.rpc.names, [E])
                    status, data = await self.post(path, body, {**headers, 'authorization': 'Basic x'})
                    self.assertEqual((status, data['error']['code']), (401, 'credential_denied'))
                    for candidate in malformed:
                        status, data = await self.post(path, candidate, headers)
                        self.assertEqual((status, data['error']['code']), (400, 'invalid_request'), candidate)
                        self.assertEqual(self.rpc.names, [E] if 'x-atum-host-profile' in headers else [E, F])
                    status, _ = await self.post(path, None, headers)
                    self.assertEqual((status, self.rpc.names), (400, []))
                    status, data = await self.post(path, {**body, 'owner': FOREIGN}, headers)
                    self.assertEqual((status, data['error']['code']), (403, 'binding_denied'))
                    self.assertEqual(self.rpc.names, [E] if 'x-atum-host-profile' in headers else [E, F, E, F])

    async def test_set_floor_still_refuses_headerless_and_never_profiled(self):
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path):
                self.reset()
                self.rpc.floor = PROFILE
                status, data = await self.post(path, body, self.headless)
                self.assertEqual((status, data['error']['code'], self.rpc.names), (503, 'authority_unavailable', [E, F]))
                status, _ = await self.post(path, body, self.profiled)
                self.assertEqual((status, self.rpc.names), (200, [E, S, op, E, S]))

    async def test_revocation_during_headerless_floor_is_caught_by_fresh_read(self):
        cases = ((self.rotate, 403, 'host_denied', [E, F, E]),
                 (self.remove_host, 403, 'host_denied', [E, F, E]),
                 (self.remove_owner, 403, 'binding_denied', [E, F, E, F]),
                 (lambda: setattr(self.rpc, 'floor', PROFILE), 503, 'authority_unavailable', [E, F, E, F]))
        for path, body, op, _ in ROUTES:
            for index, (action, status_code, code, names) in enumerate(cases):
                with self.subTest(path=path, case=index):
                    self.reset()
                    self.hook(F, action)
                    status, data = await self.post(path, body, self.headless)
                    self.assertEqual((status, data['error']['code'], self.rpc.names), (status_code, code, names))

    async def test_rotation_after_entry_read_is_refused_before_operation(self):
        # Profiled: the first snapshot's SQL host guard refuses. Headerless: the fresh read does.
        for path, body, op, _ in ROUTES:
            for action in (self.rotate, self.remove_host):
                for headers, names in ((self.profiled, [E, S]), (self.headless, [E, F, E])):
                    with self.subTest(path=path, action=action.__name__, profiled='x-atum-host-profile' in headers):
                        self.reset()
                        self.hook(E, action)
                        status, data = await self.post(path, body, headers)
                        self.assertEqual((status, data['error']['code'], self.rpc.names), (403, 'host_denied', names))
            with self.subTest(path=path, action='remove_owner'):
                # Same as an owner removal committed just after the old second read: the
                # snapshot and operation SQL re-apply the owner predicates in their own
                # transactions (this fake keeps the row), and the fresh postcheck refuses.
                self.reset()
                self.hook(E, self.remove_owner)
                status, data = await self.post(path, body, self.profiled)
                self.assertEqual((status, data['error']['code'], self.rpc.names), (403, 'binding_denied', [E, S, op, E]))
                self.assertNotIn(DRIVE_SECRET, str(data))

    async def test_revocation_during_operation_is_caught_by_fresh_postcheck(self):
        stopped = lambda: setattr(self.rpc, 'rows', [dict(ROW, desired='stopped')])
        # (change committed during the operation, refusal, profiled statements, headerless statements)
        cases = ((self.rotate, 'host_denied', [E, S, '*', E], [E, F, E, F, S, '*', E]),
                 (self.remove_host, 'host_denied', [E, S, '*', E], [E, F, E, F, S, '*', E]),
                 (self.remove_owner, 'binding_denied', [E, S, '*', E], [E, F, E, F, S, '*', E, F]),
                 (self.later_generation, 'binding_denied', [E, S, '*', E, S], [E, F, E, F, S, '*', E, F, S]),
                 (stopped, 'binding_denied', [E, S, '*', E, S], [E, F, E, F, S, '*', E, F, S]))
        for path, body, op, _ in ROUTES:
            for index, (action, code, profiled, headless) in enumerate(cases):
                for headers, names in ((self.profiled, profiled), (self.headless, headless)):
                    with self.subTest(path=path, case=index, profiled='x-atum-host-profile' in headers):
                        self.reset()
                        self.hook(op, action)
                        status, data = await self.post(path, body, headers)
                        self.assertEqual((status, data['error']['code']), (403, code))
                        self.assertNotIn(DRIVE_SECRET, str(data))
                        self.assertNotIn(PUBLISH['result']['publicKey'], json.dumps(data))
                        self.assertEqual(self.rpc.names, [op if n == '*' else n for n in names])

    async def test_later_or_stale_generation_refused_before_operation(self):
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path):
                self.reset()
                self.later_generation()
                status, data = await self.post(path, body, self.profiled)
                self.assertEqual((status, data['error']['code'], self.rpc.names), (403, 'binding_denied', [E, S]))
                status, data = await self.post(path, {**body, 'generation': 2}, self.profiled)
                self.assertEqual((status, self.rpc.names), (200, [E, S, op, E, S]))
                self.rpc.rows = [ROW]
                status, data = await self.post(path, {**body, 'generation': 2}, self.profiled)
                self.assertEqual((status, data['error']['code'], self.rpc.names), (403, 'binding_denied', [E, S]))

    async def test_each_request_reads_enrollments_fresh(self):
        rotated = {**self.profiled, 'authorization': 'Bearer ' + OTHER_TOKEN}
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path):
                self.reset()
                self.assertEqual((await self.post(path, body, self.profiled))[0], 200)
                self.rotate()
                status, data = await self.post(path, body, self.profiled)
                self.assertEqual((status, data['error']['code'], self.rpc.names), (403, 'host_denied', [E]))
                status, _ = await self.post(path, body, rotated)
                self.assertEqual((status, self.rpc.names), (200, [E, S, op, E, S]))
                self.assertEqual(self.rpc.calls[1][1]['p_digest'], OTHER_DIGEST)
                self.remove_owner()
                status, data = await self.post(path, body, rotated)
                self.assertEqual((status, data['error']['code'], self.rpc.names), (403, 'binding_denied', [E]))

    def test_profile_constant_is_canonical_and_import_acyclic(self):
        self.assertEqual(native_mac.PAYMENT_AUTHORITY_PROFILE, APP_PROFILE)
        self.assertEqual(drive_token.PAYMENT_AUTHORITY_PROFILE, APP_PROFILE)
        for name in ('native_mac.py', 'drive_token.py', 'rpc.py'):
            imported = set()
            for node in ast.walk(ast.parse((SRC / name).read_text())):
                if isinstance(node, ast.Import): imported |= {a.name for a in node.names}
                if isinstance(node, ast.ImportFrom): imported.add(node.module)
            self.assertNotIn('app', imported, name)
            self.assertFalse(imported & {'native_mac', 'drive_token'}, name)
            self.assertEqual((SRC / name).read_text().count("'atum.payment-authority/1'"), 1 if name == 'rpc.py' else 0, name)

    def test_exact_profile_check_performs_no_io_or_yield(self):
        # The reuse is sound only while this check neither awaits nor reads for the exact profile.
        from auth import Enrollment
        host = Enrollment(COMPUTER, INC, DIGEST, frozenset([OWNER]))
        check = self.bridge.require_host_profile(self.profiled, host)
        with self.assertRaises(StopIteration):
            check.send(None)
        self.assertEqual(self.rpc.names, [])


class SharedLoginRPC(GuardedRPC):
    """GuardedRPC that also offers SQLRPC.host_read, as one login per call mode does.

    host_read sends the enrollment statement, runs admit() on its rows, and
    sends the second statement on the same login only if admit() passed.
    """
    host_reads = True

    def __init__(self):
        super().__init__()
        self.logins = []

    async def call(self, name, params):
        self.logins.append([name])
        return await GuardedRPC.call(self, name, params)

    async def host_read(self, name, admit, *, followup=None):
        login = [E]
        self.logins.append(login)
        host, params = admit(await GuardedRPC.call(self, E, {}))
        login.append(name)
        result = await GuardedRPC.call(self, name, params)
        if followup is not None:
            step, step_params = followup(host, result)
            login.append(step)
            result = await GuardedRPC.call(self, step, step_params)
        return host, result


class SharedLoginEntryTests(EntryEnrollmentReadTests):
    """Every case above again, with an RPC that can share a login. Statements, their
    order and parameters, refusals and precedence are unchanged; native Mac's two
    enrollment read + snapshot pairs on a profiled dynamic request now each share
    one login, and nothing else does."""

    def setUp(self):
        super().setUp()
        self.rpc = SharedLoginRPC()
        self.bridge = Bridge(self.rpc, [], dynamic=True)

    async def post(self, path, body, headers):
        self.rpc.logins.clear()
        return await super().post(path, body, headers)

    async def test_profiled_native_mac_and_drive_token_share_each_pair_login(self):
        for path, body, op, _ in ROUTES:
            with self.subTest(path=path):
                self.reset()
                status, data = await self.post(path, body, self.profiled)
                self.assertEqual(status, 200, data)
                self.assertEqual(self.rpc.logins, [[E, S, op], [E, S]])

    async def test_every_other_request_keeps_one_statement_per_login(self):
        for path, body, op, _ in ROUTES:
            for mode in ('headerless', 'dynamic=1', 'no host_read'):
                with self.subTest(path=path, mode=mode):
                    self.reset()
                    headers = self.headless if mode == 'headerless' else self.profiled
                    if mode == 'dynamic=1':
                        self.bridge.dynamic = 1
                    if mode == 'no host_read':  # RPC stub without host_read support
                        self.rpc.host_reads = False
                    status, _ = await self.post(path, body, headers)
                    self.assertEqual(status, 200)
                    self.assertTrue(all(len(login) == 1 for login in self.rpc.logins), self.rpc.logins)

    async def test_refusals_on_a_shared_login_never_send_the_snapshot(self):
        for path, body, _, _ in ROUTES[:2]:
            cases = (
                ({**self.profiled, 'authorization': 'Bearer ' + OTHER_TOKEN}, {**body, 'extra': 1}, 403, 'host_denied'),
                ({**self.profiled, 'authorization': 'Basic x'}, body, 401, 'credential_denied'),
                (self.profiled, {**body, 'extra': 1}, 400, 'invalid_request'),
                (self.profiled, {**body, 'generation': True}, 400, 'invalid_request'),
                (self.profiled, {**body, 'owner': FOREIGN}, 403, 'binding_denied'),
            )
            for headers, payload, status, code in cases:
                with self.subTest(path=path, code=code, payload=sorted(payload)):
                    self.reset()
                    got, data = await self.post(path, payload, headers)
                    self.assertEqual((got, data['error']['code']), (status, code))
                    self.assertEqual(self.rpc.logins, [[E]])


if __name__ == '__main__':
    unittest.main()
