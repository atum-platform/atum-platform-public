-- Destructive rollback is allowed only before any email-bound invitation has
-- been accepted. Otherwise preserve the forward schema and deploy a new repair.
begin;

do $$ begin
  if exists(select 1 from atum_private.company_invite_links where binding_kind='email') then
    raise exception '0367 rollback refused: email-bound invitation evidence exists';
  end if;
end $$;

drop function if exists atum.company_email_invitation_claim(uuid,text,uuid,jsonb);
drop function if exists atum.company_email_invitation_create(uuid,uuid,uuid,bytea,integer,text,uuid,text,bytea,bytea,text);
drop function if exists atum.company_email_invitation_authorize(uuid,uuid);
drop function if exists atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text);
drop function if exists atum_private.company_invite_link_admit(uuid,uuid,text,boolean);
alter function atum.company_invite_link_command_pre_0367(uuid,text,uuid,uuid,uuid,jsonb,text)
  rename to company_invite_link_command;
revoke all on function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)
  from public,anon,authenticated;
grant execute on function atum.company_invite_link_command(uuid,text,uuid,uuid,uuid,jsonb,text)
  to service_role;

drop table atum_private.company_email_invitation_outbox;
drop table atum_private.company_email_claim_requests;
drop table atum_private.company_email_invitation_requests;
drop index atum_private.company_invite_links_email_claim;
drop index atum_private.company_invite_links_one_pending_email;
alter table atum_private.company_invite_links
  drop constraint company_invite_links_email_binding,
  drop column terminal_at,
  drop column claimed_at,
  drop column claimed_by,
  drop column fingerprint_key_version,
  drop column email_fingerprint,
  drop column binding_kind;

commit;
