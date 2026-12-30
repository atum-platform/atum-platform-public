-- Connect-card admission follows the runtime authority, never legacy occurrences on S2.
begin;
create function atum.matrix_first_learning(p_owner uuid,p_assistant uuid,p_action text,p_instruction text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; f atum_private.first_run_google; runtime text;
begin
 a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
 if p_action is null or p_action not in ('admit','cancel') then raise exception 'matrix_invalid'; end if;
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 -- Serialize against runtime handover as well as concurrent card requests.
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||a.principal::text,0));
 select r.runtime into runtime from atum_private.agent_runtime r where r.owner=p_owner and r.agent=a.principal;
 if runtime is distinct from 'hermes' then
   return atum.matrix_first_run_google(p_owner,p_assistant,p_action,p_instruction);
 end if;
 perform pg_advisory_xact_lock(hashtextextended('atum.first-run-google:'||p_owner::text,263));
 if not a.is_default or not atum_private.google_main_agent(p_owner,a.principal) then raise exception 'matrix_denied'; end if;
 select * into f from atum_private.first_run_google where owner=p_owner for update;
 -- Once admitted, a background learning turn may already have started. Never claim cancellation.
 if f.state='admitted' then return jsonb_build_object('state',case when p_action='cancel' then 'in_flight' else 'existing' end); end if;
 if f.state='cancelled' then return jsonb_build_object('state','cancelled'); end if;
 if p_action='admit' and not exists(select 1 from atum_private.google_connections where owner=p_owner and state='ready')
 then raise exception 'matrix_denied' using detail='not_connected'; end if;
 insert into atum_private.first_run_google(owner,assistant,google_revision,state)
 select p_owner,a.id,(select revision from atum_private.google_connections where owner=p_owner and state='ready'),
 case when p_action='admit' then 'admitted' else 'cancelled' end;
 return jsonb_build_object('state',case when p_action='admit' then 'created' else 'cancelled' end);
end $$;
revoke all on function atum.matrix_first_learning(uuid,uuid,text,text) from public,anon,authenticated;
grant execute on function atum.matrix_first_learning(uuid,uuid,text,text) to service_role;
commit;
