-- Rollback UNIT 2 of 0646_company_work_authority_v1.sql: the Personal acceptance floor (§4.4, §10.1).
-- Run only after Unit 1 (0646_company_work_authority_v1.down.sql).
--
-- It NEVER moves route_epoch: a Mac drains its old-epoch backlog (pull, acknowledge, close, settlement) at the epoch
-- it holds, and a company erase receipt says nothing about that backlog. So it refuses while any route with a floor
--   * lacks a stored acceptance at or above the floor, or
--   * still has an unacknowledged cutoff (applied_seq below head_seq).
-- A Mac that never returns keeps Unit 2 installed: two inert columns and four checks.
-- Then it restores the three Work writers and MCP set byte for byte and drops work_floor_read, the guard and the two
-- floor columns.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regclass('atum_private.work_floor_predecessors') is null then
    raise exception '0646 Unit 2 rollback refused: the Personal floor is not installed';
  end if;
  if to_regclass('atum_private.company_work_designations') is not null
    or to_regprocedure('atum_private.work_device_company_host(uuid)') is not null then
    raise exception '0646 Unit 2 rollback refused: roll back Unit 1 (company Work) first';
  end if;
end $$;

lock table atum_private.work_routes in share row exclusive mode;

do $$
begin
  if exists (select 1 from atum_private.work_routes
      where personal_floor_epoch is not null and (grant_epoch is null or grant_epoch < personal_floor_epoch)) then
    raise exception '0646 Unit 2 rollback refused: a route with a floor has no stored acceptance at or above it';
  end if;
  if exists (select 1 from atum_private.work_routes
      where personal_floor_epoch is not null and applied_seq < head_seq) then
    raise exception '0646 Unit 2 rollback refused: a route with a floor has an unacknowledged cutoff (applied_seq < head_seq)';
  end if;
end $$;

-- 1. The three Work writers and MCP set: only this migration's guard call may differ from the stored predecessor.
do $$
declare
  r record;
  v_body text;
  v_restored integer := 0;
begin
  for r in select p.*, i.injection, i.expected_md5 from atum_private.work_floor_predecessors p
      join (values
        ('enroll', '0a353cbcc93165ad852070dd6189bd86',
          E'\n  perform atum_private.work_floor_guard(d.device_service_id,''enroll'',v_grant_epoch,v_accepted);'),
        ('mac_event', '75293660d56f25da7e04a3eb02d041d5',
          E'\n  if v_kind in (''route_opened'',''agent_opened'') then perform atum_private.work_floor_guard(d.device_service_id,''open'',null,null); end if;'),
        ('grant_carry', '796bce1362169c8b5e9c011f60e312f9',
          E'\n  perform atum_private.work_floor_guard(d.device_service_id,''carry'',null,null);'),
        ('t3_mcp_set', '459ecff1b51d8a0b65ed5102e7a7b1d1',
          E'\n  perform atum_private.work_floor_guard(p_device_service,''mcp'',null,null);')
      ) i(name, expected_md5, injection) on i.name = p.name
      order by p.name loop
    v_body := pg_get_functiondef(r.signature::regprocedure);
    if length(v_body) - length(replace(v_body, r.injection, '')) <> length(r.injection)
      or replace(v_body, r.injection, '') is distinct from r.ddl then
      raise exception '0646 Unit 2 rollback refused: % changed after 0646; roll the later change back first', r.signature;
    end if;
    execute r.ddl;
    if (select md5(p.prosrc) from pg_proc p where p.oid = r.signature::regprocedure) is distinct from r.expected_md5
      or r.body_md5 <> r.expected_md5 then
      raise exception '0646 Unit 2 rollback failed: % was not restored byte for byte', r.signature;
    end if;
    v_restored := v_restored + 1;
  end loop;
  if v_restored <> 4 then
    raise exception '0646 Unit 2 rollback refused: expected 4 stored predecessors, found %', v_restored;
  end if;
end $$;

-- 2. The floor read, the guard and the predicate bridge.
drop function atum.work_floor_read(uuid, uuid);
drop function atum_private.work_floor_guard(uuid, text, integer, bigint);
drop function atum_private.work_floor_company_host(uuid);
drop table atum_private.work_floor_predecessors;

-- 3. The two floor columns. route_epoch is untouched.
alter table atum_private.work_routes
  drop constraint work_routes_personal_floor_pair,
  drop constraint work_routes_personal_floor_epoch_check,
  drop column personal_floor_at,
  drop column personal_floor_epoch;

notify pgrst, 'reload schema';
commit;
