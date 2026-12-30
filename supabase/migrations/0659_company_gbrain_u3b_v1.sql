-- U3b B0. No marker or policy change. Readers are fenced in the same transaction
-- as each restriction. Only an attested reset drains the receipt.
begin;

create table atum_private.company_brain_instances (
  company uuid primary key references atum_private.company_workspaces(principal) on delete restrict,
  computer uuid not null,                                   -- the S2 host that holds the instance
  state text not null default 'provisioning'
    check (state in ('provisioning','active','withdrawing','inaccessible','deletion_pending','erased')),
  binding_generation bigint not null default 1 check (binding_generation > 0),
  restriction_epoch bigint not null default 0 check (restriction_epoch >= 0),
  manifest_revision bigint not null default 0 check (manifest_revision >= 0),
  index_revision bigint not null default 0 check (index_revision >= 0),
  edge_port integer check (edge_port between 33000 and 33999),
  native_port integer generated always as (edge_port + 1000) stored,           -- 34000–34999
  -- one-use scan claim (§4.5)
  scan_due_at timestamptz not null default clock_timestamp(),
  scan_claim uuid,
  scan_claimed_at timestamptz,
  scan_lease_until timestamptz,
  scan_base_manifest bigint,
  scan_space_id text,
  observed_at timestamptz,          -- START time (claim time) of the last ACCEPTED complete observation
  scan_error text,
  receipts jsonb not null default '[]'::jsonb,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  check ((state = 'erased') = (edge_port is null)),
  check ((scan_claim is null) = (scan_claimed_at is null)),
  check ((scan_claim is null) = (scan_lease_until is null))
);
create unique index company_brain_instances_edge_port
  on atum_private.company_brain_instances(edge_port) where edge_port is not null;

create table atum_private.company_brain_files (              -- the manifest of source company-shared
  company uuid not null references atum_private.company_brain_instances(company) on delete cascade,
  file_id uuid not null default gen_random_uuid(),           -- stable for one provider id; slug = 'file-' || file_id
  resource text not null check (length(resource) between 1 and 512),
  path text not null check (length(path) between 1 and 700
    and atum_private.wave_a_doc_path_valid('/Shared/' || path)        -- M0614:254–259, immutable
    and path ~ '\.(md|txt)$'),
  revision bigint not null default 1 check (revision > 0),
  etag text not null check (length(etag) between 1 and 256),
  size bigint not null check (size between 0 and 65536),
  sha256 text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  state text not null default 'current' check (state in ('current','withdrawn')),
  changed_manifest_revision bigint not null,
  indexed_revision bigint,                                   -- revision the host verified in the index
  indexed_sha256 text check (indexed_sha256 is null or indexed_sha256 ~ '^[0-9a-f]{64}$'),
  index_revision bigint,
  check ((indexed_revision is null) = (index_revision is null)),
  check ((indexed_revision is null) = (indexed_sha256 is null)),
  primary key (company, file_id),
  unique (company, resource)
);

create table atum_private.company_brain_grants (
  digest text primary key check (digest ~ '^[0-9a-f]{64}$'),  -- sha256 of the grant; the grant is never stored
  company uuid not null,
  file_id uuid not null,
  revision bigint not null,
  binding_generation bigint not null,
  space_id text not null,
  expires_at timestamptz not null,
  used_at timestamptz,
  foreign key (company, file_id) references atum_private.company_brain_files(company, file_id) on delete cascade
);
create index company_brain_grants_company on atum_private.company_brain_grants(company, expires_at);

create table atum_private.company_brain_retrievals (         -- the retrieval ledger; content-free; no FK to the manifest
  agent uuid not null references atum.principals(id) on delete cascade,
  company uuid not null,
  file_id uuid not null,
  revision bigint not null,
  index_revision bigint not null,
  restriction_epoch bigint not null,
  context_epoch bigint not null,                             -- the agent's context epoch when first retrieved
  generation bigint not null,                                -- the placement generation that retrieved it
  computer uuid not null,                                    -- the host that retrieved it: the proved caller of record_retrieval
  incarnation uuid not null,                                 -- that host's incarnation at the time
  first_request uuid not null,
  first_at timestamptz not null default clock_timestamp(),
  primary key (agent, file_id, revision, index_revision)
);
create index company_brain_retrievals_file on atum_private.company_brain_retrievals(company, file_id, revision);
create index company_brain_retrievals_company on atum_private.company_brain_retrievals(company, agent);

create table atum_private.company_brain_restrictions (       -- one row per restrictive event (the receipt)
  id uuid primary key default gen_random_uuid(),
  company uuid not null,
  cause text not null check (cause in ('manifest','access','instance')),
  restriction_epoch bigint,                                  -- set for 'manifest' and 'instance'; null for 'access'
  files jsonb not null,                                      -- [{fileId, throughRevision, reason}], reason in
                                                             -- replaced | left_shared | ineligible | access_narrowed | instance_withdrawn
  agents uuid[] not null default '{}',                       -- ledger readers fenced by this event
  evidence jsonb not null default '{}'::jsonb,
  drained uuid[] not null default '{}',                      -- readers whose stop and reset the host has attested
  fenced_at timestamptz not null default clock_timestamp(),
  finalized_at timestamptz,                                  -- set when agents <@ drained (at once when agents = '{}')
  check (agents @> drained),
  check ((cause = 'access') = (restriction_epoch is null))
);
create index company_brain_restrictions_open on atum_private.company_brain_restrictions(company) where finalized_at is null;

