-- 0276: Team Space offboarding correctness.
--
-- A-1: the existing fenced `reconciled` mutation now completes every removal whose
-- last room ban it witnesses. Completion stays inside the platform transaction; the
-- deployed schemaVersion-1 controller already sends this mutation and needs no new RPC.
-- A-2: an attempted/bound room is possible live access even when the last acknowledged
-- roster omitted the person. Revocation therefore stays `revoking` until witnessed.
-- A-3: a mapped exclusion can reconcile while a never-acknowledged new admission lacks
-- a Matrix identity. Previously acknowledged but now-unmapped people still fail closed.
--
-- The company-channel-rooms/1.1 successor freezes the overlapping room-manager
-- semantics. The native company-workspace 1.1 wire and controller schemaVersion 1
-- request/response shapes are unchanged.
--
-- 0274 belongs to PR #646 and 0275 to the in-flight silent-occurrence lane. They are
-- independently reserved in the lineage verifier, so this lane takes the next free
-- main-sequence number below the separate 0290 hotfix reserve.
-- Rollback: supabase/rollbacks/0276_team_space_offboarding.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regprocedure('atum.company_member_revoke_pre_0276(text,uuid,uuid,uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum.company_channel_room_controller_pre_0276(uuid,text,uuid,uuid,jsonb)') is not null
    or to_regprocedure('atum_private.company_channel_context_pre_0276(uuid,text,uuid,uuid)') is not null
    or to_regprocedure('atum_private.company_channel_mapped_pre_0276(uuid,uuid)') is not null then
    raise exception '0276 apply refused: already applied or partial 0276 state';
  end if;
  if to_regprocedure('atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum_private.company_channel_context(uuid,text,uuid,uuid)') is null
    or to_regprocedure('atum_private.company_channel_mapped(uuid,uuid)') is null
    or to_regprocedure('atum.company_member_removal_complete(uuid,text,uuid,uuid)') is null then
    raise exception '0276 refused: apply 0197, 0248 and 0267 first';
  end if;
  if not exists(select 1 from pg_proc
      where oid='atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)'::regprocedure
        and prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}')
    or not exists(select 1 from pg_proc
      where oid='atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)'::regprocedure
        and prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}') then
    raise exception '0276 refused: predecessor authority changed';
  end if;
end $guard$;

-- Freeze all four predecessors so rollback restores their exact reviewed bodies.
alter function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  rename to company_member_revoke_pre_0276;
alter function atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_room_controller_pre_0276;
alter function atum_private.company_channel_context(uuid,text,uuid,uuid)
  rename to company_channel_context_pre_0276;
alter function atum_private.company_channel_mapped(uuid,uuid)
  rename to company_channel_mapped_pre_0276;
revoke all on function
  atum.company_member_revoke_pre_0276(text,uuid,uuid,uuid,uuid,jsonb),
  atum.company_channel_room_controller_pre_0276(uuid,text,uuid,uuid,jsonb),
  atum_private.company_channel_context_pre_0276(uuid,text,uuid,uuid),
  atum_private.company_channel_mapped_pre_0276(uuid,uuid)
  from public,anon,authenticated,service_role;

-- A-2. Preserve the 0267 core byte-for-byte, then repair only its unsafe fast path.
-- A never-attempted room is proven absent and retains the old same-transaction removal.
-- Once create crossed (or may have crossed) the Matrix boundary, acknowledged_members is
-- not proof of absence: an invite can race the generation recheck and acknowledgement.
create function atum.company_member_revoke(
  p_entry text,p_caller uuid,p_company uuid,p_member uuid,p_request uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_before_state text; v_issuer text; v_result jsonb;
begin
  -- Match the predecessor's workspace -> membership lock order. Reading before either
  -- lock let a concurrent completed removal be observed as active and flipped back.
  select issuer into v_issuer from atum_private.company_workspaces
    where principal=p_company for update;
  select state into v_before_state from atum_private.company_memberships
    where company=p_company and member=p_member for update;
  v_result:=atum.company_member_revoke_pre_0276(
    p_entry,p_caller,p_company,p_member,p_request,p_input
  );
  if v_before_state in ('active','invited') and v_result->>'outcome'='removed' then
    if v_before_state='active'
      and exists(select 1 from atum_private.company_channel_rooms
        where company=p_company and (create_attempted or room is not null))
      and (
        exists(select 1 from atum.principal_identities i
          join atum_private.human_matrix_users hu
            on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=p_member and i.issuer=v_issuer)
        or exists(select 1 from atum_private.company_channel_rooms r
          where r.company=p_company and p_member=any(r.reconciled_members))
      ) then
      update atum_private.company_memberships set state='revoking'
        where company=p_company and member=p_member and state='removed';
      if found then v_result:=jsonb_set(v_result,'{outcome}','"revoking"'::jsonb); end if;
    else
      -- The predecessor registers every channel before taking its fast path. Once we
      -- have proved no possible Matrix access, retain no phantom exclusion work.
      delete from atum_private.company_member_removal_channels
        where company=p_company and member=p_member;
    end if;
  end if;
  return v_result;
end $$;
revoke all on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb)
  to service_role;

