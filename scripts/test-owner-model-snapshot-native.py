#!/usr/bin/env python3
"""Run only against the disposable local PG17 fixture via the native harness."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys

spec=importlib.util.spec_from_file_location('proof',Path(__file__).with_name('owner-model-proof.py'))
proof=importlib.util.module_from_spec(spec);spec.loader.exec_module(proof)
psql=sys.argv[1]
if os.environ.get('PGHOST')!='127.0.0.1' or os.environ.get('PGDATABASE')!='owner_o0_baselines':
    raise SystemExit('requires disposable owner_o0_baselines on localhost')
args=[psql,'-XAtq','-v','ON_ERROR_STOP=1']
os.environ['PGOPTIONS']='-c statement_timeout=15000'
def execute(sql):return subprocess.check_output(args,input=sql,text=True)
a='44399000-0000-4000-8000-000000000001';b='44399000-0000-4000-8000-000000000002'
execute(f"insert into atum.principals(id,kind) values('{a}','human'),('{b}','human');")
start=proof.snapshot(psql)
pending=subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
try:
    pending.stdin.write(f"begin; select ledger.topup('{a}',1000000,'o0-first-start','o0-first-start');\n\\echo WRITTEN\n")
    pending.stdin.flush()
    while pending.stdout.readline().strip()!='WRITTEN':
        if pending.poll() is not None:raise AssertionError('pending transaction died')
    execute(f"select ledger.grant_promo('{b}',2000000,'o0-first-commit','o0-first-commit');")
    middle=proof.snapshot(psql)
    pending.stdin.write('commit;\n\\q\n');pending.stdin.flush();pending.wait(timeout=15)
    if pending.returncode:raise AssertionError(pending.stderr.read())
    end=proof.snapshot(psql)
    first=proof.diff(start,middle);second=proof.diff(middle,end)
    assert not first['unexplained'] and not second['unexplained']
    assert first['new_postings']==2 and second['new_postings']==2
    expected=second['postings'];expected[0]={**expected[0],'account':'deliberately-wrong-owner-account'}
    assert {'posting_intent_mismatch':True} in proof.diff(middle,end,expected)['unexplained']
    print('OWNER_MODEL_SNAPSHOT_NATIVE_OK assertions=5 uncommitted_invisible commit_order_inversion wrong_account_detected')
finally:
    if pending.poll() is None:pending.kill();pending.wait()
