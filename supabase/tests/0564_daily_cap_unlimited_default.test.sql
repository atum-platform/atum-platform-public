-- Run via scripts/run-model-policy-pgtap.sh. Seed the production-shaped
-- predecessor before running the upgrade inside this disposable transaction.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\i :cap_down

delete from atum_private.cloud_dispatch_policy;
\ir ../../scripts/cloud-file-test-fixture.sql
select set_config('u.explicit_owner',atum.matrix_resolve_principal('https://authority.test/','CAP-OWNER')->>'principal',true);
select set_config('u.explicit_agent',atum.matrix_assign_agent(current_setting('u.explicit_owner')::uuid,
  'https://authority.test/','capped-agent','@capped-agent:authority.test')::text,true);
insert into atum_private.matrix_model_destination_state(owner,agent,revision,daily_protons)
values(current_setting('u.explicit_owner')::uuid,current_setting('u.explicit_agent')::uuid,3,200000);
select set_config('u.day',(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date::text,true);
select set_config('u.res',(select id::text from atum.cloud_admission_reservations
 where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid
 order by created_at limit 1),true);
select set_config('u.hold',(ledger.hold(current_setting('f.owner')::uuid,10000000000,'usage','unlimited-admission')->>'hold'),true);
insert into atum.cloud_admission_reservations(owner,agent,subject,idempotency_key,fingerprint,funding,wallet_hold,
 ceiling_micro_protons,compute_seconds,expires_at,compute_funding)
 values(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'{"kind":"turn"}',
 'unlimited-admission',md5('unlimited-admission'),'wallet',current_setting('u.hold')::uuid,
 10000000000,60,clock_timestamp()+interval '1 hour','paid');
select set_config('u.admit',(select id::text from atum.cloud_admission_reservations
  where idempotency_key='unlimited-admission'),true);
insert into atum.cloud_admission_model_calls(reservation,request_key,alias,ceiling_micro_protons,charged_micro_protons)
 values(current_setting('u.res')::uuid,'unlimited-spend','default',300000000000,300000000000);

-- The two reusable fixtures use the same synthetic controller digest.
update atum_private.cloud_controller_credentials set digest=repeat('b',64)
  where controller='16100000-0000-4000-8000-000000000001';
\ir fixtures/0467_company_host.seed.sql
select ledger._topup(current_setting('d0.company')::uuid,3000000000,'disposable company cap proof','0564-company',
  atum_private.company_ledger_accounts(current_setting('d0.company')::uuid));
select set_config('u.room',cr.room,true),set_config('u.proof',jsonb_build_object(
  'channelId',c.id,'memberPrincipal',a.member,'admissionGeneration',a.generation,
  'channelGeneration',c.generation,'threadRootEventId','$root')::text,true)
from atum_private.company_channels c
join atum_private.company_channel_rooms cr on (cr.company,cr.channel)=(c.company,c.id)
join atum_private.company_channel_admissions a on (a.company,a.channel)=(c.company,c.id)
where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;
insert into atum_private.s2_company_turn_tariffs values(current_setting('d0.agent')::uuid,current_setting('u.room'),0);
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
values(repeat('a',64),current_setting('d0.company')::uuid,current_setting('d0.agent')::uuid,
 'company',current_setting('d0.company')::uuid,'{"settled":0,"raw_highwater":"0"}');

set local role service_role;
select atum.company_funding_configure(current_setting('d0.owner')::uuid,current_setting('d0.company')::uuid,
  gen_random_uuid(),true,405000000,405000000,1215000000);
select atum.matrix_model_destination_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)
  #>>'{dailyCap,dailyProtons}' as old_default \gset
reset role;
select is(:'old_default'::text,'200000','rollback restores the former default');
create temp table personal_before as select to_jsonb(s) row from atum_private.matrix_model_destination_state s
  where s.agent=current_setting('u.explicit_agent')::uuid;
create temp table company_before as select to_jsonb(p) row from atum_private.company_funding_policy p
  where p.company=current_setting('d0.company')::uuid;

\i :cap_up

select is((select to_jsonb(s) from atum_private.matrix_model_destination_state s
  where s.agent=current_setting('u.explicit_agent')::uuid),(select row from personal_before),'existing personal cap row is unchanged');
select is((select to_jsonb(p) from atum_private.company_funding_policy p
  where p.company=current_setting('d0.company')::uuid),(select row from company_before),'existing company policy row is unchanged');
