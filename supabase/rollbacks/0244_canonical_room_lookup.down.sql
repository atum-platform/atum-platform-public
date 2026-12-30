-- 0244 rollback: restore 0223's atum.app_bot_status and 0179's
-- atum.matrix_agents_projection byte for byte, then drop the canonical room
-- authority (table, record mechanism, indexes). Refuses while any mapping is
-- recorded — routing metadata is durable and is never erased by a down
-- migration. A body that is neither 0244's nor its predecessor is never
-- overwritten. A repeated rollback is a no-op.
-- Forward rollback: supabase/migrations/0244_canonical_room_lookup.sql.
begin;

do $$
begin
  if to_regclass('atum_private.canonical_rooms') is not null then
    if exists(select 1 from atum_private.canonical_rooms) then
      raise exception '0244 rollback refused: canonical room mappings exist';
    end if;
  end if;
  if (select md5(prosrc) from pg_proc where oid='atum.app_bot_status(uuid,text)'::regprocedure)
       not in ('1af7d552614e1cf2a998f46e0559e9df','f377e7363e93eac6f3b504c1eede3ef7')
     or (select md5(prosrc) from pg_proc where oid='atum.matrix_agents_projection(uuid)'::regprocedure)
       not in ('4379d636c517bdb79adc3c264d4df2cf','4052b1fb6df808f48d911e4f109168bd') then
    raise exception 'unsafe_0244_rollback';
  end if;
end $$;

-- 0223's body, unchanged.
create or replace function atum.app_bot_status(p_principal uuid,p_slug text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare b atum_private.app_bots; bot jsonb; c atum_private.app_bot_consents; link jsonb;
begin
  select * into b from atum_private.app_bots where slug=p_slug;
  if not found then raise exception 'app_bot_unknown' using errcode='22023'; end if;
  if not exists(select 1 from atum.principals where id=p_principal and kind='human' and state='active')
    then raise exception 'matrix_denied' using errcode='42501'; end if;
  select x into bot from jsonb_array_elements(atum.app_bot_catalog(p_principal)) x where x->>'slug'=p_slug;
  select * into c from atum_private.app_bot_consents where principal=p_principal and app_id=b.app_id;
  link:=atum.matrix_app_connection_state(p_principal,b.app_id);
  return jsonb_build_object('profile','atum.app-bot-status/1','bot',bot,
    'consent',jsonb_build_object(
      'state',case
        when c.principal is null or c.disclosure_version<>b.disclosure_version then 'required'
        when c.revoked_at is not null then 'revoked' else 'accepted' end,
      'disclosure_version',b.disclosure_version,
      'locale',case when c.revoked_at is null and c.disclosure_version=b.disclosure_version then c.locale else null end,
      'accepted_at',case when c.disclosure_version=b.disclosure_version then c.accepted_at else null end),
    'link',jsonb_build_object('state',coalesce(link->>'state','never_linked'),
      'ready',coalesce(link->>'readiness'='ready',false),
      'available',coalesce((link->>'available')::boolean,false)));
end $$;

-- 0179's body, unchanged.
create or replace function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a atum.assistants; result jsonb := '[]'; tombstones jsonb; item jsonb; binding atum.matrix_agents;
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
    select * into binding from atum.matrix_agents where principal=a.principal and owner=p_owner;
    item := atum_private.assistant_owner_projection(a)
      || jsonb_build_object('principal',a.principal,'matrixUser',binding.matrix_user,
        'agentPrincipal',a.principal,'answering',coalesce(binding.answering_mode,'local'),
        'answeringChangedAt',case when binding.answering_mode_changed_at is null then null
          else floor(extract(epoch from binding.answering_mode_changed_at)*1000) end);
    if a.is_default then item := item || jsonb_build_object('retired_agents',tombstones); end if;
    result := result || jsonb_build_array(item);
  end loop;
  return result;
end $$;

drop function if exists atum_private.canonical_room_record(uuid,uuid,uuid,text);
drop table if exists atum_private.canonical_rooms;

commit;
