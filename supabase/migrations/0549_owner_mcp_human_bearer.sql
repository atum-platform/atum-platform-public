begin;

-- Shell supplies the issuer and subject from fresh MAS introspection. Resolve
-- an existing person even before alias allocation, without provisioning one.
create function atum.owner_mcp_human_binding(p_issuer text,p_subject text) returns uuid
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select i.principal from atum.principal_identities i
  join atum.principals p on p.id=i.principal and p.kind='human' and p.state='active'
  where i.issuer=p_issuer and i.subject=p_subject
    and not exists(select 1 from atum.matrix_agents a where a.issuer=i.issuer and a.mas_user=i.subject)
$$;

-- The owner id comes from the service-only binding above. Apply the account
-- registry's Google policy and share the existing custody/owner lock order.
create function atum.google_mcp_human_prepare(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.google_connections;
begin
  if not atum_private.cloud_owner_serial(p_owner)
    or atum_private.google_data_allowed(p_owner,'google') is distinct from true
  then raise exception 'matrix_denied' using errcode='42501'; end if;
  select * into c from atum_private.google_connections where owner=p_owner and state='ready' for share;
  if not found then raise exception 'matrix_denied' using detail='not_connected'; end if;
  return jsonb_build_object('ownerPrincipal',c.owner,'revision',c.revision,
    'refreshCiphertext',c.refresh_ciphertext,'keyVersion',c.key_version,'scopes',to_jsonb(c.scopes));
end $$;

create function atum.google_mcp_human_confirm(p_owner uuid,p_revision bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if not atum_private.cloud_owner_serial(p_owner)
    or atum_private.google_data_allowed(p_owner,'google') is distinct from true
  then raise exception 'matrix_denied' using errcode='42501'; end if;
  perform 1 from atum_private.google_connections
    where owner=p_owner and revision=p_revision and state='ready' for share;
  return found;
end $$;

revoke all on function atum.owner_mcp_human_binding(text,text),
  atum.google_mcp_human_prepare(uuid),atum.google_mcp_human_confirm(uuid,bigint)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.owner_mcp_human_binding(text,text),
  atum.google_mcp_human_prepare(uuid),atum.google_mcp_human_confirm(uuid,bigint) to service_role;

commit;
