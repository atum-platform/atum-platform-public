\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;

-- 0529: the plan fact (gate 4a / G9) and the opt-in consent record (gate 4b-2) of the Work route (contract spec/work-route/v1.2).
-- A Mac reports "Codex is connected here"; the owner's app grants and revokes a default-off, scoped consent; the Mac reads it inside the
-- account sync; the cloud reads it with the agent's own credential. Nothing in any of it carries a token.

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_msg=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_msg||coalesce(':'||nullif(v_detail,''),'');
end $$;

-- ── Fixtures: an owner with two assistants and two Macs, a second owner with one assistant ──────────────────────────
select set_config('w.owner',atum.matrix_resolve_principal('https://work.test','O-WRELAY-1')->>'principal',true);
select set_config('w.other',atum.matrix_resolve_principal('https://work.test','O-WRELAY-2')->>'principal',true);
select set_config('w.a1',atum.matrix_assign_agent(current_setting('w.owner')::uuid,'https://work.test','wrelay-a1','@wrelay-a1:work.test')::text,true);
select set_config('w.a2',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values (current_setting('w.a2')::uuid,'agent');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,'https://work.test','wrelay-a2','@wrelay-a2:work.test');
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  values (current_setting('w.owner')::uuid,current_setting('w.a2')::uuid,gen_random_uuid(),'Subscription fixture two',false);
select set_config('w.b1',atum.matrix_assign_agent(current_setting('w.other')::uuid,'https://work.test','wrelay-b1','@wrelay-b1:work.test')::text,true);
select set_config('w.dev','e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
select set_config('w.dev2','e2b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',true);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,
  matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select d,current_setting('w.owner')::uuid,'MacBook Pro','26.6.2',k,atum_private.key_id(k),k,atum_private.key_id(k),'@w:work.test',m,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active'
from (values
  (current_setting('w.dev')::uuid,'WRELAYMAC1',atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg')),
  (current_setting('w.dev2')::uuid,'WRELAYMAC2',atum_private.p256_spki('MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzQA1jzcQW-YCPTcj-Z8_Jl0nUInMgICzWUqAudHJQ70kwSRyJu8CrB760jBeO10g_h2M4NNBV3kr-Km2RkhBtQ'))
) v(d,m,k);

create function pg_temp.enroll(p_dev text,p_epoch int default 1) returns jsonb language sql as $$
  select atum.device_service_work_enroll(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_enroll','deviceServiceId',p_dev,
    'socketPath','/Users/nm/.atum/w/0123456789ab/g','gateId',jsonb_build_object('deviceServiceId',p_dev,'accountId',current_setting('w.owner'),'routeEpoch',p_epoch))) $$;
create function pg_temp.pull(p_applied bigint,p_dev text default current_setting('w.dev'),p_extra jsonb default '{}') returns jsonb language sql as $$
  select atum.device_service_work_sync_pull_12(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_pull','deviceServiceId',p_dev,
    'accountId',current_setting('w.owner'),'appliedSeq',p_applied,'routeEpoch',1,'contract','1.2')||p_extra) $$;
create function pg_temp.ack(p_extra jsonb default '{}',p_applied bigint default 0) returns jsonb language sql as $$
  select atum.device_service_work_sync_ack_12(current_setting('w.owner')::uuid,jsonb_build_object('operation','work_sync_ack','deviceServiceId',current_setting('w.dev'),
    'accountId',current_setting('w.owner'),'appliedSeq',p_applied,'settledSeq',p_applied,'routeEpoch',1,'appliedAt',floor(extract(epoch from clock_timestamp())*1000))||p_extra) $$;
create function pg_temp.now_ms() returns bigint language sql as $$ select floor(extract(epoch from clock_timestamp())*1000)::bigint $$;
create function pg_temp.report(p_state text,p_at bigint,p_over jsonb default '{}',p_dev text default current_setting('w.dev'),p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(p_owner,jsonb_build_object('operation','work_subscription_report','deviceServiceId',p_dev,
    'accountId',current_setting('w.owner'),'routeEpoch',1,'provider','codex','state',p_state,'observedAt',p_at)||p_over) $$;
create function pg_temp.cset(p_agents jsonb,p_devs jsonb,p_sched boolean default false,p_over jsonb default '{}',p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_consent_set(p_owner,jsonb_build_object('operation','work_consent_set','provider','codex','agents',p_agents,'devices',p_devs,
    'alsoWhenScheduled',p_sched)||p_over) $$;
create function pg_temp.crevoke(p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_consent_revoke(p_owner,'{"operation":"work_consent_revoke","provider":"codex"}') $$;
create function pg_temp.state(p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select atum.device_service_work_subscription_state(p_owner,'{"operation":"work_subscription_read"}') $$;
create function pg_temp.snap(p_dev text default current_setting('w.dev')) returns jsonb language sql as $$
  select atum_private.work_consent_snapshot(current_setting('w.owner')::uuid,p_dev::uuid) $$;
create function pg_temp.cloud(p_cred text default current_setting('w.cred',true)) returns jsonb language sql as $$
  select atum.agent_runtime_work_subscriptions(p_cred)->'subscriptions' $$;
create function pg_temp.sorted(p_ids text[]) returns jsonb language sql as $$ select jsonb_agg(x order by x) from unnest(p_ids::uuid[]) x $$;
create function pg_temp.a1(p_dev text) returns jsonb language sql as $$
  select (select e from jsonb_array_elements(pg_temp.cloud()) e where e->>'deviceServiceId'=p_dev) $$;
select set_config('w.a1j',to_jsonb(current_setting('w.a1'))::text,true);
select set_config('w.a2j',to_jsonb(current_setting('w.a2'))::text,true);
select set_config('w.d1j',to_jsonb(current_setting('w.dev'))::text,true);
select set_config('w.d2j',to_jsonb(current_setting('w.dev2'))::text,true);
select set_config('w.t0',pg_temp.now_ms()::text,true);


select pg_temp.enroll(current_setting('w.dev'));
select pg_temp.enroll(current_setting('w.dev2'));
update atum_private.work_routes set grant_accepted_ms=1790000000000,grant_epoch=1;
select pg_temp.pull(0);
select pg_temp.report('connected',pg_temp.now_ms());
select pg_temp.cset(jsonb_build_array(current_setting('w.a1')),jsonb_build_array(current_setting('w.dev')),true);
insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
 select current_setting('w.owner')::uuid,current_setting('w.a1')::uuid,1,c.alias,c.default_effort,p.policy_digest
 from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active where p.singleton and p.active;
commit;
