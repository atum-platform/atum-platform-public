-- Rollback for 0335 (account-wide subscription provider connections, R1).
--
-- A connection row holds the only copy of a sealed provider credential and a subscription model
-- choice changes what every future cloud turn spends, so the rollback refuses while either exists.
-- Erase first with atum.provider_connection_erase(owner) and write an Atum cloud choice. This is
-- deliberate: a rollback must never silently destroy a person's subscription or keep using it
-- after the code that established it is gone.
begin;

do $$ begin
  if exists(select 1 from atum_private.provider_connections) then
    raise exception '0335 rollback refused: a provider connection exists';
  end if;
  if exists(select 1 from atum_private.matrix_subscription_model_choices) then
    raise exception '0335 rollback refused: a subscription model choice exists';
  end if;
  -- A live subscription grant would be left pointing at a source the rolled-back code no longer
  -- knows. Expired/stopped grants are inert and are normalised below before the 0226 bound returns.
  if exists(select 1 from atum_private.cloud_model_grants
      where model_source='opencode_go' and stopped_at is null and expires_at>clock_timestamp()) then
    raise exception '0335 rollback refused: a live subscription grant exists';
  end if;
end $$;

-- Expired subscription grants carry the 0 sentinel; 0226's check requires at least 1 once the
-- source column is gone. They are inert, so normalise them to the pre-0335 managed floor. The
-- sentinel constraint must go first: it ties the source column to the 0 value.
alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_subscription_zero_protons;
update atum_private.cloud_model_grants set model_max_turn_micro_protons=1
  where model_source='opencode_go' and model_max_turn_micro_protons=0;
alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_model_max_turn_micro_protons_check,
  add constraint cloud_model_grants_model_max_turn_micro_protons_check
    check (model_max_turn_micro_protons between 1 and 9007199254740991);

-- Restore 0236's retention body; it must stop naming the tables this rollback drops.
create or replace function atum_private.cloud_health_retention(p_batch integer default 10000) returns integer
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_terms integer; v_denials integer;
begin
  if p_batch is null or p_batch not between 1 and 20000 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  with old_terms as (
    select o.id from atum_private.matrix_lease_term_log o
      where o.started_at < clock_timestamp() - interval '14 days'
      order by o.started_at limit p_batch for update skip locked)
  delete from atum_private.matrix_lease_term_log t using old_terms where t.id = old_terms.id;
  get diagnostics v_terms = row_count;
  with old_hours as (
    select d.agent, d.reason, d.hour from atum_private.cloud_admission_denial_log d
      where d.hour < clock_timestamp() - interval '30 days'
      order by d.hour limit p_batch for update skip locked)
  delete from atum_private.cloud_admission_denial_log t using old_hours h
    where t.agent = h.agent and t.reason = h.reason and t.hour = h.hour;
  get diagnostics v_denials = row_count;
  return v_terms + v_denials;
end $$;

