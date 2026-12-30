-- Slice P: inert until explicit service-only activation. No saved destination intent is rewritten.
begin;
create table atum_private.agent_home_cloud_only_settings (
 singleton boolean primary key default true check(singleton), enabled boolean not null default false,
 changed_at timestamptz not null default clock_timestamp(), changed_reason text not null default 'installed off'
);
alter table atum_private.agent_home_cloud_only_settings enable row level security;
revoke all on atum_private.agent_home_cloud_only_settings from public,anon,authenticated,service_role;
insert into atum_private.agent_home_cloud_only_settings(singleton) values(true);
create function atum_private.agent_home_cloud_only() returns boolean
language sql volatile security definer set search_path=pg_catalog,pg_temp as $$
 select enabled from atum_private.agent_home_cloud_only_settings where singleton;
$$;
create function atum.agent_home_cloud_only_status() returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('enabled',enabled,'disclosureVersion',
 (select version from atum_private.cloud_disclosures where kind='cloud' and active))
 from atum_private.agent_home_cloud_only_settings where singleton;
$$;
create function atum_private.agent_home_cloud_only_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.agent_home_cloud_only() then return new; end if;
 if (tg_table_name='agent_home_placements' and to_jsonb(new)->>'location_kind'='mac')
 or (tg_table_name='agent_home_moves' and to_jsonb(new)->>'target_kind'='mac'
   and (tg_op='INSERT' or (to_jsonb(new)->>'status' in ('requested','draining','ready_to_commit','committed')
     and (to_jsonb(old)->>'target_kind' is distinct from 'mac' or to_jsonb(old)->>'status' is distinct from to_jsonb(new)->>'status')))) then
   raise exception 'agent_home_unavailable' using errcode='PT409', detail='platform_not_ready';
 elsif tg_table_name='matrix_executor_leases' and exists(select 1 from atum.matrix_executors
   where id=(to_jsonb(new)->>'executor')::uuid and kind='local') then
   raise exception 'matrix_denied' using detail='local_answering';
 elsif tg_table_name='matrix_agents' and to_jsonb(new)->>'answering_mode'='local'
   and (tg_op='UPDATE' or to_jsonb(new)->>'app_id' is null) then
   -- New agents are cloud-owned before controller enrollment; internal local updates are refused.
   if tg_op='INSERT' then new.answering_mode:='cloud'; return new; end if;
   raise exception 'matrix_conflict' using errcode='PT409', detail='platform_not_ready';
 end if;
 return new;
end $$;
create trigger cloud_only_placement before insert or update of location_kind on atum_private.agent_home_placements
 for each row execute function atum_private.agent_home_cloud_only_guard();
create trigger cloud_only_move before insert or update of target_kind,status on atum_private.agent_home_moves
 for each row execute function atum_private.agent_home_cloud_only_guard();
create trigger cloud_only_local_lease before insert or update on atum_private.matrix_executor_leases
 for each row execute function atum_private.agent_home_cloud_only_guard();
create trigger cloud_only_answering before insert or update of answering_mode on atum.matrix_agents
 for each row execute function atum_private.agent_home_cloud_only_guard();
