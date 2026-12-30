-- REQ-CONTACT-MANAGEMENT-01 Wave P2 + Read C/D: Contacts & Team People Agent Reads v1.
-- Shared private cores (atum_private.contact_facts, atum_private.company_channel_people_v2),
-- Read A rename-and-wrap on atum.cloud_controller_agent (handling operation `contactFacts`
-- itself with all nine authority/term/dispatch checks while delegating existing operations
-- byte-for-byte), Read B host contacts helper (atum.agent_runtime_host_contacts),
-- Read C v2 company channel roster (atum.company_ai_channel_roster_v2), and
-- Read D company host channel people (atum.s2_company_channel_people).
-- Rollback: supabase/rollbacks/0638_contacts_agent_reads_v1.down.sql.
begin;
set local lock_timeout = '5s';

do $$
begin
  if to_regprocedure('atum.cloud_controller_agent(uuid,text,uuid,jsonb)') is null
     or to_regprocedure('atum_private.cloud_controller_agent_pre_0638(uuid,text,uuid,jsonb)') is not null
     or to_regclass('atum_private.personal_contacts') is null
     or to_regclass('atum_private.personal_contact_books') is null
     or to_regclass('atum_private.company_member_descriptions') is null
     or to_regprocedure('atum_private.cloud_invocation_unattended(uuid,uuid)') is null
     or to_regprocedure('atum_private.agent_runtime_host_term(text)') is null then
    raise exception '0638 predecessor drift';
  end if;
end $$;

-- ── 1. Shared SQL cores (private, zero non-owner grants) ─────────────────────

create function atum_private.contact_facts(p_owner uuid) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_book_rev bigint;
  v_contacts jsonb;
begin
  if p_owner is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  select coalesce((select b.revision from atum_private.personal_contact_books b where b.owner = p_owner), 0)
  into v_book_rev;

  -- Active human subjects only, capped at 500 rows; `note` is never selected or returned.
  select coalesce((
    select jsonb_agg(
      jsonb_build_object(
        'matrixUser', x.matrix_user,
        'alias', to_jsonb(x.alias),
        'relationship', to_jsonb(x.relationship),
        'revision', x.revision
      )
      order by x.created_at asc, x.id asc
    )
    from (
      select c.id, c.created_at, u.matrix_user, c.alias, c.relationship, c.revision
      from atum_private.personal_contacts c
      join atum.principals p
        on p.id = c.subject and p.kind = 'human' and p.state = 'active'
      join atum_private.human_matrix_users u
        on u.principal = p.id
      join atum.principal_identities i
        on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
      where c.owner = p_owner
      order by c.created_at asc, c.id asc
      limit 500
    ) x
  ), '[]'::jsonb)
  into v_contacts;

  return jsonb_build_object(
    'schemaVersion', 1,
    'bookRevision', v_book_rev,
    'contacts', v_contacts
  );
end $$;

create function atum_private.company_channel_people_v2(
  p_company uuid,
  p_channel uuid
) returns jsonb
language plpgsql stable set search_path = pg_catalog, pg_temp as $$
declare
  v_members jsonb;
