-- 0278 rollback: restore the company-wide public-channel predecessor and exact
-- wrapped RPCs. New private/admission activity cannot be represented by 0277,
-- so rollback refuses it. The public -> company visibility rewrite is reversed.
--
-- What the guard below refuses (it raises before anything changes):
--   * a private channel, a topic/purpose/metadata revision, any channel invitation row
--     (in any state, including ones a company removal cancelled) or any v1.4 request
--     journal row: 0277 has nowhere to keep them;
--   * an admission that is not a first-generation `active` row of an active member at
--     the member's current epoch (any other state, a generation advanced by a leave or
--     re-join, or a stale epoch): the company-wide predecessor derives the roster from
--     memberships alone and would silently re-admit or forget it;
--   * a removal-ledger row with `nothing_to_ban_at`. That column is 0278's negative
--     witness: "this leaver had no admission or possible grant in that room, so there
--     was nothing to ban". The restored 0197 completion gate understands only a recorded
--     ban (`banned_at`), so it reads such a row as a bound room that was never banned and
--     denies completion for a member who is still `revoking`; and dropping the column
--     would erase the only record that the absence was witnessed. Rollback therefore
--     refuses instead of converting it. Once a multi-channel offboarding has relied on
--     the witness, 0278 is roll-forward only (fix forward); converting a witness into a
--     ban for the predecessor is not implemented and would need its own review.
-- A removal that completed with a recorded ban (`banned_at`) is representable by the
-- predecessor and does not block rollback.
begin;
set local lock_timeout='10s';

do $guard$ begin
  if to_regprocedure('atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum.company_channel_command_v11_pre_0278(uuid,text,uuid,uuid,jsonb)') is null
    or to_regprocedure('atum_private.company_drive_authority_pre_0278(uuid,uuid,uuid,boolean)') is null
    or to_regprocedure('atum.company_member_removal_complete_pre_0278(uuid,text,uuid,uuid)') is null then
    raise exception '0278 rollback refused: predecessor state missing';
  end if;
  if exists(select 1 from atum_private.company_channels where visibility='private'
      or topic<>'' or purpose<>'' or metadata_revision<>1)
    or exists(select 1 from atum_private.company_channel_invitations)
    or exists(select 1 from atum_private.company_channel_v14_requests)
    or exists(select 1 from atum_private.company_member_removal_channels where nothing_to_ban_at is not null)
    or exists(select 1 from atum_private.company_channel_admissions a
      join atum_private.company_memberships m on m.company=a.company and m.member=a.member
      where a.state<>'active' or a.generation<>1 or a.membership_epoch<>m.admission_epoch or m.state<>'active') then
    raise exception '0278 rollback refused: admission or metadata authority has live changes';
  end if;
end $guard$;

drop function atum.company_channel_room_reconciled_v11(uuid,text,uuid,uuid,jsonb);
drop function atum.company_channel_work_v11(uuid,text,bigint,uuid,uuid);
drop function atum.company_channel_room_lifecycle_v11(uuid,text,uuid,uuid,jsonb);
drop function atum_private.company_channel_lifecycle_context_v11(uuid,text,uuid,uuid);
drop function atum.company_channel_room_plan_v11(uuid,text,uuid,uuid,bigint);
drop function atum.company_channel_manager_term_check(uuid,text,uuid,bigint,uuid,text);
drop function atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb);
drop function atum.company_channel_command(uuid,text,uuid,uuid,jsonb);
alter function atum.company_channel_command_pre_0278(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_command;
alter function atum.company_channel_command_v11_pre_0278(uuid,text,uuid,uuid,jsonb)
  rename to company_channel_command_v11;

drop function atum_private.company_drive_authority(uuid,uuid,uuid,boolean);
alter function atum_private.company_drive_authority_pre_0278(uuid,uuid,uuid,boolean)
  rename to company_drive_authority;
drop function atum.company_member_removal_complete(uuid,text,uuid,uuid);
alter function atum.company_member_removal_complete_pre_0278(uuid,text,uuid,uuid)
  rename to company_member_removal_complete;

drop function atum_private.company_channel_legacy_projection(uuid,uuid,uuid);
drop function atum_private.company_channel_v14_store(uuid,uuid,text,uuid,uuid,jsonb,jsonb);
drop function atum.company_channel_command_v14(uuid,uuid,uuid,jsonb);
drop function atum.company_channel_read_v14(uuid,text,uuid,uuid);
drop function atum_private.company_channel_v14_projection(uuid,uuid,uuid);
drop function atum_private.company_channel_room_projection(uuid,uuid);
drop function atum_private.company_room_banned_member_refs(jsonb);
drop function atum_private.company_channel_expected_exclusions(uuid,uuid);
drop function atum_private.company_channel_expected_members(uuid,uuid);
drop function atum_private.company_channel_audience(uuid,uuid,uuid);
drop trigger company_channel_new_default_admission on atum_private.company_channels;
drop function atum_private.company_channel_new_default_admission();
drop trigger company_channel_default_admission on atum_private.company_memberships;
drop function atum_private.company_channel_default_admission();
drop function atum_private.company_channel_invitation_expire(uuid,uuid);
drop function atum_private.company_channel_admit(uuid,uuid,uuid,text);
drop function atum_private.company_channel_next_generation(uuid,uuid,uuid);
drop trigger company_channel_visibility_normalize on atum_private.company_channels;
drop function atum_private.company_channel_visibility_normalize();

drop table atum_private.company_channel_v14_requests;
drop table atum_private.company_channel_invitations;
drop table atum_private.company_channel_admissions;
drop table atum_private.company_channel_admission_counters;
alter table atum_private.company_member_removal_channels
  drop constraint company_member_removal_channels_one_witness,
  drop column nothing_to_ban_at;

drop index atum_private.company_channels_public_name_unique;
alter table atum_private.company_channels drop column metadata_revision,drop column purpose,drop column topic;
alter table atum_private.company_channels drop constraint company_channels_visibility_check;
update atum_private.company_channels set visibility='company' where visibility='public';
alter table atum_private.company_channels alter column visibility set default 'company';
alter table atum_private.company_channels add constraint company_channels_visibility_check check(visibility='company');
alter table atum_private.company_channels add constraint company_channels_company_display_name_key unique(company,display_name);

revoke all on function atum.company_channel_command(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid)
  from public,anon,authenticated,service_role;
grant execute on function atum.company_channel_command(uuid,text,uuid,uuid,jsonb),
  atum.company_channel_command_v11(uuid,text,uuid,uuid,jsonb),
  atum.company_member_removal_complete(uuid,text,uuid,uuid) to service_role;
commit;
