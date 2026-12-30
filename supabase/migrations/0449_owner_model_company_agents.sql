-- O2 personal automation boundary. Organization identity never creates an assistant.

-- Rename exact predecessors, then rebind triggers and restore original function ACLs.

begin;

create temporary table o2_trigger_rebind on commit drop as select t.tgname,t.tgrelid::regclass::text relation,pg_get_triggerdef(t.oid) definition from pg_trigger t where t.tgfoid in (to_regprocedure('atum_private.matrix_default_assistant()'),to_regprocedure('atum_private.matrix_execution_policy_agent_default()'),to_regprocedure('atum_private.agent_routine_seed_on_assistant()'),to_regprocedure('atum_private.matrix_seed_default_pet()'),to_regprocedure('atum_private.matrix_execution_policy_assistant_default()'),to_regprocedure('atum_private.assistant_slug_for_default()'),to_regprocedure('atum_private.assistant_mirror_to_handle()'),to_regprocedure('atum_private.agent_seat_cancel_on_retire()'),to_regprocedure('atum_private.agent_sweep_assistant_lifecycle()'),to_regprocedure('atum_private.agent_sweep_warmup_lifecycle()'),to_regprocedure('atum_private.agent_sweep_warmup_retire()'),to_regprocedure('atum_private.ensure_default_routines(uuid)'),to_regprocedure('atum_private.morning_brief_zone_reconcile(uuid,text)'),to_regprocedure('atum_private.agent_sweep_warmup_activate(uuid)'),to_regprocedure('atum_private.agent_sweep_job_project(uuid)'),to_regprocedure('atum_private.renew_agent_seat(uuid)'),to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)'),to_regprocedure('atum.cloud_controller_mas_binding(uuid,uuid,text)'),to_regprocedure('atum.matrix_agent_profiles(uuid,uuid,jsonb)'),to_regprocedure('atum.matrix_store_cloud_model_binding(text,uuid,text)'),to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)'),to_regprocedure('atum.matrix_model_daily_notice(uuid,uuid,jsonb)'),to_regprocedure('atum_private.agent_sweep_warmup_zone_changed()'),to_regprocedure('atum.admin_report_assistants(integer)'),to_regprocedure('atum_private.agent_sweep_zone_changed()'));

create temporary table o2_function_acl on commit drop as select p.oid::regprocedure::text signature,a.* from pg_proc p cross join lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a where p.oid in (to_regprocedure('atum_private.matrix_default_assistant()'),to_regprocedure('atum_private.matrix_execution_policy_agent_default()'),to_regprocedure('atum_private.agent_routine_seed_on_assistant()'),to_regprocedure('atum_private.matrix_seed_default_pet()'),to_regprocedure('atum_private.matrix_execution_policy_assistant_default()'),to_regprocedure('atum_private.assistant_slug_for_default()'),to_regprocedure('atum_private.assistant_mirror_to_handle()'),to_regprocedure('atum_private.agent_seat_cancel_on_retire()'),to_regprocedure('atum_private.agent_sweep_assistant_lifecycle()'),to_regprocedure('atum_private.agent_sweep_warmup_lifecycle()'),to_regprocedure('atum_private.agent_sweep_warmup_retire()'),to_regprocedure('atum_private.ensure_default_routines(uuid)'),to_regprocedure('atum_private.morning_brief_zone_reconcile(uuid,text)'),to_regprocedure('atum_private.agent_sweep_warmup_activate(uuid)'),to_regprocedure('atum_private.agent_sweep_job_project(uuid)'),to_regprocedure('atum_private.renew_agent_seat(uuid)'),to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)'),to_regprocedure('atum.cloud_controller_mas_binding(uuid,uuid,text)'),to_regprocedure('atum.matrix_agent_profiles(uuid,uuid,jsonb)'),to_regprocedure('atum.matrix_store_cloud_model_binding(text,uuid,text)'),to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)'),to_regprocedure('atum.matrix_model_daily_notice(uuid,uuid,jsonb)'),to_regprocedure('atum_private.agent_sweep_warmup_zone_changed()'),to_regprocedure('atum.admin_report_assistants(integer)'),to_regprocedure('atum_private.agent_sweep_zone_changed()'));

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_default_assistant()'))) not in ('38ea364b0188fda9efe8431314deffae','2420be5a1cae9a1d2d59f0daae480b9b') or to_regprocedure('atum_private.matrix_default_assistant()') is null then raise exception '0449 predecessor drift: atum_private.matrix_default_assistant()'; end if; end $$;

alter function atum_private.matrix_default_assistant() rename to matrix_default_assistant_pre_0449;

revoke all on function atum_private.matrix_default_assistant_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

do $variant$ begin if md5((select prosrc from pg_proc where oid='atum_private.matrix_default_assistant_pre_0449()'::regprocedure))='2420be5a1cae9a1d2d59f0daae480b9b' then execute $held_ddl$CREATE OR REPLACE FUNCTION atum_private.matrix_default_assistant()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=(new.owner) and o.kind='organization') then return new; end if;
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal=new.owner and is_default) then
    insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
      values(new.owner,new.principal,gen_random_uuid(),'Atum Bot',true);
  end if;
  return new;
end $function$
$held_ddl$; else execute $prod_ddl$CREATE OR REPLACE FUNCTION atum_private.matrix_default_assistant()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=(new.owner) and o.kind='organization') then return new; end if;
  if new.app_id is null and not exists (
    select 1 from atum.assistants where owner_principal = new.owner and is_default) then
    insert into atum.assistants (owner_principal, principal, identity_id, display_name, is_default)
      values (new.owner, new.principal, gen_random_uuid(), 'Trợ lý', true);
  end if;
  return new;
end $function$
$prod_ddl$; end if; end $variant$;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_execution_policy_agent_default()'))) is distinct from 'e81672e11ba354ac6f0ca4a21fd693ee' then raise exception '0449 predecessor drift: atum_private.matrix_execution_policy_agent_default()'; end if; end $$;

alter function atum_private.matrix_execution_policy_agent_default() rename to matrix_execution_policy_agent_default_pre_0449;

revoke all on function atum_private.matrix_execution_policy_agent_default_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.matrix_execution_policy_agent_default()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=(new.owner) and o.kind='organization') then return new; end if;
  if new.app_id is null then
    perform atum_private.matrix_execution_policy_ensure(new.owner,new.principal);
  end if;
  return new;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_routine_seed_on_assistant()'))) is distinct from '9c396e33c5bc854ffd3c96d44c6357f4' then raise exception '0449 predecessor drift: atum_private.agent_routine_seed_on_assistant()'; end if; end $$;

alter function atum_private.agent_routine_seed_on_assistant() rename to agent_routine_seed_on_assistant_pre_0449;

revoke all on function atum_private.agent_routine_seed_on_assistant_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_routine_seed_on_assistant()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  begin perform atum_private.ensure_default_routines(new.principal);
  exception when others then raise warning '0273: default routine seed failed (assistant): %',sqlerrm; end;
  return null;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_seed_default_pet()'))) is distinct from '99412943fa068ee1a5ae1dec368ee84d' then raise exception '0449 predecessor drift: atum_private.matrix_seed_default_pet()'; end if; end $$;

alter function atum_private.matrix_seed_default_pet() rename to matrix_seed_default_pet_pre_0449;

