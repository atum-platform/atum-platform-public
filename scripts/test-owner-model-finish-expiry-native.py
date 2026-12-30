#!/usr/bin/env python3
"""Retain the reviewer's paid identity-lock expiry reproduction on disposable PG17."""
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


issuer = 'https://finish-expiry.test/'
owner = execute(f"select atum.matrix_resolve_principal('{issuer}','owner')->>'principal'")
execute(f"select atum.matrix_assign_agent('{owner}','{issuer}','main','@main:finish-expiry.test')")
filler_request = execute('select gen_random_uuid()')
filler = json.loads(execute(f"select atum.matrix_agent_create_begin('{owner}','{filler_request}','Fill free place',false)"))
execute(f"select atum.matrix_agent_create_finish('{owner}','{filler_request}','{issuer}','filler','@{filler['username']}:finish-expiry.test')")
definition = json.dumps({'schema_version': 1, 'soul': 'Expiry proof',
                         'model_alias': 'nguyet-thuc', 'reasoning': None, 'skills': []})
# Match the reviewer's test-only activation. Restore the shipped OFF constraint
# before the harness continues to reversal/reapply checks.
execute("""alter table atum_private.agent_management_policy
    drop constraint agent_management_policy_charging_enabled_check;
    update atum_private.agent_management_policy set charging_enabled=true;""")
try:
    for entry_index, entry in enumerate(('matrix_agent_create_finish', 'agent_management_create_finish')):
        for mode in ('expired', 'valid-control'):
            key = f'{entry}-{mode}'
            execute(f"select ledger.grant_promo('{owner}',60000000000,'test-wallet','{key}')")
            request = execute('select gen_random_uuid()')
            creation = json.loads(execute(f"select atum.matrix_agent_create_begin('{owner}','{request}','Delayed {entry_index} {mode}',true)"))
            lifetime = '2 seconds' if mode == 'expired' else '24 hours'
            execute(f"""insert into atum_private.agent_management_creates(owner,request_id,definition)
                values('{owner}','{request}','{definition}');
                insert into atum_private.agent_management_proposals
                (owner,owner_kind,requester,visibility,operation,intent,quote,request_id,created_at,expires_at)
                values('{owner}','person','{owner}','requester','create','{{}}',
                '{{"amountMicroProtons":60000000000,"periodDays":30,"policyVersion":"0314/1","renews":true}}',
                '{request}',statement_timestamp(),statement_timestamp()+interval '24 hours');
                insert into atum_private.agent_management_actions
                (owner,request_id,proposal_id,quote,definition_digest,confirmed_by,confirmed_at,expires_at)
                select owner,request_id,id,quote,encode(extensions.digest('{definition}'::jsonb::text,'sha256'),'hex'),
                owner,statement_timestamp()-interval '24 hours'+interval '{lifetime}',
                statement_timestamp()+interval '{lifetime}'
                from atum_private.agent_management_proposals where request_id='{request}';
                update atum_private.agent_management_proposals set state='consumed' where request_id='{request}';""")
            before = execute(f"""select jsonb_build_array(
                (select count(*) from atum.assistants where owner_principal='{owner}'),
                (select count(*) from ledger.operations), (select count(*) from ledger.pgledger_entries))""")
            finish = f"select atum.{entry}('{owner}','{request}','{issuer}','{key}','@{creation['username']}:finish-expiry.test')"
            blocker = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       stderr=subprocess.PIPE, text=True)
            worker = None
            try:
                blocker.stdin.write(f"""begin; select pg_advisory_xact_lock(hashtextextended(
                    jsonb_build_array('{issuer}'::text,'{key}'::text)::text,132));
\\echo LOCKED
""")
                blocker.stdin.flush()
                while blocker.stdout.readline().strip() != 'LOCKED':
                    assert blocker.poll() is None, 'lock holder died'
                worker = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE, text=True,
                                          env={**os.environ, 'PGAPPNAME': 'o1-finish-expiry'})
                worker.stdin.write(finish + ';\n')
                worker.stdin.close()
                deadline = time.monotonic() + 1.5
                while execute("select exists(select 1 from pg_stat_activity where application_name='o1-finish-expiry' and wait_event='advisory')") != 't':
                    assert time.monotonic() < deadline, 'finish did not wait before expiry'
                    time.sleep(0.01)
                assert execute(f"select expires_at>clock_timestamp() from atum_private.agent_management_actions where request_id='{request}'") == 't'
                if mode == 'expired':
                    execute(f"select pg_sleep(greatest(0,extract(epoch from expires_at-clock_timestamp()))+0.15) from atum_private.agent_management_actions where request_id='{request}'")
                blocker.stdin.write('rollback;\n\\q\n')
                blocker.stdin.flush()
                blocker.wait(timeout=10)
                worker.wait(timeout=10)
                assert worker.returncode == 0, worker.stderr.read()
                result = json.loads(worker.stdout.read().strip())
            finally:
                for process in (worker, blocker):
                    if process is not None and process.poll() is None:
                        process.terminate()
                        process.wait(timeout=10)
            after = json.loads(execute(f"""select jsonb_build_object(
                'state',a.state,'agent',r.agent,'hireConfirmed',r.hire_confirmed,
                'definitionRevision',s.definition_revision,'charged',a.charged_micro_protons,
                'audits',(select count(*) from atum_private.agent_management_log where request_id='{request}'),
                'charges',(select count(*) from ledger.operations where idempotency_key='seat-hire:{owner}:{request}'))
                from atum_private.agent_management_actions a
                join atum_private.matrix_agent_create_requests r on r.request=a.request_id and r.owner=a.owner
                left join atum.assistants s on s.principal=r.agent where a.request_id='{request}'"""))
            if mode == 'expired':
                assert result == {'error': 'expired'}, result
                assert after == {'state': 'expired', 'agent': None, 'hireConfirmed': False,
                                 'definitionRevision': None, 'charged': None, 'audits': 0, 'charges': 0}, after
                assert execute(f"""select jsonb_build_array(
                    (select count(*) from atum.assistants where owner_principal='{owner}'),
                    (select count(*) from ledger.operations), (select count(*) from ledger.pgledger_entries))""") == before
                assert json.loads(execute(finish)) == {'error': 'expired'}
            else:
                assert result['status'] == 'finished', result
                assert after['state'] == 'finished' and after['agent'] is not None, after
                assert after['charged'] == 60000000000, after
                assert after['audits'] == after['charges'] == after['definitionRevision'] == 1, after
                replay = json.loads(execute(finish))
                assert replay['status'] == 'finished' and replay['creation']['agent']['principal'] == after['agent']
                assert execute(f"select count(*) from atum_private.agent_management_log where request_id='{request}'") == '1'
                assert execute(f"select count(*) from ledger.operations where idempotency_key='seat-hire:{owner}:{request}'") == '1'
                assert execute(f"select definition_revision from atum.assistants where principal='{after['agent']}'") == '1'
            print(f'OWNER_MODEL_FINISH_EXPIRY_NATIVE_OK entry={entry} mode={mode} assertions={5 if mode == "expired" else 9}')
finally:
    execute("""update atum_private.agent_management_policy set charging_enabled=false;
        alter table atum_private.agent_management_policy add constraint
        agent_management_policy_charging_enabled_check check (charging_enabled=false);""")
