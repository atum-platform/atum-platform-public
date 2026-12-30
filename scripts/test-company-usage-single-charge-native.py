"""Real disposable SQL + gateway settlement: exactly one cost-based charge source."""
from pathlib import Path
import psycopg
from atum_gateway.usage_billing import drain, enroll, settlement, value
from atum_gateway.settlement import money

with psycopg.connect(autocommit=True) as c:
    c.execute(Path('supabase/tests/fixtures/0467_company_host.seed.sql').read_text())
    company=value(c,"select current_setting('d0.company')")
    agent=value(c,"select current_setting('d0.agent')")
    room=value(c,"select room from atum_private.company_channel_rooms where company=%s and channel=current_setting('d0.channel')::uuid",(company,))
    c.execute("update atum_private.company_funding_policy set task_limit=10000000000 where company=%s",(company,))
    value(c,"select ledger._topup(%s,20000000000,'synthetic','company-usage-proof',atum_private.company_ledger_accounts(%s))",(company,company))
    c.execute("insert into atum_private.s2_company_turn_tariffs values(%s,%s,0)",(agent,room))
    c.execute('set role service_role')
    enroll(c,'b'*64,company,agent,audience_type='company')
    c.execute('reset role')
    proof=value(c,"""select jsonb_build_object('channelId',c.id,'memberPrincipal',a.member,
      'admissionGeneration',a.generation,'channelGeneration',c.generation,'threadRootEventId','$root')
      from atum_private.company_channels c join atum_private.company_channel_admissions a on a.company=c.company and a.channel=c.id
      where c.company=%s and c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid""",(company,))
    import json
    c.execute('set role service_role')
    def turn(phase):
        return value(c,"select atum.s2_company_turn('d0-company-runtime',%s,'$usage-proof',%s::jsonb,%s)",(room,json.dumps(proof),phase))
    assert turn('reserve')['state']=='reserved'
    assert turn('reserve')['state']=='duplicate'
    # Real usage adapter, real ledger, no mocked SQL/money. Simulate observed provider spend.
    class Provider:
        def write(self,key,limit,disabled):
            self.limit=limit; self.disabled=disabled
            return dict(hash=key,limit=str(limit/1000000),disabled=disabled,limit_reset=None)
    drain(c,'b'*64,Provider())
    # Interim sends with default interim-assistant messages enabled must not close
    # the receipt or remove the ceiling before later model calls in this turn.
    for _ in range(3):
        assert turn('check')['state']=='checked'
        assert value(c,'select atum.company_usage_ceiling(%s,%s)',(company,agent))>100000
    c.execute("reset role")
    assert value(c,"select completed_at is null from atum_private.s2_company_turn_receipts where event='$usage-proof'")
    c.execute("set role service_role")
    audit=settlement(c,'b'*64,'0.10')
    assert audit['debit_micro_protons']==money(100000),audit
    assert turn('settle')['state']=='settled'
    assert turn('settle')['state']=='settled'
    settlement(c,'b'*64,'0.10')
    c.execute('reset role')
    assert value(c,"select count(*) from ledger.operations where principal=%s and kind='usage_model'",(company,))==1
    assert value(c,"select count(*) from ledger.operations where principal=%s and kind='settle_usage'",(company,))==0
    assert value(c,"select (ledger._balances(%s)->>'available')::bigint",(company,))==20000000000-money(100000)
    assert value(c,"select count(*) from atum_private.s2_company_turn_receipts where payer=%s and amount=0 and hold is null and funding is null",(company,))==1
    # Execute the exact upgrade guard with a real legacy-shaped hold. The failed
    # upgrade transaction must leave neither a new hold nor a receipt behind.
    migration=Path('supabase/migrations/0533_company_native_usage_billing.sql').read_text()
    guard=migration[migration.index('do $$ begin'):migration.index('end $$;')+len('end $$;')]
    try:
        with c.transaction():
            held=value(c,"select ledger._hold(%s,1,'usage','0533-legacy-proof',atum_private.company_ledger_accounts(%s))",(company,company))
            c.execute("insert into atum_private.s2_company_turn_receipts(payer,agent,room,event,source,amount,hold) values(%s,%s,%s,'$legacy',%s::jsonb,1,%s)",(company,agent,room,json.dumps(proof),held['hold']))
            c.execute(guard)
    except psycopg.errors.RaiseException as error:
        assert '0533 unresolved legacy turn hold' in str(error)
    else:
        raise AssertionError('legacy upgrade guard allowed an unresolved financial hold')
    assert value(c,"select (ledger._balances(%s)->>'available')::bigint",(company,))==20000000000-money(100000)
    print('LEGACY_UPGRADE_GUARD_OK real_hold_refused=true failed_upgrade_rolled_back=true')
    print('COMPANY_SINGLE_CHARGE_OK assertions=18 usage_model=1 fixed_turn=0 payer=company replay_debit=0')
