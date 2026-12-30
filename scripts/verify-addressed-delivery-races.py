#!/usr/bin/env python3
"""Exercise S2 transaction races against an explicitly selected disposable DB.

CI: ATUM_TEST_DATABASE_URL=... python3 scripts/verify-addressed-delivery-races.py
Local schema-only scratch: --container supabase_db_atum-chat --database atum_s2_5ce3
No model calls. Random fixture identities are removed in finally.
"""
import argparse
import json
import os
import subprocess
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--container')
parser.add_argument('--database')
args = parser.parse_args()
if args.container:
    if not args.database or args.database == 'postgres':
        parser.error('container mode requires a named scratch database, not postgres')
    command = ['docker', 'exec', '-i', args.container, 'psql', '-U', 'supabase_admin', '-d', args.database]
else:
    url = os.environ.get('ATUM_TEST_DATABASE_URL')
    if not url:
        parser.error('set ATUM_TEST_DATABASE_URL to a disposable integration database')
    command = ['psql', url]
command += ['-XqAt', '-v', 'ON_ERROR_STOP=1']


def query(sql):
    result = subprocess.run(command, input=sql, text=True, capture_output=True, timeout=20)
    if result.returncode:
        raise AssertionError(result.stderr)
    return result.stdout.strip()


def process(sql):
    proc = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    proc.stdin.write(sql + '\n')
    proc.stdin.flush()
    return proc


def held(sql):
    proc = process('begin; set local statement_timeout=\'15s\'; ' + sql + '\n\\echo HELD')
    while (line := proc.stdout.readline()):
        if line.strip() == 'HELD':
            return proc
    raise AssertionError(proc.stderr.read())


def finish(proc, sql=''):
    out, err = proc.communicate(sql + '\n\\q\n', timeout=20)
    if proc.returncode:
        raise AssertionError(err)
    return out.strip()


def wait_blocked(name):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if query(f"select count(*) from pg_stat_activity where application_name='{name}' and wait_event_type='Lock';") == '1':
            return
        time.sleep(.02)
    raise AssertionError('expected a real database lock wait for ' + name)


owner, peer, room, assistant = [str(uuid.uuid4()) for _ in range(4)]
carrier = json.dumps({'contract': 'atum.addressed-mentions/1', 'targets': [
    {'target': {'type': 'assistant', 'id': assistant}, 'revision': 1, 'start_offset': 0, 'end_offset': 6}]})


def enqueue(source):
    return f"select atum.desktop_enqueue_addressed_message('{owner}','{room}','{source}','@Alpha help','en','{carrier}'::jsonb,null)->>'replayed';"


def job(source):
    return json.loads(query(f"select row_to_json(j) from atum.addressed_turn_jobs j where source_message_id='{source}';"))


def claim():
    query(f"select count(*) from atum.claim_addressed_turn_jobs('{owner}',1,150);")


def persist(j):
    return f"select atum.persist_addressed_turn_reply('{j['id']}','{j['lease_token']}','{uuid.uuid4()}','answer');"


running = []
try:
    query(f"""
    insert into auth.users(id,email) values ('{owner}','{owner}@example.test'),('{peer}','{peer}@example.test');
    insert into atum.handles(user_id,handle,display_name) values ('{owner}','s2-{owner[:8]}','Owner'),('{peer}','s2-{peer[:8]}','Peer');
    insert into atum.account_memberships(user_id,status,email_verified) values ('{owner}','active',true);
    insert into atum.conversations(id,user_id) values ('{room}','{owner}');
    insert into atum.conversation_participants(conversation_id,participant_type,user_id) values ('{room}','user','{owner}'),('{room}','user','{peer}');
    insert into atum.assistants(id,owner_user_id,display_name,is_default) values ('{assistant}','{owner}','Alpha',false);
    """)
    # Lost send response: the second transaction waits, then replays one source/job.
    source = str(uuid.uuid4())
    first = held(enqueue(source)); running.append(first)
    second = process("set application_name='s2-duplicate'; " + enqueue(source)); running.append(second)
    wait_blocked('s2-duplicate')
    finish(first, 'commit;')
    assert finish(second) == 'true'
    assert query(f"select count(*) from atum.addressed_turn_jobs where source_message_id='{source}';") == '1'
    query(f"update atum.messages set recalled_at=now() where id='{source}';")
    print('PASS concurrent duplicate send replays one job')

    # Revoke must not scan past an uncommitted source and let unblock revive it.
    source = str(uuid.uuid4())
    first = held(enqueue(source)); running.append(first)
    second = process(f"set application_name='s2-block'; insert into atum.blocks(blocker_user_id,blocked_user_id) values ('{owner}','{peer}');"); running.append(second)
    wait_blocked('s2-block')
    finish(first, 'commit;'); finish(second)
    query(f"delete from atum.blocks where blocker_user_id='{owner}' and blocked_user_id='{peer}';")
    assert job(source)['status'] == 'dead_lettered'
    print('PASS concurrent enqueue/block then unblock remains revoked')

    # A response waiting behind a source edit cannot persist after the edit commits.
    source = str(uuid.uuid4()); query(enqueue(source)); claim(); current = job(source)
    first = held(f"update atum.messages set content='edited',version=version+1 where id='{source}';"); running.append(first)
    second = process("set application_name='s2-edit'; " + persist(current)); running.append(second)
    wait_blocked('s2-edit')
    finish(first, 'commit;'); finish(second)
    assert job(source)['status'] == 'dead_lettered'
    assert query(f"select count(*) from atum.messages where metadata->>'addressed_job_id'='{current['id']}';") == '0'
    print('PASS edit racing completion prevents late reply')

    # Lease validation must use wall time after a lock wait, not transaction now().
    source = str(uuid.uuid4()); query(enqueue(source)); claim(); current = job(source)
    query(f"update atum.addressed_turn_jobs set lease_expires_at=clock_timestamp()+interval '1 second' where id='{current['id']}';")
    first = held(f"select id from atum.messages where id='{source}' for update;"); running.append(first)
    second = process("set application_name='s2-lease'; " + persist(current)); running.append(second)
    wait_blocked('s2-lease')
    time.sleep(1.1)
    finish(first, 'commit;')
    assert finish(second) == ''
    assert job(source)['terminal_reply_id'] is None
    print('PASS lease expiring during lock wait fences completion')
finally:
    for proc in running:
        if proc.poll() is None:
            proc.kill(); proc.communicate()
    query(f"delete from atum.conversations where id='{room}'; delete from atum.account_memberships where user_id='{owner}'; delete from auth.users where id in ('{owner}','{peer}');")
