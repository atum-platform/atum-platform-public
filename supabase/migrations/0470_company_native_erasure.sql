-- S5 D5: extend 0404's erasure state, never the paused 0442 witness/controller.
begin;
-- 0404 is deliberately held on production; keep its extension inert there.
do $held_0404$ begin
  if to_regclass('atum_private.company_private_cos_erasure_intents') is null then
    return;
  end if;
set local lock_timeout='10s';

alter table atum_private.company_private_cos_erasure_intents
  add column native_required boolean not null default false,
  add column native_inventory jsonb,
  add column native_report jsonb,
  add column native_discoveries jsonb not null default '[]'::jsonb;

-- Independent platform history, not a host-supplied cleanup inventory. Retain
-- generations through Stop/move/rollback so erasure cannot see only "latest".
create table atum_private.company_erasure_generations(
  company uuid not null,agent uuid not null,host uuid not null,generation bigint not null,
  host_incarnation uuid not null,home_ref text,
  primary key(company,agent,host,generation),
  check(generation between 1 and 9007199254740991));
create table atum_private.company_erasure_witness_operations(
  operation uuid primary key,erasure uuid not null,
  digest text not null check(digest ~ '^[a-f0-9]{64}$'));
alter table atum_private.company_erasure_generations enable row level security;
alter table atum_private.company_erasure_witness_operations enable row level security;
revoke all on atum_private.company_erasure_generations,atum_private.company_erasure_witness_operations
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
if exists(select 1 from pg_roles where rolname='ledger_operator') then
  execute $operator$revoke all on atum_private.company_erasure_generations,atum_private.company_erasure_witness_operations
  from ledger_operator;$operator$;
end if;

insert into atum_private.company_erasure_generations
select r.owner,r.agent,r.computer,r.generation,r.incarnation,
  'sha256:'||encode(extensions.digest(r.home_root,'sha256'),'hex')
from atum_private.agent_runtime r join atum.principals p on p.id=r.owner
where p.kind='organization' and r.runtime='hermes' and r.generation>0
  and r.computer is not null and r.incarnation is not null;

create function atum_private.company_erasure_reopen(p_company uuid,p_agent uuid) returns void
language sql security definer set search_path=pg_catalog,pg_temp as $$
  update atum_private.company_private_cos_erasure_intents set
    native_required=true,native_report=null,
    local_cleanup_at=null,controller_fenced_at=null,backup_expected_at=null,
    native_inventory=case when native_inventory is null then null else
      jsonb_set(jsonb_set(native_inventory,'{sealed}','false'::jsonb),'{revision}',
        to_jsonb((native_inventory->>'revision')::bigint+1)) end,
    state=case when state='verified_complete' then 'fenced_pending' else state end,
    storage_empty_at=null,settle_until=null,storage_reverified_at=null,
    backup_inventory_at=null,backup_pending_snapshot_ids=null,
    backup_health=case when backup_snapshot_ids is null then null else 'pending' end,
    next_check_at=clock_timestamp(),updated_at=clock_timestamp()
  where company=p_company and agent=p_agent
$$;
create function atum_private.company_erasure_runtime_record() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare added integer;
begin
  if new.runtime<>'hermes' or not exists(select 1 from atum.principals where id=new.owner and kind='organization') then return new;end if;
  if new.desired='running' and exists(select 1 from atum_private.agent_home_tombstones
    where owner_principal=new.owner and agent_principal=new.agent) then
    raise exception 'agent_home_tombstoned' using errcode='42501';end if;
  if new.generation<1 or new.computer is null or new.incarnation is null then return new;end if;
  insert into atum_private.company_erasure_generations values(new.owner,new.agent,new.computer,new.generation,
    new.incarnation,'sha256:'||encode(extensions.digest(new.home_root,'sha256'),'hex')) on conflict do nothing;
  get diagnostics added=row_count;
  if added=0 and new.home_root is not null then
    update atum_private.company_erasure_generations set home_ref='sha256:'||encode(extensions.digest(new.home_root,'sha256'),'hex')
      where company=new.owner and agent=new.agent and host=new.computer and generation=new.generation and home_ref is null;
    get diagnostics added=row_count;
  end if;
  if added>0 then perform atum_private.company_erasure_reopen(new.owner,new.agent);end if;
  return new;
