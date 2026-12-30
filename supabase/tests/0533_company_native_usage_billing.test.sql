begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok(to_regclass('atum_private.company_pilot_keys') is null,'no isolated key custody');
select ok(position('ledger.settle_usage' in pg_get_functiondef('atum.s2_company_turn(text,text,text,jsonb,text)'::regprocedure))=0,'native turn cannot charge');
select ok(position('ledger._hold' in pg_get_functiondef('atum.s2_company_turn(text,text,text,jsonb,text)'::regprocedure))=0,'native turn cannot double reserve');
select throws_ok($$insert into atum_private.s2_company_turn_tariffs values(gen_random_uuid(),'!test',1)$$,'23514',null,'nonzero tariff rejected');
\ir fixtures/0467_company_host.seed.sql
select ok(atum.company_wallet(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid)->>'lowBalanceNotice' is not null,'admin gets existing wallet low balance notice');
select throws_ok($$select atum.company_wallet(current_setting('d0.member')::uuid,current_setting('d0.company')::uuid)$$,'P0001','matrix_denied','ordinary member cannot read admin wallet notice');

create temp table turn_args as
select c.company, cr.room, jsonb_build_object('channelId',c.id,'memberPrincipal',a.member,
'admissionGeneration',a.generation,'channelGeneration',c.generation,'threadRootEventId','$root') proof
from atum_private.company_channels c
join atum_private.company_channel_rooms cr on (cr.company,cr.channel)=(c.company,c.id)
join atum_private.company_channel_admissions a on (a.company,a.channel)=(c.company,c.id)
where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;
insert into atum_private.s2_company_turn_tariffs select current_setting('d0.agent')::uuid,room,0 from turn_args;
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
select repeat('a',64),company,current_setting('d0.agent')::uuid,'company',company,'{"settled":0,"raw_highwater":"0"}'::jsonb from turn_args;
create function pg_temp.turn(phase text, event_ref text default '$task') returns jsonb language sql as $$
select atum.s2_company_turn('d0-company-runtime',room,event_ref,proof,phase) from turn_args $$;
create function pg_temp.cap() returns bigint language sql as $$
select atum.company_usage_ceiling(company,current_setting('d0.agent')::uuid) from turn_args $$;
select is(pg_temp.turn('reserve')->>'state','insufficient_funds','empty wallet refused plainly');
select ledger._topup(company,100,'0533-dust','dust',atum_private.company_ledger_accounts(company)) from turn_args;
select is(pg_temp.turn('reserve')->>'state','insufficient_funds','dust below gateway step refused');
select ledger._topup(company,10000000000,'0533-funded','funded',atum_private.company_ledger_accounts(company)) from turn_args;
update atum_private.company_funding_policy set task_limit=1 where company=current_setting('d0.company')::uuid;
select is(pg_temp.turn('reserve')->>'state','policy_refused','rounded-zero task allowance refused');
update atum_private.company_funding_policy set task_limit=3000000000 where company=current_setting('d0.company')::uuid;
select is(pg_temp.turn('reserve')->>'state','reserved','funded task opens');
select ok(pg_temp.cap()>0,'open turn has allowance');
select is(pg_temp.turn('check')->>'state','checked','interim send checks without completion');
select is(pg_temp.turn('check')->>'state','checked','second interim send checks');
select ok(pg_temp.cap()>0,'later model calls retain allowance after multiple sends');
select is(pg_temp.turn('reserve','$busy')->>'state','busy','overlapping turn receives busy refusal');
update atum_private.s2_company_turn_receipts set opened_at=clock_timestamp()-interval '6 minutes' where event='$task';
select is(pg_temp.turn('reserve','$replacement')->>'state','reserved','short-window stale turn superseded');
select ok((select expired from atum_private.s2_company_turn_receipts where event='$task'),'superseded receipt retained expired');
update atum_private.hermes_usage_keys set retired_at=clock_timestamp(),state=state||'{"final":true}'::jsonb where key_hash=repeat('a',64);
select is(pg_temp.turn('settle','$replacement')->>'state','settled','turn completion after key retirement needs no live meter');
select ok(pg_temp.cap()>0,'real turn end retains sixty-second grace');
update atum_private.s2_company_turn_receipts set completed_at=clock_timestamp()-interval '61 seconds' where event='$replacement';
select is(pg_temp.cap(),null::bigint,'allowance disappears only after real completion and grace');
update atum_private.hermes_usage_keys set retired_at=null,state=state||'{"final":false}'::jsonb where key_hash=repeat('a',64);
select is(pg_temp.turn('reserve','$silent')->>'state','reserved','silent turn opens');
update atum_private.s2_company_turn_receipts set opened_at=clock_timestamp()-interval '3 hours' where event='$silent';
select ok(atum_private.s2_company_turn_expire_one(),'null-hold stale sweep succeeds');
select ok((select expired from atum_private.s2_company_turn_receipts where event='$silent'),'null-hold sweep updates exact receipt');
select is(pg_temp.turn('reserve','$policy')->>'state','reserved','policy test opens');
update atum_private.company_funding_policy set enabled=false where company=current_setting('d0.company')::uuid;
select is(pg_temp.cap(),null::bigint,'disabled policy removes allowance');
select is(pg_temp.turn('reserve','$disabled')->>'state','policy_refused','disabled policy refuses reserve');
select is(pg_temp.turn('settle','$policy')->>'state','settled','disabled policy still permits turn cleanup');
update atum_private.company_funding_policy set enabled=true,revision=revision+1 where company=current_setting('d0.company')::uuid;
select is(pg_temp.cap(),null::bigint,'revision change invalidates old ceiling including grace');
select * from finish();
rollback;
