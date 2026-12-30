-- Session-handoff relay P1: additive 1.3 over 0529; no new store.
begin;
set local lock_timeout='5s';
-- The ordinary Atum choice remains the fallback. NULL on every pre-existing row.
alter table atum_private.matrix_model_choices add column work_selection jsonb;
alter table atum_private.matrix_model_choices add constraint work_selection_shape check (
  work_selection is null or coalesce((jsonb_typeof(work_selection)='object'
    and work_selection ?& array['provider','plan','model']
    and work_selection - array['provider','plan','model']='{}'::jsonb
    and work_selection->>'provider'='atum-work' and work_selection->>'plan'='codex'
    and jsonb_typeof(work_selection->'model')='string' and length(work_selection->>'model') between 1 and 200),false));

-- A normal picker update clears a prior relay selection. Relay setters change the
-- selection in the same revision write, so they bypass this clear.
create function atum_private.work_selection_clear() returns trigger language plpgsql
set search_path=pg_catalog,pg_temp as $$
begin
 if new.work_selection is not distinct from old.work_selection and
   (new.revision is distinct from old.revision or new.model is distinct from old.model or new.effort is distinct from old.effort) then
   new.work_selection:=null;
 end if;
 return new;
end $$;
create trigger work_selection_clear before update on atum_private.matrix_model_choices
for each row execute function atum_private.work_selection_clear();

-- Called only by the owner-session shell (p_owner is authenticated there).
-- expectedRevision makes a stale/replayed picker write unable to overwrite a newer choice.
create function atum.device_service_work_selection_set(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid; v_expected bigint; v_selection jsonb; v_revision bigint;
begin
 if p_input is null or jsonb_typeof(p_input) is distinct from 'object'
   or not (p_input ?& array['operation','agentPrincipal','expectedRevision','selection'])
   or p_input->>'operation' is distinct from 'work_selection_set'
   or p_input-array['operation','agentPrincipal','expectedRevision','selection'] <> '{}'::jsonb
   or jsonb_typeof(p_input->'selection') is distinct from 'object'
   or jsonb_typeof(p_input->'expectedRevision') is distinct from 'number'
   or (p_input->>'expectedRevision') !~ '^[0-9]{1,16}$'
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_agent:=(p_input->>'agentPrincipal')::uuid; v_expected:=(p_input->>'expectedRevision')::bigint;
 if v_expected>9007199254740991 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_selection:=p_input->'selection';
 if not (v_selection ?& array['provider','plan','model']) or v_selection-array['provider','plan','model'] <> '{}'::jsonb
   or v_selection->>'provider' is distinct from 'atum-work' or v_selection->>'plan' is distinct from 'codex'
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
 perform atum_private.matrix_model_owned_agent(p_owner,v_agent);
 if not exists(select 1 from atum_private.device_services d where d.owner_principal=p_owner
   and atum_private.work_consent_covers(p_owner,d.device_service_id,v_agent)
   and atum_private.work_subscription_status(d.device_service_id)='connected')
 then raise exception 'matrix_denied' using detail='plan_not_connected_or_consented'; end if;
 select revision into v_revision from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent for update;
 if coalesce(v_revision,0)<>v_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='selection_revision'; end if;
 if exists(select 1 from atum_private.matrix_model_choices where owner=p_owner and agent=v_agent and work_selection=v_selection) then
  return v_selection||jsonb_build_object('revision',v_revision);
 end if;
 if v_revision is null then
  insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest,work_selection)
   select p_owner,v_agent,1,c.alias,c.default_effort,p.policy_digest,v_selection
   from atum_private.matrix_model_policy p join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active
   where p.singleton and p.active;
  if not found then raise exception 'model_policy_unavailable'; end if;
  v_revision:=1;
 else
  update atum_private.matrix_model_choices set revision=revision+1,work_selection=v_selection,updated_at=clock_timestamp()
    where owner=p_owner and agent=v_agent returning revision into v_revision;
 end if;
 return v_selection||jsonb_build_object('revision',v_revision);
end $$;

-- 1.2 remains untouched. 1.3 asks explicitly for the additional fields, and uses
-- the same account/device authorization, locks, page and consent source as 1.2.
create function atum.device_service_work_sync_pull_13(p_owner uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_page jsonb;
begin
 if p_input->>'contract' is distinct from '1.3' then raise exception 'matrix_invalid' using detail='invalid'; end if;
 v_page:=atum.device_service_work_sync_pull_12(p_owner,jsonb_set(p_input,'{contract}','"1.2"'));
 return v_page||jsonb_build_object('selections',coalesce((select jsonb_agg(jsonb_build_object('agentPrincipal',c.agent,
    'selection',c.work_selection||jsonb_build_object('revision',c.revision)) order by c.agent)
   from atum_private.matrix_model_choices c where c.owner=p_owner and c.work_selection is not null
     and c.agent in (select jsonb_array_elements_text(v_page->'entitled')::uuid)),'[]'::jsonb));
end $$;

create function atum.agent_runtime_work_selection(p_credential text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b jsonb; v_selection jsonb;
begin
 b:=atum.agent_runtime_credential_check(p_credential);
 if b->>'desired'<>'running' or b->>'state'<>'active' then raise exception 'runtime_stale'; end if;
 select work_selection||jsonb_build_object('revision',revision) into v_selection
 from atum_private.matrix_model_choices where owner=(b->>'owner')::uuid and agent=(b->>'agent')::uuid;
 return jsonb_build_object('selection',v_selection);
end $$;
revoke all on function atum_private.work_selection_clear() from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.device_service_work_selection_set(uuid,jsonb),atum.device_service_work_sync_pull_13(uuid,jsonb),atum.agent_runtime_work_selection(text)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.device_service_work_selection_set(uuid,jsonb),atum.device_service_work_sync_pull_13(uuid,jsonb),atum.agent_runtime_work_selection(text) to service_role;
commit;