end $$;
create trigger company_erasure_runtime_record after insert or update on atum_private.agent_runtime
  for each row execute function atum_private.company_erasure_runtime_record();

create function atum_private.company_erasure_rejoin() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare old_pair record;
begin
  for old_pair in select i.agent from atum_private.company_private_cos_erasure_intents i
    join atum_private.company_private_cos_pairs p using(membership_incarnation)
    where i.company=new.company and i.member=new.member and p.membership_epoch<new.membership_epoch
      and (i.native_required or exists(select 1 from atum_private.company_erasure_generations g
        where g.company=i.company and g.agent=i.agent)) loop
    perform atum_private.company_erasure_reopen(new.company,old_pair.agent);
  end loop;
  return new;
end $$;
create trigger company_erasure_rejoin after insert on atum_private.company_private_cos_pairs
  for each row execute function atum_private.company_erasure_rejoin();

-- Unknown observations are never forgotten by replacing the latest report. They
-- stop blocking only when an independent producer includes the exact item in
-- its expected inventory. Historical discoveries remain as private audit data.
create function atum_private.company_erasure_unexpected(p_inventory jsonb,p_observations jsonb) returns jsonb
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select coalesce(jsonb_agg(observation),'[]'::jsonb) from (
    select distinct observation from jsonb_array_elements(p_observations) observation
    where not exists(select 1 from jsonb_array_elements(coalesce(p_inventory->'runtimes','[]'::jsonb)) r
      where (observation->'runtime'='null'::jsonb or observation->'runtime'=r->'runtime')
        and r->'items' @> jsonb_build_array(observation->'item'))
  ) unresolved
$$;

