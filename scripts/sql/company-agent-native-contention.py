"""Real migrated two-connection schedules; runs only inside the owned native cluster."""
import json
import os
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor
import threading
import psycopg

root = Path(__file__).resolve().parents[2]
port = os.environ['ATUM_CLOUD_TEST_PORT']
with psycopg.connect(host='127.0.0.1', port=port, dbname='postgres') as a, psycopg.connect(
    host='127.0.0.1', port=port, dbname='postgres') as b:
    fixture = (root / 'supabase/tests/0442_company_agent_full_power.test.sql').read_text()
    fixture = fixture.split("update atum_private.cloud_model_grants set stopped_at=clock_timestamp() where token_digest=current_setting('t5.grant_digest');")[0]
    cur = a.execute(fixture)
    while True:
        if cur.description:
            for row in cur.fetchall():
                assert not (isinstance(row[0], str) and row[0].startswith('not ok')), row
        if not cur.nextset():
            break
    controller, executor, release, released = a.execute("select current_setting('t5.controller'),current_setting('t5.executor'),current_setting('fp.release2')::jsonb,current_setting('fp.released2')::jsonb").fetchone()
    a.commit()
    def home(conn, payload):
        return conn.execute('select atum.company_agent_home(%s,%s,%s,%s::jsonb)',
                            (controller, '7'*64, executor, json.dumps(payload))).fetchone()[0]
    # A holds an uncommitted epoch-3 takeover; B must read the epoch-2 release
    # receipt without using that historical evidence as current write authority.
    import uuid
    admitted = a.execute('select atum.company_agent_native_dispatch(%s,%s,%s,%s,%s)',
                        (controller, '7'*64, executor, release['taskId'], uuid.uuid4())).fetchone()[0]
    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(home, b, release)
        assert future.result(timeout=5) == released
    b.commit()
    a.commit()
    assert home(b, release) == released
    b.commit()
    changed = dict(release, generation=99)
    try:
        home(b, changed)
        raise AssertionError('changed receipt payload accepted')
    except psycopg.Error as exc:
        assert exc.sqlstate == 'PT409' and 'request_conflict' in str(exc)
        b.rollback()
    current = dict(release, requestId=str(uuid.uuid4()), leaseToken=admitted['lease']['leaseToken'],
                   leaseGeneration=admitted['lease']['leaseGeneration'], expectedGeneration=3, generation=4,
                   intent='update')
    home(a, current)
    attempted = threading.Event()
    def competing_write():
        attempted.set()
        try:
            home(b, dict(current, requestId=str(uuid.uuid4())))
            raise AssertionError('competing CAS accepted')
        except psycopg.Error as exc:
            assert exc.sqlstate == 'PT409' and 'generation_conflict' in str(exc)
            b.rollback()
    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(competing_write)
        assert attempted.wait(5)
        a.commit()
        future.result(timeout=10)
    # Release the current writer, then exercise actual transaction-loss boundaries.
    home(a, dict(current, requestId=str(uuid.uuid4()), expectedGeneration=4, generation=5, intent='release'))
    a.commit()
    run, lease = a.execute("select to_jsonb(r),to_jsonb(l) from atum_private.company_ai_runs r join atum_private.company_ai_leases l on l.executor=r.private_executor where r.task=%s", (release['taskId'],)).fetchone()
    a.commit()
    outbox_id = str(uuid.uuid4())
    final_input = dict(schemaVersion=1, requestId=str(uuid.uuid4()), taskId=release['taskId'],
        membershipIncarnation=run['membership_incarnation'], authorityEpoch=run['assignment_epoch'],
        contextEpoch=run['private_context_epoch'], homeGeneration=run['private_home_generation'],
        profileDigest=run['private_profile_digest'], holderId=lease['holder'], homeEpoch=lease['home_epoch'],
        leaseToken=lease['token'], leaseGeneration=lease['generation'], computeSeconds=1,
        outbox=dict(outboxId=outbox_id, kind='answer', bodySha256='d'*64,
                    bodyKey=f"v1/{run['company']}/{run['agent']}/outbox/{outbox_id}"))
    def private(conn, resource, payload):
        return conn.execute('select atum.company_private_cos_controller(%s,%s,%s,%s,%s::jsonb)',
                            (controller, '7'*64, executor, resource, json.dumps(payload))).fetchone()[0]
    private(a, 'outbox', final_input)
    a.rollback()  # process lost before commit: neither settlement nor outbox survives
    assert b.execute('select count(*) from atum_private.cloud_agent_outbox where outbox_id=%s', (outbox_id,)).fetchone()[0] == 0
    b.commit()
    with psycopg.connect(host='127.0.0.1', port=port, dbname='postgres') as lost:
        final = private(lost, 'outbox', final_input)
        lost.commit()  # process lost after commit, before HTTP response delivery
    assert private(b, 'outbox', final_input) == final
    b.commit()
    publication = {key: value for key, value in final_input.items() if key not in ('outbox','leaseGeneration','computeSeconds')}
    publication.update(requestId=str(uuid.uuid4()), outboxId=outbox_id, transactionId=final['transactionId'],
                       eventId='$native-process-loss-final', recovering=True)
    with psycopg.connect(host='127.0.0.1', port=port, dbname='postgres') as lost:
        published = private(lost, 'published', publication)
        lost.commit()
    assert private(b, 'published', publication) == published
    b.commit()
    assert home(b, release) == released
    b.commit()
print('COMPANY_AGENT_NATIVE_CONTENTION_OK receipt_during_takeover receipt_after_takeover changed_payload CAS terminal_receipt completion_rollback completion_connection_loss publication_connection_loss')
