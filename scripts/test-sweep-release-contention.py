"""Two real PostgreSQL sessions for the nudge release operation.

Proves that release, expiry recovery and the retry bound serialize on the same
state lock: a replay returns the first durable response, expiry never
double-charges or publishes, and the retry bound retires exactly once.

Run only against the disposable database owned by test-cloud-native.sh.
"""
import json
import os
import subprocess
import time

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

psql = [os.environ.get("PG_BIN", "/opt/homebrew/opt/postgresql@17/bin") + "/psql",
        "-X", "-qAt", "-h", "127.0.0.1", "-p", os.environ.get("ATUM_CLOUD_TEST_PORT", "55438"),
        "-d", "postgres", "-v", "ON_ERROR_STOP=1"]


def sql(body):
    try:
        return subprocess.check_output(psql, input=body, text=True, stderr=subprocess.PIPE).strip()
    except subprocess.CalledProcessError as exc:
        raise SystemExit("psql failed: " + (exc.stderr or "")) from None


def run(body):
    done = subprocess.run(psql, input=body, text=True, capture_output=True)
    return done.returncode, done.stdout.strip(), done.stderr.strip()


def wait_sleep(label, process):
    until = time.monotonic() + 5
    while sql("select count(*) from pg_stat_activity where application_name='%s' and wait_event='PgSleep';" % label) != "1":
        if process.poll() is not None:
            raise AssertionError("first transaction exited early: " + process.stderr.read().strip())
        if time.monotonic() > until:
            process.kill()
            raise AssertionError("first transaction did not reach its held-lock barrier")
        time.sleep(0.02)


def race(label, first, second):
    """Run first (locked, then sleeping) and second concurrently; return both results."""
    process = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, text=True)
    process.stdin.write("begin;set statement_timeout='10s';set application_name='contention_release_%s';%s;"
                        "select pg_sleep(2);commit;\n" % (label, first))
    process.stdin.close()
    wait_sleep("contention_release_" + label, process)
    second_code, second_out, second_err = run(
        "set statement_timeout='10s';set application_name='contention_release_second';" + second)
    first_out, first_err = process.stdout.read(), process.stderr.read()
    if process.wait() != 0:
        raise SystemExit("first transaction failed: " + first_err)
    return first_out.strip(), (second_code, second_out, second_err)


setup = sql("""
select set_config('rc.owner',atum.matrix_resolve_principal('https://release-contention.test/','owner')->>'principal',false);
select set_config('rc.agent',atum.matrix_assign_agent(current_setting('rc.owner')::uuid,
  'https://release-contention.test/','release-agent','@release-agent:release-contention.test')::text,false);
select set_config('rc.executor',gen_random_uuid()::text,false);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values(current_setting('rc.executor')::uuid,current_setting('rc.owner')::uuid,
    current_setting('rc.agent')::uuid,'ATUM_RELEASE_CONTENTION_'||gen_random_uuid(),
    gen_random_uuid(),'active');
create table if not exists public.sweep_release_contention(
  id int primary key, owner uuid not null, agent uuid not null, assistant uuid not null,
  executor uuid not null, lease uuid not null);
truncate public.sweep_release_contention;
insert into public.sweep_release_contention(id,owner,agent,assistant,executor,lease)
select 1,current_setting('rc.owner')::uuid,current_setting('rc.agent')::uuid,
  (select id from atum.assistants where owner_principal=current_setting('rc.owner')::uuid
    and principal=current_setting('rc.agent')::uuid),
  current_setting('rc.executor')::uuid,gen_random_uuid();
select atum_private.agent_sweep_ensure(owner,assistant)::text
  from public.sweep_release_contention where id=1;
select jsonb_build_object('owner',owner,'agent',agent,'assistant',assistant,'executor',executor,'lease',lease)
  from public.sweep_release_contention where id=1;
""")
fixture = json.loads(setup.splitlines()[-1])
owner, agent, lease = fixture["owner"], fixture["agent"], fixture["lease"]

