"""Two real SQL sessions racing a Work withdrawal, on a disposable native cluster only.

Each case copies the migrated database, commits the 0676 suite's own fixture up to
its first admitted turn, and then holds one session open inside its transaction
until the other is seen waiting on a lock. Nothing depends on timing: a second
session that does not wait fails the case.

Usage: python3 scripts/scoped-work-withdrawal-race-check.py
Connection: PGHOST/PGPORT/PGUSER/PGDATABASE, defaulting to the generic pgTAP cluster.
"""
import json
import os
from pathlib import Path
import subprocess
import time
from uuid import uuid4

root = Path(__file__).resolve().parents[1]
os.environ.setdefault('PGHOST', '127.0.0.1')
os.environ.setdefault('PGPORT', os.environ.get('ATUM_NATIVE_PGTAP_PORT', '55543'))
os.environ.setdefault('PGUSER', 'postgres')
base = os.environ.get('PGDATABASE', 'postgres')
copy = 'scoped_work_race_' + uuid4().hex
psql = [os.environ.get('PSQL', '/opt/homebrew/opt/postgresql@17/bin/psql'), '-X', '-q', '-At', '-v', 'ON_ERROR_STOP=1']


def query(sql, db=copy):
    return subprocess.check_output(psql + ['-d', db], input=sql, text=True, cwd=root).strip()


if not __debug__ or base != 'postgres' or not (os.environ['PGHOST'] == '127.0.0.1' or os.environ['PGHOST'].startswith('/')):
    raise SystemExit('use unoptimized Python and the local disposable postgres database')
data = Path(query('show data_directory;', base))
if data.name != 'data' or not data.parent.name.startswith('atum-generic-pgtap.'):
    raise SystemExit('disposable database required')
assert query("select to_regprocedure('atum.scoped_work_stop_route(text,text,text,text,uuid)') is not null;", base) == 't', \
    '0687 is not installed'

suite = (root / 'supabase/tests/0676_company_base_macs.test.sql').read_text(encoding='utf-8')
cut = "select to_regprocedure('atum.scoped_work_route(text,text,text,text,uuid,text,text)') is not null as scoped_relay \\gset\n"
assert suite.count(cut) == 1, '0676 suite predecessor drift'
# The same enrolled Mac, publication, plan and consent as the 0681 fixture, committed.
seed = suite.split(cut)[0].replace('\\ir fixtures/', '\\ir supabase/tests/fixtures/') + r"""
insert into atum_private.device_service_work_t3_mcp(device_service_id,connect_url,sealed_credential,key_version,expires_at_ms)
  values (:'mac_owner','https://base1.atumplatform.com/mcp',:'sealed_cred_1',1,
          (extract(epoch from clock_timestamp())*1000)::bigint + 600000);
insert into atum_private.work_subscription_facts(device_service_id,provider,state,observed_ms,models)
  values (:'mac_owner','codex','connected',(extract(epoch from clock_timestamp())*1000)::bigint,
          '[{"id":"sol","displayName":"Sol"}]'::jsonb);
select atum.device_service_work_heartbeat(:'owner_id',jsonb_build_object('operation','work_heartbeat',
  'deviceServiceId',:'mac_owner','accountId',:'owner_id','routeEpoch',1,'tunnelState','online'));
insert into atum_private.work_account_consents(owner,state,revision,granted_at)
  values (:'owner_id','on',1,clock_timestamp());
select atum.company_base_mac_grant_mint(:'comp_a',:'agent_a',:'room_inc_a',1,
  'codex:sol',:'inp_dig_1',:'tok_dig_1',60,:'turn_id')->>'grantId' as scoped_grant \gset
select 'FENCE:' || jsonb_build_object('owner',:'owner_id','company',:'comp_a','agent',:'agent_a',
  'roomInc',:'room_inc_a','mac',:'mac_owner','room',:'room','turn',:'turn_id','grant',:'scoped_grant',
  'token',:'tok_dig_1','input',:'inp_dig_1','source',(
    select jsonb_build_object('channelId',ch.id,'memberPrincipal',a.member,'admissionGeneration',a.generation,
      'channelGeneration',ch.generation,'threadRootEventId','$base','readersProved',true,'originServerTs',0)
    from atum_private.company_channels ch join atum_private.company_channel_admissions a on a.channel=ch.id
    where ch.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.owner')::uuid))::text;
commit;
"""


