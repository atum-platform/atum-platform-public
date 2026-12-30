"""S1 (2026-12-12) SQL evidence: payer-stop precedence and release re-check on real Postgres.

Uses a private Unix-socket-only Postgres instance created by the test. No caller-supplied DSN.
It creates a minimal synthetic stand-in for the two private tables the gateway
reads and stubs the three authority functions; the real migrations are not applied here, so this
proves the gateway predicate's SQL semantics (jsonb casts, NULL handling, the correlated payer-stop
test, scope isolation) rather than the migration chain. A concurrent operator is simulated by a
second autocommit connection that mutates state while custody is open.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import uuid

PG_BIN = os.environ.get('ATUM_S1_PG_BIN')

SCHEMA = """
create schema atum_private; create schema atum;
create table atum_private.hermes_usage_keys (
 key_hash text primary key check(key_hash ~ '^[a-f0-9]{64}$'),
 payer uuid not null, agent uuid not null, audience_type text not null
   check (audience_type in ('owner','company','guest','stranger_pool')),
 purpose text not null default 'chat', sealed_key text, state jsonb not null);
create unique index hermes_one_spendable_key on atum_private.hermes_usage_keys(payer,purpose)
 where audience_type='owner' and (state->>'final')::boolean is not true;
create unique index hermes_one_company_agent_key on atum_private.hermes_usage_keys(payer,agent,purpose)
 where audience_type='company' and (state->>'final')::boolean is not true;
create table atum_private.hermes_payer_stops (
 payer uuid primary key, reason text not null, created_at timestamptz not null default clock_timestamp());
create table atum_private.s1_binding_allowed (allowed boolean not null);
insert into atum_private.s1_binding_allowed values (true);
create function atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint) returns boolean
 language sql as 'select allowed from atum_private.s1_binding_allowed';
create function atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text) returns jsonb
 language plpgsql as $$
begin
 if current_setting('transaction_isolation') is distinct from 'repeatable read' then
  raise exception 'payment_authority_isolation_required' using errcode = '25001';
 end if;
 if not (select allowed from atum_private.s1_binding_allowed) then
  raise exception 'runtime_binding_invalid';
 end if;
 if $7 = 'video' then
  return jsonb_build_object('scope', 'video');
 end if;
 return jsonb_build_object('scope', 'legacy');
end $$;
create function atum_private.video_consent_current(uuid) returns boolean language sql as 'select true';
create function atum_private.host_media_allowed(uuid,uuid,text,uuid,uuid,bigint) returns boolean
 language sql as 'select true';
