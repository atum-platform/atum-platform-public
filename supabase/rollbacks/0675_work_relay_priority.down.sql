-- Paired rollback for 0675_work_relay_priority.sql. First withdraw every caller: a Shell that mints for phones, a
-- desktop that signs, and a Work build that checks. Peers cannot be checked afterwards, so their targets refuse them.
--
-- Restores 0668's two bodies byte for byte by applying 0675's edits backwards. Their attributes, owner and grants are
-- never touched. Drops only 0675's own objects, without CASCADE. Refuses:
--   * drift: a function, grant, column or trigger that is not the one 0675 installed;
--   * dependents: another function that uses 0675's objects (PostgreSQL itself refuses views and foreign keys);
--   * saved orders that are not set aside. In the same maintenance window, first run
--       create table atum_private.work_relay_priority_kept as table atum_private.work_relay_priority;
--       revoke all on atum_private.work_relay_priority_kept from public, anon, authenticated, service_role;
--     Applying 0675 again takes that copy back;
--   * a proof that could still be replayed. Wait two minutes after the last signed request;
--   * live peer bindings. They cannot be set aside, because a revocation would be missed meanwhile. End them with
--       delete from atum_private.work_desktop_peer_bindings;
--     and those peers pair again.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regclass('atum_private.work_relay_priority') is null
    or to_regclass('atum_private.work_desktop_peer_nonces') is null
    or to_regclass('atum_private.work_desktop_peer_bindings') is null then
    raise exception '0675 rollback refused: 0675 is not installed';
  end if;
end $$;

lock table atum_private.work_relay_priority, atum_private.work_desktop_peer_nonces,
  atum_private.work_desktop_peer_bindings in access exclusive mode;

do $guard$
declare
  r record;
  p record;
  v_tables regclass[] := array['atum_private.work_relay_priority', 'atum_private.work_desktop_peer_nonces',
    'atum_private.work_desktop_peer_bindings']::regclass[];
  v_own oid[] := '{}';
begin
  -- 1. Drift
  for r in select * from (values
    ('atum.work_desktop_peer_check(uuid,uuid,jsonb,text)', '66f9a543b83bb5fd9ad4bc6b2bb4e76b', 's', true),
    ('atum.work_desktop_peer_signed(uuid,jsonb,jsonb,text,uuid)', 'd18ba88719e21bfebdedadc52536f321', 'v', true),
    ('atum.work_mobile_sync_mint(uuid,uuid,uuid,uuid,jsonb)', '047f201811a001041c92603e0195930e', 'v', true),
    ('atum.work_relay_priority_read(uuid)', 'b362e5dedddb38c325267194a375a1dd', 'v', true),
    ('atum.work_relay_priority_set(uuid,jsonb)', 'badee6eea4194433913d2c309c9e19cb', 'v', true),
    ('atum_private.work_desktop_peer_bind(uuid,uuid,text,uuid,integer,jsonb,jsonb)', '063ae00d1fbe55a848f0fde9265b1c97', 'v', true),
    ('atum_private.work_mac_order(uuid)', '5c679ae37fee2abb6bae415c0bac7257', 's', false),
    ('atum_private.work_multimac_authority_ended()', 'c4df251106b7f5154c3f935e8c7dabe7', 'v', true),
    ('atum_private.work_multimac_company_host(uuid)', '866ce17575f7dca62b29f63ed62f2ee9', 's', true),
    ('atum_private.work_multimac_owner_deleted()', 'f140cce3a190f1cdbc21217f5817c2d3', 'v', true),
    ('atum_private.work_relay_priority_order_ok(uuid[])', 'c43fb515daf976eaf39dd173155c37ee', 'i', true),
    ('atum_private.work_snapshot_revision(uuid,uuid[])', 'c15f1b1e85b31fe839b9b290f338a5af', 's', true)
  ) t(signature, body_md5, volatility, definer) loop
    select f.oid, f.prosrc, f.provolatile, f.prosecdef, f.proconfig, f.proowner, f.proacl, n.nspname into p
      from pg_proc f join pg_namespace n on n.oid = f.pronamespace where f.oid = to_regprocedure(r.signature);
    if not found or md5(p.prosrc) <> r.body_md5 or p.provolatile::text <> r.volatility or p.prosecdef <> r.definer
      or p.proconfig is distinct from array['search_path=pg_catalog, pg_temp'] or p.proacl is null
      or exists (select 1 from aclexplode(p.proacl) a where a.grantee <> p.proowner
        and not (p.nspname = 'atum' and a.grantee = 'service_role'::regrole and not a.is_grantable)) then
      raise exception '0675 rollback refused: % changed after 0675', r.signature;
    end if;
    v_own := v_own || p.oid;
  end loop;
  if (select string_agg(a.attrelid::regclass::text || '.' || a.attname, ',' order by array_position(v_tables, a.attrelid::regclass), a.attnum)
      from pg_attribute a where a.attrelid = any(v_tables) and a.attnum > 0 and not a.attisdropped) is distinct from
    'atum_private.work_relay_priority.owner_principal,atum_private.work_relay_priority.device_order,atum_private.work_relay_priority.revision,atum_private.work_relay_priority.updated_at'
    || ',atum_private.work_desktop_peer_nonces.device_service_id,atum_private.work_desktop_peer_nonces.nonce,atum_private.work_desktop_peer_nonces.expires_at'
    || ',atum_private.work_desktop_peer_bindings.assertion_id,atum_private.work_desktop_peer_bindings.owner_principal,atum_private.work_desktop_peer_bindings.caller_kind,atum_private.work_desktop_peer_bindings.caller_id,atum_private.work_desktop_peer_bindings.caller_epoch,atum_private.work_desktop_peer_bindings.target_id,atum_private.work_desktop_peer_bindings.target_enrollment_epoch,atum_private.work_desktop_peer_bindings.route_epoch,atum_private.work_desktop_peer_bindings.environment_id,atum_private.work_desktop_peer_bindings.mobile_session,atum_private.work_desktop_peer_bindings.created_at,atum_private.work_desktop_peer_bindings.expires_at' then
    raise exception '0675 rollback refused: a table changed after 0675';
  end if;
  if exists (select 1 from pg_trigger t where t.tgrelid = any(v_tables) and not t.tgisinternal) then
    raise exception '0675 rollback refused: a trigger was added to a 0675 table';
  end if;

  -- 2. Dependents that the catalog does not record
  for r in select f.oid::regprocedure as signature from pg_proc f
    where not (f.oid = any(v_own)) and f.pronamespace::regnamespace::text !~ '^pg_'
      and f.prosrc ~ '(work_relay_priority|work_multimac_|work_desktop_peer_(nonces|bind|signed|check)|work_mobile_sync_mint)'
  loop
    raise exception '0675 rollback refused: % depends on 0675', r.signature;
  end loop;

  -- 3. Rows
  if to_regclass('atum_private.work_relay_priority_kept') is null then
    if exists (select 1 from atum_private.work_relay_priority) then
      raise exception '0675 rollback refused: saved Mac orders are not set aside in atum_private.work_relay_priority_kept';
    end if;
  elsif exists (
    (select owner_principal, device_order, revision, updated_at from atum_private.work_relay_priority
      except select owner_principal, device_order, revision, updated_at from atum_private.work_relay_priority_kept)
    union all
    (select owner_principal, device_order, revision, updated_at from atum_private.work_relay_priority_kept
      except select owner_principal, device_order, revision, updated_at from atum_private.work_relay_priority)
  ) then
    raise exception '0675 rollback refused: atum_private.work_relay_priority_kept is not a copy of the saved Mac orders';
  end if;
  if exists (select 1 from atum_private.work_desktop_peer_nonces where expires_at > clock_timestamp()) then
    raise exception '0675 rollback refused: a spent proof has not expired';
  end if;
  if exists (select 1 from atum_private.work_desktop_peer_bindings where expires_at > clock_timestamp()) then
    raise exception '0675 rollback refused: live peer bindings exist';
  end if;
