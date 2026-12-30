-- REQ-CONTACT-MANAGEMENT-01 Wave P3 Part 1: Team Space people-roles read & admin description write.
-- Descriptive member titles and reporting edges (zero permission effect), monotonic revision
-- preserved across clear/leave/rejoin, deterministic leave cleanup, and S10 account-deletion erasure.
-- Rollback: supabase/rollbacks/0636_company_people_roles_v1.down.sql.
begin;
set local lock_timeout = '5s';

-- ── 1. Table, indexes & client-trust access boundary ─────────────────────────

create table atum_private.company_member_descriptions (
  company uuid not null,
  member uuid not null,
  title text check (
    title is null or (
      title = normalize(title, NFC)
      and title = btrim(title)
      and length(title) between 1 and 160
      and title !~ E'[\u0001-\u001F\u007F-\u009F\u00A0\u061C\u1680\u2000-\u200A\u200E\u200F\u2028\u2029\u202A-\u202E\u202F\u205F\u2066-\u2069\u3000]'
      and title !~ '  '
    )
  ),
  manager uuid,
  set_by uuid references atum.principals(id) on delete set null,
  revision bigint not null default 1 check (revision between 1 and 9007199254740991),
  primary key (company, member),
  check (manager is distinct from member),
  foreign key (company, member) references atum_private.company_memberships(company, member) on delete cascade,
  foreign key (company, manager) references atum_private.company_memberships(company, member) on delete set null (manager)
);

create index company_member_descriptions_manager_idx
  on atum_private.company_member_descriptions(company, manager)
  where manager is not null;

create index company_member_descriptions_manager_principal_idx
  on atum_private.company_member_descriptions(manager)
  where manager is not null;

create index company_member_descriptions_set_by_idx
  on atum_private.company_member_descriptions(set_by)
  where set_by is not null;

alter table atum_private.company_member_descriptions enable row level security;
revoke all on atum_private.company_member_descriptions
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

-- ── 2. Private helpers & server-owned column guard ───────────────────────────

create function atum_private.company_description_sanitize_title(p_value text) returns text
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare
  v_len integer;
  v_nonws constant text := E'[^ \u0001-\u001F\u007F-\u009F\u00A0\u061C\u1680\u2000-\u200A\u200E\u200F\u2028\u2029\u202A-\u202E\u202F\u205F\u2066-\u2069\u3000]';
begin
  if p_value is null then
    return null;
  end if;
  if normalize(p_value, NFC) <> p_value then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  v_len := length(p_value);
  if v_len < 1 or v_len > 160 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  if p_value !~ ('^' || v_nonws || '+(?: ' || v_nonws || '+)*$') then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  return p_value;
end $$;

create function atum_private.company_description_json(
  p_company uuid,
  p_member_ref text,
  p_row atum_private.company_member_descriptions
) returns jsonb
language sql stable set search_path = pg_catalog, pg_temp as $$
  select jsonb_build_object(
    'memberRef', p_member_ref,
    'title', to_jsonb(p_row.title),
    'reportsTo', to_jsonb((
      select mgr_r.member_ref
      from atum_private.company_memberships mgr_m
      join atum.principals mgr_p on mgr_p.id = mgr_m.member
      join atum_private.company_member_refs mgr_r
        on mgr_r.company = mgr_m.company and mgr_r.member = mgr_m.member
      where p_row.manager is not null
        and mgr_m.company = p_company
        and mgr_m.member = p_row.manager
        and mgr_m.state = 'active'
        and mgr_p.kind = 'human'
        and mgr_p.state = 'active'
    )),
    'descriptionRevision', coalesce(p_row.revision, 0)
  )
$$;

create function atum_private.company_description_guard_update() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if new.company is distinct from old.company or new.member is distinct from old.member then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  -- Pure provenance clearing (set_by -> null during S10 or FK ON DELETE SET NULL) does not
  -- alter descriptive facts and preserves revision.
  if new.title is not distinct from old.title
     and new.manager is not distinct from old.manager
     and new.set_by is null
     and old.set_by is not null
     and new.revision = old.revision then
    return new;
  end if;
  if old.revision >= 9007199254740991 then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;
  new.revision := old.revision + 1;
  return new;
end $$;

create trigger company_member_descriptions_guard_update
  before update on atum_private.company_member_descriptions
  for each row execute function atum_private.company_description_guard_update();

-- ── 3. Membership-leave cleanup trigger (preserves monotonic revision) ───────

