-- Resolve the existing owner chat-view identity for a live G12 runtime bearer.
-- No new credential, room grant, reader session, operation journal or content store.
begin;
create function atum.agent_runtime_chats_binding(p_credential text,p_issuer text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; a atum.matrix_agents; oi atum.principal_identities;
begin
  r:=atum.agent_runtime_credential_check(p_credential);
  if r->>'audience' is distinct from 'owner' or r->>'runtime' is distinct from 'hermes'
    or (r->>'generation')::bigint<1 then raise exception 'matrix_denied' using errcode='42501'; end if;
  -- Same personal-agent and owner-identity mapping as cloud_controller_mas_binding,
  -- without its controller lease. Preserve active assistant/principal boundaries.
  select * into a from atum.matrix_agents where owner=(r->>'owner')::uuid
    and principal=(r->>'agent')::uuid and issuer=p_issuer and app_id is null for share;
  select * into oi from atum.principal_identities where principal=(r->>'owner')::uuid
    and issuer=p_issuer for share;
  if a.principal is null or oi.principal is null
    or not exists(select 1 from atum.principals where id=a.principal and kind='agent' and state='active')
    or not exists(select 1 from atum.assistants where principal=a.principal
      and owner_principal=a.owner and status='active') then
    raise exception 'matrix_denied' using errcode='42501';
  end if;
  return jsonb_build_object('owner',r->'owner','agent',r->'agent',
    'generation',r->'generation','computer',r->'computer','incarnation',r->'incarnation',
    'audience',r->'audience','issuer',a.issuer,'masUser',a.mas_user,'ownerMasUser',oi.subject);
end $$;
revoke all on function atum.agent_runtime_chats_binding(text,text) from public,anon,authenticated;
grant execute on function atum.agent_runtime_chats_binding(text,text) to service_role;
commit;