-- Trusted provisioning/backup-publication/index producer seam. D1's witness
-- transport MUST NOT invoke this using witness-authored expected items.
create function atum.company_private_cos_erasure_inventory(p_erasure uuid,p_inventory jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare i atum_private.company_private_cos_erasure_intents;p atum_private.company_private_cos_pairs;
  entry jsonb;target jsonb;prior jsonb;
begin
  select * into strict i from atum_private.company_private_cos_erasure_intents where erasure_id=p_erasure for update;
  select * into strict p from atum_private.company_private_cos_pairs where membership_incarnation=i.membership_incarnation;
  if (atum_private.json_keys_exact(p_inventory,array['revision','scope','sealed','runtimes','objectStores'])
    and atum_private.json_int(p_inventory->'revision',1,9007199254740991) is not null
    and jsonb_typeof(p_inventory->'sealed')='boolean'
    and p_inventory->'scope'=jsonb_build_object('kind','pair','companyId',i.company,'pairId',i.membership_incarnation,'incarnation',p.membership_epoch)
    and jsonb_typeof(p_inventory->'runtimes')='array' and jsonb_array_length(p_inventory->'runtimes') between 1 and 1000
    and jsonb_typeof(p_inventory->'objectStores')='array' and jsonb_array_length(p_inventory->'objectStores') between 1 and 8) is not true then
    raise exception 'matrix_invalid' using errcode='22023';end if;
  if i.native_inventory=p_inventory then return;end if;
  if (p_inventory->>'revision')::bigint<>coalesce((i.native_inventory->>'revision')::bigint,0)+1 then
    raise exception 'matrix_request_conflict' using errcode='PT409';end if;
  for entry in select value from jsonb_array_elements(p_inventory->'objectStores') loop
    if (atum_private.json_keys_exact(entry,array['bucket','prefix'])
      and entry->>'bucket' ~ '^[a-z0-9][a-z0-9.-]{2,62}$'
      and entry->>'prefix'=i.company::text||'/'||i.agent::text||'/') is not true then
      raise exception 'matrix_invalid' using errcode='22023';end if;
  end loop;
  for entry in select value from jsonb_array_elements(p_inventory->'runtimes') loop
    if (atum_private.json_keys_exact(entry,array['runtime','items'])
      and atum_private.json_keys_exact(entry->'runtime',array['hostId','agentId','runtimeGeneration'])
      and entry#>>'{runtime,agentId}'=i.agent::text
      and jsonb_typeof(entry->'items')='array' and jsonb_array_length(entry->'items') between 1 and 10000
      and exists(select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent
        and g.host::text=entry#>>'{runtime,hostId}' and g.generation::text=entry#>>'{runtime,runtimeGeneration}')) is not true then
      raise exception 'matrix_invalid' using errcode='22023';end if;
    for target in select value from jsonb_array_elements(entry->'items') loop
      if (target->>'kind' in ('home','local_snapshot','backup_object','derived') and length(target->>'ref') between 1 and 2048
        and case when target->>'kind'='backup_object' then
          atum_private.json_keys_exact(target,array['kind','ref','version']) and length(target->>'version') between 1 and 1024
          and exists(select 1 from jsonb_array_elements(p_inventory->'objectStores') s
            where starts_with(target->>'ref','s3://'||(s->>'bucket')||'/'||(s->>'prefix')))
        else atum_private.json_keys_exact(target,array['kind','ref'])
          and case when target->>'kind'='derived' then true else target->>'ref' ~ '^sha256:[a-f0-9]{64}$' end end) is not true then
        raise exception 'matrix_invalid' using errcode='22023';end if;
    end loop;
  end loop;
  -- No dropped generation, snapshot, backup data version/delete marker, or
  -- derived namespace. A producer may add late copies, never shrink the ledger.
  if exists(select 1 from jsonb_array_elements(coalesce(i.native_inventory->'runtimes','[]'::jsonb)) old
    where not exists(select 1 from jsonb_array_elements(p_inventory->'runtimes') fresh
      where fresh->'runtime'=old->'runtime' and fresh->'items' @> (old->'items')))
    or exists(select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent
      and (g.home_ref is null or not exists(select 1 from jsonb_array_elements(p_inventory->'runtimes') r
        where r#>>'{runtime,hostId}'=g.host::text and r#>>'{runtime,runtimeGeneration}'=g.generation::text
          and r->'items' @> jsonb_build_array(jsonb_build_object('kind','home','ref',g.home_ref))))) then
    raise exception 'company_erasure_inventory_incomplete' using errcode='22023';end if;
  perform atum_private.company_erasure_reopen(i.company,i.agent);
  update atum_private.company_private_cos_erasure_intents set native_inventory=p_inventory where erasure_id=p_erasure;
end $$;

alter function atum.company_private_cos_erasure_claim(uuid,integer) rename to company_private_cos_erasure_claim_pre_0470;
alter function atum.company_private_cos_erasure_claim_pre_0470(uuid,integer) set schema atum_private;
create function atum.company_private_cos_erasure_claim(p_worker uuid,p_limit integer default 10) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb;items jsonb;
begin
  result:=atum_private.company_private_cos_erasure_claim_pre_0470(p_worker,p_limit);
  select coalesce(jsonb_agg(value||jsonb_build_object('nativeRequired',i.native_required or exists(
    select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent),
    'nativeInventory',i.native_inventory,'nativeUnexpectedItems',atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries))),'[]'::jsonb) into items
  from jsonb_array_elements(result->'items') value join atum_private.company_private_cos_erasure_intents i
    on i.erasure_id::text=value->>'erasureId';
  return jsonb_set(result,'{items}',items);
end $$;

create function atum.company_private_cos_erasure_refresh(p_erasure uuid) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('nativeRequired',i.native_required or exists(
    select 1 from atum_private.company_erasure_generations g where g.company=i.company and g.agent=i.agent),
    'nativeInventory',i.native_inventory,'nativeUnexpectedItems',atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries))
  from atum_private.company_private_cos_erasure_intents i where erasure_id=p_erasure
$$;

alter function atum.company_private_cos_erasure_worker(uuid,jsonb) rename to company_private_cos_erasure_worker_pre_0470;
alter function atum.company_private_cos_erasure_worker_pre_0470(uuid,jsonb) set schema atum_private;
create function atum.company_private_cos_erasure_worker(p_worker uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare i atum_private.company_private_cos_erasure_intents;r jsonb;op jsonb;
begin
  -- Match predecessor's runner -> intent lock order (no inventory lock across I/O).
  perform 1 from atum_private.company_private_cos_erasure_runner
    where singleton and worker=p_worker and lease_expires_at>clock_timestamp() for update;
  if not found then raise exception 'matrix_denied';end if;
  select * into strict i from atum_private.company_private_cos_erasure_intents
    where erasure_id=(p_input->>'erasureId')::uuid for update;
  if p_input->>'operation'='native_inventory' then
    r:=p_input->'report';
    if (atum_private.json_keys_exact(p_input,array['operation','erasureId','report'])
      and atum_private.json_keys_exact(r,array['inventoryRevision','verified','missingItems','unexpectedItems','witnessOperations'])
      and atum_private.json_int(r->'inventoryRevision',0,9007199254740991) is not null
      and jsonb_typeof(r->'verified')='boolean' and jsonb_typeof(r->'missingItems')='array'
      and jsonb_typeof(r->'unexpectedItems')='array' and jsonb_typeof(r->'witnessOperations')='array') is not true then
      raise exception 'matrix_invalid' using errcode='22023';end if;
    if r->'verified'='true'::jsonb and (r->'inventoryRevision' is distinct from i.native_inventory->'revision'
      or i.native_inventory->'sealed' is distinct from 'true'::jsonb or r->'missingItems'<>'[]'::jsonb
      or r->'unexpectedItems'<>'[]'::jsonb or jsonb_array_length(r->'witnessOperations')=0
      or atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries)<>'[]'::jsonb) then
      raise exception 'matrix_denied';end if;
    for op in select value from jsonb_array_elements(r->'witnessOperations') loop
      if (atum_private.json_keys_exact(op,array['operationId','sha256']) and atum_private.json_uuid(op->'operationId')
        and op->>'sha256' ~ '^[a-f0-9]{64}$') is not true then raise exception 'matrix_invalid' using errcode='22023';end if;
      if exists(select 1 from atum_private.company_erasure_witness_operations prior where prior.operation=(op->>'operationId')::uuid
        and (prior.erasure<>i.erasure_id or prior.digest<>op->>'sha256')) then raise exception 'matrix_request_conflict' using errcode='PT409';end if;
      insert into atum_private.company_erasure_witness_operations values((op->>'operationId')::uuid,i.erasure_id,op->>'sha256') on conflict do nothing;
    end loop;
    update atum_private.company_private_cos_erasure_intents set native_report=r,
      native_discoveries=(select coalesce(jsonb_agg(value),'[]'::jsonb) from (
        select distinct value from jsonb_array_elements(i.native_discoveries||(r->'unexpectedItems'))) all_seen),
      updated_at=clock_timestamp()
      where erasure_id=i.erasure_id;
    return jsonb_build_object('state',i.state,'nativeVerified',r->'verified');
  end if;
  if p_input->>'operation'='complete' and (i.native_required or exists(select 1 from atum_private.company_erasure_generations g
    where g.company=i.company and g.agent=i.agent)) and
    (i.native_inventory->'sealed' is distinct from 'true'::jsonb or i.native_report->'verified' is distinct from 'true'::jsonb
      or i.native_report->'inventoryRevision' is distinct from i.native_inventory->'revision'
      or atum_private.company_erasure_unexpected(i.native_inventory,i.native_discoveries)<>'[]'::jsonb) then raise exception 'matrix_denied';end if;
  return atum_private.company_private_cos_erasure_worker_pre_0470(p_worker,p_input);
end $$;

revoke all on function atum_private.company_erasure_reopen(uuid,uuid),atum_private.company_erasure_runtime_record(),
  atum_private.company_erasure_rejoin(),atum_private.company_erasure_unexpected(jsonb,jsonb),atum_private.company_private_cos_erasure_claim_pre_0470(uuid,integer),
  atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb),
  atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum.company_private_cos_erasure_inventory(uuid,jsonb),atum.company_private_cos_erasure_refresh(uuid)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
if exists(select 1 from pg_roles where rolname='ledger_operator') then
  execute $operator$revoke all on function atum_private.company_erasure_reopen(uuid,uuid),atum_private.company_erasure_runtime_record(),
  atum_private.company_erasure_rejoin(),atum_private.company_erasure_unexpected(jsonb,jsonb),atum_private.company_private_cos_erasure_claim_pre_0470(uuid,integer),
  atum_private.company_private_cos_erasure_worker_pre_0470(uuid,jsonb),
  atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum.company_private_cos_erasure_inventory(uuid,jsonb),atum.company_private_cos_erasure_refresh(uuid)
  from ledger_operator;$operator$;
end if;
grant execute on function atum.company_private_cos_erasure_claim(uuid,integer),atum.company_private_cos_erasure_worker(uuid,jsonb),
  atum.company_private_cos_erasure_inventory(uuid,jsonb),atum.company_private_cos_erasure_refresh(uuid) to service_role;
end $held_0404$;
commit;
