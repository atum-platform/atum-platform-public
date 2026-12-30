begin;
alter function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint) rename to host_model_selection_pre_0493;
create function atum.host_model_selection(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; confirmation jsonb; eligible boolean;
begin
 result:=atum.host_model_selection_pre_0493(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 if result->>'provider'='openai-codex' then
  confirmation:=atum_private.training_confirmation_json(p_owner);
  -- Personal cloud enrollment only. Company/shared enrollment never inherits personal consent.
  select exists(select 1 from atum.principals p join atum_private.agent_runtime r on r.owner=p.id
    join atum_private.cloud_enrollments e on e.owner=r.owner and e.agent=r.agent
    where p.id=p_owner and p.kind='human' and p.state='active' and r.agent=p_agent
     and e.kind='cloud' and e.state='active') into eligible;
  result:=result||coalesce((select jsonb_build_object('chatgpt_relay',jsonb_build_object(
   'connection_id',connection_id,'revision',revision)) from atum_private.chatgpt_relays
   where eligible and owner=p_owner and state='enabled' and migrated_at is null),'{}'::jsonb);
  if confirmation->>'revision' is not null then
   result:=result||jsonb_build_object('chatgpt_google',jsonb_build_object(
    'current',eligible and (confirmation->>'current')::boolean,
    'wording_version',confirmation->>'wordingVersion','connection_id',(select connection_id::text from atum_private.provider_training_confirmations where owner=p_owner and provider='openai_codex'),
    'revision',confirmation->'revision'));
  end if;
 end if;
 return result;
end $$;
revoke all on function atum.host_model_selection_pre_0493(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint) to service_role;
commit;
