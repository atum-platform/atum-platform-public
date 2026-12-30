from contextlib import nullcontext
from datetime import datetime, timezone
from unittest.mock import Mock, patch
from atum_gateway.guest_billing import reconcile_month, provision
from atum_gateway import usage_billing as b


def test_rollover_never_forgives_usage_read_after_boundary():
    for when, baseline in [(datetime(2026,10,31,tzinfo=timezone.utc),900),
                            (datetime(2026,11,2,tzinfo=timezone.utc),100), (None,100)]:
        conn=Mock(); conn.execute.return_value.fetchone.return_value=(900,when)
        with patch.object(b,'value',return_value=100):
            reconcile_month(conn,'key',datetime(2026,11,3,tzinfo=timezone.utc).timestamp())
        assert conn.execute.call_args.args[1] == ('key',datetime(2026,11,1).date(),baseline)
        assert 'on conflict do nothing' in conn.execute.call_args.args[0]


def test_guest_provision_creates_zero_limit_key_with_one_model_and_seals_it():
    conn=Mock(); conn.transaction.side_effect=lambda: nullcontext()
    conn.execute.return_value.fetchone.return_value=None
    provider=Mock(); provider.owner_keys.return_value=[]
    provider.create.return_value={'data':{'hash':'a'*64},'key':'fixture'}
    custody=Mock(); custody.seal.return_value='sealed'
    with patch.object(b,'locked',return_value=nullcontext()), patch.object(b,'value',return_value=True), patch.object(b,'provision_budget'), patch.object(b,'enroll') as enroll, patch.object(b,'tick') as tick:
        assert provision(conn,'owner','agent','contact',provider,custody,'approved/model',['approved/model']) == 'a'*64
    provider.guard.assert_called_once_with('a'*64,['approved/model'],None)
    custody.seal.assert_called_once_with('fixture','owner','a'*64)
    assert enroll.call_args.kwargs == dict(audience_type='guest',audience_scope_id='contact')
    tick.assert_called_once()


def test_guest_sweeper_uses_contact_model_instead_of_owner_catalog():
    from atum_gateway import chat_key_policy as job
    conn=Mock(); conn.execute.return_value.fetchall.return_value=[('a'*64,)]
    conn.execute.return_value.fetchone.return_value=('approved/model',)
    with patch.object(b,'value',return_value=True), patch.object(job,'assignments',return_value=[]), patch.object(job,'attest') as attest:
        job.sweep(conn,Mock(),['owner/model','other/model'])
    assert attest.call_args.args[3] == ['approved/model']