revoke all on function atum_private.matrix_seed_default_pet_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.matrix_seed_default_pet()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare f atum_private.account_preferences; initial_pet jsonb;
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  if new.owner_principal is null or not new.is_default then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||new.owner_principal::text,149));
  insert into atum_private.matrix_pet_visits(owner,assistant) values(new.owner_principal,new.principal) on conflict(owner) do nothing;
  select * into f from atum_private.account_preferences where owner_principal=new.owner_principal for update;
  if f.snapshot->'assistants' ? new.principal::text then return new; end if;
  initial_pet:=jsonb_build_object('pet',jsonb_build_object('ref',jsonb_build_object('kind','bundled','slug','gigi'),'enabled',true,'scale',1));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(new.owner_principal,1,jsonb_build_object('schema_version',1,'assistants',jsonb_build_object(new.principal::text,initial_pet)),
      jsonb_build_object(new.principal::text,'default'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,
      snapshot=atum_private.account_preferences.snapshot||jsonb_build_object('schema_version',1,'assistants',coalesce(atum_private.account_preferences.snapshot->'assistants','{}'::jsonb)
        ||(excluded.snapshot->'assistants')),pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return new;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.matrix_execution_policy_assistant_default()'))) is distinct from 'bbbe4f7afd43e928af38715fa333e387' then raise exception '0449 predecessor drift: atum_private.matrix_execution_policy_assistant_default()'; end if; end $$;

alter function atum_private.matrix_execution_policy_assistant_default() rename to matrix_execution_policy_assistant_default_pre_0449;

revoke all on function atum_private.matrix_execution_policy_assistant_default_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.matrix_execution_policy_assistant_default()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  if new.status='active' and new.owner_principal is not null and new.principal is not null then
    perform atum_private.matrix_execution_policy_ensure(new.owner_principal,new.principal);
  end if;
  return new;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.assistant_slug_for_default()'))) is distinct from '190511800222e65e4bb7b0e60894c7e9' then raise exception '0449 predecessor drift: atum_private.assistant_slug_for_default()'; end if; end $$;

alter function atum_private.assistant_slug_for_default() rename to assistant_slug_for_default_pre_0449;

revoke all on function atum_private.assistant_slug_for_default_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.assistant_slug_for_default()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  if new.is_default and new.slug is null then
    new.slug := atum_private.default_assistant_slug(new.owner_user_id);
  end if;

  return new;
end;
$function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.assistant_mirror_to_handle()'))) not in ('36d00830e34960ad174d697eed3dc0a7','4fcdffa15ec81fbfad8d78233b308598') or to_regprocedure('atum_private.assistant_mirror_to_handle()') is null then raise exception '0449 predecessor drift: atum_private.assistant_mirror_to_handle()'; end if; end $$;

alter function atum_private.assistant_mirror_to_handle() rename to assistant_mirror_to_handle_pre_0449;

revoke all on function atum_private.assistant_mirror_to_handle_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

do $variant$ begin if md5((select prosrc from pg_proc where oid='atum_private.assistant_mirror_to_handle_pre_0449()'::regprocedure))='4fcdffa15ec81fbfad8d78233b308598' then execute $held_ddl$CREATE OR REPLACE FUNCTION atum_private.assistant_mirror_to_handle()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  if pg_trigger_depth() > 1 or not new.is_default then
    return new;
  end if;
  update atum.handles
    set assistant_name = new.display_name, assistant_naming_state = 'done'
    where user_id = new.owner_user_id
      and not (assistant_name is null and new.display_name in ('Trợ lý','Atum','Atum Bot'))
      and assistant_name is distinct from new.display_name;
  return new;
end;
$function$
$held_ddl$; else execute $prod_ddl$CREATE OR REPLACE FUNCTION atum_private.assistant_mirror_to_handle()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  if pg_trigger_depth() > 1 or not new.is_default then
    return new;
  end if;
  update atum.handles
    set assistant_name = new.display_name, assistant_naming_state = 'done'
    where user_id = new.owner_user_id
      -- Registering a placeholder is not a naming choice. Preserve both the
      -- unprompted greeting and an explicit deferral (done + NULL). Both
      -- placeholders count: the legacy one and the product name that replaced
      -- it.
      and not (assistant_name is null and new.display_name in ('Trợ lý', 'Atum'))
      and assistant_name is distinct from new.display_name;
  return new;
end;
$function$
$prod_ddl$; end if; end $variant$;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_seat_cancel_on_retire()'))) is distinct from '061dff0bec5e53de67c2e5ad2f8cf4b6' then raise exception '0449 predecessor drift: atum_private.agent_seat_cancel_on_retire()'; end if; end $$;

alter function atum_private.agent_seat_cancel_on_retire() rename to agent_seat_cancel_on_retire_pre_0449;

revoke all on function atum_private.agent_seat_cancel_on_retire_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_seat_cancel_on_retire()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (new.owner_principal) is not null and exists(select 1 from atum.principals o where o.id=(new.owner_principal) and o.kind='organization') then return new; end if;
  if tg_op = 'UPDATE' and new.status = 'retired' and old.status = 'active' then
    update atum_private.agent_hire_seats set renewal_enabled = false where assistant_id = new.id;
  end if;
  return new;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_assistant_lifecycle()'))) is distinct from '9e42cffa8d02324ce394e7970195e270' then raise exception '0449 predecessor drift: atum_private.agent_sweep_assistant_lifecycle()'; end if; end $$;

alter function atum_private.agent_sweep_assistant_lifecycle() rename to agent_sweep_assistant_lifecycle_pre_0449;

revoke all on function atum_private.agent_sweep_assistant_lifecycle_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_sweep_assistant_lifecycle()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare v_agent uuid:=case when tg_op='DELETE' then old.principal else new.principal end;
begin
  -- O2: ownership kind is a server-owned database fact.
  if (case when tg_op='DELETE' then old.owner_principal else new.owner_principal end) is not null and exists(select 1 from atum.principals o where o.id=(case when tg_op='DELETE' then old.owner_principal else new.owner_principal end) and o.kind='organization') then return case when tg_op='DELETE' then old else new end; end if;
  if tg_op='DELETE' or new.status<>'active' then
    update atum_private.cloud_occurrences set expires_at=least(expires_at,clock_timestamp())
      where agent=v_agent and kind='followup_sweep' and state='dispatched';
    perform atum_private.agent_sweep_recover_expired(v_agent);
    update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
      updated_at=clock_timestamp() where agent=v_agent and kind='followup_sweep' and state='claimed';
    delete from atum_private.agent_sweep_findings where agent=v_agent;
    delete from atum_private.agent_sweep_native_authorizations where agent=v_agent;
    delete from atum_private.agent_sweep_setting_requests where assistant=old.id;
    delete from atum_private.agent_sweep_state where agent=v_agent;
    if tg_op='DELETE' then return old; end if;
    return new;
  end if;
  if new.owner_principal is not null and new.principal is not null
    and exists(select 1 from atum.matrix_agents m where m.owner=new.owner_principal and m.principal=new.principal and m.app_id is null)
  then
    insert into atum_private.agent_sweep_state(agent,owner,assistant,next_due_at)
      values(new.principal,new.owner_principal,new.id,
        atum_private.agent_sweep_next_boundary(new.principal,clock_timestamp()))
      on conflict(agent) do nothing;
  end if;
  return new;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_lifecycle()'))) is distinct from '142a54175978cb3c8202eb515bbf25d7' then raise exception '0449 predecessor drift: atum_private.agent_sweep_warmup_lifecycle()'; end if; end $$;

alter function atum_private.agent_sweep_warmup_lifecycle() rename to agent_sweep_warmup_lifecycle_pre_0449;

revoke all on function atum_private.agent_sweep_warmup_lifecycle_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_sweep_warmup_lifecycle()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
begin
  -- O2: ownership kind is a server-owned database fact.
  if (case when tg_op='DELETE' then old.owner_principal else new.owner_principal end) is not null and exists(select 1 from atum.principals o where o.id=(case when tg_op='DELETE' then old.owner_principal else new.owner_principal end) and o.kind='organization') then return case when tg_op='DELETE' then old else new end; end if;
  if tg_op<>'DELETE' and new.status='active' and new.principal is not null then
    perform atum_private.agent_sweep_warmup_activate(new.principal);
  end if;
  return case when tg_op='DELETE' then old else new end;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_retire()'))) is distinct from 'ec2ce3b8fe8616603904b6fd096feda7' then raise exception '0449 predecessor drift: atum_private.agent_sweep_warmup_retire()'; end if; end $$;

alter function atum_private.agent_sweep_warmup_retire() rename to agent_sweep_warmup_retire_pre_0449;

revoke all on function atum_private.agent_sweep_warmup_retire_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_sweep_warmup_retire()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare v_agent uuid:=case when tg_op='DELETE' then old.principal else new.principal end;
begin
  -- O2: ownership kind is a server-owned database fact.
  if (case when tg_op='DELETE' then old.owner_principal else new.owner_principal end) is not null and exists(select 1 from atum.principals o where o.id=(case when tg_op='DELETE' then old.owner_principal else new.owner_principal end) and o.kind='organization') then return case when tg_op='DELETE' then old else new end; end if;
  if tg_op='DELETE' or new.status<>'active' then
    update atum_private.cloud_occurrences set state=case when state='claimed' then 'skipped' else state end,
      skip_reason=case when state='claimed' then 'revoked' else skip_reason end,
      expires_at=case when state='dispatched' then least(expires_at,clock_timestamp()) else expires_at end,
      lease_token=case when state='claimed' then null else lease_token end,updated_at=clock_timestamp()
      where agent=v_agent and kind='warmup_nudge' and state in ('claimed','dispatched');
    delete from atum_private.agent_sweep_native_authorizations where agent=v_agent
      and occurrence in (select id from atum_private.cloud_occurrences where agent=v_agent and kind='warmup_nudge');
  end if;
  return case when tg_op='DELETE' then old else new end;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.ensure_default_routines(uuid)'))) is distinct from '209dcaa8d8028191306c117feefeed09' then raise exception '0449 predecessor drift: atum_private.ensure_default_routines(uuid)'; end if; end $$;

alter function atum_private.ensure_default_routines(uuid) rename to ensure_default_routines_pre_0449;

revoke all on function atum_private.ensure_default_routines_pre_0449(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.ensure_default_routines(p_agent uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.assistants; v_key text; v_made integer:=0;
  v_schedule jsonb;
  v_enabled boolean; v_routine uuid; v_zone text; v_next timestamptz; v_locale text; v_title text; r atum_private.agent_routines;
begin
  -- O2: ownership kind is a server-owned database fact.
  select * into a from atum.assistants s where s.principal=p_agent and s.is_default and s.status='active';
  if not found then return 0; end if;
  if exists(select 1 from atum.principals o where o.id=a.owner_principal and o.kind='organization') then return 0; end if;
  for v_key in select unnest(array['hoi_tham','weekly_roundup']) loop
  v_schedule:=case when v_key='hoi_tham' then '{"kind":"daily","hour":8,"minute":0}'::jsonb else '{"kind":"weekly","weekdays":[1],"hour":8,"minute":0}'::jsonb end;
  select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent=p_agent;
  if not found then
    select s.enabled into v_enabled from atum_private.agent_routine_seed_settings s where s.seed_key=v_key and s.agent is null;
  end if;
  if not coalesce(v_enabled,false) then continue; end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-seed:'||p_agent::text,228));
  if exists(select 1 from atum_private.agent_routine_seeds where agent=p_agent and seed_key=v_key) then continue; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-routine-quota:'||a.id::text,228));

  select id into v_routine from atum_private.agent_routines
    where owner=a.owner_principal and assistant=a.id and title = any(case when v_key='hoi_tham' then array['Hỏi thăm','Morning brief'] else array['Tổng kết tuần','Weekly roundup'] end) order by created_at,id limit 1;
  if found then
    insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,v_routine);
    continue;
  end if;
  if (select count(*) from atum_private.agent_routines where owner=a.owner_principal and assistant=a.id)>=64 then
    continue;
  end if;

  select z.zone into v_zone from atum_private.owner_time_zones z
    where z.owner=a.owner_principal and exists(select 1 from pg_timezone_names n where n.name=z.zone);
  if not found then continue; end if;
  v_locale:=case when v_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
  v_title:=case when v_key='hoi_tham' then case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end else case when v_locale='vi' then 'Tổng kết tuần' else 'Weekly roundup' end end;
  v_next:=atum_private.agent_routine_next_at(v_schedule,v_zone,case when v_key='weekly_roundup' then greatest(clock_timestamp(),a.created_at+interval '3 days') else clock_timestamp() end);
  if v_next is null then continue; end if;
  insert into atum_private.agent_routines(owner,assistant,agent,title,instruction,schedule,timezone,
    enabled,notifications,next_run_at)
  values(a.owner_principal,a.id,p_agent,v_title,case when v_key='hoi_tham' then atum_private.hoi_tham_instruction_v6(v_locale) else atum_private.weekly_roundup_instruction_v1() end,v_schedule,v_zone,true,true,v_next)
  returning * into r;
  insert into atum_private.agent_routine_seeds(agent,seed_key,routine) values(p_agent,v_key,r.id);
  v_made:=v_made+1;
  end loop;
  return v_made;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.morning_brief_zone_reconcile(uuid,text)'))) is distinct from '0965ca5fe7ebe013c05401cdd5211cfb' then raise exception '0449 predecessor drift: atum_private.morning_brief_zone_reconcile(uuid,text)'; end if; end $$;

alter function atum_private.morning_brief_zone_reconcile(uuid,text) rename to morning_brief_zone_reconcile_pre_0449;

revoke all on function atum_private.morning_brief_zone_reconcile_pre_0449(uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.morning_brief_zone_reconcile(p_owner uuid, p_zone text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.assistants; r atum_private.agent_routines; v_locale text; v_next timestamptz; changed integer:=0; made integer:=0;
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=(p_owner) and o.kind='organization') then return 0; end if;
  if p_owner is null or p_zone is null or not exists(select 1 from pg_timezone_names n where n.name=p_zone) then return 0; end if;
  select * into a from atum.assistants s where s.owner_principal=p_owner and s.is_default and s.status='active';
  if not found then return 0; end if;
  select routine.* into r from atum_private.agent_routine_seeds seed join atum_private.agent_routines routine on routine.id=seed.routine
    where seed.agent=a.principal and seed.seed_key='hoi_tham' and routine.owner=a.owner_principal
      and routine.assistant=a.id and routine.agent=a.principal for update of routine;
  if found and p_zone<>r.timezone
    and (r.revision=1 or exists(select 1 from atum_private.morning_brief_v6_repairs v6
      where v6.routine=r.id and r.revision=v6.from_revision+1
        and (v6.from_revision=1 or exists(
      select 1 from atum_private.morning_brief_v5_repairs v5
      where v5.routine=r.id and v6.from_revision=v5.from_revision+1
        and (v5.from_revision=1 or exists(
          select 1 from atum_private.morning_brief_v4_repairs v4
          where v4.routine=r.id and v5.from_revision=v4.from_revision+1
            and (v4.from_revision=1 or (v4.from_revision=2 and exists(
              select 1 from atum_private.morning_brief_v3_repairs v3
              where v3.routine=r.id and v3.from_revision=1)))))))))
    and r.timezone='Asia/Ho_Chi_Minh' and r.title='Hỏi thăm'
    and r.schedule='{"kind":"daily","hour":8,"minute":0}'::jsonb and r.enabled and r.notifications
    and r.manual_run_at is null and r.instruction=atum_private.hoi_tham_instruction_v6('vi') then
    v_locale:=case when p_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'vi' else 'en' end;
    v_next:=atum_private.agent_routine_next_at(r.schedule,p_zone,clock_timestamp());
    if v_next is not null then
      update atum_private.agent_routines set title=case when v_locale='vi' then 'Hỏi thăm' else 'Morning brief' end,
        instruction=atum_private.hoi_tham_instruction_v6(v_locale),timezone=p_zone,next_run_at=v_next,
        revision=revision+1,updated_at=clock_timestamp() where id=r.id;
      changed:=1;
    end if;
  end if;
  select routine.* into r from atum_private.agent_routine_seeds seed
    join atum_private.agent_routines routine on routine.id=seed.routine
    where seed.agent=a.principal and seed.seed_key='weekly_roundup'
      and routine.owner=p_owner and routine.agent=a.principal and routine.assistant=a.id for update of routine;
  if found and r.revision=1 and r.timezone='Asia/Ho_Chi_Minh' and p_zone<>r.timezone
    and r.title='Tổng kết tuần' and r.schedule='{"kind":"weekly","weekdays":[1],"hour":8,"minute":0}'::jsonb
    and r.enabled and r.notifications and r.manual_run_at is null
    and r.instruction=atum_private.weekly_roundup_instruction_v1() then
    update atum_private.agent_routines set timezone=p_zone,
      title=case when p_zone in ('Asia/Ho_Chi_Minh','Asia/Saigon') then 'Tổng kết tuần' else 'Weekly roundup' end,
      next_run_at=atum_private.agent_routine_next_at(r.schedule,p_zone,greatest(clock_timestamp(),a.created_at+interval '3 days')),
      revision=revision+1,updated_at=clock_timestamp() where id=r.id;
    changed:=changed+1;
  end if;
  made:=atum_private.ensure_default_routines(a.principal);
  return changed+made;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_activate(uuid)'))) is distinct from 'b6dd3ce89d608d8174a9b2411d37a367' then raise exception '0449 predecessor drift: atum_private.agent_sweep_warmup_activate(uuid)'; end if; end $$;

alter function atum_private.agent_sweep_warmup_activate(uuid) rename to agent_sweep_warmup_activate_pre_0449;

revoke all on function atum_private.agent_sweep_warmup_activate_pre_0449(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_sweep_warmup_activate(p_agent uuid)
 RETURNS atum_private.agent_sweep_state
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare s atum_private.agent_sweep_state; a atum.assistants; p atum_private.agent_sweep_policy; v_zone text;
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=((select m.owner from atum.matrix_agents m where m.principal=p_agent)) and o.kind='organization') then return null; end if;
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found then return null; end if;
  select * into a from atum.assistants where principal=p_agent and status='active';
  select * into p from atum_private.agent_sweep_policy where singleton;
  if a.id is null or a.created_at<p.warmup_cutover_at or s.warmup_anchor_at is not null then return s; end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=s.owner;
  update atum_private.agent_sweep_state set warmup_anchor_at=a.created_at,warmup_next_index=1,
    warmup_next_due_at=case when v_zone is null then a.created_at+interval '5 minutes'
      else atum_private.agent_sweep_warmup_due(a.created_at,1,v_zone) end,
    warmup_release_count=0,
    next_due_at=greatest(next_due_at,a.created_at+interval '2 hours'),updated_at=clock_timestamp()
    where agent=p_agent returning * into s;
  return s;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_job_project(uuid)'))) is distinct from '107d2dac8b0e4029c0eef407f64f96ef' then raise exception '0449 predecessor drift: atum_private.agent_sweep_job_project(uuid)'; end if; end $$;

alter function atum_private.agent_sweep_job_project(uuid) rename to agent_sweep_job_project_pre_0449;

revoke all on function atum_private.agent_sweep_job_project_pre_0449(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.agent_sweep_job_project(p_agent uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  j atum_private.agent_jobs; d atum_private.agent_job_definitions;
  r atum_private.agent_routines; n jsonb; e jsonb; h text; rev bigint;
  jid text:='as_'||replace(p_agent::text,'-','');
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=((select m.owner from atum.matrix_agents m where m.principal=p_agent)) and o.kind='organization') then return ; end if;
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found or not s.native_job_active then return; end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  select * into j from atum_private.agent_jobs where job_id=jid for update;
  select * into d from atum_private.agent_job_definitions where job_id=jid and definition_revision=j.definition_revision;
  -- Reuse Hermes definition shape; interval is descriptive. The durable due pointer is authoritative.
  r.id:=p_agent; r.title:='Follow-up sweep'; r.instruction:='Evaluate trusted sweep evidence using the sweep execution profile.';
  r.schedule:=jsonb_build_object('kind','daily','hour',8,'minute',0);
  n:=atum_private.agent_job_native_definition(r)||jsonb_build_object('id',jid,
    'origin',jsonb_build_object('platform','atum','kind','managed_job','job_id',jid),
    'schedule',jsonb_build_object('kind','interval','minutes',p.source_interval_ms/60000,'display','Managed sweep'),
    'schedule_display','Managed sweep','model',p.everyday_model,'reasoning_effort',p.everyday_effort,
    'enabled_toolsets','[]'::jsonb);
  e:=jsonb_build_object('profile','atum.managed-sweep-extension/1',
    'source',jsonb_build_object('kind','sweep','agentPrincipal',p_agent,'occurrenceScheduleId','sys_followup_sweep_v1'),
    'sweep',jsonb_build_object('settingsRevision',s.settings_revision,'policyVersion',p.version,
      'policyDigest',p.policy_digest,'occurrenceDefinitionDigest',p.definition_digest,
      'intervalMs',p.source_interval_ms,'quietMs',p.quiet_ms,
      'normalStartHour',p.normal_start_hour,'normalEndHour',p.normal_end_hour,
      'warmupOffsetsMs',to_jsonb(p.warmup_offsets_ms),
      'warmupAnchorAt',case when s.warmup_anchor_at is null then null else floor(extract(epoch from s.warmup_anchor_at)*1000) end,
      'warmupNextIndex',s.warmup_next_index,
      'nextDueAt',floor(extract(epoch from s.next_due_at)*1000),
      'warmupNextDueAt',case when s.warmup_next_due_at is null then null else floor(extract(epoch from s.warmup_next_due_at)*1000) end),
    'execution',jsonb_build_object('class','sweep','budgetClass','sweep',
      'admission','agent-sweep','requestId','armId','executionProfile','atum.native-sweep/1'));
  if d.job_id is not null and d.native_definition=n and d.atum_extension=e then
    rev:=d.definition_revision; h:=d.definition_digest;
  else
    rev:=coalesce(j.definition_revision,0)+1;
    h:=atum_private.agent_job_definition_digest(jid,rev,n,e);
    insert into atum_private.agent_job_definitions(job_id,definition_revision,definition_digest,native_definition,atum_extension)
      values(jid,rev,h,n,e);
  end if;
  insert into atum_private.agent_jobs(job_id,owner,assistant,agent,source_kind,source_id,
    definition_revision,definition_digest,execution_generation,clock_state,enabled,source_schedule_kind,
    scheduled_next_run_at,manual_run_at,last_claimed_at,created_at)
    values(jid,s.owner,s.assistant,s.agent,'sweep',s.agent,rev,h,1,'external',s.enabled,'sweep',
      least(s.next_due_at,s.warmup_next_due_at),null,s.last_claimed_at,clock_timestamp())
    on conflict(job_id) do update set definition_revision=excluded.definition_revision,
      definition_digest=excluded.definition_digest,enabled=excluded.enabled,
      scheduled_next_run_at=excluded.scheduled_next_run_at,last_claimed_at=excluded.last_claimed_at,
      updated_at=clock_timestamp();
  if s.active_occurrence is null then perform atum_private.agent_job_arm_reconcile(jid); end if;
end $function$
;

do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.renew_agent_seat(uuid)'))) is distinct from 'f410935309c5610e98e761feec8911fd' then raise exception '0449 predecessor drift: atum_private.renew_agent_seat(uuid)'; end if; end $$;

alter function atum_private.renew_agent_seat(uuid) rename to renew_agent_seat_pre_0449;

revoke all on function atum_private.renew_agent_seat_pre_0449(uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

CREATE OR REPLACE FUNCTION atum_private.renew_agent_seat(p_seat uuid)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare s atum_private.agent_hire_seats; attempt_time timestamptz := clock_timestamp();
  next_end timestamptz;
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=((select seat.owner from atum_private.agent_hire_seats seat where seat.id=p_seat)) and o.kind='organization') then return 'not_due'; end if;
  select * into s from atum_private.agent_hire_seats where id = p_seat for update;
  if not found or not s.renewal_enabled or s.next_attempt_at > attempt_time then return 'not_due'; end if;
  if s.period_end > attempt_time then return 'not_due'; end if;
  if not exists (select 1 from atum.assistants where id = s.assistant_id and owner_principal = s.owner and status = 'active') then
    update atum_private.agent_hire_seats set renewal_enabled = false where id = s.id;
    return 'retired';
  end if;
  next_end := case when s.period_end < attempt_time
    then greatest(s.period_end + interval '30 days', attempt_time + interval '30 days')
    else s.period_end + interval '30 days' end;
  begin
    -- Idempotent per (seat, period): a retry of the same period replays, never double-charges.
    perform ledger.charge(s.owner, s.price_micro_protons, 'agent_hire_renewal',
      'agent-seat:' || s.assistant_id::text || ':' || (s.period_number + 1)::text,
      'seat-renewal:' || s.id::text || ':' || (s.period_number + 1)::text);
    update atum_private.agent_hire_seats set period_number = period_number + 1,
      period_start = case when s.period_end < attempt_time then attempt_time else s.period_end end,
      period_end = next_end,
      renewal_error = null,
      next_attempt_at = next_end
      where id = s.id;
    return 'renewed';
  exception when raise_exception or object_not_in_prerequisite_state then
    if sqlerrm not in ('ledger_insufficient_protons', 'ledger_unknown_principal') then raise; end if;
    update atum_private.agent_hire_seats set renewal_error = 'insufficient_protons',
      next_attempt_at = attempt_time + interval '15 minutes' where id = s.id;
    return 'insufficient_protons';
  end;
end $function$
;

-- Round 3 personal boundary: cloud_controller_assignments.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_assignments(uuid,text,bigint)'))) is distinct from 'e54fceb3956b40065ca7cd5495e08e75' then raise exception '0449 predecessor drift: atum.cloud_controller_assignments(uuid,text,bigint)'; end if; end $$;
alter function atum.cloud_controller_assignments(uuid,text,bigint) rename to cloud_controller_assignments_pre_0449;
revoke all on function atum.cloud_controller_assignments_pre_0449(uuid,text,bigint) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.cloud_controller_assignments(
  p_controller uuid,p_credential_digest text,p_after bigint default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
  if p_after is not null and p_after<0 then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(item order by change_id),'[]'::jsonb) into result from (
    select e.change_id,jsonb_strip_nulls(jsonb_build_object(
      'changeId',e.change_id,'executorId',e.executor,'enrollmentId',e.id,
      'kind',e.kind,'ownerPrincipal',e.owner,'_ownerIssuer',coalesce(b.issuer,m.issuer),
      '_ownerMasUser',coalesce(b.subject,oi.subject),'agentPrincipal',e.agent,
      'agentUserId',m.matrix_user,'deviceId',x.device,'enrollmentState',e.state,
      'trust',e.trust,'disclosureVersion',e.disclosure_version,
      'ownerDevice',e.owner_device,'conversationBootstrap',
        case when lifecycle.request is not null and lifecycle.room_id is null then true end,
      'ownerTimeZone',(select z.zone from atum_private.owner_time_zones z where z.owner=e.owner),
      'ownerLocation',(select case when l.enabled and coalesce(l.city,l.region,l.country) is not null
          then jsonb_strip_nulls(jsonb_build_object('city',l.city,'region',l.region,'country',l.country))
        end from atum_private.owner_locations l where l.owner=e.owner),
      'ownerLanguage',(select g.language from atum_private.owner_languages g where g.owner=e.owner),
      'handoffUntil',case when e.handoff_until is null then null
        else floor(extract(epoch from e.handoff_until)*1000) end)) item
    from atum_private.cloud_enrollments e join atum.matrix_executors x on x.id=e.executor
      left join atum.matrix_agents m on m.principal=e.agent and m.owner=e.owner
      left join atum_private.cloud_owner_reader_bindings b on b.enrollment=e.id
      left join atum.principal_identities oi on oi.principal=e.owner and oi.issuer=m.issuer
      left join atum_private.mobile_agent_lifecycle_requests lifecycle on lifecycle.enrollment=e.id
    where e.kind in ('cloud','owner_reader') and exists(select 1 from atum.principals owner_kind where owner_kind.id=e.owner and owner_kind.kind='human') and e.controller=p_controller and (p_after is null or e.change_id>p_after)
      and (e.state<>'revoked' or e.updated_at>clock_timestamp()-interval '24 hours')
    order by e.change_id limit 100
  ) rows;
  return jsonb_build_object('assignments',result,
    'cursor','c'||coalesce((result->-1->>'changeId')::bigint,p_after,0),'pollAfterMs',5000,'companyAgentNative',jsonb_build_object('version',1));
end $$;

-- Round 3 personal boundary: cloud_controller_mas_binding.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_mas_binding(uuid,uuid,text)'))) is distinct from 'd2d7713c48545b3f56b99b87d02434e6' then raise exception '0449 predecessor drift: atum.cloud_controller_mas_binding(uuid,uuid,text)'; end if; end $$;
alter function atum.cloud_controller_mas_binding(uuid,uuid,text) rename to cloud_controller_mas_binding_pre_0449;
revoke all on function atum.cloud_controller_mas_binding_pre_0449(uuid,uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.cloud_controller_mas_binding(p_controller uuid,p_executor uuid,p_credential_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; a atum.matrix_agents; b atum_private.cloud_owner_reader_bindings; oi atum.principal_identities;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.state in ('revoking','revoked') then raise exception 'matrix_denied'; end if;
  if e.kind not in ('cloud','owner_reader') or not exists(select 1 from atum.principals where id=e.owner and kind='human') then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and owner=e.owner for share;
  if x.id is null then raise exception 'matrix_denied'; end if;
  if e.kind='owner_reader' then
    select * into b from atum_private.cloud_owner_reader_bindings where enrollment=e.id;
    select * into oi from atum.principal_identities where principal=e.owner and issuer=b.issuer and subject=b.subject for share;
    if b.enrollment is null or oi.principal is null then raise exception 'matrix_denied'; end if;
    return jsonb_build_object('kind','owner_reader','issuer',b.issuer,'masUser',b.subject,'ownerMasUser',b.subject,
      'ownerPrincipal',e.owner,'agentPrincipal',null,'deviceId',x.device);
  end if;
  select * into a from atum.matrix_agents where owner=e.owner and principal=e.agent and app_id is null for share;
  select * into oi from atum.principal_identities where principal=e.owner and issuer=a.issuer for share;
  if a.principal is null or oi.principal is null then raise exception 'matrix_denied'; end if;
  return jsonb_build_object('kind','cloud','issuer',a.issuer,'masUser',a.mas_user,'ownerMasUser',oi.subject,
    'ownerPrincipal',e.owner,'agentPrincipal',a.principal,'userId',a.matrix_user,'deviceId',x.device);
end $$;

-- Round 3 personal boundary: matrix_agent_profiles.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_agent_profiles(uuid,uuid,jsonb)'))) is distinct from '2602e0b23870b8dbf26c7200530cedea' then raise exception '0449 predecessor drift: atum.matrix_agent_profiles(uuid,uuid,jsonb)'; end if; end $$;
alter function atum.matrix_agent_profiles(uuid,uuid,jsonb) rename to matrix_agent_profiles_pre_0449;
revoke all on function atum.matrix_agent_profiles_pre_0449(uuid,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.matrix_agent_profiles(p_owner uuid,p_origin uuid,p_input jsonb)
returns jsonb language sql security definer set search_path=pg_catalog,pg_temp as $$
  select case when exists(select 1 from atum.principals where id=p_owner and kind='human') then atum_private.agent_profiles(p_owner,p_origin,p_input,null,false) else jsonb_build_object('error','denied') end;
$$;

-- Round 3 personal boundary: matrix_store_cloud_model_binding.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_store_cloud_model_binding(text,uuid,text)'))) is distinct from 'b0bbc7d0693dd165e9b8b766b2d2145f' then raise exception '0449 predecessor drift: atum.matrix_store_cloud_model_binding(text,uuid,text)'; end if; end $$;
alter function atum.matrix_store_cloud_model_binding(text,uuid,text) rename to matrix_store_cloud_model_binding_pre_0449;
revoke all on function atum.matrix_store_cloud_model_binding_pre_0449(text,uuid,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.matrix_store_cloud_model_binding(
  p_token_digest text,p_controller uuid,p_credential_digest text
) returns jsonb language plpgsql security definer set search_path='' as $$
declare admitted jsonb;result jsonb;
begin
  begin admitted:=atum.cloud_model_grant_check(p_token_digest,p_controller,p_credential_digest);
  exception when sqlstate 'P0001' then
    if sqlerrm='matrix_denied' then raise exception 'matrix_denied' using errcode='42501';end if;raise;end;
  if admitted->>'state' is distinct from 'active' then raise exception 'matrix_denied' using errcode='42501';end if;
  if admitted->>'funding'='company_wallet' and admitted->>'grantProfile' in
      ('atum.company-ai/1','atum.company-private-cos/1','atum.company-ai/2','atum.company-private-cos/2') then
    return jsonb_build_object('kind','company_wallet');end if;
  if admitted->>'funding'='company_wallet' or coalesce(admitted->>'grantProfile','') like 'atum.company-%' then raise exception 'matrix_denied' using errcode='42501'; end if;
  select jsonb_build_object('owner',g.owner,'assistantId',s.id,'executorId',g.executor,'conversationId',i.room) into result
    from atum_private.cloud_model_grants g join atum.matrix_invocations i on i.fence=g.invocation
    join atum.principals owner_kind on owner_kind.id=g.owner and owner_kind.kind='human'
    join atum.assistants s on s.principal=g.agent and s.owner_principal=g.owner and s.status='active'
    where g.token_digest=p_token_digest and g.controller=p_controller and g.owner=(admitted->>'owner')::uuid;
  if result is null then raise exception 'matrix_denied' using errcode='42501';end if;return result;
end $$;

-- Round 3 personal boundary: cloud_controller_agent_lifecycle_room.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)'))) is distinct from '4cf64343afdb7512c502f97fca911f50' then raise exception '0449 predecessor drift: atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text)'; end if; end $$;
alter function atum.cloud_controller_agent_lifecycle_room(uuid,uuid,text,text) rename to cloud_controller_agent_lifecycle_room_pre_0449;
revoke all on function atum.cloud_controller_agent_lifecycle_room_pre_0449(uuid,uuid,text,text) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.cloud_controller_agent_lifecycle_room(
  p_controller uuid,p_executor uuid,p_credential_digest text,p_room text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_enrollment atum_private.cloud_enrollments;
  v_row atum_private.mobile_agent_lifecycle_requests;
begin
  if p_room is null or length(p_room) not between 2 and 1024 or p_room !~ '^![!-~]+$'
    then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.mobile-agent-lifecycle-executor:'||p_executor::text,232));
  select * into v_enrollment from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud'
      and state not in ('revoking','revoked') for share;
  if not found then raise exception 'matrix_denied'; end if;
  if not exists(select 1 from atum.principals where id=v_enrollment.owner and kind='human') then raise exception 'matrix_denied'; end if;
  select lifecycle.* into v_row from atum_private.mobile_agent_lifecycle_requests lifecycle
    where lifecycle.enrollment=v_enrollment.id and lifecycle.owner=v_enrollment.owner
      and lifecycle.agent=v_enrollment.agent for update;
  -- The row exists only for the phone/sign-up lifecycle.  An existing binding is never replaced;
  -- a roomless row is bound here exactly as in 0233/0312 so its bootstrap bit clears.
  if found then
    if v_row.room_id is not null and v_row.room_id<>p_room
      then raise exception 'matrix_conflict' using errcode='PT409'; end if;
    if v_row.room_id is null then
      update atum_private.mobile_agent_lifecycle_requests set room_id=p_room,
        updated_at=clock_timestamp() where owner=v_row.owner and request=v_row.request;
      -- Assignment polling must observe that conversationBootstrap changed to false.
      update atum_private.cloud_enrollments set updated_at=clock_timestamp()
        where id=v_enrollment.id;
    end if;
  end if;
  -- 0312: the room just bound (or bound earlier and not yet recorded) is the agent's canonical
  -- room, for `GET /agents` `roomId` and the follow-up sweep claim.  An existing mapping is never
  -- replaced; a failure here never fails the binding.
  if atum_private.canonical_room_fits(p_room)
    and not exists(select 1 from atum_private.canonical_rooms r
      where r.owner=v_enrollment.owner and r.agent=v_enrollment.agent) then
    begin
      perform atum_private.canonical_room_record(v_enrollment.owner,null,v_enrollment.agent,p_room);
    exception when others then
      null;
    end;
  end if;
  return jsonb_build_object('profile','atum.controller-agent-lifecycle/1','roomId',p_room);
end $$;

-- Round 3 personal boundary: matrix_model_daily_notice.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.matrix_model_daily_notice(uuid,uuid,jsonb)'))) is distinct from 'debf57400cf3f06e58dd6ec71a09ec15' then raise exception '0449 predecessor drift: atum.matrix_model_daily_notice(uuid,uuid,jsonb)'; end if; end $$;
alter function atum.matrix_model_daily_notice(uuid,uuid,jsonb) rename to matrix_model_daily_notice_pre_0449;
revoke all on function atum.matrix_model_daily_notice_pre_0449(uuid,uuid,jsonb) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.matrix_model_daily_notice(p_owner uuid, p_agent uuid, p_input jsonb)
returns jsonb language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare v_op text; v_result jsonb;
begin
  if p_owner is null or p_agent is null or p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'matrix_invalid';
  end if;
  v_op := p_input->>'operation';
  if v_op = 'claim' then
    if not atum_private.json_keys_exact(p_input, array['operation','claimToken'])
      or not atum_private.json_uuid(p_input->'claimToken') then
      raise exception 'matrix_invalid';
    end if;
  elsif v_op = 'published' then
    if not atum_private.json_keys_exact(p_input, array['operation','claimToken','noticeKey','publishedEvent'])
      or not atum_private.json_uuid(p_input->'claimToken')
      or not atum_private.json_text(p_input->'noticeKey', '^daily-cap-notice:[0-9a-fA-F-]{36}:[0-9]{4}-[0-9]{2}-[0-9]{2}:eighty_percent$', 200)
      or not atum_private.json_text(p_input->'publishedEvent', '^\$[!-~]+$', 1024) then
      raise exception 'matrix_invalid';
    end if;
  else
    raise exception 'matrix_invalid';
  end if;
  if not exists(select 1 from atum.principals where id=p_owner and kind='human') then raise exception 'matrix_denied' using errcode='42501'; end if;
  perform 1 from atum.matrix_agents where owner = p_owner and principal = p_agent;
  if not found then raise exception 'matrix_denied' using errcode = '42501'; end if;
  if v_op = 'claim' then
    v_result := atum_private.matrix_model_daily_notice_claim(p_owner, p_agent, (p_input->>'claimToken')::uuid);
  else
    v_result := atum_private.matrix_model_daily_notice_published(p_owner, p_agent,
      p_input->>'noticeKey', p_input->>'publishedEvent', (p_input->>'claimToken')::uuid);
  end if;
  return jsonb_build_object('profile', 'atum.daily-cap-notice/1') || v_result;
end
$$;

-- Round 3 personal boundary: agent_sweep_warmup_zone_changed.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_warmup_zone_changed()'))) is distinct from 'e036bc0c76d2cb22f5228c6c2e39ca60' then raise exception '0449 predecessor drift: atum_private.agent_sweep_warmup_zone_changed()'; end if; end $$;
alter function atum_private.agent_sweep_warmup_zone_changed() rename to agent_sweep_warmup_zone_changed_pre_0449;
revoke all on function atum_private.agent_sweep_warmup_zone_changed_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum_private.agent_sweep_warmup_zone_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if exists(select 1 from atum.principals where id=new.owner and kind='organization') then return new; end if;
  update atum_private.agent_sweep_state set
      warmup_next_index=case when clock_timestamp()<warmup_anchor_at+interval '48 hours'
        then warmup_next_index else 5 end,
      warmup_next_due_at=case when clock_timestamp()<warmup_anchor_at+interval '48 hours'
        then atum_private.agent_sweep_warmup_due(warmup_anchor_at,warmup_next_index,new.zone)
        else null end,
      updated_at=clock_timestamp()
    where owner=new.owner and warmup_next_index between 1 and 4;
  return new;
end $$;

-- Round 3 personal boundary: admin_report_assistants.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum.admin_report_assistants(integer)'))) is distinct from 'b5317f48a19231001100ea58a331dc1b' then raise exception '0449 predecessor drift: atum.admin_report_assistants(integer)'; end if; end $$;
alter function atum.admin_report_assistants(integer) rename to admin_report_assistants_pre_0449;
revoke all on function atum.admin_report_assistants_pre_0449(integer) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum.admin_report_assistants(p_days integer default 14)
returns jsonb
language sql
stable
security definer
set search_path = pg_catalog, pg_temp
as $$
  with v as (
    select (now() at time zone 'utc')::date as today,
           greatest(1, least(coalesce(p_days, 14), 90)) as n
  ),
  days as (
    select d::date as day
    from v, generate_series(v.today - (v.n - 1), v.today, interval '1 day') d
  ),
  inv as (
    select (i.created_at at time zone 'utc')::date as day,
           (o.invocation is not null) as cloud
    from atum.matrix_invocations i
    join atum.principals invocation_owner on invocation_owner.id=i.owner and invocation_owner.kind='human'
    left join atum_private.cloud_invocation_outcomes o on o.invocation = i.fence
  ),
  turns as (
    select day,
           count(*) filter (where cloud) as cloud,
           count(*) filter (where not cloud) as mac
    from inv group by 1
  ),
  outcomes as (
    select (settled_at at time zone 'utc')::date as day, outcome, count(*) as c
    from atum_private.cloud_invocation_outcomes o
    join atum.matrix_invocations i on i.fence=o.invocation
    join atum.principals outcome_owner on outcome_owner.id=i.owner and outcome_owner.kind='human' group by 1, 2
  ),
  lat as (
    select extract(epoch from (o.settled_at - i.created_at)) as secs
    from atum_private.cloud_invocation_outcomes o
    join atum.matrix_invocations i on i.fence = o.invocation
    join atum.principals latency_owner on latency_owner.id=i.owner and latency_owner.kind='human'
    cross join v
    where (o.settled_at at time zone 'utc')::date >= v.today - (v.n - 1)
      and o.settled_at >= i.created_at
  )
  select jsonb_build_object(
    'assistants', jsonb_build_object(
      'total', (select count(*) from atum.assistants where (owner_principal is null and owner_user_id is not null) or exists(select 1 from atum.principals owner_kind where owner_kind.id=assistants.owner_principal and owner_kind.kind='human')),
      'by_status', (
        select coalesce(jsonb_object_agg(status, c), '{}'::jsonb)
        from (select status, count(*) as c from atum.assistants where (owner_principal is null and owner_user_id is not null) or exists(select 1 from atum.principals owner_kind where owner_kind.id=assistants.owner_principal and owner_kind.kind='human') group by 1) s
      )
    ),
    'cloud', jsonb_build_object(
      'enrollments_active', (select count(*) from atum_private.cloud_enrollments
        join atum.principals enrollment_owner on enrollment_owner.id=cloud_enrollments.owner and enrollment_owner.kind='human'
        where cloud_enrollments.kind = 'cloud' and cloud_enrollments.state not in ('revoking', 'revoked')),
      'seats_used', (select count(*) from atum_private.cloud_enrollments
        join atum.principals enrollment_owner on enrollment_owner.id=cloud_enrollments.owner and enrollment_owner.kind='human'
        where cloud_enrollments.state not in ('revoking', 'revoked')),
      'seats_capacity', (select coalesce(sum(capacity), 0)
        from atum_private.cloud_controllers where active and retired_at is null),
      'enrollments_by_state', (
        select coalesce(jsonb_object_agg(k, c), '{}'::jsonb)
        from (select cloud_enrollments.kind || '/' || cloud_enrollments.state as k, count(*) as c
          from atum_private.cloud_enrollments
          join atum.principals enrollment_owner on enrollment_owner.id=cloud_enrollments.owner and enrollment_owner.kind='human' group by 1) e
      )
    ),
    'days', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'day', d.day,
        'cloud_turns', coalesce(t.cloud, 0),
        'mac_turns', coalesce(t.mac, 0),
        'answered', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'answered'), 0),
        'stopped', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'stopped'), 0),
        'failed', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'failed'), 0),
        'uncertain', coalesce((select sum(c) from outcomes x where x.day = d.day and x.outcome = 'uncertain'), 0)
      ) order by d.day), '[]'::jsonb)
      from days d left join turns t using (day)
    ),
    'latency_seconds', jsonb_build_object(
      'samples', (select count(*) from lat),
      'p50', (select round((percentile_cont(0.5) within group (order by secs))::numeric, 1) from lat),
      'p90', (select round((percentile_cont(0.9) within group (order by secs))::numeric, 1) from lat)
    )
  );
