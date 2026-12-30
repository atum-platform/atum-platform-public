-- 0352: keep the portable placement generation synchronized with the canonical
-- cloud HomeStore pointer.  Ordinary cloud writes previously advanced only
-- atum_private.cloud_agent_home; agent_home_ensure then correctly refused the
-- mismatched placement as a concurrent/stale lineage.
begin;
set local lock_timeout='10s';

do $guard$
begin
  if to_regclass('atum_private.cloud_agent_home') is null
    or to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.agent_home_checkpoints') is null
    or to_regclass('atum_private.agent_home_moves') is null
    or to_regprocedure('atum_private.agent_home_ensure(uuid,uuid)') is null
    or to_regprocedure('atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)') is null
  then raise exception '0352 refused: apply cloud home and agent placement authority first'; end if;
  if to_regprocedure('atum_private.agent_home_generation_reconcile()') is not null then
    raise exception '0352 apply refused: generation reconcile already exists';
  end if;
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)')))
      is distinct from '8d137340f8cda3b78d9cef6fb598c532' then
    raise exception '0352 refused: cloud_agent_home_write is not the reviewed 0182 body';
  end if;
end $guard$;

-- Advance the pointer by exactly one generation and, when a portable placement
-- already exists, advance that record under the same row locks and transaction.
-- The placement lock precedes the cloud-pointer lock, matching the move/checkpoint
-- functions. A real portable rollback floor remains intact; an untouched
-- genesis-only cloud placement follows the current HomeStore generation because
-- no older portable checkpoint exists to restore.
create or replace function atum_private.cloud_agent_home_write(
  p_owner uuid,p_agent uuid,p_home jsonb,p_lease_generation bigint,p_invocation uuid
) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare h atum_private.cloud_agent_home; p atum_private.agent_home_placements;
  v_generation bigint; v_has_home boolean; v_has_placement boolean; v_genesis_only boolean;
begin
  v_generation:=atum_private.json_int(p_home->'generation',1,9007199254740991);
  if v_generation is null or p_lease_generation is null or p_lease_generation<1
    or not atum_private.cloud_agent_home_ref_valid(p_home,p_owner,p_agent,v_generation) then
    raise exception 'matrix_invalid' using errcode='22023';
  end if;

  select * into p from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for update;
  v_has_placement:=found;
  select * into h from atum_private.cloud_agent_home
    where owner_principal=p_owner and agent_principal=p_agent for update;
  v_has_home:=found;

  if v_has_placement then
    v_genesis_only:=p.active_move_id is null
      and not exists(select 1 from atum_private.agent_home_moves m where m.home_id=p.home_id)
      and not exists(select 1 from atum_private.agent_home_checkpoints c
        where c.home_id=p.home_id and c.state in ('reserved','committed'))
      and (select count(*) from atum_private.agent_home_checkpoints c
        where c.home_id=p.home_id and c.state='genesis' and c.generation=p.selected_generation)=1;
  end if;

  if (v_has_home and v_generation<>h.generation+1)
    or (not v_has_home and v_generation<>1) then
    raise exception 'agent_home_generation_conflict' using errcode='PT409';
  end if;
  if v_has_placement and (
      p.state<>'active' or p.location_kind<>'cloud'
      or (v_has_home and p.selected_generation<>h.generation)
      or (not v_has_home and not (v_genesis_only and p.selected_generation=1))
      or exists(select 1 from atum_private.agent_home_checkpoints c
        where c.home_id=p.home_id and c.state='reserved')
      or exists(select 1 from atum_private.agent_home_moves m
        where m.move_id=p.active_move_id and m.status in ('draining','ready_to_commit'))
    ) then
    raise exception 'agent_home_generation_conflict' using errcode='PT409';
  end if;

  insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,
      manifest_sha256,size_bytes,image_digest,config_digest,quiesced,parent_generation,
      committed_lease_generation,committed_invocation,committed_at)
    values(p_agent,p_owner,v_generation,p_home->>'manifestKey',p_home->>'manifestSha256',
      (p_home->>'sizeBytes')::bigint,p_home->>'imageDigest',p_home->>'configDigest',
      (p_home->>'quiesced')::boolean,v_generation-1,p_lease_generation,p_invocation,clock_timestamp())
    on conflict(agent_principal) do update set generation=excluded.generation,
      manifest_key=excluded.manifest_key,manifest_sha256=excluded.manifest_sha256,
      size_bytes=excluded.size_bytes,image_digest=excluded.image_digest,
      config_digest=excluded.config_digest,quiesced=excluded.quiesced,
      parent_generation=excluded.parent_generation,
      committed_lease_generation=excluded.committed_lease_generation,
      committed_invocation=excluded.committed_invocation,committed_at=excluded.committed_at
    returning * into h;
  insert into atum_private.cloud_agent_home_history select h.*;

  if v_has_placement then
    if v_genesis_only then
      update atum_private.agent_home_checkpoints set generation=h.generation,
        producing_home_epoch=p.home_epoch,expected_placement_revision=p.placement_revision+1,
        manifest_sha256=h.manifest_sha256,upload_verified=true,committed_at=h.committed_at
        where home_id=p.home_id and state='genesis' and generation=p.selected_generation;
      update atum_private.agent_home_placements set selected_generation=h.generation,
        rollback_floor_generation=h.generation,placement_revision=placement_revision+1,
        updated_at=clock_timestamp() where home_id=p.home_id;
    else
      update atum_private.agent_home_placements set selected_generation=h.generation,
        placement_revision=placement_revision+1,updated_at=clock_timestamp()
        where home_id=p.home_id;
    end if;
  end if;
  return h.generation;
