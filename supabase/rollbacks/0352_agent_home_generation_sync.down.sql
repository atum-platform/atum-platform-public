-- Rollback of 0352. The data reconcile is intentionally not reversed: its
-- rows now match the canonical cloud pointer. Restoring the drift-producing
-- writer is safe only before any active cloud placement exists.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)')))
      is distinct from 'e7bb29cc0707fbc3f408bb2317e282ab'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_home_generation_reconcile()')))
      is distinct from 'ca18c80b05625a5e7bbe7145c5c39deb' then
    raise exception '0352 rollback refused: installed bodies are not 0352';
  end if;
  if exists(select 1 from atum_private.agent_home_placements
      where state='active' and location_kind='cloud') then
    raise exception 'unsafe_0352_rollback: active cloud placement exists';
  end if;
end $guard$;

drop function atum_private.agent_home_generation_reconcile();

create or replace function atum_private.cloud_agent_home_write(p_owner uuid,p_agent uuid,p_home jsonb,p_lease_generation bigint,p_invocation uuid) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.cloud_agent_home;
begin
  insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,manifest_sha256,size_bytes,image_digest,config_digest,
      quiesced,parent_generation,committed_lease_generation,committed_invocation,committed_at)
    values(p_agent,p_owner,(p_home->>'generation')::bigint,p_home->>'manifestKey',p_home->>'manifestSha256',(p_home->>'sizeBytes')::bigint,
      p_home->>'imageDigest',p_home->>'configDigest',(p_home->>'quiesced')::boolean,(p_home->>'generation')::bigint-1,p_lease_generation,p_invocation,clock_timestamp())
    on conflict(agent_principal) do update set generation=excluded.generation,manifest_key=excluded.manifest_key,manifest_sha256=excluded.manifest_sha256,
      size_bytes=excluded.size_bytes,image_digest=excluded.image_digest,config_digest=excluded.config_digest,quiesced=excluded.quiesced,
      parent_generation=excluded.parent_generation,committed_lease_generation=excluded.committed_lease_generation,
      committed_invocation=excluded.committed_invocation,committed_at=excluded.committed_at
    returning * into h;
  insert into atum_private.cloud_agent_home_history select h.*;
  return h.generation;
end $$;

revoke all on function atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

do $check$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)')))
      is distinct from '8d137340f8cda3b78d9cef6fb598c532'
    or to_regprocedure('atum_private.agent_home_generation_reconcile()') is not null then
    raise exception '0352 rollback failed: 0182 writer was not restored';
  end if;
end $check$;

commit;
