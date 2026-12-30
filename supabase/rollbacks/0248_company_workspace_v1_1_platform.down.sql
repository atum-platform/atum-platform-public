-- 0248 rollback: remove the 1.1 entry points, the revocation core, member refs, the invite
-- budget, the pilot allow-list, invite bindings, revocation replay, the default-channel
-- marker and company retirement. The 0196 v1 wrapper is restored by name; its bytes and
-- result are unchanged. State 1.1 wrote stays valid under v1 (revoking/removed rows, the
-- channel named general); only the system_key marker and retired_at are dropped, so a
-- default channel becomes an ordinary channel and a retired company (no active member) is
-- simply not listed. A repeated rollback is a no-op.
-- Forward migration: supabase/migrations/0248_company_workspace_v1_1_platform.sql.
begin;
drop function if exists atum.company_workspace_command_v11(uuid,text,uuid,jsonb);
drop function if exists atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb);
drop function if exists atum_private.company_channel_snapshot_v11(uuid,jsonb);
drop function if exists atum.company_member_revoke(text,uuid,uuid,uuid,uuid,jsonb);
drop function if exists atum_private.company_list_v11(uuid);
drop function if exists atum_private.company_snapshot_v11(uuid,uuid);
drop function if exists atum_private.company_summary_v11(uuid,text);
drop function if exists atum_private.company_resolve_handle(uuid,text);
drop function if exists atum_private.company_invite_failed(uuid);
drop function if exists atum_private.company_invite_budget(uuid);
drop function if exists atum_private.company_role_v11(uuid,uuid);
drop function if exists atum_private.company_open(uuid);
drop function if exists atum_private.company_admitted(uuid);
drop function if exists atum_private.company_member_handle(uuid);
drop function if exists atum_private.company_member_ref(uuid,uuid);
drop table if exists atum_private.company_revocations;
drop table if exists atum_private.company_invite_bindings;
drop table if exists atum_private.company_creation_allowlist;
drop table if exists atum_private.company_invite_failures;
drop table if exists atum_private.company_member_refs;
do $$ begin
  if to_regprocedure('atum.company_workspace_command_v2(uuid,text,uuid,jsonb)') is not null then
    drop function if exists atum.company_workspace_command(uuid,text,uuid,jsonb);
    alter function atum.company_workspace_command_v2(uuid,text,uuid,jsonb)
      rename to company_workspace_command;
  end if;
  if to_regprocedure('atum.company_workspace_command(uuid,text,uuid,jsonb)') is not null then
    grant execute on function atum.company_workspace_command(uuid,text,uuid,jsonb) to service_role;
  end if;
