#!/usr/bin/env python3
"""Exercise the recorded cron command against a blocked disposable scan."""
import os
import subprocess
import sys

if os.environ.get('PGHOST') != '127.0.0.1' or os.environ.get('PGDATABASE') != 'postgres':
    raise SystemExit('requires disposable postgres on localhost')
args = [sys.argv[1], '-XAtq', '-v', 'ON_ERROR_STOP=1']

def execute(sql):
    return subprocess.check_output(args, input=sql, text=True)

# Preserve the real fixture and any retained diagnostics across this test.
execute("""create table public.o0_timeout_runs as table atum_private.owner_model_check_runs;
create table public.o0_timeout_results as table atum_private.owner_model_check_results;
delete from atum_private.owner_model_check_runs;
insert into atum_private.owner_model_check_runs(checked_at,violations,information)
values(now()-interval '27 hours',7,0);""")
command = execute("select command from cron.job where jobname='atum-owner-model-daily'").strip()
blocker = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, text=True)
try:
    # Allow the run's INSERT, then block the actual checker read. Its error must
    # roll back the initial zero-count run instead of publishing false health.
    blocker.stdin.write("begin; lock table atum_private.cloud_model_grants in access exclusive mode;\n\\echo LOCKED\n")
    blocker.stdin.flush()
    while blocker.stdout.readline().strip() != 'LOCKED':
        if blocker.poll() is not None:
            raise AssertionError('lock holder died')
    for mode, sql, message in (
        ('lock', command, 'lock timeout'),
        # Exercise statement cancellation without waiting two production minutes.
        ('statement', command.replace("statement_timeout='2min'", "statement_timeout='100ms'"), 'statement timeout'),
    ):
        result = subprocess.run(args, input=sql, text=True, capture_output=True, timeout=15)
        assert result.returncode != 0 and message in result.stderr, result.stderr
        assert execute("select count(*)=1 and min(violations)=7 from atum_private.owner_model_check_runs").strip() == 't'
        assert execute("select (atum.owner_model_health()->>'stale')::boolean").strip() == 't'
        print(f'OWNER_MODEL_TIMEOUT_NATIVE_OK mode={mode} assertions=3 stale_not_zero')
finally:
    if blocker.poll() is None:
        blocker.stdin.write('rollback;\n\\q\n')
        blocker.stdin.flush()
        blocker.wait(timeout=10)
    execute("""delete from atum_private.owner_model_check_runs;
insert into atum_private.owner_model_check_runs select * from public.o0_timeout_runs;
insert into atum_private.owner_model_check_results select * from public.o0_timeout_results;
drop table public.o0_timeout_results,public.o0_timeout_runs;""")