def fresh():
    """A committed copy of the fixture with a minted grant that is still valid."""
    for setting in query("select unnest(s.setconfig) from pg_db_role_setting s join pg_database d on d.oid=s.setdatabase "
                         "where d.datname=current_database() and s.setrole=0;", base).splitlines():
        name, value = setting.split('=', 1)
        query(f"alter database {copy} set {name} = '{value}';", base)
    out = subprocess.check_output(psql + ['-d', copy, '-f', '-'], input=seed, text=True, cwd=root)
    return json.loads(next(line[6:] for line in out.splitlines() if line.startswith('FENCE:')))


def session(name, sql):
    env = dict(os.environ, PGAPPNAME=name)
    child = subprocess.Popen(psql + ['-d', copy], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, cwd=root, env=env)
    child.stdin.write(sql + '\n')
    child.stdin.flush()
    return child


def wait_until(condition, what):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        if query(f"select exists (select 1 from pg_stat_activity where datname=current_database() and {condition});") == 't':
            return
        time.sleep(0.05)
    raise AssertionError(what)


def race(first, second):
    """Run `first` and keep its transaction open until `second` is waiting on a lock."""
    a = session('fence_first', f"begin;\n{first}\nset application_name='fence_first_done';")
    wait_until("application_name='fence_first_done' and state='idle in transaction'", 'first session did not finish its step')
    b = session('fence_second', second)
    b.stdin.close()
    wait_until("application_name='fence_second' and wait_event_type='Lock'", 'second session did not wait for the first')
    a.stdin.write('commit;\n')
    a.stdin.close()
    first_out, second_out = a.stdout.read().strip(), b.stdout.read().strip()
    assert a.wait() == 0, first_out
    b.wait()
    return first_out, second_out