end $fn$;

-- Operator-only, idempotent repair for the exact safe production shape: an
-- active cloud placement with no move history and no reserved/committed
-- portable checkpoint. The sole genesis record is moved with the placement.
create function atum_private.agent_home_generation_reconcile() returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_agent uuid; p atum_private.agent_home_placements;
  h atum_private.cloud_agent_home; v_count bigint:=0;
begin
  for v_agent in
    select placement.agent_principal from atum_private.agent_home_placements placement
    join atum_private.cloud_agent_home home
      on home.owner_principal=placement.owner_principal
      and home.agent_principal=placement.agent_principal
    where placement.state='active' and placement.location_kind='cloud'
      and placement.active_move_id is null
      and placement.selected_generation<home.generation
    order by placement.agent_principal
  loop
    perform pg_advisory_xact_lock(hashtextextended('atum.agent-home:'||v_agent::text,277));
    select * into p from atum_private.agent_home_placements
      where agent_principal=v_agent for update;
    select * into h from atum_private.cloud_agent_home
      where owner_principal=p.owner_principal and agent_principal=v_agent for update;
    if p.state='active' and p.location_kind='cloud' and p.active_move_id is null
      and p.selected_generation<h.generation
      and p.rollback_floor_generation=p.selected_generation
      and not exists(select 1 from atum_private.agent_home_moves m where m.home_id=p.home_id)
      and not exists(select 1 from atum_private.agent_home_checkpoints c
        where c.home_id=p.home_id and c.state in ('reserved','committed'))
      and (select count(*) from atum_private.agent_home_checkpoints c
        where c.home_id=p.home_id and c.state='genesis' and c.generation=p.selected_generation)=1
    then
      update atum_private.agent_home_checkpoints set generation=h.generation,
        producing_home_epoch=p.home_epoch,expected_placement_revision=p.placement_revision+1,
        manifest_sha256=h.manifest_sha256,upload_verified=true,committed_at=h.committed_at
        where home_id=p.home_id and state='genesis' and generation=p.selected_generation;
      update atum_private.agent_home_placements set selected_generation=h.generation,
        rollback_floor_generation=h.generation,placement_revision=placement_revision+1,
        updated_at=clock_timestamp() where home_id=p.home_id;
      v_count:=v_count+1;
    end if;
  end loop;
  return v_count;
end $fn$;

revoke all on function
  atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid),
  atum_private.agent_home_generation_reconcile()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- Reconcile any remaining pre-0352 genesis-only drift. Repeating the helper is
-- a no-op because the candidate predicate requires placement < cloud pointer.
select atum_private.agent_home_generation_reconcile();

do $check$
begin
  if md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid)')))
      is distinct from 'e7bb29cc0707fbc3f408bb2317e282ab'
    or md5((select prosrc from pg_proc where oid=to_regprocedure(
      'atum_private.agent_home_generation_reconcile()')))
      is distinct from 'ca18c80b05625a5e7bbe7145c5c39deb' then
    raise exception '0352 failed: installed generation-sync bodies are not the reviewed bodies';
  end if;
end $check$;

commit;