-- A-3. A partial plan is allowed only to carry mapped bans past genuinely new,
-- never-acknowledged admissions. An unresolved person already in reconciled_members
-- still makes the plan unavailable, because omitting them could issue an unsafe ban.
create function atum_private.company_channel_context(
  p_controller uuid,p_digest text,p_company uuid,p_channel uuid
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; ch atum_private.company_channels;
  m atum_private.company_channel_manager; r atum_private.company_channel_rooms;
  members jsonb; exclusions jsonb; member_count bigint; exclusion_count bigint;
  revoking_exclusion_count bigint;
begin
  if not atum_private.cloud_controller_current(p_controller,p_digest) then
    raise exception 'matrix_denied';
  end if;
  select * into w from atum_private.company_workspaces
    where principal=p_company for share;
  if not found then raise exception 'matrix_denied'; end if;
  perform 1 from atum.principals
    where id=p_company and kind='organization' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into ch from atum_private.company_channels
    where company=p_company and id=p_channel for share;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into r from atum_private.company_channel_rooms
    where company=p_company and channel=p_channel for share;
  if not found then raise exception 'matrix_not_found'; end if;
  select * into m from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active' for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;

  perform 1 from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active'
    order by h.id for share of h;
  select count(*) into member_count
    from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active';
  select coalesce(jsonb_agg(
    jsonb_build_object('principal',q.principal,'masUser',q.mas_user,'userId',q.matrix_user)
    order by q.principal
  ),'[]'::jsonb) into members from (
    select cm.member principal,min(i.subject) mas_user,min(hu.matrix_user) matrix_user,
      count(*) identity_count
    from atum_private.company_memberships cm
    join atum.principals h on h.id=cm.member
    join atum.principal_identities i
      on i.principal=h.id and i.issuer=w.issuer
    join atum_private.human_matrix_users hu
      on hu.principal=h.id and hu.issuer=w.issuer and hu.mas_user=i.subject
    where cm.company=p_company and cm.state='active'
      and h.kind='human' and h.state='active'
    group by cm.member
    having count(*)=1
  ) q;

  -- A zero-mapping exclusion that was never acknowledged had no Matrix authority to
  -- revoke. Omit it just as the work predicate does. Any duplicate mapping, or any
  -- zero-mapping exclusion proved present by reconciled_members, still fails closed.
  select count(*) into exclusion_count
    from atum_private.company_member_removal_channels x
    join atum_private.company_memberships cm
      on cm.company=x.company and cm.member=x.member
    where x.company=p_company and x.channel=p_channel
      and cm.state in ('revoking','removed')
      and (
        x.member=any(r.reconciled_members)
        or exists(select 1 from atum.principal_identities i
          join atum_private.human_matrix_users hu
            on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=x.member and i.issuer=w.issuer)
      );
  select count(*) into revoking_exclusion_count
    from atum_private.company_member_removal_channels x
    join atum_private.company_memberships cm
      on cm.company=x.company and cm.member=x.member
    where x.company=p_company and x.channel=p_channel and cm.state='revoking'
      and (select count(*) from atum.principal_identities i
        join atum_private.human_matrix_users hu
          on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
        where i.principal=x.member and i.issuer=w.issuer)=1;
  select coalesce(jsonb_agg(
    jsonb_build_object('principal',q.principal,'masUser',q.mas_user,'userId',q.matrix_user)
    order by q.principal
  ),'[]'::jsonb) into exclusions from (
    select x.member principal,min(i.subject) mas_user,min(hu.matrix_user) matrix_user,
      count(*) identity_count
    from atum_private.company_member_removal_channels x
    join atum_private.company_memberships cm
      on cm.company=x.company and cm.member=x.member
    join atum.principal_identities i
      on i.principal=x.member and i.issuer=w.issuer
    join atum_private.human_matrix_users hu
      on hu.principal=x.member and hu.issuer=w.issuer and hu.mas_user=i.subject
    where x.company=p_company and x.channel=p_channel
      and cm.state in ('revoking','removed')
    group by x.member
    having count(*)=1
  ) q;
  if exclusion_count>100 or jsonb_array_length(exclusions)<>exclusion_count then
    raise exception 'matrix_unavailable' using errcode='PT503';
  end if;
  if member_count>100 or jsonb_array_length(members)<>member_count then
    if revoking_exclusion_count=0 or exists(
      select 1 from atum_private.company_memberships cm
      join atum.principals h on h.id=cm.member
      where cm.company=p_company and cm.state='active'
        and h.kind='human' and h.state='active'
        and cm.member=any(r.reconciled_members)
        and (select count(*) from atum.principal_identities i
          join atum_private.human_matrix_users hu
            on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=cm.member and i.issuer=w.issuer)<>1
    ) then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  end if;
  return jsonb_build_object(
    'schemaVersion',1,'companyId',p_company,'channelId',p_channel,
    'companyGeneration',w.generation,'channelGeneration',ch.generation,
    'channelState',ch.state,'posting',case when ch.state='archived'
      then 'archived_read_only' else 'open' end,
    'displayName',ch.display_name,'issuer',w.issuer,
    'managerPrincipal',m.principal,'managerMasUser',m.mas_user,
    'managerUserId',m.matrix_user,'assignmentEpoch',m.assignment_epoch,
    'members',members,'exclusions',exclusions
  );
end $$;
revoke all on function atum_private.company_channel_context(uuid,text,uuid,uuid)
  from public,anon,authenticated,service_role;

-- Work is safe when everybody is mapped, or when a mapped exclusion
-- needs a ban and every unresolved admission is absent from the acknowledged roster.
-- A zero-mapping, never-acknowledged exclusion is skipped consistently with context;
-- duplicate mappings and acknowledged-now-unmapped exclusions still fail closed.
create function atum_private.company_channel_mapped(p_company uuid,p_channel uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select coalesce((select
    (
      not exists(
        select 1 from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=p_company and cm.state='active'
          and h.kind='human' and h.state='active'
          and (select count(*) from atum.principal_identities i
            join atum_private.human_matrix_users hu
              on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
            where i.principal=cm.member and i.issuer=w.issuer)<>1
      )
      or (
        exists(
          select 1 from atum_private.company_member_removal_channels x
          join atum_private.company_memberships cm
            on cm.company=x.company and cm.member=x.member
          where x.company=p_company and x.channel=p_channel
            and cm.state='revoking'
            and (select count(*) from atum.principal_identities i
              join atum_private.human_matrix_users hu
                on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
              where i.principal=x.member and i.issuer=w.issuer)=1
        )
        and not exists(
          select 1 from atum_private.company_memberships cm
          join atum.principals h on h.id=cm.member
          where cm.company=p_company and cm.state='active'
            and h.kind='human' and h.state='active'
            and cm.member=any(r.reconciled_members)
            and (select count(*) from atum.principal_identities i
              join atum_private.human_matrix_users hu
                on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
              where i.principal=cm.member and i.issuer=w.issuer)<>1
        )
      )
    )
    and not exists(
      select 1 from atum_private.company_member_removal_channels x
      join atum_private.company_memberships cm
        on cm.company=x.company and cm.member=x.member
      where x.company=p_company and x.channel=p_channel
        and cm.state in ('revoking','removed')
        and (select count(*) from atum.principal_identities i
          join atum_private.human_matrix_users hu
            on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
          where i.principal=x.member and i.issuer=w.issuer)<>1
        and (
          x.member=any(r.reconciled_members)
          or exists(select 1 from atum.principal_identities i
            join atum_private.human_matrix_users hu
              on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
            where i.principal=x.member and i.issuer=w.issuer)
        )
    )
    from atum_private.company_channel_rooms r
    join atum_private.company_workspaces w on w.principal=r.company
    where r.company=p_company and r.channel=p_channel),false)
$$;
revoke all on function atum_private.company_channel_mapped(uuid,uuid)
  from public,anon,authenticated,service_role;

-- A-1. The existing accepted witness is the production completion path. The frozen
-- predecessor validates controller authority, lease, generations, exact principals and
-- the policy digest before this wrapper can inspect the already-accepted exclusions.
create function atum.company_channel_room_controller(
  p_controller uuid,p_credential_digest text,p_company uuid,p_channel uuid,p_input jsonb
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_result jsonb; v_member uuid; v_before_generation bigint; v_after_generation bigint;
begin
  v_result:=atum.company_channel_room_controller_pre_0276(
    p_controller,p_credential_digest,p_company,p_channel,p_input
  );
  if p_input->>'operation'<>'reconciled' then return v_result; end if;
  v_before_generation:=(p_input->>'authorityGeneration')::bigint;
  for v_member in select value::uuid
      from jsonb_array_elements_text(p_input->'excludedPrincipals') loop
    if exists(select 1 from atum_private.company_memberships
        where company=p_company and member=v_member and state='revoking') then
      begin
        perform atum.company_member_removal_complete(
          p_controller,p_credential_digest,p_company,v_member
        );
      exception when raise_exception then
        if sqlerrm<>'matrix_denied' then raise; end if;
      end;
    end if;
  end loop;
  select generation into v_after_generation from atum_private.company_workspaces
    where principal=p_company;
  if v_after_generation>v_before_generation then
    -- `revoking -> removed` changes no active roster or exclusion target. Carrying the
    -- accepted witness across only these completion generations prevents a false second
    -- room pass while retaining every older/stale generation fence.
    update atum_private.company_channel_rooms
      set reconciled_authority_generation=v_after_generation,
        updated_at=clock_timestamp()
      where company=p_company
        and reconciled_authority_generation=v_before_generation;
    v_result:=jsonb_set(v_result,'{companyGeneration}',to_jsonb(v_after_generation));
  end if;
  return v_result;
end $$;
revoke all on function atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_room_controller(uuid,text,uuid,uuid,jsonb)
  to service_role;

-- One-time production repair. Companies already stuck at `revoking` predate the
-- reconciled completion caller, so an otherwise-current room would never be scanned
-- again. Complete only zero-mapping people absent from every acknowledged roster, then
-- bump each company that entered this repair exactly once. Remaining possible-access
-- removals become due; completed impossible-access removals clear their stale exclusions.
with repair_companies as materialized (
  select distinct company from atum_private.company_memberships where state='revoking'
), completed_unmapped as (
  update atum_private.company_memberships cm
    set state='removed',accepted_at=null
  from atum_private.company_workspaces w
  where cm.company=w.principal and cm.state='revoking'
    and not exists(select 1 from atum.principal_identities i
      join atum_private.human_matrix_users hu
        on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where i.principal=cm.member and i.issuer=w.issuer)
    and not exists(select 1 from atum_private.company_channel_rooms r
      where r.company=cm.company and cm.member=any(r.reconciled_members))
  returning cm.company,cm.member
), deleted_unmapped as (
  delete from atum_private.company_member_removal_channels x
  using completed_unmapped c
  where x.company=c.company and x.member=c.member
  returning x.company
), deleted_preexisting_unmapped as (
  delete from atum_private.company_member_removal_channels x
  using atum_private.company_memberships cm,atum_private.company_workspaces w
  where cm.company=x.company and cm.member=x.member and cm.state='removed'
    and w.principal=x.company
    and not exists(select 1 from atum.principal_identities i
      join atum_private.human_matrix_users hu
        on hu.principal=i.principal and hu.issuer=i.issuer and hu.mas_user=i.subject
      where i.principal=x.member and i.issuer=w.issuer)
    and not exists(select 1 from atum_private.company_channel_rooms r
      where r.company=x.company and x.member=any(r.reconciled_members))
  returning x.company
)
update atum_private.company_workspaces w set generation=w.generation+1
from repair_companies r where w.principal=r.company;

commit;