end $$;
drop index if exists atum_private.company_channels_one_default;
alter table atum_private.company_channels drop column if exists system_key;
alter table atum_private.company_workspaces drop column if exists retired_at;
-- restore the 0197 room work scan (before the mapped-people filter)
create or replace function atum.company_channel_work(
  p_controller uuid,p_credential_digest text,
  p_after_rank bigint default null,p_after_company uuid default null,
  p_after_channel uuid default null
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.company_channel_manager; items jsonb; next_cursor jsonb;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or ((p_after_rank is null)!=(p_after_company is null))
    or ((p_after_rank is null)!=(p_after_channel is null))
    or p_after_rank is not null and p_after_rank<1 then
    raise exception 'matrix_denied';
  end if;
  select * into m from atum_private.company_channel_manager
    where singleton and controller=p_controller and assignment_state='active'
    for share;
  if not found then raise exception 'matrix_unavailable' using errcode='PT503'; end if;
  -- Rank every immutable channel row before filtering `due`. Reconciled rows
  -- therefore leave the work set without renumbering the cursor's surviving
  -- tail; a later channel insert is picked up by the next scan from null.
  with candidates as (
    select r.company,r.channel,r.attempt,ch.state channel_state,r.room,
      r.reconciled_authority_generation,r.reconciled_channel_generation,
      r.reconciled_manager_epoch,r.reconciled_channel_state,
      r.reconciled_members,r.reconciled_exclusions,
      row_number() over(partition by r.company order by r.channel) company_rank,
      case when r.room is null and not r.create_attempted then 'create'
        when r.room is null then 'recover' else 'reconcile' end action,
      case when r.failure_reason is not null then 'failed'
        when r.room is null and not r.create_attempted then 'not_provisioned'
        when r.room is null then 'provisioning' else 'reconciling' end room_state,
      w.generation authority_generation,ch.generation channel_generation,
      coalesce((select array_agg(cm.member order by cm.member)
        from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=r.company and cm.state='active'
          and h.kind='human' and h.state='active'),'{}'::uuid[]) members,
      coalesce((select array_agg(x.member order by x.member)
        from atum_private.company_member_removal_channels x
        join atum_private.company_memberships cm
          on cm.company=x.company and cm.member=x.member
        where x.company=r.company and x.channel=r.channel
          and cm.state in ('revoking','removed')),'{}'::uuid[]) exclusions
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch
      on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p
      on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where
      c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members
      or c.reconciled_exclusions<>c.exclusions
  ), paged as (
    select * from due
    where p_after_rank is null
      or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  ), first_page as (
    select * from paged order by company_rank,company,channel limit 100
  )
  select coalesce(jsonb_agg(jsonb_build_object(
    'companyId',company,'channelId',channel,'attemptId',attempt,
    'managerAssignmentEpoch',m.assignment_epoch,'roomState',room_state,
    'action',action
  ) order by company_rank,company,channel),'[]'::jsonb)
  into items from first_page;

  -- Re-run the bounded key query only to emit a cursor when a 101st row exists.
  -- This is the same stable all-channel rank used by the page above.
  with candidates as (
    select r.company,r.channel,
      row_number() over(partition by r.company order by r.channel) company_rank,
      w.generation authority_generation,ch.generation channel_generation,
      coalesce((select array_agg(cm.member order by cm.member)
        from atum_private.company_memberships cm
        join atum.principals h on h.id=cm.member
        where cm.company=r.company and cm.state='active'
          and h.kind='human' and h.state='active'),'{}'::uuid[]) members,
      coalesce((select array_agg(x.member order by x.member)
        from atum_private.company_member_removal_channels x
        join atum_private.company_memberships cm
          on cm.company=x.company and cm.member=x.member
        where x.company=r.company and x.channel=r.channel
          and cm.state in ('revoking','removed')),'{}'::uuid[]) exclusions,
      r.room,r.reconciled_authority_generation,r.reconciled_channel_generation,
      r.reconciled_manager_epoch,r.reconciled_channel_state,
      r.reconciled_members,r.reconciled_exclusions,ch.state channel_state
    from atum_private.company_channel_rooms r
    join atum_private.company_channels ch
      on ch.company=r.company and ch.id=r.channel
    join atum_private.company_workspaces w on w.principal=r.company
    join atum.principals p
      on p.id=r.company and p.kind='organization' and p.state='active'
  ), due as (
    select * from candidates c where
      c.room is null
      or c.reconciled_authority_generation<>c.authority_generation
      or c.reconciled_channel_generation<>c.channel_generation
      or c.reconciled_manager_epoch<>m.assignment_epoch
      or c.reconciled_channel_state is distinct from c.channel_state
      or c.reconciled_members<>c.members
      or c.reconciled_exclusions<>c.exclusions
  ), paged as (
    select * from due
    where p_after_rank is null
      or (company_rank,company,channel)>(p_after_rank,p_after_company,p_after_channel)
    order by company_rank,company,channel limit 101
  )
  select case when count(*)>100 then (
    select jsonb_build_object('rank',company_rank,'companyId',company,'channelId',channel)
    from paged order by company_rank,company,channel offset 99 limit 1
  ) else null end into next_cursor from paged;
  return jsonb_build_object(
    'schemaVersion',1,'managerAssignmentEpoch',m.assignment_epoch,
    'channels',items,'nextCursor',next_cursor
  );
end $$;
drop function if exists atum_private.company_channel_mapped(uuid,uuid);
commit;