end $guard$;

-- Restore 0668's bodies before their table goes.
do $edit$
declare r record; v_ddl text;
begin
  for r in select * from (values
    (1, 'atum_private.work_mac_order(uuid)',
      E'    order by (r.liveness_rank = 3), array_position(pref.device_order, r.device_service_id) nulls last,\n      r.liveness_rank, r.tier,',
      E'    order by r.liveness_rank, r.tier,'),
    (2, 'atum_private.work_mac_order(uuid)',
      E'  ) r\n  left join atum_private.work_relay_priority pref on pref.owner_principal = p_owner;\n',
      E'  ) r;\n'),
    (3, 'atum_private.work_snapshot_revision(uuid,uuid[])',
      E'    select revision from atum_private.work_relay_priority where owner_principal = p_owner\n    union all\n',
      '')
  ) t(ord, signature, edit, marker) order by ord loop
    v_ddl := pg_get_functiondef(to_regprocedure(r.signature));
    execute replace(v_ddl, r.edit, r.marker);
  end loop;
  for r in select * from (values
    ('atum_private.work_mac_order(uuid)', '1578c7a16168119497bc0d1608651e4b'),
    ('atum_private.work_snapshot_revision(uuid,uuid[])', 'c9cff111869fd82e3a764b27429701bd')
  ) t(signature, body_md5) loop
    if (select md5(f.prosrc) from pg_proc f where f.oid = to_regprocedure(r.signature)) is distinct from r.body_md5 then
      raise exception '0675 rollback failed: % was not restored', r.signature;
    end if;
  end loop;
end $edit$;

drop trigger work_multimac_owner_deleted on atum.principals;
drop trigger work_multimac_company_host on atum_private.work_phone_company_hosts;
drop trigger work_multimac_host_deleted on atum_private.work_desktop_peer_hosts;
drop trigger work_multimac_host_changed on atum_private.work_desktop_peer_hosts;
drop trigger work_multimac_route_deleted on atum_private.work_routes;
drop trigger work_multimac_route_changed on atum_private.work_routes;
drop trigger work_multimac_device_deleted on atum_private.device_services;
drop trigger work_multimac_device_changed on atum_private.device_services;

drop function
  atum.work_desktop_peer_check(uuid, uuid, jsonb, text),
  atum.work_mobile_sync_mint(uuid, uuid, uuid, uuid, jsonb),
  atum.work_desktop_peer_signed(uuid, jsonb, jsonb, text, uuid),
  atum.work_relay_priority_set(uuid, jsonb),
  atum.work_relay_priority_read(uuid),
  atum_private.work_desktop_peer_bind(uuid, uuid, text, uuid, integer, jsonb, jsonb),
  atum_private.work_multimac_company_host(uuid),
  atum_private.work_multimac_owner_deleted(),
  atum_private.work_multimac_authority_ended();

drop table atum_private.work_desktop_peer_bindings;
drop table atum_private.work_desktop_peer_nonces;
drop table atum_private.work_relay_priority;
drop function atum_private.work_relay_priority_order_ok(uuid[]);

notify pgrst, 'reload schema';
commit;