create table atum_private.company_brain_context_resets (     -- busy is held while a row exists (§4.6)
  agent uuid primary key references atum_private.company_runtime_cutovers(agent) on delete restrict,
  company uuid not null,
  context_epoch bigint not null,                             -- the exact epoch the home must be emptied for
  home_computer uuid not null,                               -- the RECORDED HOME: the placement that last retrieved
  home_incarnation uuid not null,                            --   (computer, incarnation, generation of the agent's newest
  home_generation bigint not null check (home_generation > 0), --   ledger row), copied at the fence. Used by §4.6 step C only
  fenced_at timestamptz not null default clock_timestamp(),
  requested_at timestamptz not null default clock_timestamp()
);
alter table atum_private.company_brain_instances enable row level security;
revoke all on atum_private.company_brain_instances from public, anon, authenticated, service_role;
alter table atum_private.company_brain_files enable row level security;
revoke all on atum_private.company_brain_files from public, anon, authenticated, service_role;
alter table atum_private.company_brain_grants enable row level security;
revoke all on atum_private.company_brain_grants from public, anon, authenticated, service_role;
alter table atum_private.company_brain_retrievals enable row level security;
revoke all on atum_private.company_brain_retrievals from public, anon, authenticated, service_role;
alter table atum_private.company_brain_restrictions enable row level security;
revoke all on atum_private.company_brain_restrictions from public, anon, authenticated, service_role;
alter table atum_private.company_brain_context_resets enable row level security;
revoke all on atum_private.company_brain_context_resets from public, anon, authenticated, service_role;

create function atum_private.company_brain_reset_readers(p_company uuid, p_agents uuid[],
                                                        p_member uuid default null) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare a uuid; v_ctx bigint;
begin
  if coalesce(cardinality(p_agents), 0) = 0 then return; end if;
  -- lock 5: every affected cutover first, in agent order
  perform 1 from atum_private.company_runtime_cutovers c
    where c.agent = any(p_agents) order by c.agent for update;
  -- lock 6: ONE statement, GLOBAL turn-id order (the order and the row filter of M0655:799–804): every
  -- cancellable turn of those agents, plus — for the access cause — every turn the 0655 membership
  -- trigger will close later in this same transaction (M0655:2137–2142), so that pass finds its rows held
  perform 1 from atum_private.company_turns t
    where (t.agent = any(p_agents) or (p_member is not null and t.company = p_company and t.member = p_member))
      and (t.state = 'open' or t.disposition in ('pending','reply','notice'))
    order by t.id for update;
  -- lock 7: the advances; each trigger close finds its rows already held by this transaction
  for a in select x from unnest(p_agents) x order by x loop
    v_ctx := atum_private.company_s2_context_advance(a);          -- existing primitive, M0655:2086–2090
    if v_ctx is null then continue; end if;                       -- no cutover row: nothing to reset
    update atum_private.company_runtime_cutovers
      set restart_pending_at = coalesce(restart_pending_at, clock_timestamp()), updated_at = clock_timestamp()
      where agent = a;
    insert into atum_private.company_brain_context_resets
        (agent, company, context_epoch, home_computer, home_incarnation, home_generation)
      select a, p_company, v_ctx, l.computer, l.incarnation, l.generation          -- the recorded home (§4.1)
        from atum_private.company_brain_retrievals l where l.agent = a
        order by l.generation desc, l.first_at desc limit 1
      on conflict (agent) do update set context_epoch = excluded.context_epoch, fenced_at = clock_timestamp(),
        home_computer = excluded.home_computer, home_incarnation = excluded.home_incarnation,
        home_generation = excluded.home_generation;
    if not found then raise exception 'brain_reset_mismatch'; end if;              -- a reader with no ledger row: a bug, never a silent skip
  end loop;
end $$;

create function atum_private.company_brain_policy_prelock() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if (old.shared and not new.shared) or (old.pairs and not new.pairs) then
    -- ONE statement, turn-id order: every cancellable turn of every agent the AFTER trigger will close
    -- (the agent predicate of M0655:2113–2114 and the row filter of M0655:803, both verbatim)
    perform 1 from atum_private.company_turns t
      where t.agent in (select c.agent from atum_private.company_runtime_cutovers c
            where c.company = new.company
              and ((c.kind = 'company' and old.shared and not new.shared)
                or (c.kind = 'member' and old.pairs and not new.pairs)))
        and (t.state = 'open' or t.disposition in ('pending', 'reply', 'notice'))
      order by t.id for update;
  end if;
  return new;
end $$;
create trigger company_brain_policy_prelock before update on atum_private.company_s2_policy
  for each row execute function atum_private.company_brain_policy_prelock();
create function atum_private.company_brain_hold_restart() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if old.restart_pending_at is not null and new.restart_pending_at is null
     and exists (select 1 from atum_private.company_brain_context_resets r where r.agent = new.agent) then
    new.restart_pending_at := old.restart_pending_at;             -- keep busy until the host reports the reset
  end if;
  return new;
end $$;
create trigger company_brain_hold_restart before update on atum_private.company_runtime_cutovers
  for each row execute function atum_private.company_brain_hold_restart();

-- A manifest withdrawal matches all earlier reads through the affected revision,
-- including before a rename. Membership writers already hold the membership row.
create function atum_private.company_brain_restrict(p_company uuid, p_cause text, p_epoch bigint,
    p_files jsonb default null, p_member uuid default null) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare readers uuid[];
begin
  select coalesce(array_agg(distinct l.agent), '{}') into readers
    from atum_private.company_brain_retrievals l
    join atum_private.company_runtime_cutovers c on c.agent=l.agent and c.company=l.company
    join atum_private.company_workspaces w on w.principal=c.company
    where l.company=p_company and case p_cause
      when 'instance' then true
      when 'access' then coalesce(c.member,w.owner)=p_member
      when 'manifest' then exists (select 1 from jsonb_array_elements(p_files) f
        where (f->>'fileId')::uuid=l.file_id and l.revision <= (f->>'throughRevision')::bigint)
    end;
  if p_cause='access' and cardinality(readers)=0 then return; end if;
  if p_files is null then
    select coalesce(jsonb_agg(jsonb_build_object('fileId',file_id,'throughRevision',rev,
      'reason',case p_cause when 'instance' then 'instance_withdrawn' else 'access_narrowed' end) order by file_id),'[]')
      into p_files from (select file_id,max(revision) rev from atum_private.company_brain_retrievals
        where company=p_company and agent=any(readers) group by file_id) f;
  end if;
  perform atum_private.company_brain_reset_readers(p_company,readers,p_member);
  insert into atum_private.company_brain_restrictions(company,cause,restriction_epoch,files,agents,finalized_at)
    values(p_company,p_cause,p_epoch,p_files,readers,case when cardinality(readers)=0 then clock_timestamp() end);
