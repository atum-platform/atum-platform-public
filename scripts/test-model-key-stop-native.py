"""Exercise both purposes with the real billing role on the generic pgTAP harness's cluster."""
import hashlib
import os
from pathlib import Path
import runpy
import sys

import psycopg

from atum_gateway.model_key import Custody, pull


def check(cluster, port):
    if not __debug__ or cluster.name != 'data' or not cluster.parent.name.startswith('atum-generic-pgtap.'):
        raise RuntimeError('requires the disposable pgTAP harness and enabled assertions')
    options = dict(host='127.0.0.1', port=port, user='postgres', dbname='postgres', autocommit=True)
    with psycopg.connect(**options) as admin, psycopg.connect(**options) as gateway:
        for db in (admin, gateway):
            actual = Path(db.execute('show data_directory').fetchone()[0]).resolve()
            if actual != cluster:
                raise RuntimeError('wrong disposable cluster')
        verifier = runpy.run_path('deploy/activation/bridge-password.py')['verifier']
        template = Path('deploy/gateway/billing-login.sql').read_text()
        admin.execute(template.replace('__BILLING_VERIFIER__', verifier(os.urandom(32).hex())))

        token = os.urandom(32).hex()
        with admin.transaction():
            seed = Path('supabase/tests/fixtures/0465_hermes_chats.seed.sql').read_text()
            # Both the host registration and the start must use our synthetic token digest.
            assert seed.count("repeat('a',64)") == 2
            admin.execute(seed.replace("repeat('a',64)", "'" + hashlib.sha256(token.encode()).hexdigest() + "'"))
            owner, agent = admin.execute("select current_setting('ch.owner'),current_setting('ch.agent')").fetchone()
            admin.execute("""select atum.video_generation_consent(%s,'confirm',
                '{"wordingVersion":"minimax-video-v1"}'::jsonb)""", (owner,))
        gateway.execute('set role atum_gateway_billing')
        assert gateway.execute('select current_user').fetchone()[0] == 'atum_gateway_billing'
        binding = dict(owner=owner, agent=agent, generation=1,
                       computer='46500000-0000-4000-8000-000000000003',
                       incarnation='46500000-0000-4000-8000-000000000004')
        headers = {'authorization': 'Bearer ' + token}

        class ConcurrentStop(Custody):
            calls = 0

            def open(self, *args):
                result = super().open(*args)
                self.calls += 1
                if self.calls == 2:
                    admin.execute("""insert into atum_private.hermes_payer_stops(payer,reason)
                                     values (%s,'synthetic_stop')""", (owner,))
                return result

        for purpose in ('chat', 'video'):
            scope = binding if purpose == 'chat' else dict(binding, purpose=purpose)
            local = ConcurrentStop(os.urandom(32))
            key_hash = os.urandom(32).hex()
            plain = 'sk-or-' + os.urandom(24).hex()
            admin.execute("""insert into atum_private.hermes_usage_keys
                (key_hash,payer,agent,audience_type,audience_scope_id,state,purpose,sealed_key)
                values (%s,%s,%s,'owner',%s,
                '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":4}'::jsonb,%s,%s)""",
                (key_hash, owner, agent, owner, purpose, local.seal(plain, owner, key_hash)))
            assert pull(gateway, local, headers, scope)['api_key'] == plain
            for expected in ('model key changed during pull', 'model key unavailable'):
                try:
                    pull(gateway, local, headers, scope)
                except ValueError as exc:
                    assert str(exc) == expected
                else:
                    raise AssertionError('payer stop was ignored')
            assert local.calls == 2
            admin.execute("""delete from atum_private.hermes_payer_stops
                             where payer=%s and reason='synthetic_stop'""", (owner,))
            print('S1_BILLING_ROLE_OK', purpose, 'healthy, concurrent stop, existing stop')


if __name__ == '__main__':
    check(Path(sys.argv[1]).resolve(), int(sys.argv[2]))
