"""Two real PostgreSQL sessions reserve the same 80% notice key (0270).

Run only against the disposable database owned by test-cloud-native.sh. The first session inserts
the one reservation and holds its row lock; the second starts during that window and must see
`held`, never a second grant. After the first commits, a same-token replay must see `none`, and a
rival after time has passed must still see `held`: there is no lease takeover and no second send
authorization for the day. This proves the actual two-session serialization plus the replay rules.
"""
import json
import os
import subprocess
import time

psql = [os.environ.get("PG_BIN", "/opt/homebrew/opt/postgresql@17/bin") + "/psql",
        "-X", "-qAt", "-h", "127.0.0.1", "-p", os.environ.get("ATUM_CLOUD_TEST_PORT", "55438"),
        "-d", "postgres", "-v", "ON_ERROR_STOP=1"]

def sql(body):
    try:
        return subprocess.check_output(psql, input=body, text=True, stderr=subprocess.PIPE).strip()
    except subprocess.CalledProcessError as exc:
        raise SystemExit("psql failed: " + (exc.stderr or "")) from None

fixture = sql("""
select set_config('test.owner',(atum.matrix_resolve_principal('https://daily-cap-contention.test/','owner')->>'principal'),false);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://daily-cap-contention.test/','agent-one','@agent-one:daily-cap-contention.test')::text,false);
select ledger.grant_promo(current_setting('test.owner')::uuid,1000000000000,'test-wallet','270:contention-grant')->>'kind';
select atum.matrix_model_daily_cap_write(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',gen_random_uuid(),
    'expectedRevision',0,'dailyProtons',200000));
select atum.matrix_model_hold(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  160000000000,'270:contention-hold')->>'kind';
select jsonb_build_object('owner',current_setting('test.owner'),'agent',current_setting('test.agent'));
""")
ids = json.loads(fixture.splitlines()[-1])
owner, agent = ids["owner"], ids["agent"]
day = sql("select (clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::text")
key = f"daily-cap-notice:{agent}:{day}:eighty_percent"

def claim(token, sleep_seconds=0):
    return ("begin;set statement_timeout='8s';"
            f"select atum_private.matrix_model_daily_notice_claim('{owner}'::uuid,'{agent}'::uuid,'{token}'::uuid);"
            + (f"select pg_sleep({sleep_seconds});" if sleep_seconds else "")
            + "commit;")

first = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
first.stdin.write(claim("27000000-0000-4000-8000-00000000c001", 2))
first.stdin.close()
time.sleep(0.5)
second = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
second.stdin.write(claim("27000000-0000-4000-8000-00000000c002"))
second.stdin.close()
out_first = first.stdout.read().strip().splitlines()
err_first = first.stderr.read().strip()
rc_first = first.wait()
out_second = second.stdout.read().strip().splitlines()
err_second = second.stderr.read().strip()
rc_second = second.wait()
if rc_first != 0 or rc_second != 0:
    raise SystemExit(f"claim session failed: first={err_first or out_first} second={err_second or out_second}")
first_state = json.loads(out_first[-1])
second_state = json.loads(out_second[-1])
if first_state.get("state") != "claim" or second_state.get("state") != "held":
    raise SystemExit(f"unexpected concurrent claim results: first={first_state} second={second_state}")
time.sleep(2)
replay_state = json.loads(sql(claim("27000000-0000-4000-8000-00000000c001")))
rival_state = json.loads(sql(claim("27000000-0000-4000-8000-00000000c003")))
if replay_state.get("state") != "none":
    raise SystemExit(f"same-token replay received a send grant: {replay_state}")
if rival_state.get("state") != "held":
    raise SystemExit(f"rival after time received a send grant: {rival_state}")
row = sql(f"select state||':'||notice_key from atum_private.matrix_model_daily_notices where owner='{owner}' and agent='{agent}' and day='{day}'")
if row != f"claimed:{key}":
    raise SystemExit(f"unexpected reservation row: {row}")
print("DAILY_CAP_NOTICE_CONTENTION_OK first=claim second=held replay=none rival=held one_row=true")