end $$;

create function atum_private.company_brain_on_access_change() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if tg_op='DELETE' or (old.state='active' and new.state<>'active')
      or old.admission_epoch is distinct from new.admission_epoch then
    perform atum_private.company_brain_restrict(old.company,'access',null,null,old.member);
  end if;
  return null;
end $$;
create trigger company_brain_on_access_change after update of state, admission_epoch or delete
  on atum_private.company_memberships for each row execute function atum_private.company_brain_on_access_change();

create function atum_private.company_brain_reset_finish(a uuid, co uuid, epoch bigint, proof jsonb) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  delete from atum_private.company_brain_retrievals where agent=a and company=co and context_epoch<epoch;
  delete from atum_private.company_brain_context_resets where agent=a and company=co and context_epoch=epoch;
  if not found then raise exception 'brain_reset_mismatch'; end if;
  perform 1 from atum_private.company_brain_restrictions
    where company=co and finalized_at is null and a=any(agents) order by id for update;
  update atum_private.company_brain_restrictions
    set drained=array_append(drained,a), evidence=evidence||jsonb_build_object(a::text,proof),
        finalized_at=case when agents <@ array_append(drained,a) then clock_timestamp() end
    where company=co and finalized_at is null and a=any(agents) and not a=any(drained);
end $$;

create function atum_private.company_brain_reset_evidence_ok(e jsonb, host uuid, generation bigint,
    agent uuid, fence timestamptz) returns boolean
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare issued timestamptz := (e->>'issued_at')::timestamptz;
begin
  return (atum_private.json_keys_exact(e,array['runtime','items','issued_at'])
    and e->'runtime'=jsonb_build_object('host_id',host,'runtime_generation',generation,'agent_id',agent)
    and issued between fence and clock_timestamp()
    and jsonb_array_length(e->'items')=2
    and (select bool_and((atum_private.json_keys_exact(i,array['kind','state','observed_at'])
          and (i->>'observed_at')::timestamptz between fence and issued) is true)
        and count(*) filter(where i->>'kind'='container' and i->>'state' in ('absent','exited'))=1
        and count(*) filter(where i->>'kind'='conversation_stores' and i->>'state' in ('deleted','absent'))=1
      from jsonb_array_elements(e->'items') i)) is true;
exception when data_exception then return false;
end $$;

