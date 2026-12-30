-- 0400 rollback: retire v2 panel launch capabilities and restore the 0399 schema.
-- Bot API codes have no legacy installation/subject and cannot be translated.
-- Purge their codes and frozen redemption wires, as in the existing retention
-- path (0080); content-free audit events survive via ON DELETE SET NULL.
-- This also revokes outstanding v2 codes. Legacy launch rows are untouched.
begin;
set local lock_timeout='10s';
lock table atum.app_launch_endpoints, atum.app_launch_codes,
  atum.app_launch_redemptions, atum.app_launch_events,
  atum_private.bot_panel_bindings, atum_private.bot_panel_attempts
  in access exclusive mode;

delete from atum.app_launch_redemptions redemption
using atum.app_launch_codes code
where redemption.launch_id=code.id and code.bot_subject is not null;
delete from atum.app_launch_codes where bot_subject is not null;

-- Drop callers before their helpers, without CASCADE so unrelated dependencies
-- cause an atomic failure rather than silently removing other capabilities.
drop function atum.bot_panel_authorize(text,text,uuid);
drop function atum.bot_panel_redeem(text,text,text,uuid,text,uuid,text,text);
drop function atum.bot_panel_launch_authorized(uuid,uuid);
drop function atum_private.redeem_bot_panel_code(uuid,text,uuid,text);
drop function atum.register_bot_panel_launch(uuid,uuid,text,text[],text,boolean);
drop function atum.matrix_bot_panel_read_status(uuid,uuid);
drop function atum.bot_panel_complete_link(text,text,jsonb);
drop function atum.bot_panel_link_attempt(text,text,bigint);
drop function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text);
drop function atum.matrix_bot_panel_status(uuid,uuid);
drop function atum.redeem_app_launch_code(uuid,text,uuid,text);
drop function atum.app_launch_declaration(uuid);

alter function atum.matrix_issue_app_launch_code_for_version_pre_0400(uuid,uuid,uuid,text,integer,text,text,text)
  rename to matrix_issue_app_launch_code_for_version;
alter function atum.redeem_app_launch_code_pre_0400(uuid,text,uuid,text)
  rename to redeem_app_launch_code;
alter function atum.app_launch_declaration_pre_0400(uuid)
  rename to app_launch_declaration;
-- 0400 revoked service_role on the saved originals; renaming alone cannot
-- restore these grants. Other original ACLs and function attributes survive.
grant execute on function atum.matrix_issue_app_launch_code_for_version(uuid,uuid,uuid,text,integer,text,text,text),
  atum.redeem_app_launch_code(uuid,text,uuid,text), atum.app_launch_declaration(uuid) to service_role;

-- Exact predecessor body from 0266, the last pre-0400 replacement. Keep the
-- existing trigger and its original identity/ACLs.
create or replace function atum_private.guard_connected_app_launch()
returns trigger language plpgsql security definer set search_path='' as $$
declare connection jsonb;
begin
  if new.principal is not null and new.link_state='shadow' and new.guest_consent_at is not null then
    if not atum_private.app_bot_guest_authority_is_current(new.principal,new.app_id,new.app_version_id,
      new.installation_id,new.pairwise_subject,new.guest_consent_at) then
      raise exception 'app_launch_not_linked' using errcode='42501';
    end if;
    return new;
  end if;
  connection:=atum_private.app_connection_state_owned(new.user_id,new.principal,new.app_id);
  if (new.principal is not null or exists(select 1 from atum.apps app
      where app.id=new.app_id and app.connection_required)) and (
    connection->>'state' is distinct from 'linked'
    or connection->>'readiness' is distinct from 'ready'
    or connection->>'available' is distinct from 'true'
    or connection->>'installation_id' is distinct from new.installation_id::text
    or connection->>'link_epoch' is distinct from new.link_epoch::text
  ) then raise exception 'app_launch_not_linked' using errcode='42501'; end if;
  return new;
end $$;

alter table atum.app_launch_codes
  drop constraint bot_panel_subject_shape,
  drop column bot_subject,
  alter column installation_id set not null,
  alter column pairwise_subject set not null;
alter table atum.app_launch_endpoints
  drop column launch_profile, drop column approved_audience, drop column embed_host;
drop table atum_private.bot_panel_attempts;
drop table atum_private.bot_panel_bindings;
notify pgrst, 'reload schema';
commit;
