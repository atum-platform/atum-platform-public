-- Keep effort metadata with the reporting device and preserve the legacy readers' model row shape.
begin;
set local lock_timeout='5s';

create or replace function atum_private.account_plan_models_ok(p_models jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p_models)='array' then
    jsonb_array_length(p_models)<=16
    and not exists (
      select 1 from jsonb_array_elements(p_models) m
      where case when jsonb_typeof(m)='object' then
        jsonb_typeof(m->'id') is distinct from 'string'
        or jsonb_typeof(m->'displayName') is distinct from 'string'
        or (m - array['id','displayName','efforts','defaultEffort']) <> '{}'::jsonb
        or case when m ? 'efforts' then
          case when jsonb_typeof(m->'efforts') = 'array' then
            jsonb_array_length(m->'efforts') not between 1 and 9
            or (m->'efforts') <@ '["none","minimal","low","medium","high","xhigh","max","ultra","ultrathink"]'::jsonb is not true
            or jsonb_array_length(m->'efforts') <>
              (select count(distinct level) from jsonb_array_elements(m->'efforts') level)
          else true end
        else false end
        or (m ? 'defaultEffort' and
            (jsonb_typeof(m->'defaultEffort') = 'string' and
             m->'efforts' @> jsonb_build_array(m->'defaultEffort')) is not true)
        or m->>'id' !~ '^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$'
        or m->>'displayName' !~ '^[A-Za-z0-9][A-Za-z0-9 ._()/+:-]{0,119}$'
      else true end
    )
    and jsonb_array_length(p_models)=(select count(distinct m->>'id') from jsonb_array_elements(p_models) m)
  else false end
$$;

create function atum_private.work_legacy_model_rows(p_models jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(model - array['efforts','defaultEffort'] order by ordinal), '[]'::jsonb)
  from jsonb_array_elements(p_models) with ordinality m(model, ordinal)
$$;
revoke all on function atum_private.work_legacy_model_rows(jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Keep the existing auth and provider-specific routing in place across the native Go rollout.
do $migration$
declare
  definition text;
  predecessor text;
begin
  definition := pg_get_functiondef('atum.device_service_work_subscription_state(uuid,jsonb)'::regprocedure);
  predecessor := definition;
  definition := replace(definition,
    $old$exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider'))$old$,
    $new$exists(select 1 from jsonb_object_keys(p_input) k where k not in ('operation','provider','modelEfforts'))
    or (p_input ? 'modelEfforts' and p_input->'modelEfforts' is distinct from 'true'::jsonb)$new$);
  if definition = predecessor then raise exception 'work effort read validation predecessor drift'; end if;
  predecessor := definition;
  definition := replace(definition,
    $old$jsonb_build_object('models',f.models)$old$,
    $new$jsonb_build_object('models', case when p_input->'modelEfforts' = 'true'::jsonb
          then f.models else atum_private.work_legacy_model_rows(f.models) end)$new$);
  if definition = predecessor then raise exception 'work effort read projection predecessor drift'; end if;
  execute definition;

  definition := pg_get_functiondef('atum.account_connections(uuid)'::regprocedure);
  predecessor := definition;
  definition := replace(definition,
    $old$jsonb_agg(value order by ordinality,value->>'id')$old$,
    $new$jsonb_agg(value - array['efforts','defaultEffort'] order by ordinality,value->>'id')$new$);
  if definition = predecessor then raise exception 'account connection projection predecessor drift'; end if;
  execute definition;

  select pg_get_constraintdef(oid) into definition from pg_constraint
    where conrelid = 'atum_private.matrix_model_choices'::regclass and conname = 'work_selection_shape';
  predecessor := definition;
  definition := replace(definition, $old$'low'::text, 'medium'::text, 'high'::text$old$,
    $new$'none'::text, 'minimal'::text, 'low'::text, 'medium'::text, 'high'::text, 'xhigh'::text, 'max'::text, 'ultra'::text, 'ultrathink'::text$new$);
  if definition is null or definition = predecessor then raise exception 'work selection constraint predecessor drift'; end if;
  alter table atum_private.matrix_model_choices drop constraint work_selection_shape;
  execute 'alter table atum_private.matrix_model_choices add constraint work_selection_shape ' || definition;

  definition := pg_get_functiondef('atum.device_service_work_selection_set(uuid,jsonb)'::regprocedure);
  predecessor := definition;
  definition := replace(definition, $old$'low', 'medium', 'high'$old$,
    $new$'none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'ultra', 'ultrathink'$new$);
  if definition = predecessor then raise exception 'work selection setter predecessor drift'; end if;
  predecessor := definition;
  definition := replace(definition,
    $old$ if exists(select 1 from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent and work_selection=v_selection) then$old$,
    $new$ -- Check the final device after resolving the explicit or inherited pin.
 if v_selection ? 'deviceServiceId' and v_plan <> 'opencode-go' and not exists (
   select 1 from atum_private.work_subscription_facts f
   where f.device_service_id=(v_selection->>'deviceServiceId')::uuid and f.provider=v_plan
     and atum_private.work_subscription_status(f.device_service_id,f.provider) in ('connected','stale')
     and (
       exists(select 1 from jsonb_array_elements(f.models) m where m->>'id'=v_selection->>'model'
         and (not (v_selection ? 'effort') or m->'efforts' @> jsonb_build_array(v_selection->'effort')))
       or (v_plan='codex' and f.models='[]'::jsonb and not (v_selection ? 'effort')
         and not exists(
           select 1 from atum_private.work_subscription_facts known
           join atum_private.device_services d using (device_service_id)
           cross join lateral jsonb_array_elements(known.models) m
           where d.owner_principal=p_owner and d.state='active' and known.provider=v_plan
             and atum_private.work_subscription_status(known.device_service_id,known.provider) in ('connected','stale')
             and m->>'id'=v_selection->>'model'
         ))
     )
 ) then raise exception 'matrix_invalid' using detail='invalid_field'; end if;
 if exists(select 1 from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent and work_selection=v_selection) then$new$);
  if definition = predecessor then raise exception 'work selection Mac check predecessor drift'; end if;
  execute definition;
end
$migration$;

commit;