create function atum.company_brain_provision(p_company uuid,p_computer uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare port integer; i atum_private.company_brain_instances;
begin
  perform pg_advisory_xact_lock(hashtextextended('company-brain-ports',0));
  if not exists(select 1 from atum_private.company_s2_policy where company=p_company and brain)
    or not exists(select 1 from atum_private.agent_runtime_hosts where computer=p_computer)
    then raise exception 'brain_binding_changed'; end if;
  select n into port from generate_series(33000,33999) n where not exists
    (select 1 from atum_private.company_brain_instances where edge_port=n) order by n limit 1;
  if port is null then raise exception 'brain_not_ready'; end if;
  insert into atum_private.company_brain_instances as prev(company,computer,edge_port)
    values(p_company,p_computer,port) on conflict(company) do update
      set state='provisioning',computer=p_computer,edge_port=port,binding_generation=prev.binding_generation+1,
          receipts='[]',observed_at=null,scan_error=null,scan_due_at=clock_timestamp(),updated_at=clock_timestamp()
      where prev.state='erased' returning * into i;
  if not found then raise exception 'brain_not_ready'; end if;
  return jsonb_build_object('state',i.state,'bindingGeneration',i.binding_generation,
    'ports',jsonb_build_object('edge',i.edge_port,'native',i.native_port));
end $$;

create function atum.company_brain_withdraw(p_company uuid,p_reason text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare epoch bigint;
begin
  update atum_private.company_brain_instances set state='withdrawing',binding_generation=binding_generation+1,
    restriction_epoch=restriction_epoch+1,scan_claim=null,scan_claimed_at=null,scan_lease_until=null,
    scan_base_manifest=null,scan_space_id=null,updated_at=clock_timestamp(),
    receipts=jsonb_build_array(jsonb_build_object('step','withdrawing','at',clock_timestamp(),'reason',left(p_reason,256)))
    where company=p_company and state in ('active','provisioning') returning restriction_epoch into epoch;
  if not found then raise exception 'brain_not_ready'; end if;
  delete from atum_private.company_brain_grants where company=p_company;
  perform atum_private.company_brain_restrict(p_company,'instance',epoch);
  return jsonb_build_object('state','withdrawing','restrictionEpoch',epoch);
end $$;

create function atum.company_brain_status(p_company uuid) returns jsonb
language sql security definer set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object('state',i.state,'bindingGeneration',i.binding_generation,'restrictionEpoch',i.restriction_epoch,
    'manifestRevision',i.manifest_revision,'indexRevision',i.index_revision,'observedAt',i.observed_at,
    'scanError',i.scan_error,'receipts',i.receipts,
    'files',(select count(*) from atum_private.company_brain_files where company=p_company and state='current'),
    'pendingImports',(select count(*) from atum_private.company_brain_files where company=p_company and state='current'
      and (revision,sha256) is distinct from (indexed_revision,indexed_sha256)),
    'pendingPurges',(select count(*) from atum_private.company_brain_files where company=p_company and state='withdrawn'
      and indexed_revision is not null),
    'manifestFresh',coalesce(i.observed_at>=clock_timestamp()-interval '180 seconds',false),
    'readers',array(select distinct agent from atum_private.company_brain_retrievals where company=p_company),
    'resets',array(select jsonb_build_object('agent',r.agent,'home',r.home_computer,'contextEpoch',r.context_epoch,
      'requestedAt',r.requested_at,'overdue',r.requested_at < clock_timestamp()-interval '180 seconds',
      'waiting',case when not exists(select from atum_private.agent_runtime_hosts h
        where h.computer=r.home_computer and h.incarnation=r.home_incarnation) then 'unreachable_home'
        when exists(select from atum_private.company_s2_matrix_sessions ms where ms.agent=r.agent and ms.state<>'revoked')
          then 'sessions' else 'host_report' end)
      from atum_private.company_brain_context_resets r where r.company=p_company),
    'restrictions',array(select jsonb_build_object('id',id,'cause',cause,'agents',agents,'drained',drained,
      'state',case when finalized_at is null then 'draining' else 'final' end,'fencedAt',fenced_at,'finalizedAt',finalized_at)
      from atum_private.company_brain_restrictions where company=p_company order by fenced_at desc))
    from atum_private.company_brain_instances i where company=p_company
$$;

create function atum.company_brain_read_check(p_grant uuid, p_file uuid, p_revision bigint) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare g atum_private.company_brain_grants; i atum_private.company_brain_instances;
  f atum_private.company_brain_files; v_company uuid;
  v_digest text := encode(sha256(convert_to(p_grant::text, 'UTF8')), 'hex');
begin
  if p_grant is null or p_file is null or p_revision is null then raise exception 'brain_read_denied'; end if;
  select company into v_company from atum_private.company_brain_grants where digest = v_digest;   -- no lock: learn the company
  if not found then raise exception 'brain_read_denied'; end if;
  select * into i from atum_private.company_brain_instances where company = v_company for share;  -- lock 1
  select * into g from atum_private.company_brain_grants where digest = v_digest for update;      -- lock 3: a second consumer waits here
  if not found                                   -- deleted by a restriction while this call waited
     or g.used_at is not null                    -- the other consumer committed first
     or g.expires_at <= clock_timestamp()        -- WALL CLOCK, read after both waits (never now())
     or g.file_id <> p_file or g.revision <> p_revision
     or i.state <> 'active' or i.binding_generation <> g.binding_generation
     or not exists (select 1 from atum_private.company_s2_policy p where p.company = v_company and p.brain)
  then raise exception 'brain_read_denied'; end if;
  select * into f from atum_private.company_brain_files
    where company = v_company and file_id = p_file and state = 'current' and revision = p_revision;
  if not found or not exists (select 1 from atum_private.company_drive_spaces s
      where s.company = v_company and s.space_id = g.space_id and s.state in ('active','reconciling'))
  then raise exception 'brain_read_denied'; end if;
  update atum_private.company_brain_grants set used_at = clock_timestamp() where digest = v_digest;
  return jsonb_build_object('spaceId', g.space_id, 'path', 'Shared/' || f.path, 'resource', f.resource,
                            'etag', f.etag, 'size', f.size, 'sha256', f.sha256);
end $$;

create function atum.company_brain_scan_claim() returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare i atum_private.company_brain_instances; start_at timestamptz; space text; co uuid;
begin
  select j.company,s.space_id into co,space from atum_private.company_brain_instances j
    join atum_private.company_drive_spaces s using(company)
    where j.state='active' and s.state in ('active','reconciling') and s.space_id is not null
      and j.scan_due_at<=clock_timestamp() and (j.scan_lease_until is null or j.scan_lease_until<=clock_timestamp())
    order by j.scan_due_at,j.company limit 1 for update of j skip locked;
  if not found then return null; end if;
  start_at:=clock_timestamp();
  update atum_private.company_brain_instances set scan_claim=gen_random_uuid(),scan_claimed_at=start_at,
    scan_lease_until=start_at+interval '90 seconds',scan_base_manifest=manifest_revision,scan_space_id=space
    where company=co returning * into i;
  return jsonb_build_object('company',co,'claim',i.scan_claim,'leaseSeconds',90,'bindingGeneration',i.binding_generation,
    'spaceId',space,'baseManifest',i.manifest_revision,'files',array(
    select jsonb_build_object('resource',resource,'path',path,'etag',etag,'size',size,'sha256',sha256)
    from atum_private.company_brain_files where company=co and state='current' order by file_id));
end $$;

create function atum.company_brain_scan_guard(p_company uuid,p_claim uuid) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare i atum_private.company_brain_instances; ms bigint;
begin
  select * into i from atum_private.company_brain_instances where company=p_company;
  ms:=floor(1000*extract(epoch from i.scan_lease_until-clock_timestamp()));
  if p_claim is null or i.scan_claim is null or i.scan_claim<>p_claim or i.scan_claimed_at is null
    or ms is null or ms<=0 or i.state<>'active' or i.scan_base_manifest is distinct from i.manifest_revision
    or not exists(select 1 from atum_private.company_drive_spaces where company=p_company
      and space_id=i.scan_space_id and state in ('active','reconciling'))
    then raise exception 'brain_scan_superseded'; end if;
  return jsonb_build_object('bindingGeneration',i.binding_generation,'spaceId',i.scan_space_id,
    'baseManifest',i.scan_base_manifest,'leaseRemainingMs',ms);
end $$;

create function atum.company_brain_manifest_observe(p_company uuid,p_claim uuid,p_complete boolean,
    p_entries jsonb,p_gone jsonb,p_more boolean,p_error text default null) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare i atum_private.company_brain_instances; removed jsonb; changed boolean; fenced boolean; rev bigint;
begin
  select * into i from atum_private.company_brain_instances where company=p_company for update;
  perform atum.company_brain_scan_guard(p_company,p_claim);
  update atum_private.company_brain_instances set scan_claim=null,scan_lease_until=null,scan_claimed_at=null,
    scan_base_manifest=null,scan_space_id=null,updated_at=clock_timestamp(),
    scan_due_at=clock_timestamp()+case when p_complete and p_more then interval '0' else interval '30 seconds' end,
    scan_error=case when p_complete is not true then coalesce(left(p_error,128),'incomplete') end
    where company=p_company;
  if p_complete is not true then return '{"accepted":true,"advanced":false}'; end if;
  if p_more is null or jsonb_typeof(p_entries) is distinct from 'array' or jsonb_typeof(p_gone) is distinct from 'array'
    or jsonb_array_length(p_entries)>1000 or jsonb_array_length(p_gone)>1000
    or exists(select from jsonb_array_elements(p_entries) v where
      (atum_private.json_keys_exact(v,array['resource','path','etag','size','sha256'])
        and jsonb_typeof(v->'resource')='string' and jsonb_typeof(v->'path')='string'
        and jsonb_typeof(v->'etag')='string' and jsonb_typeof(v->'sha256')='string'
        and atum_private.json_int(v->'size',0,65536) is not null) is not true)
    or exists(select from jsonb_array_elements(p_gone) v where
      (atum_private.json_keys_exact(v,array['resource','reason']) and jsonb_typeof(v->'resource')='string'
        and v->>'reason' in ('left_shared','ineligible') and exists(select from atum_private.company_brain_files
          where company=p_company and resource=v->>'resource' and state='current')) is not true)
    or exists(select from jsonb_array_elements(p_entries||p_gone) v group by v->>'resource' having count(*)>1)
    or exists(select from jsonb_array_elements(p_entries) v group by v->>'path' having count(*)>1)
    or exists(select resource from atum_private.company_brain_files where company=p_company and state='current'
              except select v->>'resource' from jsonb_array_elements(p_entries||p_gone) v)
    then raise exception 'brain_scan_invalid'; end if;

  select jsonb_agg(jsonb_build_object('fileId',f.file_id,'throughRevision',f.revision,
    'reason',coalesce(v->>'reason','replaced')) order by f.file_id) into removed
    from atum_private.company_brain_files f join jsonb_array_elements(p_entries||p_gone) v on f.resource=v->>'resource'
    where f.company=p_company and f.state='current' and (v ? 'reason' or f.sha256<>v->>'sha256');
  fenced:=removed is not null;
  rev:=i.manifest_revision+1;
  update atum_private.company_brain_files set state='withdrawn',changed_manifest_revision=rev
    where company=p_company and resource in (select v->>'resource' from jsonb_array_elements(p_gone) v);
  insert into atum_private.company_brain_files as f(company,resource,path,etag,size,sha256,changed_manifest_revision)
    select p_company,v.resource,v.path,v.etag,v.size,v.sha256,rev
    from jsonb_to_recordset(p_entries) v(resource text,path text,etag text,size bigint,sha256 text)
    on conflict(company,resource) do update set state='current',path=excluded.path,etag=excluded.etag,
      size=excluded.size,sha256=excluded.sha256,changed_manifest_revision=rev,
      revision=f.revision+case when (f.state,f.path,f.sha256) is distinct from ('current',excluded.path,excluded.sha256)
        then 1 else 0 end
    where (f.state,f.path,f.etag,f.size,f.sha256) is distinct from
      ('current',excluded.path,excluded.etag,excluded.size,excluded.sha256);
  changed:=found or fenced;
  update atum_private.company_brain_instances set observed_at=i.scan_claimed_at,
    manifest_revision=manifest_revision+changed::int,restriction_epoch=restriction_epoch+fenced::int where company=p_company;
  if fenced then
    delete from atum_private.company_brain_grants where company=p_company
      and file_id in (select (v->>'fileId')::uuid from jsonb_array_elements(removed) v);
    perform atum_private.company_brain_restrict(p_company,'manifest',i.restriction_epoch+1,removed);
  end if;
  return jsonb_build_object('accepted',true,'advanced',changed);
exception when check_violation or not_null_violation or data_exception then raise exception 'brain_scan_invalid';
end $$;


-- Lock order: authenticated snapshot (including move expiry), instance, files,
-- grants, running binding. Cleanup reports take reset/receipt locks instead.
create function atum.host_company_brain(p_computer uuid,p_incarnation uuid,p_digest text,
    p_company uuid,p_op text,p_input jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_rows jsonb; v_after uuid; v_agent uuid; v_gen bigint; v_epoch bigint; e jsonb; step text;
  x atum_private.company_brain_context_resets; i atum_private.company_brain_instances;
  item atum_private.company_brain_files; candidate record; agents jsonb:='[]'; ports jsonb;
  w jsonb; b jsonb; v_ctx bigint; v_released jsonb; token uuid; space text; result jsonb;
begin
  v_rows:=atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest);
  if p_op is null or (p_op='obligations')<>(p_company is null) or jsonb_typeof(p_input) is distinct from 'object'
    then raise exception 'runtime_invalid'; end if;
  v_after:=(p_input->>'after')::uuid;
  v_agent:=(p_input->>'agent')::uuid;
  v_gen:=(p_input->>'generation')::bigint;
  v_epoch:=(p_input->>'contextEpoch')::bigint;
  e:=p_input->'evidence';
  if p_op in ('context_reset_poll','context_reset_report') then
    if not exists (select 1 from jsonb_array_elements(v_rows) r                       -- host snapshot: stopped and moving included
          where r->>'owner' = p_company::text and r->>'agent' = v_agent::text and (r->>'generation')::bigint = v_gen)
       or not exists (select 1 from atum_private.agent_runtime r                      -- the exact CURRENT home placement
          where r.agent = v_agent and r.owner = p_company and r.computer = p_computer
            and r.incarnation = p_incarnation and r.generation = v_gen)
    then raise exception 'runtime_binding_invalid'; end if;
    select * into x from atum_private.company_brain_context_resets where agent = v_agent and company=p_company for update;
    if p_op='context_reset_poll' then
      return jsonb_build_object('pending', x.agent is not null, 'contextEpoch', x.context_epoch);
    end if;
    if x.agent is null then return jsonb_build_object('cleared', false, 'pending', false, 'contextEpoch', null); end if;
    if x.context_epoch is distinct from (p_input->>'contextEpoch')::bigint then                     -- a newer epoch arrived during cleanup
      return jsonb_build_object('cleared', false, 'pending', true, 'contextEpoch', x.context_epoch); end if;
    begin
      if (e->>'container' in ('absent','exited') and atum_private.json_keys_exact(e,array['container','observedAt','removed','kept'])
        and jsonb_typeof(e->'observedAt')='string' and e->'removed'<>'null' and e->'kept'<>'null'
        and (e->>'observedAt')::timestamptz between x.fenced_at and clock_timestamp()) is not true
        then raise exception 'brain_reset_mismatch'; end if;
    exception when data_exception then raise exception 'brain_reset_mismatch';
    end;
    perform atum_private.company_brain_reset_finish(v_agent,p_company,x.context_epoch,e);
    return '{"cleared":true,"pending":false,"contextEpoch":null}';
  end if;
  if p_op in ('obligations','retired_reset_poll','retired_reset_report','withdraw_ack') then
    perform 1 from atum_private.agent_runtime_hosts h
      where h.computer = p_computer and h.incarnation = p_incarnation and h.digest = p_digest for share;
    if not found then raise exception 'runtime_binding_invalid'; end if;
  end if;
  if p_op='obligations' then
    return (with o as (
        select c.company,
          exists (select 1 from atum_private.company_brain_context_resets y
                   where y.company = c.company and y.home_computer = p_computer and y.home_incarnation = p_incarnation
                     and not exists (select 1 from jsonb_array_elements(v_rows) r where r->>'agent' = y.agent::text)) as resets,
          (select inst.state from atum_private.company_brain_instances inst
            where inst.company = c.company and inst.computer = p_computer
              and (inst.state in ('withdrawing', 'inaccessible', 'deletion_pending')
                or (inst.state in ('provisioning', 'active') and not exists
                     (select 1 from jsonb_array_elements(v_rows) r where r->>'owner' = c.company::text)))) as instance
        from (select y.company from atum_private.company_brain_context_resets y
                where y.home_computer = p_computer and y.home_incarnation = p_incarnation
              union
              select inst.company from atum_private.company_brain_instances inst
                where inst.computer = p_computer and inst.state <> 'erased') c),
      page as (select * from o where (o.resets or o.instance is not null)
                 and (v_after is null or o.company > v_after) order by o.company limit 64)
      select jsonb_build_object(
        'companies', coalesce(jsonb_agg(jsonb_build_object('company', company, 'resets', resets, 'instance', instance)
                                        order by company), '[]'::jsonb),
        'next', case when count(*) = 64 then max(company::text) end) from page);
  elsif p_op in ('retired_reset_poll','retired_reset_report') then
    if not exists (select 1 from jsonb_array_elements(v_rows) r where r->>'owner' = p_company::text)
       and not exists (select 1 from atum_private.company_brain_context_resets y
            where y.company = p_company and y.home_computer = p_computer and y.home_incarnation = p_incarnation)
    then raise exception 'runtime_binding_invalid'; end if;
    if p_op='retired_reset_poll' then
      return jsonb_build_object('resets', coalesce((select jsonb_agg(jsonb_build_object(
            'agent', z.agent, 'generation', z.home_generation, 'contextEpoch', z.context_epoch) order by z.agent)
          from (select * from atum_private.company_brain_context_resets y
                where y.company = p_company and y.home_computer = p_computer and y.home_incarnation = p_incarnation
                  and not exists (select 1 from jsonb_array_elements(v_rows) r where r->>'agent' = y.agent::text)
                order by y.agent limit 64) z), '[]'::jsonb));
    end if;
    select * into x from atum_private.company_brain_context_resets
      where agent = v_agent and company = p_company for update;                                   -- lock 8
    if not found then
      return jsonb_build_object('cleared', false, 'pending', false, 'contextEpoch', null, 'waiting', null); end if;
    if exists (select 1 from jsonb_array_elements(v_rows) r where r->>'agent' = v_agent::text) then
      raise exception 'brain_reset_mismatch'; end if;               -- launch-eligible: the start path owns it (step B)
    if (x.home_computer, x.home_incarnation, x.home_generation) is distinct from (p_computer, p_incarnation, v_gen)
       or not exists (select 1 from atum_private.company_erasure_generations g                    -- retained history (the table of 0572:750–752)
            where g.company = p_company and g.agent = v_agent and g.host = p_computer and g.generation = v_gen)
       or exists (select 1 from atum_private.company_brain_retrievals l                           -- a retrieval made on another home
            where l.agent = v_agent and (l.computer, l.incarnation) is distinct from (p_computer, p_incarnation))
    then raise exception 'runtime_binding_invalid'; end if;
    if x.context_epoch is distinct from v_epoch then                               -- a newer fence arrived: redo the cleanup for it
      return jsonb_build_object('cleared', false, 'pending', true, 'contextEpoch', x.context_epoch, 'waiting', null); end if;
    if not atum_private.company_brain_reset_evidence_ok(e, p_computer, v_gen, v_agent, x.fenced_at) then
      raise exception 'brain_reset_mismatch'; end if;               -- stale or incomplete evidence
    if exists (select 1 from atum_private.company_s2_matrix_sessions s
               where s.agent = v_agent and s.state <> 'revoked') then
      perform atum.company_s2_sessions_revoke_begin(v_agent);       -- M0655:672–684: needs no live binding
      return jsonb_build_object('cleared', false, 'pending', true, 'contextEpoch', x.context_epoch, 'waiting', 'sessions');
    end if;
    perform atum_private.company_brain_reset_finish(v_agent, p_company, x.context_epoch, e);
    return jsonb_build_object('cleared', true, 'pending', false, 'contextEpoch', null, 'waiting', null);
  elsif p_op='withdraw_ack' then
    select * into i from atum_private.company_brain_instances where company=p_company and computer=p_computer for update;
    if not found then raise exception 'runtime_binding_invalid'; end if;
    step:=p_input->>'step';
    if (jsonb_typeof(e)='object' and case step
      when 'inaccessible' then i.state='withdrawing' and e @> '{"accessRemoved":true,"routeAbsent":true,"unitStopped":true}'
        and e->>'clients' in ('revoked_confirmed','database_dropped')
      when 'deletion_pending' then i.state='inaccessible'
      when 'erased' then i.state='deletion_pending'
      else false end) is not true then raise exception 'brain_not_ready'; end if;
    i.receipts:=i.receipts||jsonb_build_object('step',step,'at',clock_timestamp(),'evidence',e);
    if step='erased' then
      delete from atum_private.company_brain_files where company=p_company;
      delete from atum_private.company_brain_restrictions where company=p_company and finalized_at is not null;
      delete from atum_private.company_brain_retrievals l where company=p_company and not exists
        (select 1 from atum_private.company_brain_context_resets y where y.agent=l.agent);
      select jsonb_agg(jsonb_build_object('step',v->'step','at',v->'at') order by n)
        into i.receipts from jsonb_array_elements(i.receipts) with ordinality s(v,n);
      i.edge_port:=null;
    end if;
    update atum_private.company_brain_instances set state=step,edge_port=i.edge_port,receipts=i.receipts,
      updated_at=clock_timestamp() where company=p_company;
    return jsonb_build_object('state',step);
  end if;

  if p_op in ('ready','index_commit') then
    select * into i from atum_private.company_brain_instances where company=p_company for update;
  elsif p_op in ('grant','record_retrieval') then
    if p_op='record_retrieval' then perform set_config('synchronous_commit','on',true); end if;
    select * into i from atum_private.company_brain_instances where company=p_company for share;
  elsif p_op in ('plan','site','check') then
    select * into i from atum_private.company_brain_instances where company=p_company;
  else raise exception 'runtime_invalid';
  end if;
  if i.computer is distinct from p_computer or i.state not in ('provisioning','active')
    or not exists(select 1 from atum_private.company_s2_policy where company=p_company and brain)
    or (p_op in ('ready','index_commit','record_retrieval')
      and i.binding_generation is distinct from (p_input->>'bindingGeneration')::bigint)
    then raise exception 'brain_binding_changed'; end if;
  ports:=jsonb_build_object('edge',i.edge_port,'native',i.native_port);
  if p_op='site' then
    for candidate in select c.* from atum_private.company_runtime_cutovers c
      where c.company=p_company and c.state='serving' and not exists
        (select 1 from atum_private.company_brain_context_resets y where y.agent=c.agent) order by c.agent loop
      begin
        b:=atum_private.company_host_agent_binding(candidate.agent);
      exception when raise_exception then
        if sqlerrm='matrix_denied' then continue; end if;
        raise;
      end;
      if b->>'computer'=p_computer::text and b->>'incarnation'=p_incarnation::text and b->>'owner'=p_company::text then
        agents:=agents||jsonb_build_object('agent',candidate.agent,'kind',candidate.kind,'executor',candidate.executor,
          'binding',jsonb_build_object('agent',candidate.agent,'audience',b#>>'{audience,kind}',
          'audienceId',b#>>'{audience,id}','generation',b->'generation','computer',p_computer,
          'incarnation',p_incarnation,'membershipIncarnation',b->'membershipIncarnation'));
        if jsonb_array_length(agents)>500 then raise exception 'brain_not_ready'; end if;
      end if;
    end loop;
    return jsonb_build_object('schemaVersion',2,'company',p_company,'computer',p_computer,'state',i.state,
      'bindingGeneration',i.binding_generation,'ports',ports,'source','company-shared',
      'operations',array['get_page','search'],'agents',agents);
  elsif p_op='ready' then
    if i.state<>'provisioning' or ports is distinct from p_input->'ports' then raise exception 'brain_not_ready'; end if;
    update atum_private.company_brain_instances set state='active',updated_at=clock_timestamp() where company=p_company;
    return '{"state":"active"}';
  end if;
  if i.state<>'active' then raise exception 'brain_not_ready'; end if;
  if p_op='plan' then
    -- The page and both revision counters must come from one statement snapshot.
    select jsonb_build_object('bindingGeneration',j.binding_generation,'restrictionEpoch',j.restriction_epoch,
      'manifestRevision',j.manifest_revision,'indexRevision',j.index_revision,'files',page.files,'next',page.cursor)
      into result from atum_private.company_brain_instances j cross join lateral (
        select coalesce(jsonb_agg(jsonb_build_object('fileId',file_id,'state',state,'revision',revision,'size',size,
          'sha256',sha256,'path',path,'indexedRevision',indexed_revision,'indexedSha256',indexed_sha256,
          'indexRevision',index_revision) order by file_id),'[]') files,
          case when count(*)=100 then max(file_id::text) end cursor
        from (select * from atum_private.company_brain_files where company=j.company and (state='current' or indexed_revision is not null)
          and (v_after is null or file_id>v_after) order by file_id limit 100) f) page
      where j.company=p_company and j.computer=p_computer and j.state='active' and j.binding_generation=i.binding_generation;
    if not found then raise exception 'brain_binding_changed'; end if;
    return result;
  elsif p_op='grant' then
    select * into item from atum_private.company_brain_files where company=p_company
      and file_id=(p_input->>'fileId')::uuid and state='current' and revision=(p_input->>'revision')::bigint;
    if not found then raise exception 'file_not_current'; end if;
    select space_id into space from atum_private.company_drive_spaces where company=p_company and state in ('active','reconciling');
    if space is null then raise exception 'brain_not_ready'; end if;
    -- Shared instance locks allow concurrent mints. Serialize the cap separately.
    perform pg_advisory_xact_lock(hashtextextended('brain-grants:'||p_company,0));
    delete from atum_private.company_brain_grants where company=p_company and expires_at<=clock_timestamp();
    if (select count(*) from atum_private.company_brain_grants where company=p_company and used_at is null)>=16
      then raise exception 'brain_not_ready'; end if;
    token:=gen_random_uuid();
    insert into atum_private.company_brain_grants(digest,company,file_id,revision,binding_generation,space_id,expires_at)
      values(encode(sha256(convert_to(token::text,'UTF8')),'hex'),p_company,item.file_id,item.revision,
        i.binding_generation,space,clock_timestamp()+interval '60 seconds');
    return jsonb_build_object('grant',token,'expiresIn',60,'size',item.size,'sha256',item.sha256);
  elsif p_op='index_commit' then
    update atum_private.company_brain_files set indexed_revision=(p_input->>'revision')::bigint,
      indexed_sha256=p_input->>'sha256',index_revision=case when p_input->>'revision' is not null then i.index_revision+1 end
      where company=p_company and file_id=(p_input->>'fileId')::uuid and
        ((p_input->'revision'='null' and p_input->'sha256'='null')
          or (state='current' and revision=(p_input->>'revision')::bigint and sha256=p_input->>'sha256'));
    if not found then raise exception 'file_not_current'; end if;
    update atum_private.company_brain_instances set index_revision=index_revision+1,updated_at=clock_timestamp()
      where company=p_company;
    return jsonb_build_object('indexRevision',i.index_revision+1);
  end if;
  w:=p_input->'binding';
  v_agent:=(w->>'agent')::uuid;
  if not atum_private.company_s2_cutover_serving(v_agent) then raise exception 'brain_client_revoked'; end if;
  -- the client binding check (also used by `check`): the RUNNING binding, compared whole (idiom M0655:506–514)
  begin
    b := atum_private.company_host_agent_binding(v_agent);       -- M0655:482–489 → company_s2_binding(agent, true):
  exception when raise_exception then                            -- state='active', desired='running', serving, audience live
    if sqlerrm = 'matrix_denied' then raise exception 'brain_client_revoked'; end if;
    raise;
  end;
  if (b->>'owner', b->>'agent', b->>'computer', b->>'incarnation', (b->>'generation')::bigint,
      b#>>'{audience,kind}', b#>>'{audience,id}', b->>'membershipIncarnation')
     is distinct from
     (p_company::text, w->>'agent', p_computer::text, p_incarnation::text, (w->>'generation')::bigint,
      w->>'audience', w->>'audienceId', w->>'membershipIncarnation')
     or w->>'computer' is distinct from p_computer::text or w->>'incarnation' is distinct from p_incarnation::text
  then raise exception 'brain_client_revoked'; end if;
  if p_op='check' then
    return jsonb_build_object('state',i.state,'bindingGeneration',i.binding_generation,'restrictionEpoch',i.restriction_epoch,
      'manifestRevision',i.manifest_revision,'indexRevision',i.index_revision,
      'manifestFresh',coalesce(i.observed_at>=clock_timestamp()-interval '180 seconds',false),
      'resetPending',exists(select 1 from atum_private.company_brain_context_resets where agent=v_agent),
      'files',array(select jsonb_build_object('fileId',file_id,'state',state,'revision',revision,'sha256',sha256,
        'indexedRevision',indexed_revision,'indexRevision',index_revision)
        from atum_private.company_brain_files where company=p_company and file_id in
          (select value::uuid from jsonb_array_elements_text(p_input->'fileIds')) order by file_id));
  end if;
  if i.restriction_epoch is distinct from (p_input->>'restrictionEpoch')::bigint then
    raise exception 'restriction_epoch_mismatch'; end if;
  if i.observed_at is null or i.observed_at < clock_timestamp() - interval '180 seconds' then
    raise exception 'manifest_stale'; end if;
  if exists (select 1 from atum_private.company_brain_context_resets r where r.agent = v_agent) then
    raise exception 'context_reset_pending'; end if;
  select c.context_epoch into v_ctx from atum_private.company_runtime_cutovers c where c.agent = v_agent;

  with hit as (
    select (h->>'fileId')::uuid file_id, (h->>'revision')::bigint revision,
           h->>'sha256' sha256, (h->>'indexRevision')::bigint index_revision
    from jsonb_array_elements(p_input->'hits') h
  ), ok as (
    select hit.* from hit join atum_private.company_brain_files f
      on f.company = p_company and f.file_id = hit.file_id
     and f.state = 'current' and f.revision = hit.revision and f.sha256 = hit.sha256
     and f.indexed_revision = hit.revision and f.indexed_sha256 = hit.sha256
     and f.index_revision = hit.index_revision
     and atum_private.wave_a_doc_visible((b->>'memberPrincipal')::uuid, p_company, '/Shared/' || f.path)   -- M0614:261–272
  ), ins as (
    insert into atum_private.company_brain_retrievals
      (agent, company, file_id, revision, index_revision, restriction_epoch, context_epoch, generation,
       computer, incarnation, first_request)
    select v_agent, p_company, file_id, revision, index_revision, i.restriction_epoch, v_ctx,
           (b->>'generation')::bigint, p_computer, p_incarnation, (p_input->>'request')::uuid
    from ok on conflict (agent, file_id, revision, index_revision) do nothing
  )
  select coalesce(jsonb_agg(file_id order by file_id), '[]'::jsonb) into v_released from ok;
  return jsonb_build_object('released', v_released);             -- EXACTLY the declared shape of §4.3: one key, no version
end $$;
revoke all on function atum.host_company_brain(uuid,uuid,text,uuid,text,jsonb) from public, anon, authenticated, service_role;
-- atum_host_bridge receives execute through deploy/activation/bridge-login.sql (one new line in `wanted`)
revoke all on function atum.company_brain_scan_claim(), atum.company_brain_scan_guard(uuid,uuid),
  atum.company_brain_manifest_observe(uuid,uuid,boolean,jsonb,jsonb,boolean,text),
  atum.company_brain_read_check(uuid,uuid,bigint) from public, anon, authenticated, service_role;
grant execute on function atum.company_brain_scan_claim(), atum.company_brain_scan_guard(uuid,uuid),
  atum.company_brain_manifest_observe(uuid,uuid,boolean,jsonb,jsonb,boolean,text),
  atum.company_brain_read_check(uuid,uuid,bigint) to atum_drive_ingress;
-- provision / withdraw / status: revoke from public, anon, authenticated; grant execute to service_role only.

-- EVERY new atum_private routine and trigger function, explicitly. PostgreSQL grants EXECUTE on a new function
-- to PUBLIC by default, so "no grant" is not "no access" (the convention of 0527:16 and 0495:12,23,31,41).
revoke all on function
  atum_private.company_brain_reset_readers(uuid, uuid[], uuid),
  atum_private.company_brain_reset_finish(uuid, uuid, bigint, jsonb),
  atum_private.company_brain_reset_evidence_ok(jsonb, uuid, bigint, uuid, timestamptz),
  atum_private.company_brain_on_access_change(),
  atum_private.company_brain_hold_restart(),
  atum_private.company_brain_policy_prelock()
  from public, anon, authenticated, service_role;
revoke all on function atum_private.company_brain_restrict(uuid,text,bigint,jsonb,uuid)
  from public, anon, authenticated, service_role;
revoke all on function atum.company_brain_provision(uuid,uuid), atum.company_brain_withdraw(uuid,text),
  atum.company_brain_status(uuid) from public, anon, authenticated;
grant execute on function atum.company_brain_provision(uuid,uuid), atum.company_brain_withdraw(uuid,text),
  atum.company_brain_status(uuid) to service_role;
commit;
