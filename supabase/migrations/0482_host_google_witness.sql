-- Only the platform bridge supplies the certified image and route policy. Host
-- callers supply a binding, never provider/model names or approval flags.
begin;
insert into atum_private.provider_connection_policy(provider,terms,google_data,source,checked_on) values
 ('atum_nguyet_thuc_zdr','allowed','allowed','Atum GPT-6 Luna via K1 OpenRouter; ZDR, data_collection deny, no fallbacks',date '2026-11-14')
 on conflict(provider) do nothing;
create or replace function atum.host_google_route(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint,p_image text,p_route_url text,p_route_digest text,p_publish boolean)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; w atum_private.agent_runtime_google_fences;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r->>'image' is distinct from p_image then raise exception 'runtime_binding_invalid'; end if;
 perform 1 from atum_private.provider_connection_policy
  where provider='atum_nguyet_thuc_zdr' and google_data='allowed' for share;
 if not found then return false; end if;
 if p_publish then
  insert into atum_private.google_model_routes values(p_route_digest,p_route_url,array['atum_nguyet_thuc_zdr'],true)
   on conflict(digest) do nothing;
  perform 1 from atum_private.google_model_routes where digest=p_route_digest and route_url=p_route_url
   and providers=array['atum_nguyet_thuc_zdr'] and enabled for share;
  if not found then return false; end if;
  insert into atum_private.agent_runtime_google_fences values(p_agent,p_owner,p_generation,p_computer,p_incarnation,
   p_image,p_route_digest,p_route_url,true,true,clock_timestamp()+interval '5 minutes')
  on conflict(agent) do update set owner=excluded.owner,generation=excluded.generation,computer=excluded.computer,
   incarnation=excluded.incarnation,image=excluded.image,route_digest=excluded.route_digest,route_url=excluded.route_url,
   fence_active=true,latched=true,verified_until=excluded.verified_until;
 end if;
 select * into w from atum_private.agent_runtime_google_fences where agent=p_agent and owner=p_owner for share;
 if not found or (w.generation,w.computer,w.incarnation,w.image,w.route_digest,w.route_url)
  is distinct from (p_generation,p_computer,p_incarnation,p_image,p_route_digest,p_route_url)
  or not w.fence_active or not w.latched or w.verified_until<=clock_timestamp() then return false; end if;
 return atum_private.agent_runtime_google_refusal(p_owner,p_agent) is null;
end $$;
revoke all on function atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean) to service_role;
-- Project the saved per-agent choice into native enrollment. Native G13 owns
-- access-token availability; legacy desktop relay presence is irrelevant here.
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