$$;

-- Round 3 sibling legacy sweep timezone boundary.
do $$ begin if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.agent_sweep_zone_changed()'))) is distinct from 'd02995a672eac82178d6f845be6f8528' then raise exception '0449 predecessor drift: atum_private.agent_sweep_zone_changed()'; end if; end $$;
alter function atum_private.agent_sweep_zone_changed() rename to agent_sweep_zone_changed_pre_0449;
revoke all on function atum_private.agent_sweep_zone_changed_pre_0449() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
create or replace function atum_private.agent_sweep_zone_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  -- O2: ownership kind is a server-owned database fact.
  if exists(select 1 from atum.principals o where o.id=(new.owner) and o.kind='organization') then return new; end if;
  if tg_op='INSERT' or new.zone is distinct from old.zone then
    update atum_private.agent_sweep_state set
      next_due_at=atum_private.agent_sweep_next_boundary(agent,clock_timestamp()),
      updated_at=clock_timestamp() where owner=new.owner;
  end if;
  return new;
end $$;

do $rebind$ declare t record; a record; role_name text; begin
 for t in select * from o2_trigger_rebind loop
   execute format('drop trigger %I on %s',t.tgname,t.relation);
   execute t.definition;
 end loop;
 for a in select distinct signature from o2_function_acl loop
   execute format('revoke all on function %s from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress',a.signature);
 end loop;
 for a in select * from o2_function_acl loop
   role_name:=case when a.grantee=0 then 'public' else quote_ident(pg_get_userbyid(a.grantee)) end;
   execute format('grant %s on function %s to %s%s',a.privilege_type,a.signature,role_name,case when a.is_grantable then ' with grant option' else '' end);
 end loop;