set local role service_role;
select atum.matrix_model_destination_read(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid)::text as snapshot \gset
select atum.cloud_admission_model_reserve(current_setting('u.admit')::uuid,'never-set','default',1000000)->>'state' as personal_admit \gset
select atum.matrix_model_destination_read(current_setting('u.explicit_owner')::uuid,current_setting('u.explicit_agent')::uuid)
  #>>'{dailyCap,dailyProtons}' as stored_cap \gset
reset role;
select is(:'snapshot'::jsonb#>>'{dailyCap,dailyProtons}','0','missing personal cap reads as unlimited');
select is(:'snapshot'::jsonb->'spend'->>'usedProtons','300000','snapshot still counts spend');
select is(:'snapshot'::jsonb->'spend'->>'state','normal','unlimited spend is normal above the former cap');
select is(:'snapshot'::jsonb->'spend'->>'notice','none','unlimited spend has no cap notice');
select is(:'personal_admit'::text,'reserved','service admission allows spend above the former default');
select is(:'stored_cap'::text,'200000','the former default is still visible when explicitly set');

set local role service_role;
select atum.matrix_model_daily_cap_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',gen_random_uuid(),
    'expectedRevision',(:'snapshot'::jsonb->>'revision')::bigint,'dailyProtons',200000))::text as capped \gset
select atum.cloud_admission_model_reserve(current_setting('u.admit')::uuid,'explicit','default',1000000)->>'reason' as personal_refusal \gset
select atum.matrix_model_daily_cap_write(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,
  jsonb_build_object('profile','atum.model-choice/1.3','requestId',gen_random_uuid(),
    'expectedRevision',(:'capped'::jsonb->>'revision')::bigint,'dailyProtons',0))->'spend'->>'state' as cleared \gset
reset role;
select is(:'capped'::jsonb#>>'{spend,state}','exhausted','explicit personal cap reports exhaustion');
select is(:'personal_refusal'::text,'daily_cap_exhausted','service admission enforces the explicit cap');
select is(:'cleared'::text,'normal','writing zero clears the personal cap');
update atum_private.matrix_model_destination_state set daily_protons=null
  where owner=current_setting('f.owner')::uuid and agent=current_setting('f.agent')::uuid;
select is(atum_private.matrix_model_daily_cap(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),
  0::bigint,'existing revision with a NULL cap is unlimited');

create function pg_temp.turn(phase text, event_ref text) returns text language sql as $$
  select atum.s2_company_turn('d0-company-runtime',current_setting('u.room'),event_ref,
    current_setting('u.proof')::jsonb,phase)->>'state'
$$;
set local role service_role;
select pg_temp.turn('reserve','$capped-first') as company_first \gset
select pg_temp.turn('settle','$capped-first');
select pg_temp.turn('reserve','$company-exhausted') as company_refusal \gset
reset role;
select is(:'company_first'::text,'reserved','native company turn fits in the configured budget');
select is(:'company_refusal'::text,'policy_refused','native company turn cannot exceed its configured daily budget');

-- Isolate the requester and unlimited cases on the same funded production RPC.
update atum_private.company_funding_policy set company_daily_limit_micro_protons=null,
  requester_daily_limit_micro_protons=405000000 where company=current_setting('d0.company')::uuid;
set local role service_role;
select pg_temp.turn('reserve','$requester-exhausted') as requester_refusal \gset
reset role;
select is(:'requester_refusal'::text,'policy_refused','native company turn cannot exceed its configured requester budget');
update atum_private.company_funding_policy set requester_daily_limit_micro_protons=null
  where company=current_setting('d0.company')::uuid;
set local role service_role;
select pg_temp.turn('reserve','$uncapped-second') as company_second \gset
select pg_temp.turn('settle','$uncapped-second');
select pg_temp.turn('reserve','$uncapped-third') as company_third \gset
reset role;
select is(:'company_second'::text,'reserved','unset company budgets allow cumulative usage above the per-task ceiling');
select is(:'company_third'::text,'reserved','unlimited company usage can continue across turns');
select is((select company_used from atum_private.company_funding_usage_0395(
  current_setting('d0.company')::uuid,current_setting('d0.member')::uuid)),1215000000::bigint,
  'native reservations contribute their ceiling once to the shared daily company budget');
select ok(not has_function_privilege('authenticated','atum.s2_company_turn(text,text,text,jsonb,text)','execute'),
  'authenticated clients cannot invoke the native billing RPC directly');
select * from finish();
rollback;
