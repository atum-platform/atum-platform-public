"""Opt-in bridge regression against the disposable native pgTAP replay."""
import asyncio
import hashlib
import os
from pathlib import Path
import unittest
from unittest.mock import patch

from app import Bridge, SOUL_WRITE, VERSION
from rpc import SQLRPC


@unittest.skipUnless(os.environ.get('ATUM_SOUL_BRIDGE_TEST_PORT'), 'requires disposable native pgTAP replay')
class SoulSQLTests(unittest.IsolatedAsyncioTestCase):
    async def test_committed_write_replay_runtime_lock_and_sql_revision_conflict(self):
        import psycopg
        from psycopg.conninfo import make_conninfo

        dsn = make_conninfo(host='127.0.0.1', port=os.environ['ATUM_SOUL_BRIDGE_TEST_PORT'],
                            dbname='postgres', user='postgres')
        computer = '46500000-0000-4000-8000-000000000003'
        incarnation = '46500000-0000-4000-8000-000000000004'
        token = 'disposable-native-test-host'
        digest = hashlib.sha256(token.encode()).hexdigest()
        fixtures = Path(__file__).resolve().parents[3] / 'supabase/tests/fixtures'
        with psycopg.connect(dsn) as admin:
            admin.execute((fixtures / '0465_hermes_chats.seed.sql').read_text())
            admin.execute('update atum_private.agent_runtime_hosts set digest=%s where computer=%s',
                          (digest, computer))
            owner, agent = admin.execute("select current_setting('ch.owner'),current_setting('ch.agent')").fetchone()
            assistant, identity = admin.execute(
                "update atum.assistants set definition_revision=7, display_name='Chat agent' "
                "where principal=%s returning id,identity_revision", (agent,)).fetchone()
            admin.execute(
                """insert into atum_private.assistant_definitions(assistant_id,definition)
                   values (%s,'{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Original persona","reasoning":null,"skills":[]}')
                   on conflict (assistant_id) do update set definition=excluded.definition""", (assistant,))
            admin.execute('create role atum_host_bridge login')
            admin.execute('grant usage on schema atum to atum_host_bridge')
            admin.execute('''grant execute on function atum.agent_runtime_host_enrollments(),
                atum.agent_runtime_host_snapshot(uuid,uuid,text),
                atum.host_payment_authority_floor(uuid),
                atum.host_write_card_soul(uuid,uuid,text,uuid,uuid,bigint,bigint,bigint,text) to atum_host_bridge''')

        bridge = Bridge(SQLRPC(make_conninfo(dsn, user='atum_host_bridge')), [], dynamic=True)
        headers = {'x-atum-contract-version': VERSION, 'authorization': 'Bearer ' + token,
                   'x-atum-computer': computer, 'x-atum-incarnation': incarnation}
        body = dict(owner=owner, agent=agent, generation=1, expectedDefinitionRevision=7,
                    expectedIdentityRevision=identity, soul='New persona')
        with psycopg.connect(dsn) as admin:
            # Snapshot itself takes runtime locks. Park the writer only after
            # snapshot so this exercises 0521's FOR SHARE NOWAIT under contention.
            call = bridge.rpc.call

            async def lock_before_write(name, params):
                if name == 'host_write_card_soul':
                    admin.execute('select 1 from atum_private.agent_runtime where agent=%s for update', (agent,))
                return await call(name, params)

            with patch.object(bridge.rpc, 'call', side_effect=lock_before_write) as rpc:
                status, result = await asyncio.wait_for(bridge.handle(SOUL_WRITE, headers, body), timeout=2)
                self.assertEqual(rpc.await_args.args[0], 'host_write_card_soul')
                self.assertEqual((status, result['error']['code']), (503, 'authority_unavailable'))

        with self.assertLogs('atum_cloud_host_bridge', level='INFO') as logs:
            status, result = await bridge.handle(SOUL_WRITE, headers, body)
            self.assertEqual((status, result['data']), (200, {'definitionRevision': 8}))
            for revision in (7, 8):
                status, result = await bridge.handle(SOUL_WRITE, headers, dict(body, expectedDefinitionRevision=revision))
                self.assertEqual((status, result['data']), (200, {'definitionRevision': 8}))
        self.assertEqual(len(logs.output), 1)
        self.assertIn(f'owner={owner} agent={agent} previous_revision=7 revision=8', logs.output[0])
        self.assertIn('previous_digest=' + hashlib.sha256(b'Original persona').hexdigest(), logs.output[0])
        self.assertIn('written_digest=' + hashlib.sha256(b'New persona').hexdigest(), logs.output[0])
        self.assertNotIn('New persona', logs.output[0])
        self.assertNotIn('Original persona', logs.output[0])

        status, result = await bridge.handle(SOUL_WRITE, headers, dict(body, soul='Stale different draft'))
        self.assertEqual((status, result['error']), (409, {
            'kind': 'refused', 'code': 'revision_conflict', 'retryable': False}))
        with psycopg.connect(dsn) as admin:
            stored = admin.execute(
                "select definition->>'soul' from atum_private.assistant_definitions where assistant_id=%s",
                (assistant,)).fetchone()[0]
        self.assertEqual(stored, 'New persona')


if __name__ == '__main__':
    unittest.main()