begin
  if p_company is null or p_channel is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  with base_humans as (
    select
      m.member as principal,
      hu.matrix_user as user_id,
      atum_private.company_member_handle(m.member) as handle,
      case when w.owner = m.member then 'owner' else m.role end as role,
      exists(
        select 1
        from atum_private.company_channel_leads l
        where l.company = p_company
          and l.channel = p_channel
          and l.member = m.member
          and l.active
      ) as channel_lead,
      d.title as title,
      d.manager as manager
    from unnest(atum_private.company_channel_expected_members(p_company, p_channel)) e(member)
    join atum_private.company_memberships m
      on m.company = p_company and m.member = e.member and m.state = 'active'
    join atum_private.company_workspaces w
      on w.principal = p_company and w.retired_at is null
    join atum.principal_identities i
      on i.principal = m.member and i.issuer = w.issuer
    join atum_private.human_matrix_users hu
      on hu.principal = i.principal and hu.issuer = i.issuer and hu.mas_user = i.subject
    left join atum_private.company_member_descriptions d
      on d.company = p_company and d.member = m.member
  ),
  humans as (
    select
      h.user_id,
      jsonb_build_object(
        'userId', h.user_id,
        'handle', to_jsonb(h.handle),
        'kind', 'human',
        'role', h.role,
        'channelLead', h.channel_lead,
        'title', to_jsonb(h.title),
        'reportsTo', to_jsonb(mgr.user_id)
      ) as entry
    from base_humans h
    left join base_humans mgr
      on mgr.principal = h.manager
  ),
  services as (
    select
      o.user_id,
      jsonb_build_object(
        'userId', o.user_id,
        'handle', to_jsonb(atum_private.company_member_handle(o.principal)),
        'kind', 'assistant',
        'role', o.kind
      ) as entry
    from atum_private.company_ai_service_observations o
    join atum.principals p on p.id = o.principal and p.state = 'active'
    where o.company = p_company
      and o.channel = p_channel
      and o.membership = 'join'
      and (
        (o.kind = 'company_cos' and exists(
          select 1
          from atum_private.company_ai_agents ai
          join atum_private.company_ai_channel_memberships cm
            on cm.company = ai.company and cm.agent = ai.agent
          where ai.company = p_company
            and ai.agent = o.principal
            and ai.enabled
            and cm.channel = p_channel
            and cm.desired
            and cm.assignment_epoch = ai.assignment_epoch
        ))
        or (o.kind = 'project_reader' and exists(
          select 1
          from atum_private.company_project_reader_memberships rm
          join atum_private.company_project_readers pr on pr.executor = rm.reader
          join atum_private.company_project_sources ps
            on ps.id = rm.source and ps.company = rm.company and ps.project = rm.project
          where rm.company = p_company
            and rm.channel = p_channel
            and pr.principal = o.principal
            and rm.desired
            and ps.state = 'active'
        ))
      )
      and exists(
        select 1
        from atum_private.company_channel_rooms r
        where r.company = p_company and r.channel = p_channel and r.room = o.room
      )
  ),
  roster as (
    select user_id, entry from humans
    union all
    select user_id, entry from services
  )
  select coalesce(jsonb_agg(entry order by user_id), '[]'::jsonb)
  into v_members
  from roster;

  return jsonb_build_object(
    'schemaVersion', 2,
    'companyId', p_company,
    'channelId', p_channel,
    'members', v_members
  );
end $$;

-- ── 2. Read A: Personal controller runtime (`contactFacts` on cloud_controller_agent) ──

