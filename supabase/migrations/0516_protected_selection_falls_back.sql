-- A chosen subscription (ChatGPT, OpenCode Go) only ever adds. When a Google-latched,
-- attested agent's subscription route is not certified for Google content, serve it on
-- the protected native route (Nguyet Thuc, ZDR) instead of refusing the agent outright.
-- 0511 refused here, which stopped the agent's computer at every start.
begin;
create or replace function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_latched boolean;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 result:=atum.host_model_selection_pre_0503(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);

 v_latched:=exists(select 1 from atum_private.google_agent_latches where owner=p_owner and agent=p_agent)
  or exists(select 1 from atum_private.agent_runtime_google_fences where owner=p_owner and agent=p_agent and latched);
 -- Unlatched output is byte-compatible with 0493, including optional fields.
 if not v_latched then return result; end if;
 if atum_private.owner_chat_key_policy_attested(p_owner) then
  if coalesce(result->>'provider'='openai-codex' and jsonb_typeof(result->'chatgpt_relay')='object'
     and result#>'{chatgpt_google,current}'='true'::jsonb,false) then
   return (result-'subscription_fallback')||jsonb_build_object('google_latched',true);
  end if;
  if result->>'provider' is distinct from 'openrouter' then
   result:=jsonb_strip_nulls(jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort',result->'effort'));
  end if;
  return (result-'subscription_fallback')||jsonb_build_object('native_protected',true,'google_latched',true,
   'providerRouting',jsonb_build_object('zdr',true,'data_collection','deny'));
 end if;
 if not coalesce((select enabled from atum_private.google_mcp_settings where singleton),false) then
  raise exception 'google_route_unavailable' using errcode='42501'; end if;
 if not coalesce((result->>'provider'='openai-codex' and jsonb_typeof(result->'chatgpt_relay')='object'
   and coalesce(result#>'{chatgpt_google,current}','false'::jsonb)='true'::jsonb),false) then
  -- Witness freshness gates Google release, NEVER protected model access.
  -- This alias is certified by the app rollout gate; absence there MUST refuse.
  if not atum_private.google_protected_route_available() then
   raise exception 'google_route_unavailable' using errcode='42501';
  end if;
  result:=(result-'subscription_fallback'-'chatgpt_relay'-'chatgpt_google')||jsonb_build_object('provider','openrouter','model','google-protected');
 end if;
 return result||jsonb_build_object('google_latched',true,'google_witness_refresh',
   atum_private.agent_runtime_google_refusal(p_owner,p_agent) is not null);
end $$;
commit;
