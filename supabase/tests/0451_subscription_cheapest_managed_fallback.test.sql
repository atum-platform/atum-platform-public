begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
CREATE OR REPLACE FUNCTION pg_temp.subfb_baseline(p_result jsonb, p_invocation uuid, p_reason text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; google_state text;
begin
  select * into strict g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_choice_snapshot(g.owner,g.agent)->'grant';
  if resolved->>'state' is distinct from 'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','model_unavailable');
  end if;
  update atum_private.cloud_model_grants set model_source='atum',subscription_model=null,
    subscription_connection_revision=null,relay_device_service_id=null,relay_revision=null,
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=least((resolved->>'maxTurnMicroProtons')::bigint,g.ceiling_micro_protons)
    where invocation=p_invocation;
  model:=jsonb_build_object('token',p_result#>>'{grants,model,token}','expiresAt',floor(extract(epoch from g.expires_at)*1000),
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',least((resolved->>'maxTurnMicroProtons')::bigint,g.ceiling_micro_protons),
    'funding',g.funding,'ceilingMicroProtons',g.ceiling_micro_protons);
  -- Keep the existing Google restricted route, including its live latch checks.
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if google_state<>'none' then
    perform atum_private.google_protect_grant(p_invocation,g.owner,g.agent);
    model:=(model-'effort'-'policyDigest')||jsonb_build_object('aliases',jsonb_build_array('google-protected'),
      'alias','google-protected','model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,'maxTurnMicroProtons',least(17040015360,g.ceiling_micro_protons));
  end if;
  update atum.cloud_admission_reservations set subscription_fallback_reason=p_reason where id=g.reservation and state='open';
  if not found then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  return jsonb_set(p_result,'{grants,model}',model,false);
end $function$
;
create function pg_temp.run_fallback() returns jsonb language sql as $$
select atum_private.matrix_model_apply_managed_fallback((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid,'subscription_refused') $$;
-- Give both live catalogue models eligibility, but retain the expensive owner's choice.
update atum_private.cloud_dispatch_policy set aliases='["default","nguyet-thuc","nhat-thuc"]';
insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
select current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,1,'nhat-thuc','medium',policy_digest
from atum_private.matrix_model_policy where singleton;
create temporary table original_choice as select * from atum_private.matrix_model_choices;
create temporary table old_result as select pg_temp.subfb_baseline((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid,'subscription_refused') r;
create temporary table new_result as select pg_temp.run_fallback() r;
select is((select r#>>'{grants,model,model}' from old_result),'nhat-thuc','live predecessor reproduces expensive retained fallback');
select is((select r#>>'{grants,model,model}' from new_result),'nguyet-thuc','authorized Nguyệt Thực model chosen');
select is((select r#>>'{grants,model,alias}' from new_result),'default','default catalogue choice uses existing default grant alias');
select is((select r-'grants' from new_result),(select r-'grants' from old_result),'entire outer payload including any notice fields unchanged');
select is((select array_agg(k order by k) from new_result,jsonb_object_keys(r->'grants'->'model') k),
 (select array_agg(k order by k) from old_result,jsonb_object_keys(r->'grants'->'model') k),'model payload keys unchanged');
select is((select to_jsonb(c) from atum_private.matrix_model_choices c),(select to_jsonb(c) from original_choice c),'saved managed choice untouched');
select is((select subscription_fallback_reason from atum.cloud_admission_reservations where id=(select reservation from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid)),'subscription_refused','existing reservation updated');
update atum_private.cloud_dispatch_policy set aliases='["nhat-thuc"]';
select throws_ok('select pg_temp.run_fallback()','P0001','matrix_denied','unavailable Nguyệt Thực denies rather than promoting to Nhật Thực');
-- Review counterexample: saved Nguyệt, literal aliases allowed, default denied.
update atum_private.matrix_model_choices set model='nguyet-thuc';
update atum_private.cloud_dispatch_policy set aliases='["nguyet-thuc","nhat-thuc"]';
select is(pg_temp.subfb_baseline((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid,'subscription_refused')#>>'{grants,model,model}',
  'nguyet-thuc','live saved-Nguyệt literal-alias counterexample remains cheap');
create temporary table literal_result as select pg_temp.run_fallback() r;
select is((select r#>>'{grants,model,model}' from literal_result),'nguyet-thuc','saved-Nguyệt literal-alias fallback never promotes');
select is((select r#>>'{grants,model,alias}' from literal_result),'nguyet-thuc','emitted literal alias is the eligible alias');
select is((select model_choice from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),'nguyet-thuc','persisted grant model remains Nguyệt Thực');
update atum_private.matrix_model_choices set model='nhat-thuc';
update atum_private.cloud_dispatch_policy set aliases='["unused"]';
select throws_ok('select pg_temp.run_fallback()','P0001','matrix_denied','no eligible catalogue model retains denial');
update atum_private.cloud_dispatch_policy set aliases='["default","nhat-thuc"]';
-- Ownership/lifecycle checks must run even with a still-trusted enrollment.
savepoint inactive_agent;
-- 'Atum Bot' is reserved for the default assistant (0261), so rename before un-defaulting.
update atum.assistants set display_name='Fallback Probe',is_default=false,status='retired' where principal=current_setting('f.agent')::uuid;
select throws_ok('select pg_temp.run_fallback()','P0001','matrix_not_found','inactive assistant denied by native owned-agent guard');
rollback to savepoint inactive_agent;
savepoint inactive_principal;
update atum.principals set state='suspended' where id=current_setting('f.agent')::uuid;
select throws_ok('select pg_temp.run_fallback()','P0001','matrix_not_found','inactive agent principal denied by native guard');
rollback to savepoint inactive_principal;
savepoint inactive_owner;
update atum.principals set state='suspended' where id=current_setting('f.owner')::uuid;
select throws_ok('select pg_temp.run_fallback()','P0001','matrix_denied','inactive owner denied by native guard');
rollback to savepoint inactive_owner;
select is(atum_private.google_route_state(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid),'none','real current Google routing remains full power');
-- Exercise the retained dormant protected branch with a local route seam only;
-- google_protect_grant itself remains real, including its grant state checks.
create or replace function atum_private.google_route_state(p_owner uuid,p_agent uuid) returns text language sql as $$ select 'latched'::text $$;
create temporary table google_old as select pg_temp.subfb_baseline((select cloud_controller_operation from fd),current_setting('f.invocation')::uuid,'subscription_refused') r;
create temporary table google_new as select pg_temp.run_fallback() r;
select is((select r from google_new),(select r from google_old),'protected Google return payload byte-for-byte equivalent');
select is((select r#>>'{grants,model,alias}' from google_new),'google-protected','protected alias still applied');
select * from finish();
rollback;
