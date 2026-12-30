"""Real independent PostgreSQL sessions: no cloud resources or Python installs."""
import subprocess
import sys
import time
psql = [sys.argv[1], '-X', '-qAt', '-v', 'ON_ERROR_STOP=1']
def run(sql):
    return subprocess.run(psql + ['-c', sql], text=True, capture_output=True)
owner, agent = run('select owner,agent from public.g12_fixture').stdout.strip().split('|')
def begin():
    return f"select atum.agent_runtime_begin('{owner}','{agent}',4,'hermes','45400000-0000-4000-8000-000000000001')"
# Short check serialization only: commit before any Docker operation.
a = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
a.stdin.write(f"begin; set role service_role; select atum.agent_runtime_guard('{owner}','{agent}','controller',4,null); select 'G12_LOCK_HELD';\n")
a.stdin.flush()
while 'G12_LOCK_HELD' not in a.stdout.readline():
    if a.poll() is not None:
        raise AssertionError(a.stderr.read())
b = run("set role service_role; set lock_timeout='200ms'; " + begin())
assert b.returncode and 'lock timeout' in b.stderr, b
# Commit the short check; two same-epoch transitions race, exactly one wins.
a.stdin.write('commit;\n'); a.stdin.close(); a.wait(timeout=10)
assert a.returncode == 0
processes = [subprocess.Popen(psql + ['-c', 'set role service_role; '+begin()], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for _ in range(2)]
results = [p.communicate(timeout=15) for p in processes]
assert sorted(p.returncode == 0 for p in processes) == [False, True], results
assert any('runtime_stale' in err for _, err in results), results
print('G12_CONCURRENCY_OK start_guard_exclusion=1 concurrent_handover_winners=1 stale_loser=1')

# A bounded coordinator outage removes authority rather than reviving a stopped path.
r=run("update atum_private.agent_runtime set moving_deadline=clock_timestamp()-interval '1 second'; set role service_role; select atum.agent_runtime_expire_moves(); reset role; select state||':'||desired||':'||generation from atum_private.agent_runtime")
assert r.returncode == 0 and 'active:stopped:6' in r.stdout, r
print('G12_ABANDONMENT_OK')
# Native answering-before-row order for registered claims; inert heartbeat never waits
# for the OTHER agent's exclusive answering lock.
other=run(f"select agent from public.g12_agents where agent<>'{agent}'").stdout.strip()
a=subprocess.Popen(psql,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
a.stdin.write(f"begin; select pg_advisory_xact_lock(hashtextextended('atum.answering:{other}',0)); select 'READY';\n");a.stdin.flush()
while 'READY' not in a.stdout.readline():
    if a.poll() is not None: raise AssertionError(a.stderr.read())
r=run(f"set lock_timeout='300ms'; update atum.matrix_executors set updated_at=clock_timestamp() where agent='{other}'")
assert r.returncode == 0,r
# Row writers prelock the registered cohort before taking tuple locks.
r=run("select count(*) from pg_trigger where tgname='agent_runtime_prelock' and not tgisinternal and (tgtype::int & 1)=0")
assert r.stdout.strip()=='7',r
a.stdin.write('commit;\n');a.stdin.close();a.wait(timeout=10)
print('G12_LOCK_ORDER_OK inert_heartbeat=1 statement_prelocks=7')

# Registered bookkeeping must also survive a contended move; only claims retry.
a=subprocess.Popen(psql,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
a.stdin.write(f"begin; select pg_advisory_xact_lock(hashtextextended('atum.answering:{agent}',0)); select 'READY';\n");a.stdin.flush()
while 'READY' not in a.stdout.readline():
    if a.poll() is not None: raise AssertionError(a.stderr.read())
r=run("set lock_timeout='300ms'; select atum.agent_sweep_pending_publications(8); update atum_private.cloud_occurrences set updated_at=clock_timestamp(); update atum.matrix_executors set updated_at=clock_timestamp()")
assert r.returncode == 0,r
r=run(f"set lock_timeout='300ms'; update atum.matrix_executors set state='rotating' where agent='{agent}'")
assert r.returncode and 'runtime_retry' in r.stderr and 'deadlock' not in r.stderr,r
a.stdin.write('commit;\n');a.stdin.close();a.wait(timeout=10)
print('G12_CONTENTION_OK bookkeeping=1 claim_retry=1 no_deadlock=1')