end $rebind$;

-- O2 storage only: no API, enrollment, runtime, cron, charge or product-role grant.
create table atum_private.company_agents(
 company uuid not null references atum.principals(id),
 agent uuid primary key references atum.principals(id),
 origin text not null check(origin in ('created','hired')),
 state text not null default 'provisioning' check(state in ('provisioning','active','paused','retiring','retired')),
 assignment_epoch bigint not null default 1 check(assignment_epoch between 1 and 9007199254740991),
 definition jsonb,
 definition_revision bigint not null default 0 check(definition_revision between 0 and 9007199254740991),
 identity_revision bigint not null default 1 check(identity_revision between 1 and 9007199254740991),
 display_name text not null,
 avatar text not null default '✦',avatar_url text,
 created_by uuid not null references atum.principals(id),
 created_role text not null check(created_role in ('owner','admin')),
 created_at timestamptz not null default clock_timestamp(),updated_at timestamptz not null default clock_timestamp(),
 unique(company,agent),unique(agent,origin),
 check(definition is null or atum_private.valid_assistant_definition(definition)));
-- Reuse the *current* personal name/avatar/photo constraints, including revisions
-- to reserved names. No parallel validation policy to drift.
do $constraints$ declare c record; begin
 for c in select conname,pg_get_constraintdef(oid) definition from pg_constraint
 where conrelid='atum.assistants'::regclass
 and conname in ('assistants_display_name_valid','assistants_avatar_symbolic','assistant_photo_url_valid') loop
 execute format('alter table atum_private.company_agents add constraint %I %s',c.conname,replace(c.definition,'is_default','false'));
 end loop;
