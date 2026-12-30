"""Foreground, disposable-PG-only races using the real 0444 admission fixtures."""
import json
import os
from pathlib import Path
import subprocess
import time
import uuid

PSQL = [os.environ.get('PG_BIN', '/opt/homebrew/opt/postgresql@17/bin')+'/psql',
        '-X', '-qAt', '-h', '127.0.0.1', '-p', os.environ.get('ATUM_CLOUD_TEST_PORT','55438'),
        '-d', 'postgres', '-v', 'ON_ERROR_STOP=1']

def sql(body):
    r = subprocess.run(PSQL, input=body, text=True, capture_output=True, timeout=30)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()

def literal(value):
    return "'" + str(value).replace("'", "''") + "'"

assert os.environ.get('ATUM_CLOUD_TEST_ONLY') == '0444_company_agent_native_requeue'
for scope, key, digit in [('native','c323','3'),('private','t5','7')]:
    # Fixtures remain transactional in pgTAP. Here commit only their admission
    # prefix to make it visible to independent connections in the disposable DB.
    fixture = Path(f'supabase/tests/0444_company_agent_{scope}_requeue.test.sql').read_text().split('savepoint none_case;')[0]
    # Each fixture owns the manager singleton. Prior-scope rows are irrelevant
    # after its assertions; reset only that fixture singleton in this disposable DB.
    if scope == 'private':
        fixture = fixture.replace('begin;', 'begin; delete from atum_private.company_channel_manager;', 1)
    seed = fixture + f"""
select pg_temp.rq(pg_temp.rq_body('close','none'));
select jsonb_build_object('controller',current_setting('{key}.controller'),
 'executor',current_setting('{key}.executor'),'native',current_setting('rq.native')::jsonb,
 'request',pg_temp.rq_body('requeue','none'));
commit;
"""
    f = json.loads(sql(seed).splitlines()[-1])
    task = f['native']['taskId']
    args = ','.join(map(literal,[f['controller'],digit*64,f['executor']]))
    body = f['request']
    other = dict(body, requestId=str(uuid.uuid4()))
    def recover(b):
        return f'select atum.company_agent_native_recovery({args},{literal(json.dumps(b))}::jsonb);'
    native = f"select atum.company_agent_native_dispatch({args},{literal(task)},{literal(f['native']['lease']['holderId'])});"
    # Hold the run row, then start all four clients; verify actual lock waits
    # before releasing. This is a real inter-session race, not serial mocks.
    blocker = subprocess.Popen(PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    blocker.stdin.write(f"begin; select 1 from atum_private.company_ai_runs where task={literal(task)} for update;\n")
    blocker.stdin.flush()
    assert blocker.stdout.readline().strip() == '1'
    clients = []
    for name, stmt in [('same',recover(body)),('duplicate',recover(body)),('other',recover(other)),('native',native)]:
        p = subprocess.Popen(PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        p.stdin.write(f"set application_name='rq-race-{name}'; set statement_timeout='10s'; {stmt}\n")
        p.stdin.close()
        clients.append(p)
    try:
        deadline = time.monotonic()+8
        while int(sql("select count(*) from pg_stat_activity where application_name like 'rq-race-%' and wait_event_type='Lock';")) < 4:
            assert time.monotonic() < deadline, 'clients did not reach the locked boundary'
            time.sleep(.02)
        blocker.stdin.write('commit;\n'); blocker.stdin.close()
        blocker.wait(timeout=10)
        outputs = []
        for index, p in enumerate(clients):
            p.wait(timeout=15)
            out, err = p.stdout.read(), p.stderr.read()
            assert p.returncode == 0 or 'company_agent_home_fenced' in err or (index == 3 and 'matrix_denied' in err), err
            outputs.append(out)
        # One recovery wins; same request is replayable, differing old-term
        # request is fenced. /native returns the single current authority.
        replay = json.loads(sql(recover(body if outputs[0] else other)))
        assert replay['attempt'] == 1 and replay['state'] == 'dispatched'
        assert sql(f"select count(*) from atum_private.company_funding_reservations where task={literal(task)};") == '2'
        assert sql(f"select count(*) from atum_private.company_funding_reservations f join ledger.holds h on h.id=f.hold where f.task={literal(task)} and h.state='open';") == '1'
        current = json.loads(sql(native))
        assert current['modelToken'] == replay['dispatch']['modelToken']
        assert all(current['lease'][k] == replay['dispatch']['lease'][k]
                   for k in ('homeId','holderId','leaseToken','leaseGeneration'))
        print(f'COMPANY_RECOVERY_CONTENTION_OK scope={scope} clients=4 funded_attempts=2 open_task_holds=1', flush=True)
        # Deterministic late callback: recovery has advanced the attempt while
        # holding its transaction open; the old completion must wait, then fence.
        next_body = dict(body, requestId=str(uuid.uuid4()),
                         leaseToken=replay['dispatch']['lease']['leaseToken'],
                         leaseGeneration=replay['dispatch']['lease']['leaseGeneration'])
        sql(recover(dict(next_body, operation='close')))
        next_body['requestId'] = str(uuid.uuid4())
        blocker = subprocess.Popen(PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        blocker.stdin.write('begin; '+recover(next_body)+'\n'); blocker.stdin.flush()
        second = json.loads(blocker.stdout.readline())
        assert second['attempt'] == 2
        snapshot_query = f"select jsonb_build_object('run',(select to_jsonb(r) from atum_private.company_ai_runs r where task={literal(task)}),'operations',(select count(*) from ledger.operations));"
        blocker.stdin.write(snapshot_query+'\n'); blocker.stdin.flush()
        recovered_snapshot = blocker.stdout.readline().strip()
        callback = dict(schemaVersion=1, taskId=task, nativeAttempt=1, outcome='uncertain')
        if scope == 'native':
            callback.update(operation='complete', invocationId=f['native']['invocationId'], usage={'computeSeconds':0})
            statement = f"select atum.company_ai_invocation({args},{literal(json.dumps(callback))}::jsonb);"
        else:
            callback.update(requestId=str(uuid.uuid4()), computeSeconds=0)
            statement = f"select atum.company_private_cos_controller({args},'receipt',{literal(json.dumps(callback))}::jsonb);"
        late = subprocess.Popen(PSQL, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        clients.append(late)
        late.stdin.write("set application_name='rq-late'; set statement_timeout='10s'; "+statement+'\n'); late.stdin.close()
        deadline = time.monotonic()+8
        while sql("select count(*) from pg_stat_activity where application_name='rq-late' and wait_event_type='Lock';") != '1':
            assert time.monotonic() < deadline, 'late callback did not block on recovery'
            time.sleep(.02)
        blocker.stdin.write('commit;\n'); blocker.stdin.close(); blocker.wait(timeout=10)
        late.wait(timeout=10)
        assert late.returncode != 0 and 'company_agent_home_fenced' in late.stderr.read()
        assert sql(snapshot_query) == recovered_snapshot, 'late callback changed run/ledger'
        assert sql(f"select recovery_attempt from atum_private.company_agent_native_tasks where task={literal(task)};") == '2'
        assert sql(f"select state from atum_private.company_ai_runs where task={literal(task)};") == 'dispatched'
        assert sql(f"select count(*) from atum_private.company_funding_reservations f join ledger.holds h on h.id=f.hold where f.task={literal(task)} and h.state='open';") == '1'
        print(f'COMPANY_LATE_CALLBACK_RACE_OK scope={scope} attempt=2 stale=1', flush=True)
        env = dict(os.environ, ATUM_CALLBACK_SCOPE=scope, ATUM_CALLBACK_FIXTURE=json.dumps(f), ATUM_CALLBACK_ATTEMPT='2')
        subprocess.run(['node', '--experimental-strip-types', 'scripts/sql/company-native-callback-http.ts'],
                       env=env, check=True, timeout=30)
    finally:
        for p in [blocker]+clients:
            if p.poll() is None:
                p.kill(); p.wait()