create function atum_private.cloud_controller_agent_contact_facts(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  e atum_private.cloud_enrollments;
  a atum.matrix_agents;
  r atum_private.agent_runtime;
  l atum_private.matrix_executor_leases;
  q atum_private.cloud_agent_queue;
  i atum.matrix_invocations;
  v_gen bigint;
  v_hash text;
  v_now timestamptz := clock_timestamp();
begin
  -- Check 1: Exact keys and argument validation (mirrors 0239:319-322).
  if p_controller is null
     or p_credential_digest is null
     or p_executor is null
     or p_input is null
     or jsonb_typeof(p_input) is distinct from 'object'
     or p_input->>'operation' is distinct from 'contactFacts'
     or p_input->>'executorId' is distinct from p_executor::text
     or not atum_private.json_keys_exact(
          p_input,
          array['executorId', 'operation', 'seq', 'leaseToken', 'invocationId', 'roomId', 'eventId']
        )
     or atum_private.json_int(p_input->'seq', 1, 9007199254740991) is null
     or not atum_private.json_uuid(p_input->'leaseToken')
     or not atum_private.json_uuid(p_input->'invocationId')
     or not atum_private.json_text(p_input->'roomId', '^![!-~]+$', 1024)
     or not atum_private.json_text(p_input->'eventId', '^\$[!-~]+$', 1024) then
    raise exception 'matrix_invalid' using errcode = '22023', detail = 'invalid';
  end if;

  -- Check 2: Controller credential is current (mirrors 0239:381).
  if not atum_private.cloud_controller_current(p_controller, p_credential_digest) then
    raise exception 'matrix_denied';
  end if;

  -- Check 3: Owner serial, then enrollment FOR SHARE: cloud, active, trusted (mirrors 0239:382-385).
  if not atum_private.cloud_owner_serial((
    select owner
    from atum_private.cloud_enrollments
    where executor = p_executor and controller = p_controller
  )) then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  select * into e
  from atum_private.cloud_enrollments
  where executor = p_executor and controller = p_controller
  for share;
  if not found or e.kind <> 'cloud' or e.state <> 'active' or e.trust <> 'trusted' then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  -- Check 4: Personal agent (app_id is null, mirrors 0239:386-387).
  select * into a
  from atum.matrix_agents
  where principal = e.agent and owner = e.owner and app_id is null
  for share;
  if not found then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  -- Check 5: Runtime is controller, active, running (mirrors 0602:76-79; absent row retains controller path per 0455:1).
  select * into r
  from atum_private.agent_runtime
  where agent = e.agent
  for share;
  if found and (
       r.owner is distinct from e.owner
       or r.runtime is distinct from 'controller'
       or r.state is distinct from 'active'
       or r.desired is distinct from 'running'
     ) then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  -- Check 6: Current lease: same executor, same token, not expired (mirrors 0239:487-492).
  select * into l
  from atum_private.matrix_executor_leases
  where agent = e.agent
  for share;
  select g.generation into v_gen
  from atum_private.cloud_lease_generations g
  where g.agent = e.agent;
  if l.executor is distinct from e.executor
     or l.token::text is distinct from p_input->>'leaseToken'
     or l.expires_at is null
     or l.expires_at <= v_now
     or v_gen is null then
    raise exception 'matrix_denied' using detail = 'stale_term';
  end if;
  v_hash := atum_private.lease_token_hash(p_input->>'leaseToken');

  -- Check 7: Queue item `seq` is `taken` by THIS lease generation and token hash, with NO earlier-term exceptions.
  select * into q
  from atum_private.cloud_agent_queue
  where agent_principal = e.agent and seq = (p_input->>'seq')::bigint
  for share;
  if not found then
    raise exception 'matrix_not_found';
  end if;
  if q.state in ('queued', 'waiting_device') then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'not_taken';
  end if;
  if q.state <> 'taken' then
    raise exception 'matrix_conflict' using errcode = 'PT409', detail = 'wrong_state';
  end if;
  if q.taken_lease_generation is distinct from v_gen
     or q.taken_lease_token_hash is distinct from v_hash then
    raise exception 'matrix_denied' using detail = 'stale_term';
  end if;

  -- Check 8: Item is dispatched, source='matrix', origin_kind<>'schedule', sender_device not 'agent:*',
  -- and room/event/invocation match the request.
  if q.owner_principal is distinct from e.owner
     or not q.dispatched
     or q.source is distinct from 'matrix'
     or q.origin_kind = 'schedule'
     or coalesce(q.sender_device, '') like 'agent:%'
     or q.room_id is distinct from p_input->>'roomId'
     or q.event_id is distinct from p_input->>'eventId'
     or q.invocation_id is distinct from (p_input->>'invocationId')::uuid then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  -- Check 9: Invocation row: same owner/agent/executor, state='dispatched', same room & event,
  -- group_mode is null, and not unattended (mirrors 0602:7-17 & 0604:6-14).
  select * into i
  from atum.matrix_invocations x
  where x.fence = (p_input->>'invocationId')::uuid
    and x.owner = e.owner
    and x.agent = e.agent
    and x.executor = e.executor
  for share;
  if not found
     or i.state is distinct from 'dispatched'
     or i.room is distinct from p_input->>'roomId'
     or i.event is distinct from p_input->>'eventId'
     or i.group_mode is not null
     or coalesce(i.sender_device, '') like 'agent:%'
     or atum_private.cloud_invocation_unattended(e.agent, i.fence) then
    raise exception 'matrix_denied' using detail = 'not_eligible';
  end if;

  return atum_private.contact_facts(e.owner);
end $$;

-- Rename-and-wrap atum.cloud_controller_agent (mirrors 0353:132-141):
-- answers `contactFacts` itself and delegates every existing operation unchanged.
alter function atum.cloud_controller_agent(uuid, text, uuid, jsonb) set schema atum_private;
alter function atum_private.cloud_controller_agent(uuid, text, uuid, jsonb)
  rename to cloud_controller_agent_pre_0638;

create function atum.cloud_controller_agent(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $fn$
begin
  if p_input is not null
     and jsonb_typeof(p_input) = 'object'
     and p_input->>'operation' = 'contactFacts' then
    return atum_private.cloud_controller_agent_contact_facts(
      p_controller,
      p_credential_digest,
      p_executor,
      p_input
    );
  end if;
  return atum_private.cloud_controller_agent_pre_0638(
    p_controller,
    p_credential_digest,
    p_executor,
    p_input
  );
end $fn$;

-- ── 3. Read B: Personal native Hermes host contacts helper ───────────────────

create function atum.agent_runtime_host_contacts(p_credential text) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_term jsonb;
  v_owner uuid;
  v_agent uuid;
  v_generation bigint;
  v_agent_user text;
  v_owner_user text;
  v_room text;
begin
  if p_credential is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Verifies live credential check, audience='owner', runtime='hermes', generation>=1 (0473:264-272).
  v_term := atum_private.agent_runtime_host_term(p_credential);
  v_owner := (v_term->>'owner')::uuid;
  v_agent := (v_term->>'agent')::uuid;
  v_generation := (v_term->>'generation')::bigint;

  -- Personal-agent, active-human, active-agent, active-assistant checks (mirrors 0465:13-22).
  select m.matrix_user into v_agent_user
  from atum.matrix_agents m
  join atum.principals ap on ap.id = m.principal and ap.kind = 'agent' and ap.state = 'active'
  join atum.principals op on op.id = m.owner and op.kind = 'human' and op.state = 'active'
  join atum.assistants a on a.principal = m.principal and a.owner_principal = m.owner and a.status = 'active'
  where m.owner = v_owner
    and m.principal = v_agent
    and m.app_id is null
  for share of m, ap, op, a;

  if v_agent_user is null then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  select u.matrix_user into v_owner_user
  from atum_private.human_matrix_users u
  join atum.principal_identities i
    on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
  where u.principal = v_owner
  for share of u, i;

  if v_owner_user is null then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  -- Authorized private pair room: active placement room_id, falling back to lifecycle room (0479:54-59, 0490:17-30).
  select coalesce(
    (select p.room_id
     from atum_private.agent_runtime_placements p
     where p.owner = v_owner and p.agent = v_agent and p.state = 'active' and p.room_id is not null),
    (select l.room_id
     from atum_private.mobile_agent_lifecycle_requests l
     where l.owner = v_owner and l.agent = v_agent and l.room_id is not null
     order by l.created_at desc, l.request desc
     limit 1)
  ) into v_room;

  if v_room is null then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'owner', v_owner,
    'agent', v_agent,
    'generation', v_generation,
    'room', v_room,
    'ownerUser', v_owner_user,
    'agentUser', v_agent_user,
    'contactFacts', atum_private.contact_facts(v_owner)
  );
end $$;

-- ── 4. Read C: Company controller task v2 channel roster ─────────────────────

create function atum.company_ai_channel_roster_v2(
  p_controller uuid,
  p_credential_digest text,
  p_executor uuid,
  p_input jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_ctx jsonb;
  v_company uuid;
  v_channel uuid;
begin
  -- Reuse the complete executor/lease/run/requester/channel authority chain (mirrors 0419:8-10).
  v_ctx := atum.company_ai_context(p_controller, p_credential_digest, p_executor, p_input);
  v_company := (v_ctx#>>'{scope,companyId}')::uuid;
  v_channel := (v_ctx#>>'{scope,channelId}')::uuid;
  return atum_private.company_channel_people_v2(v_company, v_channel);
end $$;

-- ── 5. Read D: Company native Hermes channel people ──────────────────────────

create function atum.s2_company_channel_people(
  p_credential text,
  p_room text,
  p_event text,
  p_source jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  b jsonb;
  v_company uuid;
  v_member uuid;
  v_channel uuid;
begin
  b := atum.company_host_binding(p_credential);
  if b#>>'{audience,kind}' is distinct from 'company'
     or (b->>'companyId') is distinct from (b->>'payer')
     or p_room is null or length(p_room) > 512 or p_room !~ '^![^[:space:]]+$'
     or p_event is null or length(p_event) > 512 or p_event !~ '^\$[^[:space:]]+$'
     or not coalesce(
          atum_private.json_keys_exact(
            p_source,
            array['channelId', 'memberPrincipal', 'admissionGeneration', 'channelGeneration', 'threadRootEventId']
          ),
          false
        )
     or not atum_private.json_uuid(p_source->'channelId')
     or not atum_private.json_uuid(p_source->'memberPrincipal')
     or atum_private.json_int(p_source->'admissionGeneration', 1, 9007199254740991) is null
     or atum_private.json_int(p_source->'channelGeneration', 1, 9007199254740991) is null
     or length(p_source->>'threadRootEventId') > 512
     or coalesce(p_source->>'threadRootEventId', '') !~ '^\$[^[:space:]]+$' then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  v_company := (b->>'companyId')::uuid;
  v_member := (p_source->>'memberPrincipal')::uuid;
  v_channel := (p_source->>'channelId')::uuid;

  -- Membership, admission and channel-generation join (mirrors s2_company_turn 0527:151-162).
  perform 1
  from atum_private.company_memberships m
  join atum.principals h
    on h.id = m.member and h.kind = 'human' and h.state = 'active'
  join atum_private.company_channel_admissions a
    on a.company = m.company and a.member = m.member
  join atum_private.company_channels c
    on c.company = a.company and c.id = a.channel
  join atum_private.company_channel_rooms cr
    on cr.company = c.company and cr.channel = c.id and cr.room = p_room
  where m.company = v_company
    and m.member = v_member
    and m.state = 'active'
    and a.channel = v_channel
    and a.state = 'active'
    and a.membership_epoch = m.admission_epoch
    and a.generation = (p_source->>'admissionGeneration')::bigint
    and c.generation = (p_source->>'channelGeneration')::bigint
    and c.state = 'active'
  for share of m, h, a, c, cr;

  if not found
     or atum_private.company_project_reader_ready_room(v_company, v_channel) is distinct from p_room then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  return atum_private.company_channel_people_v2(v_company, v_channel);
end $$;

-- ── 6. Function ACLs ─────────────────────────────────────────────────────────

revoke all on function
  atum_private.contact_facts(uuid),
  atum_private.company_channel_people_v2(uuid, uuid),
  atum_private.cloud_controller_agent_contact_facts(uuid, text, uuid, jsonb),
  atum_private.cloud_controller_agent_pre_0638(uuid, text, uuid, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

revoke all on function
  atum.cloud_controller_agent(uuid, text, uuid, jsonb),
  atum.agent_runtime_host_contacts(text),
  atum.company_ai_channel_roster_v2(uuid, text, uuid, jsonb),
  atum.s2_company_channel_people(text, text, text, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

grant execute on function
  atum.cloud_controller_agent(uuid, text, uuid, jsonb),
  atum.agent_runtime_host_contacts(text),
  atum.company_ai_channel_roster_v2(uuid, text, uuid, jsonb),
  atum.s2_company_channel_people(text, text, text, jsonb)
  to service_role;

notify pgrst, 'reload schema';
commit;