create function atum_private.company_description_member_cleanup() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  -- Lock all affected description rows in deterministic ascending (company, member) order
  -- to prevent deadlocks across concurrent departures.
  perform 1
  from atum_private.company_member_descriptions
  where company = new.company
    and (member = new.member or manager = new.member)
  order by company, member
  for update;

  -- Departing member's own row: clear title & manager, bump revision, KEEP row so revision
  -- never resets across clear/leave/rejoin.
  update atum_private.company_member_descriptions
  set title = null,
      manager = null,
      set_by = null,
      revision = revision + 1
  where company = new.company
    and member = new.member;

  -- Departing manager's reports: clear manager & bump revision while preserving each report's title.
  update atum_private.company_member_descriptions
  set manager = null,
      revision = revision + 1
  where company = new.company
    and manager = new.member;

  return null;
end $$;

create trigger company_description_member_cleanup
  after update of state, admission_epoch on atum_private.company_memberships
  for each row
  when (old.state = 'active' and (new.state <> 'active' or new.admission_epoch <> old.admission_epoch))
  execute function atum_private.company_description_member_cleanup();

-- ── 4. S10 account-deletion erasure & 0573 registration ──────────────────────

create function atum_private.company_descriptions_erase_principal(p_principal uuid) returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  if p_principal is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Lock all existing affected rows in deterministic ascending (company, member) order so
  -- concurrent dual-S10 erasures cannot deadlock.
  perform 1
  from atum_private.company_member_descriptions
  where member = p_principal
     or manager = p_principal
     or set_by = p_principal
  order by company, member
  for update;

  delete from atum_private.company_member_descriptions
  where member = p_principal;

  update atum_private.company_member_descriptions
  set manager = null,
      set_by = case when set_by = p_principal then null else set_by end,
      revision = revision + 1
  where manager = p_principal;

  update atum_private.company_member_descriptions
  set set_by = null
  where set_by = p_principal;
end $$;

-- Register into 0573 right AFTER 0635's contacts_erase_principal(p) call so both 0617's
-- contiguous capture+guest_contacts marker and 0635's contiguous guest_contacts+contacts marker
-- remain completely intact.
do $$
declare
  body text;
  marker text := 'perform atum_private.contacts_erase_principal(p);';
  injection text := 'perform atum_private.company_descriptions_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(injection in body) > 0 then
    raise exception '0636 account deletion erasure already registered';
  end if;
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0636 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || E'\n ' || injection);
end $$;

-- ── 5. Service-only RPCs (atum.*) ────────────────────────────────────────────