def run(case):
    f = fresh()
    cred, digest = 'd0-company-runtime', 'a' * 64
    turn_args = f"'{cred}','{f['room']}','$base1'"
    sql = {
        'redeem': f"select atum.company_base_mac_grant_redeem('{f['token']}','{f['company']}','{f['agent']}','{f['roomInc']}',"
                  f"1,'{f['mac']}',1,'codex:sol','{f['input']}')->>'error';",
        'bind': f"select atum.scoped_work_route({turn_args},'{digest}','{f['grant']}','thread-a','run-a')->>'runId';",
        'off': f"select atum.device_service_work_account_consent_revoke('{f['owner']}',"
               "'{\"operation\":\"work_account_consent_revoke\"}'::jsonb)->>'revision';",
        'settle': f"select atum.company_turn({turn_args},null,'settle',"
                  f"'{{\"capabilityDigest\":\"{digest}\",\"answered\":true}}'::jsonb)->>'publication';",
        'clear': f"select atum.company_base_mac_clear('{f['owner']}','{f['company']}',1)->>'ok';",
        'stop': f"select atum.scoped_work_stop_route({turn_args},'{digest}','{f['grant']}')->>'runId';",
        'revoke': f"select atum.company_base_mac_grant_revoke('{f['company']}')->>'cancelledInflightCount';",
    }

    def check(index):
        request = json.dumps({'capabilityDigest': digest, 'kind': 'reply', 'chunkIndex': index, 'chunkCount': 2,
                              'payloadDigest': str(index + 1) * 64})
        return (f"select r->>'kind' || ':' || (r#>>'{{receipt,state}}') || ':' || coalesce(r#>>'{{route,runId}}','-') "
                f"from atum.scoped_work_reply_check({turn_args},'{json.dumps(f['source'])}'::jsonb,'{request}'::jsonb) r;")

    def grant():
        return query("select state || '|' || coalesce(revoke_reason,'-') || '|' || coalesce(work_run,'-') "
                     f"from atum_private.company_base_mac_grants where grant_id='{f['grant']}';")

    def turn():
        return query("select state || '|' || disposition || '|' || coalesce(notice_kind,'-') "
                     f"from atum_private.company_turns where id='{f['turn']}';")

    def withdrawn():
        return query(f"select jsonb_path_query_array(atum.scoped_work_withdrawn_targets('{f['owner']}',null,2),"
                     "'$.targets[*].runId')::text;")

    def cleared():
        return query(f"select jsonb_path_query_array(atum.scoped_work_cleared_targets('{f['company']}',1),"
                     "'$.targets[*].runId')::text;")

    def expect(actual, wanted):
        assert actual == wanted, f'{case}: {actual!r} is not {wanted!r}'

    if case == 'redeem_then_off':
        expect(race(sql['redeem'], sql['off']), ('', '2'))
        expect(grant(), 'redeemed|work_account_off:2|-')
        expect(turn(), 'closing|notice|interrupted')
    elif case == 'off_then_redeem':
        expect(race(sql['off'], sql['redeem']), ('2', 'grant_revoked'))
        expect(grant(), 'revoked|work_account_off:2|-')
    elif case == 'bind_then_off':
        query(sql['redeem'])
        expect(race(sql['bind'], sql['off']), ('run-a', '2'))
        expect(grant(), 'redeemed|work_account_off:2|run-a')
        expect(turn(), 'closing|notice|interrupted')
        expect(withdrawn(), '["run-a"]')
    elif case == 'off_then_bind':
        query(sql['redeem'])
        first, second = race(sql['off'], sql['bind'])
        assert first == '2' and 'matrix_denied' in second, (case, first, second)
        expect(grant(), 'redeemed|work_account_off:2|-')
        expect(withdrawn(), '[]')
    elif case == 'settle_then_off':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['settle'], sql['off']), ('reply', '2'))
        expect(turn(), 'settled|cancelled|-')
        expect(query(check(0)), 'blocked:closed:-')
        expect(withdrawn(), '["run-a"]')
    elif case == 'check_then_off':
        query(sql['redeem'] + sql['bind'] + sql['settle'])
        expect(race(check(0), sql['off']), ('scoped:checked:run-a', '2'))
        expect(turn(), 'settled|cancelled|-')
        expect(query(check(1)), 'blocked:closed:-')
    elif case == 'off_then_check':
        query(sql['redeem'] + sql['bind'] + sql['settle'])
        expect(race(sql['off'], check(0)), ('2', 'blocked:closed:-'))
        expect(turn(), 'settled|cancelled|-')
    elif case == 'clear_then_off':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['clear'], sql['off']), ('true', '2'))
        expect(grant(), 'redeemed|manual_clear|run-a')
        expect(turn(), 'closing|cancelled|-')
        expect((cleared(), withdrawn()), ('["run-a"]', '[]'))
    elif case == 'off_then_clear':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['off'], sql['clear']), ('2', 'true'))
        expect(grant(), 'redeemed|work_account_off:2|run-a')
        expect(turn(), 'closing|cancelled|-')
        expect((cleared(), withdrawn()), ('[]', '["run-a"]'))
    elif case == 'stop_then_off':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['stop'], sql['off']), ('run-a', '2'))
        expect(grant(), 'redeemed|work_account_off:2|run-a')
        expect(turn(), 'closing|notice|interrupted')
        expect(withdrawn(), '["run-a"]')
    elif case == 'off_then_stop':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['off'], sql['stop']), ('2', 'run-a'))
        expect(grant(), 'redeemed|work_account_off:2|run-a')
        expect(withdrawn(), '["run-a"]')
    elif case == 'revoke_then_off':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['revoke'], sql['off']), ('1', '2'))
        expect(grant(), 'redeemed|manual_revoke|run-a')
        expect(turn(), 'closing|notice|interrupted')
        expect(withdrawn(), '[]')
    elif case == 'off_then_revoke':
        query(sql['redeem'] + sql['bind'])
        expect(race(sql['off'], sql['revoke']), ('2', '0'))
        expect(grant(), 'redeemed|work_account_off:2|run-a')
        expect(withdrawn(), '["run-a"]')
    expect(query(f"select count(*) from atum_private.company_turn_calls where reservation='{f['turn']}';"), '0')


cases = ['redeem_then_off', 'off_then_redeem', 'bind_then_off', 'off_then_bind', 'settle_then_off',
         'check_then_off', 'off_then_check', 'clear_then_off', 'off_then_clear',
         'stop_then_off', 'off_then_stop', 'revoke_then_off', 'off_then_revoke']
chosen = os.environ.get('ATUM_SCOPED_WORK_RACE_CASES', ','.join(cases)).split(',')
if not set(chosen).issubset(cases):
    raise SystemExit('unknown race case')
for name in chosen:
    query(f'create database {copy} template postgres;', base)
    try:
        run(name)
        print(f'SCOPED_WORK_RACE_CASE_OK {name}')
    finally:
        query(f'drop database {copy} with (force);', base)
print(f'SCOPED_WORK_WITHDRAWAL_RACE_OK two_sessions=2 cases={len(chosen)}')