end $constraints$;

create table atum_private.company_agent_create_requests(
 company uuid not null references atum.principals(id),request uuid not null,
 actor uuid not null references atum.principals(id),actor_role text not null check(actor_role in ('owner','admin')),
 username text not null unique check(username ~ '^agent-[0-9a-f]{20}$'),
 display_name text not null,agent uuid unique references atum_private.company_agents(agent),
 created_at timestamptz not null default clock_timestamp(),expires_at timestamptz not null,
 check(expires_at>created_at),primary key(company,request));
create table atum_private.company_agent_identity_jobs(
 company uuid not null,agent uuid primary key,request uuid not null,
 username text not null unique check(username ~ '^agent-[a-f0-9]{20}$'),
 issuer text,mas_user text,matrix_user text,
 state text not null default 'desired' check(state in ('desired','provisioned','bound','attention','retired')),
 created_at timestamptz not null default clock_timestamp(),bound_at timestamptz,
 foreign key(company,agent) references atum_private.company_agents(company,agent),
 foreign key(company,request) references atum_private.company_agent_create_requests(company,request),
 check((issuer is null and mas_user is null and matrix_user is null)
 or (issuer is not null and mas_user is not null and matrix_user is not null)),
 check(state not in ('provisioned','bound') or issuer is not null));

