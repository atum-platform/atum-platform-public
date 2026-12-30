"""Two real SQL sessions against the disposable native pgTAP cluster only."""
import concurrent.futures
import os
from pathlib import Path
import subprocess
import uuid

root = Path(__file__).resolve().parents[1]
psql = [os.environ.get('PSQL', '/opt/homebrew/opt/postgresql@17/bin/psql'), '-X', '-q', '-At',
        '-h', '127.0.0.1', '-p', os.environ.get('ATUM_NATIVE_PGTAP_PORT', '55657'), '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1']
def query(sql):
    return subprocess.check_output(psql, input=sql, text=True, cwd=root)
assert 'atum-generic-pgtap.' in query('show data_directory;'), 'disposable database required'
seed = """begin;
set local search_path=public,extensions;
select no_plan();
\\ir supabase/tests/fixtures/0467_company_host.seed.sql
insert into atum_private.company_hire_policy(company,enabled) values(current_setting('d0.company')::uuid,true)
on conflict(company) do update set enabled=excluded.enabled;
update atum_private.company_agent_listings set live=true;
select 'BINDING:'||current_setting('d0.owner')||','||current_setting('d0.company');
commit;
"""
# psql -f is needed for fixture-relative includes.
result = subprocess.check_output(psql + ['-f', '-'], input=seed, text=True, cwd=root)
owner, company = next(line[8:].split(',') for line in result.splitlines() if line.startswith('BINDING:'))
offer = '05440000-0000-4000-8000-000000000001'
def begin(_):
    return query(f"select atum.company_hire_begin('{owner}','{company}','{offer}','{uuid.uuid4()}')->>'username';").strip()
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    usernames = list(pool.map(begin, range(2)))
assert usernames[0] == usernames[1], usernames
assert query(f"select count(*) from atum_private.company_agent_hires where company='{company}' and state<>'ended';").strip() == '1'
print('COMPANY_HIRE_RACE_OK two_sessions=2 active_hires=1 usernames=1')
