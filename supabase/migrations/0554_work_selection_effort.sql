-- Store an optional thinking level with the selected Mac plan and model.
begin;
set local lock_timeout = '5s';

alter table atum_private.matrix_model_choices drop constraint work_selection_shape;
alter table atum_private.matrix_model_choices add constraint work_selection_shape check (
  work_selection is null or coalesce((jsonb_typeof(work_selection)='object'
    and work_selection ?& array['provider','plan','model']
    and work_selection - array['provider','plan','model','effort']='{}'::jsonb
    and work_selection->>'provider'='atum-work' and work_selection->>'plan' in ('codex', 'claude', 'antigravity')
    and (not (work_selection ? 'effort') or work_selection->>'effort' in ('low', 'medium', 'high'))
    and jsonb_typeof(work_selection->'model')='string' and length(work_selection->>'model') between 1 and 200),false));

create or replace function atum.device_service_work_selection_set(p_owner uuid,p_input jsonb) returns jsonb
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
 if not (v_selection ?& array['provider','plan','model']) or v_selection-array['provider','plan','model','effort'] <> '{}'::jsonb
   or v_selection->>'provider' is distinct from 'atum-work' or coalesce(v_selection->>'plan','') not in ('codex', 'claude', 'antigravity')
   or (v_selection ? 'effort' and coalesce(v_selection->>'effort','') not in ('low', 'medium', 'high'))
   or jsonb_typeof(v_selection->'model') is distinct from 'string' or length(v_selection->>'model') not between 1 and 200
 then raise exception 'matrix_invalid' using detail='invalid'; end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.device-services:'||p_owner::text,0));
 perform atum_private.matrix_model_owned_agent(p_owner,v_agent);
 if not exists(select 1 from atum_private.device_services d
   join atum_private.work_subscription_facts f on f.device_service_id=d.device_service_id and f.provider=v_selection->>'plan'
   where d.owner_principal=p_owner
     and atum_private.work_agent_eligible(p_owner,v_agent)
     and atum_private.work_subscription_status(d.device_service_id,f.provider) in ('connected','stale')
     and (exists(select 1 from jsonb_array_elements(f.models) m where m->>'id'=v_selection->>'model')
       or (f.provider='codex' and f.models='[]'::jsonb)))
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

commit;