create function atum_private.company_agent_record_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if tg_op='UPDATE' and (new.company,new.agent,new.origin,new.created_by,new.created_role)
 is distinct from (old.company,old.agent,old.origin,old.created_by,old.created_role)
 then raise exception 'agent_owner_is_immutable' using errcode='22023'; end if;
 if not exists(select 1 from atum.principals where id=new.company and kind='organization')
 or not exists(select 1 from atum.principals where id=new.agent and kind='agent')
 or not exists(select 1 from atum.principals where id=new.created_by and kind='human')
 then raise exception 'matrix_denied' using errcode='42501'; end if;
 if new.state<>'provisioning' and not exists(select 1 from atum.matrix_agents
 where principal=new.agent and owner=new.company and app_id is null)
 then raise exception 'company_agent_binding_required' using errcode='23514'; end if;
 if exists(select 1 from atum.matrix_agents where principal=new.agent and (owner<>new.company or app_id is not null))
 then raise exception 'company_agent_binding_mismatch' using errcode='23514'; end if;
 if tg_op='UPDATE' and new.assignment_epoch<old.assignment_epoch
 then raise exception 'company_agent_epoch_regression' using errcode='23514'; end if;
 return new;
end $$;
create trigger company_agent_record_guard before insert or update on atum_private.company_agents
 for each row execute function atum_private.company_agent_record_guard();