CREATE OR REPLACE FUNCTION atum_private.matrix_model_grant_resolve(p_owner uuid, p_agent uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare snapshot jsonb;
begin
  snapshot:=atum_private.matrix_model_choice_snapshot(p_owner,p_agent);
  return snapshot->'grant';
end $function$;


CREATE OR REPLACE FUNCTION atum_private.matrix_model_apply_grant(p_result jsonb, p_invocation uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare g atum_private.cloud_model_grants; resolved jsonb; model jsonb; changed integer; google_state text;
begin
  if p_result is null or jsonb_typeof(p_result)<>'object' or p_result#>'{grants,model}' is null then
    raise exception 'unavailable';
  end if;
  select * into g from atum_private.cloud_model_grants where invocation=p_invocation for update;
  if not found then raise exception 'unavailable'; end if;
  google_state:=atum_private.google_route_state(g.owner,g.agent);
  if google_state<>'none' then
    perform atum_private.google_protect_grant(p_invocation,g.owner,g.agent);
    model:=((p_result#>'{grants,model}')-'effort'-'policyDigest') || jsonb_build_object(
      'aliases',jsonb_build_array('google-protected'),'alias','google-protected',
      'model','google-protected','googlePolicy','limited_use_v1','latchState',google_state,
      'contextBudget',1032192,'outputBudget',16384,
      'maxTurnMicroProtons',least(17040015360,g.ceiling_micro_protons));
    return jsonb_set(p_result,'{grants,model}',model,false);
  end if;
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.model-choice:'||g.agent::text,0));
  resolved:=atum_private.matrix_model_grant_resolve(g.owner,g.agent);
  if resolved->>'state'<>'active' then
    raise exception 'matrix_denied' using detail=coalesce(resolved->>'reason','provider_unavailable');
  end if;
  update atum_private.cloud_model_grants set
    aliases=jsonb_build_array(resolved->>'alias'),model_alias=resolved->>'alias',model_choice=resolved->>'model',
    model_effort=resolved->>'effort',model_policy_digest=resolved->>'policyDigest',
    model_context_tokens=(resolved->>'contextBudget')::integer,
    model_output_tokens=(resolved->>'outputBudget')::integer,
    model_max_turn_micro_protons=(resolved->>'maxTurnMicroProtons')::bigint
    where invocation=p_invocation;
  get diagnostics changed=row_count;
  if changed<>1 then raise exception 'unavailable'; end if;
  model:=(p_result#>'{grants,model}') || jsonb_build_object(
    'aliases',jsonb_build_array(resolved->>'alias'),'alias',resolved->>'alias','model',resolved->>'model',
    'effort',resolved->>'effort','policyDigest',resolved->>'policyDigest',
    'contextBudget',(resolved->>'contextBudget')::integer,
    'outputBudget',(resolved->>'outputBudget')::integer,
    'maxTurnMicroProtons',(resolved->>'maxTurnMicroProtons')::bigint);
  return jsonb_set(p_result,'{grants,model}',model,false);
end $function$;


drop function atum.cloud_model_grant_check(text,uuid,text);
alter function atum_private.cloud_model_grant_check_pre_0335(text,uuid,text)
  rename to cloud_model_grant_check;
alter function atum_private.cloud_model_grant_check(text,uuid,text) set schema atum;


CREATE OR REPLACE FUNCTION atum_private.matrix_model_destination_snapshot(p_owner uuid, p_agent uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$

declare mp atum_private.matrix_model_policy; st atum_private.matrix_model_destination_state;
  rec atum_private.matrix_model_catalog; choices jsonb; cap bigint; today date;
  used bigint; spend_state text;
begin
  perform atum_private.matrix_model_owned_agent(p_owner,p_agent);
  select * into mp from atum_private.matrix_model_policy where singleton for share;
  if not found then raise exception 'unavailable'; end if;
  select * into rec from atum_private.matrix_model_catalog where alias=mp.default_alias and active for share;
  if not found then raise exception 'unavailable'; end if;
  select * into st from atum_private.matrix_model_destination_state where owner=p_owner and agent=p_agent;

  select coalesce(jsonb_agg(item order by ord,dest),'[]'::jsonb) into choices from (
    select 0 ord,'cloud' dest,jsonb_build_object('destination','cloud','source','atum',
      'model',c.model,'effort',c.effort) item
    from atum_private.matrix_model_choices c
    join atum_private.matrix_model_catalog k on k.alias=c.model and k.active
    where c.owner=p_owner and c.agent=p_agent
    union all
    select 1,d.destination,jsonb_build_object('destination',d.destination,'source',d.source,
      'model',d.model,'effort',d.effort)
    from atum_private.matrix_model_destination_choices d
    join atum_private.device_services s on s.owner_principal=d.owner and s.state='active'
      and 'mac:'||s.device_service_id::text=d.destination
    left join atum_private.matrix_model_catalog k on d.source='atum' and k.alias=d.model and k.active
    where d.owner=p_owner and d.agent=p_agent
      and (d.source<>'atum' or (k.alias is not null and k.efforts @> jsonb_build_array(d.effort)))
  ) rows;

  cap:=coalesce(st.daily_protons,200000);
  today:=(clock_timestamp() at time zone 'Asia/Ho_Chi_Minh')::date;
  -- 0268: one daily-spend helper for the snapshot and every admission.  It sums both ledgers --
  -- cloud model calls and attributed Mac provider attempts -- as held plus settled, ceiled once on
  -- the Ho Chi Minh day.  The value is committed spend, not a settled-only display figure; the
  -- snapshot's state therefore agrees with the refusal that the next admission would produce.
  used:=(atum_private.matrix_model_daily_spend(p_agent,today)->>'usedProtons')::bigint;
  spend_state:=case when cap=0 then 'normal' when used>=cap then 'exhausted'
    when used*100>=cap*80 then 'warning' else 'normal' end;

  return jsonb_build_object(
    'profile','atum.model-choice/1.3','agentPrincipal',p_agent,
    'revision',coalesce(st.revision,0),'policyDigest',mp.policy_digest,
    'recommended',jsonb_build_object('source','atum','model',rec.alias,'effort',rec.default_effort),
    'choices',choices,
    'dailyCap',jsonb_build_object('dailyProtons',cap,'timeZone','Asia/Ho_Chi_Minh',
      'warningPercent',80,'counts','atum_billed_only'),
    'spend',jsonb_build_object('day',to_char(today,'YYYY-MM-DD'),'usedProtons',used,'state',spend_state,
      'notice',case spend_state when 'normal' then 'none' when 'warning' then 'eighty_percent' else 'exhausted' end));
end 
$function$;


CREATE OR REPLACE FUNCTION atum.matrix_model_destination_write(p_owner uuid, p_agent uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare mp atum_private.matrix_model_policy; candidate atum_private.matrix_model_catalog;
  gate jsonb; v_request uuid; expected bigint; fingerprint text; ch jsonb; v_dest text; v_source text;
  v_model text; v_effort text; denial text; result jsonb;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input) k)
       is distinct from array['choice','expectedRevision','policyDigest','profile','requestId']
    or p_input->>'profile'<>'atum.model-choice/1.3'
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or coalesce(p_input->>'policyDigest','') !~ '^[a-f0-9]{64}$'
    or jsonb_typeof(p_input->'choice')<>'object'
    or (select array_agg(k order by k) from jsonb_object_keys(p_input->'choice') k)
       is distinct from array['destination','effort','model','source']
    or jsonb_typeof(p_input->'choice'->'destination') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'source') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'model') is distinct from 'string'
    or jsonb_typeof(p_input->'choice'->'effort') is distinct from 'string'
  then raise exception 'matrix_invalid'; end if;
  ch:=p_input->'choice';
  v_dest:=ch->>'destination'; v_source:=ch->>'source'; v_model:=ch->>'model'; v_effort:=ch->>'effort';
  if not (v_dest='cloud' or v_dest ~ '^mac:[A-Za-z0-9_-]{1,128}$')
    or not (v_source in ('atum','chatgpt_plan') or v_source ~ '^own_key:[a-z0-9][a-z0-9_-]{0,71}$')
    or v_effort not in ('low','medium','high','max')
    -- Cloud is Atum-billed only; ChatGPT-plan and own-key sources are local to a Mac.
    or (v_dest='cloud' and v_source<>'atum')
    or (v_source='atum' and (v_model !~ '^[a-z0-9][a-z0-9-]{0,39}$' or v_effort='max'))
    or (v_source<>'atum' and v_model !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$')
  then raise exception 'matrix_invalid'; end if;
  v_request:=(p_input->>'requestId')::uuid;
  expected:=(p_input->>'expectedRevision')::bigint;
  fingerprint:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  gate:=atum_private.matrix_model_destination_gate(p_owner,p_agent,v_request,fingerprint,expected);
  if gate is not null then return coalesce(gate->'_replay',gate); end if;
  select * into mp from atum_private.matrix_model_policy where singleton and active for share;
  if not found then raise exception 'unavailable'; end if;
  if not atum_private.cloud_digest_equal(mp.policy_digest,p_input->>'policyDigest') then
    return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','policy_changed','policyDigest',mp.policy_digest));
  end if;

  if v_source='atum' then
    select * into candidate from atum_private.matrix_model_catalog where alias=v_model and active for share;
    if not found then return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','model_unavailable')); end if;
    if not candidate.efforts @> jsonb_build_array(v_effort) then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason','effort_unavailable'));
    end if;
  end if;

  if v_dest='cloud' then
    -- Exactly the 1.1 write's refusal: dispatch aliases, enrolment, entitlement and consent.
    denial:=atum_private.matrix_model_eligibility(p_owner,p_agent,candidate.alias,candidate.alias);
    if denial is not null then
      return jsonb_build_object('_modelChoiceError',jsonb_build_object('reason',case denial
        when 'entitlement_required' then denial when 'consent_required' then denial when 'cost_limit' then denial
        when 'data_restricted' then denial else 'model_unavailable' end));
    end if;
    -- The matrix_model_choices trigger advances the agent-wide revision.
    insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
      values(p_owner,p_agent,1,candidate.alias,v_effort,mp.policy_digest)
      on conflict(owner,agent) do update set revision=atum_private.matrix_model_choices.revision+1,
        model=excluded.model,effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
  else
    perform 1 from atum_private.device_services s
      where s.owner_principal=p_owner and s.state='active' and 'mac:'||s.device_service_id::text=v_dest;
    if not found then raise exception 'matrix_not_found'; end if;
    insert into atum_private.matrix_model_destination_choices(owner,agent,destination,source,model,effort,policy_digest)
      values(p_owner,p_agent,v_dest,v_source,v_model,v_effort,mp.policy_digest)
      on conflict(owner,agent,destination) do update set source=excluded.source,model=excluded.model,
        effort=excluded.effort,policy_digest=excluded.policy_digest,updated_at=clock_timestamp();
    insert into atum_private.matrix_model_destination_state(owner,agent,revision) values(p_owner,p_agent,1)
      on conflict(owner,agent) do update
        set revision=atum_private.matrix_model_destination_state.revision+1,updated_at=clock_timestamp();
  end if;
  result:=atum_private.matrix_model_destination_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_model_destination_requests(owner,request_id,agent,request_hash,result)
    values(p_owner,v_request,p_agent,fingerprint,result);
  return result;
end $function$;



revoke all on function atum_private.matrix_model_grant_resolve(uuid,uuid),
  atum_private.matrix_model_apply_grant(jsonb,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_model_grant_check(text,uuid,text)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

drop trigger if exists matrix_subscription_choice_clear on atum_private.matrix_model_choices;
drop trigger if exists matrix_subscription_choice_bump on atum_private.matrix_subscription_model_choices;
drop function atum_private.matrix_subscription_choice_clear();
drop function atum_private.matrix_subscription_choice_bump();

revoke all on function atum.provider_connection_status(uuid),
  atum.provider_connection_connect(uuid,jsonb),atum.provider_connection_revoke(uuid,jsonb),
  atum.provider_connection_resolve(uuid,text),
  atum.provider_connection_edge_authorize(text),atum.provider_connection_erase(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
drop function atum.provider_connection_erase(uuid);
drop function atum.provider_connection_edge_authorize(text);
drop function atum.provider_connection_resolve(uuid,text);
drop function atum.provider_connection_revoke(uuid,jsonb);
drop function atum.provider_connection_connect(uuid,jsonb);
drop function atum.provider_connection_status(uuid);
drop function atum_private.provider_connection_status_json(uuid);
drop function atum_private.provider_connection_owner(uuid);
drop function atum_private.provider_connection_catalog_digest(text);

drop table atum_private.matrix_subscription_model_choices;
drop table atum_private.provider_connection_audit;
drop table atum_private.provider_connection_edge_calls;
drop table atum_private.provider_connection_requests;
drop table atum_private.provider_connections;
drop table atum_private.provider_connection_models;

alter table atum_private.cloud_model_grants
  drop constraint cloud_model_grants_subscription_shape,
  drop column subscription_connection_revision,
  drop column subscription_model,
  drop column model_source;

grant execute on function atum.cloud_model_grant_check(text,uuid,text) to ledger_service;

commit;