"""

HEALTHY = '{"final":false,"provider_disabled":false,"disable_reason":null,"applied_rev":4}'


def start_postgres(cls):
    """Own the cluster. Never reset an existing database, even on a mistaken test invocation."""
    import psycopg
    if os.environ.get('PGHOSTADDR') or os.environ.get('PGSERVICE'):
        raise RuntimeError('S1 tests need a local socket without host or service overrides')
    pg = Path(PG_BIN)
    tmp = tempfile.TemporaryDirectory(prefix='atum-s1-', dir='/tmp')
    cls.addClassCleanup(tmp.cleanup)
    base = Path(tmp.name)
    env = {**os.environ, 'LC_ALL': 'en_US.UTF-8'}

    def pg_command(*args):
        subprocess.run(list(args), check=True, capture_output=True, env=env)

    data = base / 'data'
    pg_command(pg / 'initdb', '-D', data, '-U', 'postgres', '-A', 'trust', '--no-locale', '-E', 'UTF8')
    pg_command(pg / 'pg_ctl', '-D', data, '-l', base / 'log',
               '-o', f"-h '' -k {base} -p 55483", '-w', 'start')
    cls.addClassCleanup(pg_command, pg / 'pg_ctl', '-D', data, '-m', 'fast', '-w', 'stop')
    dsn = f'postgresql://postgres@/postgres?host={base}&port=55483'
    with psycopg.connect(dsn, autocommit=True) as db:
        db.execute(SCHEMA)
    return dsn


def reset_fixture(db):
    db.execute('truncate atum_private.hermes_payer_stops, atum_private.hermes_usage_keys;'
               'update atum_private.s1_binding_allowed set allowed=true')


@unittest.skipUnless(PG_BIN, 'set ATUM_S1_PG_BIN to the local PostgreSQL 17 bin directory')
class PayerStopPrecedenceSql(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dsn = start_postgres(cls)

    def setUp(self):
        import psycopg
        from atum_gateway.model_key import Custody
        self.conn = psycopg.connect(self.dsn, autocommit=True)
        self.addCleanup(self.conn.close)
        self.operator = psycopg.connect(self.dsn, autocommit=True)
        self.addCleanup(self.operator.close)
        self.owner, self.agent, self.other = (str(uuid.uuid4()) for _ in range(3))
        self.binding = dict(owner=self.owner, agent=self.agent, computer=str(uuid.uuid4()),
                            incarnation=str(uuid.uuid4()), generation=1)
        self.custody = Custody(b'k' * 32)
        self.plain = {'chat': 'sk-or-' + 'c' * 32, 'video': 'sk-or-' + 'v' * 32}
        self.reset_keys()

    def insert(self, key, payer, agent, audience, purpose, plain, state=HEALTHY):
        self.conn.execute('insert into atum_private.hermes_usage_keys values (%s,%s,%s,%s,%s,%s,%s::jsonb)',
                          (key, payer, agent, audience, purpose, self.custody.seal(plain, payer, key), state))

    def pull(self, purpose):
        from atum_gateway.model_key import pull
        test = self
        class Racing:
            def open(self, *args):
                plaintext = test.custody.open(*args)
                for statement in test.hook or ():
                    test.operator.execute(*statement)
                return plaintext
        binding = dict(self.binding, **({'purpose': 'video'} if purpose == 'video' else {}))
        return pull(self.conn, Racing(), {'authorization': 'Bearer synthetic-host'}, binding)

    def refused(self, purpose, message='model key changed during pull'):
        with self.assertRaises(ValueError) as caught:
            self.pull(purpose)
        self.assertEqual(str(caught.exception), message)
        self.assertNotIn(self.plain[purpose], repr(caught.exception))

    def test_healthy_key_released_for_each_purpose_only(self):
        for purpose, char in (('chat', 'a'), ('video', 'b')):
            self.assertEqual(self.pull(purpose), {'api_key': self.plain[purpose], 'key_hash': char * 64})

    def test_existing_payer_stop_wins_over_healthy_keys_for_both_purposes(self):
        self.conn.execute("insert into atum_private.hermes_payer_stops values (%s,'synthetic_stop')", (self.owner,))
        for purpose in ('chat', 'video'):
            self.refused(purpose, 'model key unavailable')

    def test_another_payers_stop_does_not_refuse(self):
        self.conn.execute("insert into atum_private.hermes_payer_stops values (%s,'synthetic_stop')", (self.other,))
        self.assertEqual(self.pull('chat')['api_key'], self.plain['chat'])

    def test_changes_while_custody_is_open_release_nothing(self):
        changes = {
            'payer_stop': ("insert into atum_private.hermes_payer_stops values (%s,'synthetic_stop')", 'owner'),
            'provider_disabled': ("update atum_private.hermes_usage_keys set state=state||'{\"provider_disabled\":true}' where payer=%s", 'owner'),
            'disable_reason': ("update atum_private.hermes_usage_keys set state=state||'{\"disable_reason\":\"wallet_empty\"}' where payer=%s", 'owner'),
            'applied_rev_unconfirmed': ("update atum_private.hermes_usage_keys set state=state||'{\"applied_rev\":-1}' where payer=%s", 'owner'),
            'final': ("update atum_private.hermes_usage_keys set state=state||'{\"final\":true}' where payer=%s", 'owner'),
            'resealed': ("update atum_private.hermes_usage_keys set sealed_key='v1.x.y.z' where payer=%s", 'owner'),
        }
        for purpose in ('chat', 'video'):
            for name, (sql, _) in changes.items():
                with self.subTest(purpose=purpose, change=name):
                    self.reset_keys()
                    self.hook = [(sql, (self.owner,))]
                    self.refused(purpose)

    def test_rotation_while_custody_is_open_releases_nothing(self):
        for purpose, old, new in (('chat', 'a', 'c'), ('video', 'b', 'd')):
            with self.subTest(purpose=purpose):
                self.reset_keys()
                sealed = self.custody.seal('sk-or-' + 'n' * 32, self.owner, new * 64)
                self.hook = [("update atum_private.hermes_usage_keys set state=state||'{\"final\":true}' where key_hash=%s", (old * 64,)),
                             ("insert into atum_private.hermes_usage_keys values (%s,%s,%s,'owner',%s,%s,%s::jsonb)",
                              (new * 64, self.owner, self.agent, purpose, sealed, HEALTHY))]
                self.refused(purpose)

    def test_binding_denied_while_custody_is_open_releases_nothing(self):
        self.hook = [('update atum_private.s1_binding_allowed set allowed=false', ())]
        self.refused('chat', 'binding denied')

    def test_purpose_and_company_audience_isolation(self):
        self.conn.execute("delete from atum_private.hermes_usage_keys where purpose='video'")
        self.refused('video', 'model key unavailable')
        # A company payer's key for a different agent is never released to this agent.
        company, specialist = str(uuid.uuid4()), str(uuid.uuid4())
        self.insert('e' * 64, company, specialist, 'company', 'chat', 'sk-or-' + 'e' * 32)
        self.binding.update(owner=company)
        self.refused('chat', 'model key unavailable')
        self.binding.update(agent=specialist)
        self.assertEqual(self.pull('chat')['key_hash'], 'e' * 64)
        self.conn.execute("insert into atum_private.hermes_payer_stops values (%s,'synthetic_stop')", (company,))
        self.refused('chat', 'model key unavailable')

    def reset_keys(self):
        self.hook = None
        reset_fixture(self.conn)
        for purpose, char in (('chat', 'a'), ('video', 'b')):
            self.insert(char * 64, self.owner, self.agent, 'owner', purpose, self.plain[purpose])


if __name__ == '__main__':
    unittest.main()