create function atum.company_people_roles_read(
  p_actor uuid,
  p_company uuid
) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_result jsonb;
begin
  if p_actor is null or p_company is null then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  -- Single-statement CTE so viewer authorization (matching company_role_v13 + company_actor),
  -- visible channels & leads (0613), active roster, descriptions, admission epochs, and
  -- snapshotDigest are all evaluated against one consistent MVCC snapshot under READ COMMITTED.
  with viewer as (
    select
      w.owner,
      w.generation as authority_generation,
      case when w.owner = m.member then 'owner' else m.role end as role,
      m.admission_epoch as viewer_admission_epoch,
      r.member_ref
    from atum_private.company_workspaces w
    join atum.principals org
      on org.id = w.principal
     and org.kind = 'organization'
     and org.state = 'active'
    join atum_private.company_memberships m
      on m.company = w.principal
     and m.member = p_actor
     and m.state = 'active'
    join atum.principals h
      on h.id = m.member
     and h.kind = 'human'
     and h.state = 'active'
    join atum_private.company_member_refs r
      on r.company = m.company
     and r.member = m.member
    where w.principal = p_company
      and w.retired_at is null
      and exists (
        select 1
        from atum.principal_identities i
        where i.principal = h.id
      )
  ),
  visible_channels as (
    select ch.id, ch.generation
    from viewer v
    join atum_private.company_channels ch
      on ch.company = p_company
     and ch.state = 'active'
    where ch.visibility = 'public'
       or exists (
         select 1
         from atum_private.company_channel_admissions va
         where va.company = p_company
           and va.channel = ch.id
           and va.member = p_actor
           and va.state = 'active'
           and va.membership_epoch = v.viewer_admission_epoch
       )
  ),
  active_people as (
    select
      r.member_ref,
      case when v.owner = m.member then 'owner' else m.role end as role,
      m.admission_epoch,
      coalesce((
        select jsonb_agg(
          jsonb_build_object('channelId', l.channel, 'revision', l.revision)
          order by l.channel
        )
        from atum_private.company_channel_leads l
        join visible_channels vc on vc.id = l.channel
        where l.company = p_company
          and l.member = m.member
          and l.active
      ), '[]'::jsonb) as channel_lead_of,
      d.title,
      (
        select mgr_r.member_ref
        from atum_private.company_memberships mgr_m
        join atum.principals mgr_p on mgr_p.id = mgr_m.member
        join atum_private.company_member_refs mgr_r
          on mgr_r.company = mgr_m.company and mgr_r.member = mgr_m.member
        where d.manager is not null
          and mgr_m.company = p_company
          and mgr_m.member = d.manager
          and mgr_m.state = 'active'
          and mgr_p.kind = 'human'
          and mgr_p.state = 'active'
      ) as reports_to,
      coalesce(d.revision, 0) as description_revision
    from viewer v
    join atum_private.company_memberships m
      on m.company = p_company
     and m.state = 'active'
    join atum.principals p
      on p.id = m.member
     and p.kind = 'human'
     and p.state = 'active'
    join atum_private.company_member_refs r
      on r.company = m.company
     and r.member = m.member
    left join atum_private.company_member_descriptions d
      on d.company = m.company
     and d.member = m.member
  ),
  aggregated as (
    select
      v.member_ref as viewer_ref,
      v.role as viewer_role,
      v.authority_generation,
      coalesce((
        select jsonb_agg(
          jsonb_build_object('channelId', vc.id, 'generation', vc.generation)
          order by vc.id
        )
        from visible_channels vc
      ), '[]'::jsonb) as visible_channels_json,
      coalesce((
        select jsonb_agg(
          jsonb_build_object(
            'memberRef', ap.member_ref,
            'role', ap.role,
            'channelLeadOf', ap.channel_lead_of,
            'title', to_jsonb(ap.title),
            'reportsTo', to_jsonb(ap.reports_to),
            'descriptionRevision', ap.description_revision
          )
          order by convert_to(ap.member_ref, 'UTF8')
        )
        from active_people ap
      ), '[]'::jsonb) as people_json,
      coalesce((
        select jsonb_agg(
          jsonb_build_object(
            'memberRef', ap.member_ref,
            'role', ap.role,
            'admissionEpoch', ap.admission_epoch,
            'channelLeadOf', ap.channel_lead_of,
            'title', to_jsonb(ap.title),
            'reportsTo', to_jsonb(ap.reports_to),
            'descriptionRevision', ap.description_revision
          )
          order by convert_to(ap.member_ref, 'UTF8')
        )
        from active_people ap
      ), '[]'::jsonb) as digest_people_json
    from viewer v
  )
  select jsonb_build_object(
    'outcome', 'ok',
    'companyId', p_company,
    'viewer', jsonb_build_object('memberRef', a.viewer_ref, 'role', a.viewer_role),
    'snapshotDigest', encode(
      extensions.digest(
        convert_to(
          jsonb_build_object(
            'profile', 'atum.company-people-roles/1',
            'companyId', p_company,
            'authorityGeneration', a.authority_generation,
            'viewer', jsonb_build_object('memberRef', a.viewer_ref, 'role', a.viewer_role),
            'visibleChannels', a.visible_channels_json,
            'people', a.digest_people_json
          )::text,
          'UTF8'
        ),
        'sha256'
      ),
      'hex'
    ),
    'people', a.people_json
  )
  into v_result
  from aggregated a;

  if v_result is null then
    raise exception 'matrix_denied' using errcode = '42501';
  end if;

  return v_result;
end $$;