sql("""
create table if not exists public.sweep_release_occurrence(id uuid primary key, scenario text not null);
truncate public.sweep_release_occurrence;
create or replace function public.sweep_release_seed(p_scenario text,p_release_count int,p_expired boolean)
returns uuid language plpgsql as $$
declare f public.sweep_release_contention; o uuid:=gen_random_uuid(); v_revision bigint; v_policy bigint;
begin
  select * into f from public.sweep_release_contention where id=1;
  select settings_revision into v_revision from atum_private.agent_sweep_state where agent=f.agent;
  select version into v_policy from atum_private.agent_sweep_policy where singleton;
  insert into atum_private.cloud_occurrences(id,owner,agent,executor,schedule_id,occurrence_at_ms,
    definition_digest,catchup_window_ms,room,state,lease_token,expires_at,kind,execution_home,
    sweep_settings_revision,sweep_policy_version,sweep_claim_request,sweep_claim_fingerprint,
    sweep_claim_owner_event,sweep_claim_owner_event_at_ms,sweep_authority,sweep_protocol_profile,
    sweep_warmup_index,sweep_model_hold_micro_protons,sweep_funding_lane)
  select o,f.owner,f.agent,f.executor,'sys_followup_sweep_v1',
    floor(extract(epoch from clock_timestamp())*1000)::bigint,
    (select definition_digest from atum_private.agent_sweep_policy where singleton),120000,
    '!release:contention','dispatched',f.lease,
    case when p_expired then clock_timestamp()-interval '1 second' else clock_timestamp()+interval '30 minutes' end,
    'warmup_nudge','mac',v_revision,v_policy,gen_random_uuid(),repeat('a',64),null,null,
    jsonb_build_object('kind','native','homeId',gen_random_uuid(),'homeEpoch',1,'executorTerm',1,'leaseId',f.lease),'atum.agent-sweep/1.1',1,100,'native_connected';
  update atum_private.agent_sweep_state set warmup_anchor_at=clock_timestamp()-interval '15 minutes',
    warmup_next_index=1,warmup_next_due_at=clock_timestamp(),warmup_release_count=p_release_count,
    active_occurrence=o,checks_held=1,models_held=1,model_micro_protons_held=100,
    checks_used=0,models_used=0,model_micro_protons_used=0 where agent=f.agent;
  insert into public.sweep_release_occurrence values(o,p_scenario);
  return o;
end $$;
""")

release_input = json.dumps({"profile": "atum.agent-sweep/1.1", "operation": "release",
                            "occurrenceId": None, "leaseToken": lease, "reason": "invalid_result",
                            "usage": {"computeSeconds": 3, "modelAttempts": 1, "inputTokens": 40,
                                      "outputTokens": 4, "modelMicroProtons": 7}})


def release_sql(occurrence):
    body = dict(json.loads(release_input), occurrenceId=occurrence)
    return ("select atum_private.agent_sweep_release_v11(%r::uuid,%r::uuid,'mac',%r::uuid,%r::jsonb)"
            % (owner, agent, lease, json.dumps(body)))


# A: two concurrent releases of the same claim replay one durable response.
a = sql("select public.sweep_release_seed('double-release',0,false);").splitlines()[-1]
first, (code, out, err) = race("a", release_sql(a), release_sql(a))
assert code == 0, err
first_json, second_json = json.loads(first), json.loads(out)
assert first_json == second_json, (first_json, second_json)
assert first_json["decision"] == "released" and first_json["releaseCount"] == 1, first_json
assert sql("select warmup_release_count from atum_private.agent_sweep_state where agent='%s';" % agent) == "1"
assert sql("select state||':'||skip_reason from atum_private.cloud_occurrences where id='%s';" % a) == "skipped:released"
assert sql("select count(*) from public.sweep_release_occurrence where id='%s';" % a) == "1"

# B: expiry recovery first; the blocked release denies instead of charging again.
b = sql("select public.sweep_release_seed('recovery-first',0,true);").splitlines()[-1]
first, (code, out, err) = race("b", "select atum_private.agent_sweep_recover_expired('%s'::uuid);" % agent,
                               release_sql(b))
assert code != 0 and "stale_authority" in err, (code, out, err)
assert sql("select state||':'||sweep_terminal_disposition from atum_private.cloud_occurrences where id='%s';" % b) == "completed:none"
assert sql("select warmup_release_count from atum_private.agent_sweep_state where agent='%s';" % agent) == "0"

# C: release first; the blocked expiry recovery observes no active claim and changes nothing.
c = sql("select public.sweep_release_seed('release-first',0,true);").splitlines()[-1]
first, (code, out, err) = race("c", release_sql(c),
                               "select atum_private.agent_sweep_recover_expired('%s'::uuid);" % agent)
assert code == 0 and out.splitlines()[-1] == "f", (code, out, err)
assert sql("select state||':'||skip_reason from atum_private.cloud_occurrences where id='%s';" % c) == "skipped:released"
assert sql("select warmup_release_count from atum_private.agent_sweep_state where agent='%s';" % agent) == "1"

# D: at the retry bound, concurrent releases retire the nudge exactly once.
d = sql("select public.sweep_release_seed('retry-bound',2,false);").splitlines()[-1]
first, (code, out, err) = race("d", release_sql(d), release_sql(d))
assert code == 0, err
first_json, second_json = json.loads(first), json.loads(out)
assert first_json == second_json, (first_json, second_json)
assert first_json["decision"] == "retired" and first_json["releaseCount"] == 2, first_json
assert sql("select state||':'||sweep_terminal_disposition from atum_private.cloud_occurrences where id='%s';" % d) == "completed:none"
assert sql("select warmup_next_index::text||':'||warmup_release_count::text from atum_private.agent_sweep_state where agent='%s';" % agent) == "2:0"
assert sql("select count(*) from public.sweep_release_occurrence where id='%s';" % d) == "1"
print("SWEEP_RELEASE_CONTENTION_OK scenarios=4")
