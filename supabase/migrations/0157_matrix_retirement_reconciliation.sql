-- Keep the active-only roster wire compatible. Its default record carries
-- explicit, owner-scoped retired-agent metadata for another Mac's cleanup.
-- No definition, skill, memory, executor credential or historical content is read.
begin;

create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select coalesce(jsonb_agg(atum_private.assistant_owner_projection(s)
      || jsonb_build_object('principal',s.principal,'matrixUser',m.matrix_user)
      order by s.created_at,s.id),'[]'::jsonb)
    into tombstones
    from atum.assistants s join atum.matrix_agents m on m.principal=s.principal
      and m.owner=p_owner and m.app_id is null
    where s.owner_principal=p_owner and s.status='retired' and not s.is_default;
  for a in select s.* from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
    where s.owner_principal=p_owner and s.status='active' order by s.is_default desc,s.created_at,s.id loop
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',
        (select matrix_user from atum.matrix_agents where principal=a.principal and owner=p_owner));
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;

-- CREATE OR REPLACE preserves the existing service-only grants. Make the
-- boundary explicit so a future replay cannot accidentally broaden it.
revoke all on function atum.matrix_agents_projection(uuid) from public,anon,authenticated;
grant execute on function atum.matrix_agents_projection(uuid) to service_role;
commit;
