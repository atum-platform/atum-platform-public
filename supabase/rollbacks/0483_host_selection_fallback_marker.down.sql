-- Restore the 0482 selection projection, including its service-only grants.
begin;
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;
begin
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 select jsonb_build_object('provider','openai-codex','model',model,'effort',effort) into result
  from atum_private.matrix_chatgpt_model_choices where owner=p_owner and agent=p_agent for share;
 if found then return result; end if;
 -- The grant resolver owns subscription connection, revision and catalogue checks.
 result:=atum_private.matrix_model_grant_resolve(p_owner,p_agent);
 if result->>'source'='opencode_go' then
  if result->>'state'='active' then
   return jsonb_build_object('provider','opencode-go','model',result->>'model','effort',result->>'effort');
  end if;
  return jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort','medium');
 end if;
 select jsonb_build_object('provider','openrouter','model',model,'effort',effort) into result
  from atum_private.matrix_model_choices where owner=p_owner and agent=p_agent for share;
 return coalesce(result,jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort','medium'));
end $$;
revoke all on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint) to service_role;
commit;
