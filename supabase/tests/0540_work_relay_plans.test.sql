\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
select no_plan();
\if :{?reuse_seed}
\else
\ir fixtures/0536_work_relay.inline-seed.sql
\endif
select set_config('r.owner',(select owner::text from atum.matrix_agents where mas_user='wrelay-a1'),true);
select set_config('r.agent',(select principal::text from atum.matrix_agents where mas_user='wrelay-a1'),true);
select set_config('r.other',(select owner::text from atum.matrix_agents where mas_user='wrelay-b1'),true);
create function pg_temp.pull(ver text) returns jsonb language plpgsql as $$
declare input jsonb;
begin
 input:=jsonb_build_object('operation','work_sync_pull','deviceServiceId','e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d','accountId',current_setting('r.owner'),'appliedSeq',0,'routeEpoch',1,'contract',ver);
 if ver='1.2' then return atum.device_service_work_sync_pull_12(current_setting('r.owner')::uuid,input); end if;
 return atum.device_service_work_sync_pull_13(current_setting('r.owner')::uuid,input);
end $$;
-- The same owner and Mac can independently report each native plan. The new
-- snapshot grants owner turns to eligible assistants without a standing grant.
create function pg_temp.plan_report(plan text, state text, at bigint) returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(current_setting('r.owner')::uuid,jsonb_build_object(
    'operation','work_subscription_report','deviceServiceId','e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',
    'accountId',current_setting('r.owner'),'routeEpoch',1,'provider',plan,'state',state,'observedAt',at)
    || case when state='connected' then jsonb_build_object('models',jsonb_build_array(jsonb_build_object('id',plan||'-model','displayName',plan||' Model'))) else '{}'::jsonb end)
$$;
create function pg_temp.plan_pick(plan text, model text, rev bigint) returns jsonb language sql as $$
  select atum.device_service_work_selection_set(current_setting('r.owner')::uuid,jsonb_build_object(
    'operation','work_selection_set','agentPrincipal',current_setting('r.agent'),'expectedRevision',rev,
    'selection',jsonb_build_object('provider','atum-work','plan',plan,'model',model)))
$$;
create function pg_temp.plan_read(plan text) returns jsonb language sql as $$
  select atum.device_service_work_subscription_state(current_setting('r.owner')::uuid,
    jsonb_build_object('operation','work_subscription_read','provider',plan))
$$;
select set_config('r.plan_now',floor(extract(epoch from clock_timestamp())*1000)::bigint::text,true);
select is(pg_temp.plan_report('claude','connected',current_setting('r.plan_now')::bigint)->>'provider','claude','same Mac reports Claude');
select is(pg_temp.plan_report('antigravity','connected',current_setting('r.plan_now')::bigint)->>'provider','antigravity','same Mac reports Antigravity separately');
select is(pg_temp.plan_read('claude')#>>'{facts,0,models,0,id}','claude-model','owner reads the native model IDs for that plan');
select is(pg_temp.plan_read('claude')#>>'{consent,state}','off','Claude has no standing grant');
select throws_ok($q$select pg_temp.plan_pick('claude','other-model',1)$q$,'P0001','matrix_denied','model absent from connected catalogs is refused');
select is(pg_temp.plan_pick('claude','claude-model',1)->>'plan','claude','connecting Claude permits selection for an entitled assistant');
select is(pg_temp.plan_pick('antigravity','antigravity-model',2)->>'plan','antigravity','connecting Antigravity permits selection independently');
select ok(not (pg_temp.pull('1.3') ? 'planConsents'),'legacy 1.3 client receives the original response shape');
select ok(not atum_private.work_consent_covers(current_setting('r.owner')::uuid,'e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',current_setting('r.agent')::uuid,'antigravity'),'unconsented Antigravity fails closed before account consent (0605)');
select is(atum.device_service_work_account_consent_set(current_setting('r.owner')::uuid,'{"operation":"work_account_consent_set","alsoWhenScheduled":true}')->>'state','on','account consent grants all plans');
with plans as (
  select jsonb_array_elements(atum.device_service_work_sync_pull_13(current_setting('r.owner')::uuid,jsonb_build_object(
    'operation','work_sync_pull','deviceServiceId','e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',
    'accountId',current_setting('r.owner'),'appliedSeq',0,'routeEpoch',1,'contract','1.3','planConsent',true))->'planConsents') p
)
select ok((select p->>'state'='on' and p->'agents' ? current_setting('r.agent') and p->'scheduledAgents' ? current_setting('r.agent') and (p->>'alsoWhenScheduled')::boolean
  from plans where p->>'provider'='antigravity'),'account consent includes scheduled work for eligible assistants');
select is(pg_temp.plan_report('claude','disconnected',current_setting('r.plan_now')::bigint)->>'state','disconnected','disconnect wins an equal-time race');
select throws_ok($q$select pg_temp.plan_pick('claude','claude-model',3)$q$,'P0001','matrix_denied','disconnect prevents a new pick');
select is(pg_temp.plan_read('antigravity')#>>'{facts,0,status}','connected','other plan is unaffected');
select ok(atum_private.work_consent_covers(current_setting('r.owner')::uuid,'e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',current_setting('r.agent')::uuid,'antigravity'),'account consent covers scheduled assistant');
update atum_private.work_agent_state set excluded=true where device_service_id='e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d' and agent_principal=current_setting('r.agent')::uuid;
select ok(not atum_private.work_consent_covers(current_setting('r.owner')::uuid,'e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d',current_setting('r.agent')::uuid,'antigravity'),'per-Mac off switch removes connection authority');
select * from finish();
rollback;