-- The binding can arrive after the desired identity job; validate both directions.
create function atum_private.company_agent_binding_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if exists(select 1 from atum_private.company_agents c where c.agent=new.principal
 and (c.company<>new.owner or new.app_id is not null))
 then raise exception 'company_agent_binding_mismatch' using errcode='23514'; end if;
 return new;
end $$;
create trigger company_agent_binding_guard before insert or update on atum.matrix_agents
 for each row execute function atum_private.company_agent_binding_guard();

create function atum_private.company_agent_definition_write(p_company uuid,p_agent uuid,
 expected_definition_revision bigint,expected_identity_revision bigint,
 new_display_name text,new_avatar text,new_definition jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum_private.company_agents;
begin
 select * into a from atum_private.company_agents where company=p_company and agent=p_agent for update;
 if not found or a.state in ('retiring','retired') then raise exception 'matrix_not_found'; end if;
 if not atum_private.valid_assistant_definition(new_definition)
 or expected_definition_revision is null or expected_definition_revision<0
 or expected_identity_revision is null or expected_identity_revision<1
 or new_display_name is null or new_avatar is null then raise exception 'matrix_invalid'; end if;
 if exists(select 1 from jsonb_array_elements(new_definition->'skills') s
 join atum_private.catalog_item_hashes h on h.sha256=s->>'sha256')
 then raise exception 'catalog_owned' using errcode='PT409'; end if;
 if exists(select 1 from jsonb_array_elements(new_definition->'skills') s where not exists
 (select 1 from atum_private.assistant_skill_bundles b where b.owner_principal=p_company
 and b.sha256=s->>'sha256' and b.available)) then raise exception 'content_unavailable' using errcode='PT409'; end if;
 if a.definition_revision in (expected_definition_revision,expected_definition_revision+1)
 and a.identity_revision in (expected_identity_revision,expected_identity_revision+1)
 and a.definition=new_definition and a.display_name=btrim(new_display_name) and a.avatar=btrim(new_avatar)
 then return to_jsonb(a); end if;
 if a.definition_revision<>expected_definition_revision or a.identity_revision<>expected_identity_revision
 then raise exception 'revision_conflict' using errcode='PT409'; end if;
 update atum_private.company_agents set display_name=btrim(new_display_name),avatar=btrim(new_avatar),
 definition=new_definition,definition_revision=definition_revision+1,
 identity_revision=identity_revision+case when (display_name,avatar) is distinct from
 (btrim(new_display_name),btrim(new_avatar)) then 1 else 0 end,updated_at=now()
 where agent=p_agent returning * into a;
 return to_jsonb(a);
end $$;

alter table atum_private.company_agents enable row level security;
alter table atum_private.company_agent_create_requests enable row level security;
alter table atum_private.company_agent_identity_jobs enable row level security;
revoke all on atum_private.company_agents,atum_private.company_agent_create_requests,
 atum_private.company_agent_identity_jobs from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum_private.company_agent_record_guard(),atum_private.company_agent_binding_guard(),
 atum_private.company_agent_definition_write(uuid,uuid,bigint,bigint,text,text,jsonb)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Requests and jobs must agree on company, account name, and target identity.
alter table atum_private.company_agent_create_requests
 add constraint company_agent_request_binding foreign key(company,agent) references atum_private.company_agents(company,agent),
 add constraint company_agent_request_identity unique(company,request,agent,username);
alter table atum_private.company_agent_identity_jobs
 add constraint company_agent_job_request_identity foreign key(company,request,agent,username)
 references atum_private.company_agent_create_requests(company,request,agent,username);
create function atum_private.company_agent_request_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not exists(select 1 from atum.principals where id=new.company and kind='organization')
 or not exists(select 1 from atum.principals where id=new.actor and kind='human')
 then raise exception 'matrix_denied' using errcode='42501';end if;
 if tg_op='INSERT' then
 perform pg_advisory_xact_lock(hashtextextended('company-agent-create:'||new.company::text,449));
 if (select count(*) from atum_private.company_agent_create_requests where company=new.company)>=50
 then raise exception 'matrix_limit';end if;
 elsif (new.company,new.request,new.actor,new.actor_role,new.username,new.display_name,new.expires_at)
 is distinct from (old.company,old.request,old.actor,old.actor_role,old.username,old.display_name,old.expires_at)
 then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
 return new;
end $$;
create trigger company_agent_request_guard before insert or update on atum_private.company_agent_create_requests
 for each row execute function atum_private.company_agent_request_guard();
revoke all on function atum_private.company_agent_request_guard()
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

commit;
