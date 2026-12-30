#!/usr/bin/env python3
"""Two-session expiry proof using test-owner-model-timeout-native.py's psql pattern."""
import json
import os
import subprocess
import sys
import time

if os.environ.get('PGHOST') != '127.0.0.1' or os.environ.get('PGDATABASE') != 'postgres':
    raise SystemExit('requires disposable postgres on localhost')
args = [sys.argv[1], '-XAtq', '-v', 'ON_ERROR_STOP=1']


def execute(sql):
    return subprocess.check_output(args, input=sql, text=True).strip()


owner = execute("select atum.matrix_resolve_principal('https://expiry.test/','expiry-owner')->>'principal'")
main = execute(f"select atum.matrix_assign_agent('{owner}','https://expiry.test/','expiry-main','@expiry-main:expiry.test')")
request = execute('select gen_random_uuid()')
creation = json.loads(execute(f"select atum.matrix_agent_create_begin('{owner}','{request}','Expiry target',false)"))
execute(f"select atum.matrix_agent_create_finish('{owner}','{request}','https://expiry.test/','expiry-target','@{creation['username']}:expiry.test')")
target = execute(f"select agent from atum_private.matrix_agent_create_requests where owner='{owner}' and request='{request}'")
for mode in ('owner', 'proposal', 'target'):
    proposal = execute(f"""insert into atum_private.agent_management_proposals
      (owner,owner_kind,requester,visibility,operation,intent,request_id,created_at,expires_at)
      values('{owner}','person','{owner}','requester','propose_retire',
      '{{"target":"{target}","expectedDefinitionRevision":0,"expectedIdentityRevision":1}}',gen_random_uuid(),statement_timestamp()-interval '24 hours'+interval '2 seconds',
      statement_timestamp()+interval '2 seconds') returning id""")
    execute(f"""insert into atum_private.agent_management_origins(person,owner,agent,proposal_id)
      values('{owner}','{owner}','{main}','{proposal}')""")
    blocker = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
    worker = None
    try:
        lock = (f"select pg_advisory_xact_lock(hashtextextended('matrix-agent-create:{owner}',146))"
                if mode == 'owner' else
                f"select id from atum_private.agent_management_proposals where id='{proposal}' for update"
                if mode == 'proposal' else
                f"select id from atum.assistants where principal='{target}' for update")
        blocker.stdin.write(f"begin; {lock};\n\\echo LOCKED\n")
        blocker.stdin.flush()
        while blocker.stdout.readline().strip() != 'LOCKED':
            if blocker.poll() is not None:
                raise AssertionError('lock holder died')
        worker = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True,
                                  env={**os.environ, 'PGAPPNAME': 'o1-confirm-expiry'})
        worker.stdin.write(f"select atum_private.agent_management_confirm('{owner}','{proposal}');\n")
        worker.stdin.close()
        deadline = time.monotonic() + 1.5
        while execute("select exists(select 1 from pg_stat_activity where application_name='o1-confirm-expiry' and wait_event_type='Lock')") != 't':
            assert time.monotonic() < deadline, 'confirmation did not wait before expiry'
            time.sleep(0.01)
        assert execute(f"select expires_at>clock_timestamp() from atum_private.agent_management_proposals where id='{proposal}'") == 't'
        execute(f"select pg_sleep(greatest(0,extract(epoch from expires_at-clock_timestamp()))+0.1) from atum_private.agent_management_proposals where id='{proposal}'")
        blocker.stdin.write('rollback;\n\\q\n')
        blocker.stdin.flush()
        blocker.wait(timeout=10)
        worker.wait(timeout=10)
        assert worker.returncode == 0, worker.stderr.read()
        assert worker.stdout.read().strip() == '{"error": "expired"}'
        assert execute(f"select state from atum_private.agent_management_proposals where id='{proposal}'") == 'expired'
        assert execute(f"select count(*) from atum_private.agent_management_actions where proposal_id='{proposal}'") == '0'
        assert execute(f"select status from atum.assistants where principal='{target}'") == 'active'
        print(f'OWNER_MODEL_CONFIRM_EXPIRY_NATIVE_OK mode={mode} assertions=6')
    finally:
        for process in (worker, blocker):
            if process is not None and process.poll() is None:
                process.terminate()
                process.wait(timeout=10)

# A fresh card over the same target and origin must really retire it. This
# verifies the expired cases did not merely hit an invalid retirement fixture.
proposal = execute(f"""insert into atum_private.agent_management_proposals
  (owner,owner_kind,requester,visibility,operation,intent,request_id,created_at,expires_at)
  values('{owner}','person','{owner}','requester','propose_retire',
  '{{"target":"{target}","expectedDefinitionRevision":0,"expectedIdentityRevision":1}}',
  gen_random_uuid(),statement_timestamp(),statement_timestamp()+interval '24 hours') returning id""")
execute(f"insert into atum_private.agent_management_origins(person,owner,agent,proposal_id) values('{owner}','{owner}','{main}','{proposal}')")
assert json.loads(execute(f"select atum_private.agent_management_confirm('{owner}','{proposal}')"))['status'] == 'retired'
assert execute(f"select status from atum.assistants where principal='{target}'") == 'retired'
print('OWNER_MODEL_CONFIRM_EXPIRY_NATIVE_OK mode=valid-control assertions=2')