create function atum.company_member_description_write(
  p_actor uuid,
  p_company uuid,
  p_member_ref text,
  p_expected_revision bigint,
  p_patch jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_has_title boolean := false;
  v_has_reports_to boolean := false;
  v_title text := null;
  v_reports_to_ref text := null;
  v_target uuid := null;
  v_manager uuid := null;
  v_row atum_private.company_member_descriptions;
  v_current_rev bigint;
begin
  if p_actor is null
     or p_company is null
     or p_member_ref is null
     or p_member_ref !~ '^[A-Za-z0-9_-]{43}$'
     or p_expected_revision is null
     or p_expected_revision < 0
     or p_expected_revision > 9007199254740991
     or p_patch is null
     or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if exists (select 1 from jsonb_object_keys(p_patch) k where k not in ('title', 'reportsTo'))
     or not (p_patch ?| array['title', 'reportsTo']) then
    raise exception 'matrix_invalid' using errcode = '22023';
  end if;

  if p_patch ? 'title' then
    if jsonb_typeof(p_patch->'title') not in ('string', 'null') then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_has_title := true;
    v_title := atum_private.company_description_sanitize_title(p_patch->>'title');
  end if;

  if p_patch ? 'reportsTo' then
    if jsonb_typeof(p_patch->'reportsTo') not in ('string', 'null') then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    v_has_reports_to := true;
    v_reports_to_ref := p_patch->>'reportsTo';
    if v_reports_to_ref is not null then
      if v_reports_to_ref !~ '^[A-Za-z0-9_-]{43}$' or v_reports_to_ref = p_member_ref then
        raise exception 'matrix_invalid' using errcode = '22023';
      end if;
    end if;
  end if;

  -- Owner/admin authorization + company workspace serialization lock (0613:124-135).
  perform atum_private.company_fleet_admin(p_actor, p_company);

  -- Resolve target and optional manager UUIDs, then lock memberships + principals in
  -- deterministic ascending member-id order to prevent deadlocks.
  select r.member into v_target
  from atum_private.company_member_refs r
  where r.company = p_company and r.member_ref = p_member_ref;

  if v_target is null then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  if v_has_reports_to and v_reports_to_ref is not null then
    select r.member into v_manager
    from atum_private.company_member_refs r
    where r.company = p_company and r.member_ref = v_reports_to_ref;
  end if;

  perform 1
  from atum_private.company_memberships m
  join atum.principals p on p.id = m.member
  where m.company = p_company
    and m.member in (v_target, coalesce(v_manager, v_target))
  order by m.member
  for share of m, p;

  if not exists (
    select 1
    from atum_private.company_memberships m
    join atum.principals p on p.id = m.member
    where m.company = p_company
      and m.member = v_target
      and m.state = 'active'
      and p.kind = 'human'
      and p.state = 'active'
  ) then
    return jsonb_build_object('outcome', 'not_found');
  end if;

  select * into v_row
  from atum_private.company_member_descriptions
  where company = p_company and member = v_target
  for update;

  v_current_rev := coalesce(v_row.revision, 0);

  -- Evaluate CAS before checking whether a requested reportsTo manager is still active so
  -- replaying an applied PATCH after the manager leaves returns 409 conflict with current.
  if v_current_rev <> p_expected_revision then
    return jsonb_build_object(
      'outcome', 'conflict',
      'scope', 'description',
      'current', atum_private.company_description_json(p_company, p_member_ref, v_row)
    );
  end if;

  if v_has_reports_to and v_reports_to_ref is not null then
    if v_manager is null or v_manager = v_target or not exists (
      select 1
      from atum_private.company_memberships m
      join atum.principals p on p.id = m.member
      where m.company = p_company
        and m.member = v_manager
        and m.state = 'active'
        and p.kind = 'human'
        and p.state = 'active'
    ) then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
  end if;

  if v_row.member is null then
    insert into atum_private.company_member_descriptions (company, member, title, manager, set_by, revision)
    values (
      p_company,
      v_target,
      case when v_has_title then v_title else null end,
      case when v_has_reports_to then v_manager else null end,
      p_actor,
      1
    )
    returning * into v_row;
  else
    if v_row.revision >= 9007199254740991 then
      raise exception 'matrix_invalid' using errcode = '22023';
    end if;
    update atum_private.company_member_descriptions
    set
      title = case when v_has_title then v_title else title end,
      manager = case when v_has_reports_to then v_manager else manager end,
      set_by = p_actor,
      revision = revision + 1
    where company = p_company and member = v_target
    returning * into v_row;
  end if;

  return jsonb_build_object(
    'outcome', 'ok',
    'companyId', p_company,
    'description', atum_private.company_description_json(p_company, p_member_ref, v_row)
  );
end $$;

-- ── 6. Function ACLs ─────────────────────────────────────────────────────────

revoke all on function
  atum_private.company_description_sanitize_title(text),
  atum_private.company_description_json(uuid, text, atum_private.company_member_descriptions),
  atum_private.company_description_guard_update(),
  atum_private.company_description_member_cleanup(),
  atum_private.company_descriptions_erase_principal(uuid)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

revoke all on function
  atum.company_people_roles_read(uuid, uuid),
  atum.company_member_description_write(uuid, uuid, text, bigint, jsonb)
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress;

grant execute on function
  atum.company_people_roles_read(uuid, uuid),
  atum.company_member_description_write(uuid, uuid, text, bigint, jsonb)
  to service_role;

notify pgrst, 'reload schema';
commit;