do $$ begin if (select md5(prosrc) from pg_proc where oid='atum_private.matrix_execution_policy_snapshot(uuid,uuid)'::regprocedure) is distinct from '614b6b16136c591fee70c1d5f74e4f63' then raise exception '0425 production body drift: matrix_execution_policy_snapshot'; end if; end $$;
do $$ begin if (select md5(prosrc) from pg_proc where oid='atum.matrix_execution_policy_write(uuid,uuid,jsonb)'::regprocedure) is distinct from '566b441c448ce1e49e128df62385fd6d' then raise exception '0425 production body drift: matrix_execution_policy_write'; end if; end $$;
do $$ begin if (select md5(prosrc) from pg_proc where oid='atum.matrix_execution_policy_off(uuid,uuid,jsonb)'::regprocedure) is distinct from 'bcd85f80698aff6b51f21583c3f835ef' then raise exception '0425 production body drift: matrix_execution_policy_off'; end if; end $$;
create function atum_private.agent_home_cloud_only_set(p_enabled boolean,p_reason text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $activate$
declare homes bigint; moves bigint; leases bigint; missing_policies bigint; local_agents bigint; disabled_cloud bigint;
begin
 set local lock_timeout = '5s';
 if p_enabled is null or nullif(btrim(p_reason),'') is null then raise exception 'invalid'; end if;
 -- Same leading lock order as flag-on policy writers; the shared lock permits independent saves.
 perform 1 from atum_private.agent_home_cloud_only_settings where singleton for update;
 lock table atum_private.agent_home_placements,atum_private.agent_home_moves,
   atum_private.matrix_executor_leases,atum.matrix_agents,atum_private.matrix_execution_policies in share row exclusive mode;
 perform atum_private.matrix_execution_policy_backfill();
 if p_enabled then
   select count(*) into homes from atum_private.agent_home_placements where location_kind='mac';
   select count(*) into moves from atum_private.agent_home_moves where target_kind='mac'
     and status not in ('committed','aborted','superseded');
   select count(*) into leases from atum_private.matrix_executor_leases l join atum.matrix_executors x on x.id=l.executor
     where x.kind='local' and l.expires_at>clock_timestamp();
   select count(*) filter(where p.agent is null),count(*) filter(where m.answering_mode='local'),
     count(*) filter(where 'cloud'=any(p.disabled) or not 'cloud'=any(p.destination_order))
   into missing_policies,local_agents,disabled_cloud
   from atum.matrix_agents m join atum.assistants a on a.principal=m.principal and a.owner_principal=m.owner and a.status='active'
   join atum.principals g on g.id=m.principal and g.state='active'
   left join atum_private.matrix_execution_policies p on p.agent=m.principal and p.owner=m.owner
   where m.app_id is null;
   if homes+moves+leases+missing_policies+local_agents+disabled_cloud>0 then
     raise exception 'cloud-only activation blocked: homes %, moves %, leases %, missing_policies %, local_agents %, disabled_cloud %',homes,moves,leases,missing_policies,local_agents,disabled_cloud;
   end if;
 end if;
 -- Only revision changes here; the backfill above is the existing 0361 inventory/default authority.
 update atum_private.matrix_execution_policies set revision=revision+1;
 if p_enabled then
  execute $policy_ddl$CREATE OR REPLACE FUNCTION atum_private.matrix_execution_policy_snapshot(p_owner uuid, p_agent uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare p atum_private.matrix_execution_policies; v_inventory text[]; v_order text[]; v_disabled text[];
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals a on a.id=m.principal and a.kind='agent' and a.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for share of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i where i.destination='cloud';
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then
    return jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
      'revision',0,'source','default','order',to_jsonb(v_inventory),'disabled','[]'::jsonb);
  end if;
  select coalesce(array_agg(x.destination order by x.bucket,x.ordinality),array[]::text[]) into v_order
  from (
    select u.destination,0 bucket,u.ordinality from unnest(p.destination_order) with ordinality u(destination,ordinality)
      where u.destination=any(v_inventory)
    union all
    select u.destination,1 bucket,u.ordinality from unnest(v_inventory) with ordinality u(destination,ordinality)
      where not u.destination=any(p.destination_order)
  ) x;
  select coalesce(array_agg(u.destination order by u.ordinality),array[]::text[]) into v_disabled
    from unnest(p.disabled) with ordinality u(destination,ordinality)
    where false;
  return jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',p.revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
end $function$
$policy_ddl$;
  execute $policy_ddl$CREATE OR REPLACE FUNCTION atum.matrix_execution_policy_write(p_owner uuid, p_agent uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies;
  replay atum_private.matrix_execution_policy_requests; l atum_private.matrix_executor_leases;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; next_revision bigint;
  request_hash text; v_order text[]; v_disabled text[]; v_inventory text[]; result jsonb;
  current_busy boolean:=false; v_now timestamptz:=clock_timestamp();
begin
  perform 1 from atum_private.agent_home_cloud_only_settings where singleton for share;
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision','order','disabled'))
    or not (p_input ?& array['requestId','expectedRevision','order','disabled'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or jsonb_typeof(p_input->'order')<>'array' or jsonb_typeof(p_input->'disabled')<>'array'
    or jsonb_array_length(p_input->'order') not between 1 and 65
    or jsonb_array_length(p_input->'disabled')>65
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  begin
    select array_agg(value order by ordinality) into v_order
      from jsonb_array_elements_text(p_input->'order') with ordinality;
    select coalesce(array_agg(value order by ordinality),array[]::text[]) into v_disabled
      from jsonb_array_elements_text(p_input->'disabled') with ordinality;
  exception when others then raise exception 'matrix_invalid' using detail='invalid'; end;
  if v_order is null or (select count(*)<>count(distinct x) from unnest(v_order) x)
    or (select count(*)<>count(distinct x) from unnest(v_disabled) x)
    or (select count(*) from unnest(v_order) x where x='cloud')<>1
    or exists(select 1 from unnest(v_order) x where x !~ '^(cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$')
    or exists(select 1 from unnest(v_disabled) x where not x=any(v_order))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.device-services:'||p_owner::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    select coalesce((select revision from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent),0) into current_revision;
    if (replay.result->>'revision')::bigint<>current_revision then
      return jsonb_build_object('_executionPolicyError',jsonb_build_object('reason','revision_conflict','revision',current_revision));
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','revision_conflict','revision',current_revision));
  end if;
  if v_order<>array['cloud']::text[] or cardinality(v_disabled)>0 then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object('reason','inventory_changed','revision',current_revision));
  end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i where i.destination='cloud';
  if cardinality(v_order)<>cardinality(v_inventory)
    or not v_order<@v_inventory or not v_inventory<@v_order then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','inventory_changed','revision',current_revision));
  end if;
  next_revision:=current_revision+1;
  insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,
      legacy_answering_mode,updated_at)
    values(p_agent,p_owner,next_revision,coalesce(p.destination_order,v_order),coalesce(p.disabled,v_disabled),a.answering_mode,v_now)
    on conflict(agent) do update set revision=excluded.revision,destination_order=excluded.destination_order,
      disabled=excluded.disabled,updated_at=excluded.updated_at
    returning * into p;
  -- Saved policy becomes the single writer. 0238: the compatibility field follows it: 'cloud' while the
  -- cloud destination is enabled (the legacy cloud entry points stay open for a fallback), 'local' once
  -- the owner has turned cloud off; a flip to 'local' waits for a busy cloud turn (the lease gate finishes
  -- it).  matrix_answering_fenced keeps local entry points open for policy-backed agents. No executor is
  -- revoked here.
  -- Activation checked cloud remains enabled; retain saved destination intent unchanged.
  result:=jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',next_revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);

  -- An all-disabled policy may drop only an idle term. A taken/dispatched turn
  -- keeps its exact term until completion, Stop or authority loss.
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now for update;
  if found then
    current_busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    if not current_busy and cardinality(v_disabled)=cardinality(v_inventory) then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    end if;
  end if;
  return result;
end $function$
$policy_ddl$;
  execute $policy_ddl$CREATE OR REPLACE FUNCTION atum.matrix_execution_policy_off(p_owner uuid, p_agent uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies; replay atum_private.matrix_execution_policy_requests;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; request_hash text; result jsonb;
  v_now timestamptz:=clock_timestamp(); v_rows integer;
begin
  perform 1 from atum_private.agent_home_cloud_only_settings where singleton for share;
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision'))
    or not (p_input ?& array['requestId','expectedRevision'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  return jsonb_build_object('_executionPolicyError',jsonb_build_object('reason','inventory_changed','revision',coalesce((select revision from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent),0)));
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object('reason','revision_conflict','revision',current_revision));
  end if;
  if found then
    -- A cloud turn in flight must commit first, as the legacy cloud-to-local switch requires.  Only a live cloud
    -- term's turn counts: a 'taken' row left by a term that is gone cannot be committed and must not freeze the agent.
    if atum_private.matrix_cloud_turn_in_flight(p_agent,v_now) then
      raise exception 'matrix_conflict' using errcode='PT409',detail='queue_busy';
    end if;
    delete from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent;
    delete from atum_private.matrix_watchdog_holds where agent=p_agent;
    -- The idle cloud term goes (the legacy path would refuse it as local_answering anyway); a Mac's term stays and
    -- the legacy local path serves it as it did before the policy.
    delete from atum_private.cloud_file_lease_attestations t using atum.matrix_executors x
      where t.agent=p_agent and x.id=t.executor and x.kind='cloud';
    delete from atum_private.matrix_executor_leases l using atum.matrix_executors x
      where l.agent=p_agent and x.id=l.executor and x.kind='cloud';
    update atum.matrix_agents set answering_mode='local',answering_mode_changed_at=v_now
      where principal=p_agent and answering_mode<>'local';
    get diagnostics v_rows=row_count;
    if v_rows=1 then
      insert into atum_private.matrix_answering_changes(owner,agent,from_mode,to_mode,revoked_executors,changed_at)
        values(p_owner,p_agent,'cloud','local',0,v_now);
    end if;
  end if;
  result:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);
  return result;
end $function$
$policy_ddl$;
 else
  execute $policy_ddl$CREATE OR REPLACE FUNCTION atum_private.matrix_execution_policy_snapshot(p_owner uuid, p_agent uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare p atum_private.matrix_execution_policies; v_inventory text[]; v_order text[]; v_disabled text[];
begin
  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals a on a.id=m.principal and a.kind='agent' and a.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for share of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent;
  if not found then
    return jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
      'revision',0,'source','default','order',to_jsonb(v_inventory),'disabled','[]'::jsonb);
  end if;
  select coalesce(array_agg(x.destination order by x.bucket,x.ordinality),array[]::text[]) into v_order
  from (
    select u.destination,0 bucket,u.ordinality from unnest(p.destination_order) with ordinality u(destination,ordinality)
      where u.destination=any(v_inventory)
    union all
    select u.destination,1 bucket,u.ordinality from unnest(v_inventory) with ordinality u(destination,ordinality)
      where not u.destination=any(p.destination_order)
  ) x;
  select coalesce(array_agg(u.destination order by u.ordinality),array[]::text[]) into v_disabled
    from unnest(p.disabled) with ordinality u(destination,ordinality)
    where u.destination=any(v_inventory);
  return jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',p.revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
end $function$
$policy_ddl$;
  execute $policy_ddl$CREATE OR REPLACE FUNCTION atum.matrix_execution_policy_write(p_owner uuid, p_agent uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies;
  replay atum_private.matrix_execution_policy_requests; l atum_private.matrix_executor_leases;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; next_revision bigint;
  request_hash text; v_order text[]; v_disabled text[]; v_inventory text[]; result jsonb;
  current_busy boolean:=false; v_now timestamptz:=clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision','order','disabled'))
    or not (p_input ?& array['requestId','expectedRevision','order','disabled'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
    or jsonb_typeof(p_input->'order')<>'array' or jsonb_typeof(p_input->'disabled')<>'array'
    or jsonb_array_length(p_input->'order') not between 1 and 65
    or jsonb_array_length(p_input->'disabled')>65
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  begin
    select array_agg(value order by ordinality) into v_order
      from jsonb_array_elements_text(p_input->'order') with ordinality;
    select coalesce(array_agg(value order by ordinality),array[]::text[]) into v_disabled
      from jsonb_array_elements_text(p_input->'disabled') with ordinality;
  exception when others then raise exception 'matrix_invalid' using detail='invalid'; end;
  if v_order is null or (select count(*)<>count(distinct x) from unnest(v_order) x)
    or (select count(*)<>count(distinct x) from unnest(v_disabled) x)
    or (select count(*) from unnest(v_order) x where x='cloud')<>1
    or exists(select 1 from unnest(v_order) x where x !~ '^(cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$')
    or exists(select 1 from unnest(v_disabled) x where not x=any(v_order))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  perform pg_advisory_xact_lock_shared(hashtextextended('atum.device-services:'||p_owner::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies
    where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','revision_conflict','revision',current_revision));
  end if;
  select coalesce(array_agg(i.destination order by case when i.destination='cloud' then 0 else 1 end,
      i.destination),array['cloud']::text[]) into v_inventory
    from atum_private.matrix_execution_inventory(p_owner,p_agent) i;
  if cardinality(v_order)<>cardinality(v_inventory)
    or not v_order<@v_inventory or not v_inventory<@v_order then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object(
      'reason','inventory_changed','revision',current_revision));
  end if;
  next_revision:=current_revision+1;
  insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,
      legacy_answering_mode,updated_at)
    values(p_agent,p_owner,next_revision,v_order,v_disabled,a.answering_mode,v_now)
    on conflict(agent) do update set revision=excluded.revision,destination_order=excluded.destination_order,
      disabled=excluded.disabled,updated_at=excluded.updated_at
    returning * into p;
  -- Saved policy becomes the single writer. 0238: the compatibility field follows it: 'cloud' while the
  -- cloud destination is enabled (the legacy cloud entry points stay open for a fallback), 'local' once
  -- the owner has turned cloud off; a flip to 'local' waits for a busy cloud turn (the lease gate finishes
  -- it).  matrix_answering_fenced keeps local entry points open for policy-backed agents. No executor is
  -- revoked here.
  perform atum_private.matrix_policy_answering_sync(p_owner,p_agent);
  result:=jsonb_build_object('profile','atum.execution-policy/1','agentPrincipal',p_agent,
    'revision',next_revision,'source','saved','order',to_jsonb(v_order),'disabled',to_jsonb(v_disabled));
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);

  -- An all-disabled policy may drop only an idle term. A taken/dispatched turn
  -- keeps its exact term until completion, Stop or authority loss.
  select * into l from atum_private.matrix_executor_leases
    where owner=p_owner and agent=p_agent and expires_at>v_now for update;
  if found then
    current_busy:=atum_private.matrix_cloud_holder_busy(p_agent,l.executor,l.token);
    if not current_busy and cardinality(v_disabled)=cardinality(v_inventory) then
      delete from atum_private.matrix_executor_leases where agent=p_agent and token=l.token;
      delete from atum_private.cloud_file_lease_attestations where agent=p_agent and lease_token=l.token;
    end if;
  end if;
  return result;
end $function$
$policy_ddl$;
  execute $policy_ddl$CREATE OR REPLACE FUNCTION atum.matrix_execution_policy_off(p_owner uuid, p_agent uuid, p_input jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare a atum.matrix_agents; p atum_private.matrix_execution_policies; replay atum_private.matrix_execution_policy_requests;
  v_request_id uuid; expected_revision bigint; current_revision bigint:=0; request_hash text; result jsonb;
  v_now timestamptz:=clock_timestamp(); v_rows integer;
begin
  if p_input is null or jsonb_typeof(p_input)<>'object'
    or exists(select 1 from jsonb_object_keys(p_input) k where k not in ('requestId','expectedRevision'))
    or not (p_input ?& array['requestId','expectedRevision'])
    or coalesce(p_input->>'requestId','') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    or jsonb_typeof(p_input->'expectedRevision')<>'number'
    or coalesce(p_input->>'expectedRevision','') !~ '^(0|[1-9][0-9]{0,15})$'
    or (p_input->>'expectedRevision')::numeric>9007199254740991
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_request_id:=(p_input->>'requestId')::uuid;
  expected_revision:=(p_input->>'expectedRevision')::bigint;
  request_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');

  perform 1 from atum.principals where id=p_owner and kind='human' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended(
    'atum.execution-policy-request:'||p_owner::text||':'||v_request_id::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  select m.* into a from atum.matrix_agents m join atum.assistants s
    on s.principal=m.principal and s.owner_principal=m.owner and s.status='active'
    join atum.principals ap on ap.id=m.principal and ap.kind='agent' and ap.state='active'
    where m.owner=p_owner and m.principal=p_agent and m.app_id is null for update of m;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into replay from atum_private.matrix_execution_policy_requests
    where owner=p_owner and request_id=v_request_id for update;
  if found then
    if replay.agent<>p_agent or replay.request_hash<>request_hash then
      return '{"_executionPolicyError":{"reason":"request_conflict"}}'::jsonb;
    end if;
    return replay.result;
  end if;
  select * into p from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent for update;
  if found then current_revision:=p.revision; end if;
  if expected_revision<>current_revision then
    return jsonb_build_object('_executionPolicyError',jsonb_build_object('reason','revision_conflict','revision',current_revision));
  end if;
  if found then
    -- A cloud turn in flight must commit first, as the legacy cloud-to-local switch requires.  Only a live cloud
    -- term's turn counts: a 'taken' row left by a term that is gone cannot be committed and must not freeze the agent.
    if atum_private.matrix_cloud_turn_in_flight(p_agent,v_now) then
      raise exception 'matrix_conflict' using errcode='PT409',detail='queue_busy';
    end if;
    delete from atum_private.matrix_execution_policies where owner=p_owner and agent=p_agent;
    delete from atum_private.matrix_watchdog_holds where agent=p_agent;
    -- The idle cloud term goes (the legacy path would refuse it as local_answering anyway); a Mac's term stays and
    -- the legacy local path serves it as it did before the policy.
    delete from atum_private.cloud_file_lease_attestations t using atum.matrix_executors x
      where t.agent=p_agent and x.id=t.executor and x.kind='cloud';
    delete from atum_private.matrix_executor_leases l using atum.matrix_executors x
      where l.agent=p_agent and x.id=l.executor and x.kind='cloud';
    update atum.matrix_agents set answering_mode='local',answering_mode_changed_at=v_now
      where principal=p_agent and answering_mode<>'local';
    get diagnostics v_rows=row_count;
    if v_rows=1 then
      insert into atum_private.matrix_answering_changes(owner,agent,from_mode,to_mode,revoked_executors,changed_at)
        values(p_owner,p_agent,'cloud','local',0,v_now);
    end if;
  end if;
  result:=atum_private.matrix_execution_policy_snapshot(p_owner,p_agent);
  insert into atum_private.matrix_execution_policy_requests(owner,request_id,agent,request_hash,result,created_at)
    values(p_owner,v_request_id,p_agent,request_hash,result,v_now);
  return result;
end $function$
$policy_ddl$;
 end if;
 update atum_private.agent_home_cloud_only_settings set enabled=p_enabled,
   changed_at=clock_timestamp(),changed_reason=p_reason where singleton;
 return atum.agent_home_cloud_only_status();
end $activate$;
do $$ begin if (select md5(prosrc) from pg_proc where oid='atum_private.agent_home_ensure(uuid,uuid)'::regprocedure) is distinct from '1e5d9039d0ae65d5f2f11c10a94db4f7' then raise exception '0425 production body drift: agent_home_ensure'; end if; end $$;
CREATE OR REPLACE FUNCTION atum_private.agent_home_ensure(p_owner uuid, p_agent uuid)
 RETURNS atum_private.agent_home_placements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare p atum_private.agent_home_placements; e record; h atum_private.cloud_agent_home;
  c atum_private.agent_home_checkpoints; v_home uuid; v_generation bigint:=1; v_manifest text:=repeat('0',64);
begin
  if not atum_private.agent_home_owned(p_owner,p_agent) then raise exception 'agent_home_denied' using errcode='42501'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-home:'||p_agent::text,277));
  select * into p from atum_private.agent_home_placements where agent_principal=p_agent for update;
  if found then
    if p.location_kind='cloud' then
      select * into h from atum_private.cloud_agent_home where owner_principal=p_owner and agent_principal=p_agent for share;
      if found and h.generation<>p.selected_generation then
        select * into c from atum_private.agent_home_checkpoints where home_id=p.home_id and state='genesis' for update;
        if p.selected_generation=1 and p.rollback_floor_generation=1 and p.active_move_id is null
          and c.generation=1 and not exists(select 1 from atum_private.agent_home_checkpoints x
            where x.home_id=p.home_id and x.checkpoint_id<>c.checkpoint_id and x.state in ('reserved','committed'))
          and not exists(select 1 from atum_private.agent_home_moves x where x.home_id=p.home_id) then
          update atum_private.agent_home_checkpoints set generation=h.generation,
            producing_home_epoch=p.home_epoch,expected_placement_revision=p.placement_revision,
            manifest_sha256=h.manifest_sha256,committed_at=h.committed_at where checkpoint_id=c.checkpoint_id;
          update atum_private.agent_home_placements set selected_generation=h.generation,
            rollback_floor_generation=h.generation,updated_at=clock_timestamp()
            where home_id=p.home_id returning * into p;
        else
          raise exception 'agent_home_generation_conflict' using errcode='PT409';
        end if;
      end if;
    end if;
    return p;
  end if;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if atum_private.agent_home_cloud_only() then e.location_kind:='cloud'; e.device_service:=null; end if;
  if e.executor is null and not atum_private.agent_home_cloud_only() then raise exception 'agent_home_unavailable' using errcode='PT503'; end if;
  if e.location_kind='cloud' then
    select * into h from atum_private.cloud_agent_home where owner_principal=p_owner and agent_principal=p_agent for share;
    if found then v_generation:=h.generation; v_manifest:=h.manifest_sha256; end if;
  end if;
  v_home:=gen_random_uuid();
  insert into atum_private.agent_home_policies(agent_principal,owner_principal,fallback_order)
    values(p_agent,p_owner,jsonb_build_array(jsonb_build_object('destination',
      atum_private.agent_home_location(e.location_kind,case when e.location_kind='mac' then e.device_service else null end),
      'enabled',true))) on conflict(agent_principal) do nothing;
  insert into atum_private.agent_home_placements(home_id,owner_principal,agent_principal,location_kind,
      location_device_service_id,home_epoch,placement_revision,selected_generation,rollback_floor_generation)
    values(v_home,p_owner,p_agent,e.location_kind,case when e.location_kind='mac' then e.device_service else null end,
      1,1,v_generation,v_generation) returning * into p;
  insert into atum_private.agent_home_checkpoints(checkpoint_id,home_id,owner_principal,agent_principal,generation,
      parent_generation,producing_home_epoch,expected_placement_revision,manifest_sha256,upload_verified,state,committed_at)
    values(gen_random_uuid(),v_home,p_owner,p_agent,v_generation,null,1,1,v_manifest,true,'genesis',
      coalesce(h.committed_at,clock_timestamp()));
  return p;
end $function$
;
do $$ begin if (select md5(prosrc) from pg_proc where oid='atum.agent_home_owner_snapshot(uuid,uuid)'::regprocedure) is distinct from '73c3abbf4c013498a9b392b6b5d2ca79' then raise exception '0425 production body drift: agent_home_owner_snapshot'; end if; end $$;
CREATE OR REPLACE FUNCTION atum.agent_home_owner_snapshot(p_owner uuid, p_agent uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare p atum_private.agent_home_placements; owner_user text; devices jsonb; reach jsonb; capability jsonb;
begin
  perform atum_private.agent_home_move_maintenance(p_owner,p_agent);
  p:=atum_private.agent_home_ensure(p_owner,p_agent);
  select * into p from atum_private.agent_home_placements where home_id=p.home_id for share;
  if p.state<>'active' or exists(select 1 from atum_private.agent_home_tombstones where home_id=p.home_id) then
    raise exception 'agent_home_tombstoned' using errcode='42501'; end if;
  select matrix_user into owner_user from atum_private.human_matrix_users where principal=p_owner;
  select coalesce(jsonb_agg(jsonb_build_object('deviceServiceId',d.device_service_id,'displayName',d.display_name,
      'eligibility',case when c.device_service_id is null then 'unavailable' else 'ready' end,
      'reason',case when c.device_service_id is null then 'catalog_unavailable' else null end)
      - case when c.device_service_id is null then 'never' else 'reason' end order by d.display_name,d.device_service_id),'[]'::jsonb)
    into devices from atum_private.device_services d
    left join atum_private.agent_home_connection_catalogs c on c.owner_principal=p_owner
      and c.agent_principal=p_agent and c.device_service_id=d.device_service_id
      and c.home_id=p.home_id and c.effective_fresh_until_platform>clock_timestamp()
      and (p.active_move_id is null and c.home_epoch=p.home_epoch and c.active_move_id is null
        or p.active_move_id is not null and exists(select 1 from atum_private.agent_home_moves m
          where m.move_id=p.active_move_id and m.target_kind='mac' and m.target_device_service_id=d.device_service_id
            and c.home_epoch=p.home_epoch+1 and c.active_move_id=m.move_id)
        or p.active_move_id is not null and not exists(select 1 from atum_private.agent_home_moves m
          where m.move_id=p.active_move_id and m.target_kind='mac' and m.target_device_service_id=d.device_service_id)
          and c.home_epoch=p.home_epoch and c.active_move_id is null)
      and jsonb_array_length(c.connections)>0
      and exists(select 1 from atum.matrix_executors x where x.owner=p_owner and x.agent=p_agent
        and x.kind='local' and (x.host_device=d.matrix_device_id or x.device=d.matrix_device_id)
        and x.state in ('active','rotating') and x.expires_at>clock_timestamp())
    where d.owner_principal=p_owner and d.state='active';
  reach:=atum_private.agent_home_current_reachability(p);
  capability:=case when p.location_kind='cloud' and not atum_private.agent_home_cloud_profile_ready(p_owner,p_agent)
      or p.location_kind='mac' and not exists(select 1 from atum_private.agent_home_connection_catalogs c
        where c.owner_principal=p_owner and c.agent_principal=p_agent
          and c.device_service_id=p.location_device_service_id and c.home_id=p.home_id
          and c.home_epoch=p.home_epoch and c.active_move_id is null
          and c.effective_fresh_until_platform>clock_timestamp())
    then jsonb_build_object('state','unavailable','reason','platform_not_ready')
    else jsonb_build_object('state','available','profile','atum.agent-home/2.4') end;
  if atum_private.agent_home_cloud_only() then devices:='[]'::jsonb; capability:=jsonb_build_object('state','unavailable','reason','platform_not_ready'); end if;
  return jsonb_build_object('_platformSequence',atum_private.agent_home_platform_sequence_next(p_owner,p_agent),
    'profile','atum.agent-home/2.4','ownerUserId',owner_user,'agentPrincipal',p_agent,
    'placement',jsonb_build_object('ownerUserId',owner_user,'agentPrincipal',p_agent,'homeId',p.home_id,
      'location',atum_private.agent_home_location(p.location_kind,p.location_device_service_id),
      'homeEpoch',p.home_epoch,'activeMove',case when p.active_move_id is null then null else
        (select jsonb_build_object('moveId',m.move_id,'status',m.status,'source',
          atum_private.agent_home_location(m.source_kind,m.source_device_service_id),'target',
          atum_private.agent_home_location(m.target_kind,m.target_device_service_id))
          from atum_private.agent_home_moves m where m.move_id=p.active_move_id) end),
    'currentHomeReachability',reach,'eligibleDevices',devices,'moveCapability',capability,
    'observedAtPlatform',floor(extract(epoch from clock_timestamp())*1000)::bigint);
end $function$
;
revoke all on function atum_private.agent_home_cloud_only(),atum_private.agent_home_cloud_only_guard(),
 atum_private.agent_home_cloud_only_set(boolean,text),atum.agent_home_cloud_only_status() from public,anon,authenticated;
grant execute on function atum_private.agent_home_cloud_only_set(boolean,text),atum.agent_home_cloud_only_status() to service_role;
commit;
