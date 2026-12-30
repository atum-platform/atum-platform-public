-- Rollback for 0601_guest_outbound_readiness.sql.
begin;
set local lock_timeout = '5s';

do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_gateway_billing') then
    drop policy if exists atum_gateway_billing_select on atum_private.guest_events;
    drop policy if exists atum_gateway_billing_insert on atum_private.guest_events;
    drop policy if exists atum_gateway_billing_update on atum_private.guest_events;
    revoke select, insert, update on table atum_private.guest_events from atum_gateway_billing;

    drop policy if exists atum_gateway_billing_select on atum_private.guest_declines;
    drop policy if exists atum_gateway_billing_insert on atum_private.guest_declines;
    revoke select, insert on table atum_private.guest_declines from atum_gateway_billing;

    drop policy if exists atum_gateway_billing_select on atum_private.guest_key_months;
    drop policy if exists atum_gateway_billing_insert on atum_private.guest_key_months;
    revoke select, insert on table atum_private.guest_key_months from atum_gateway_billing;
  end if;
end $$;

drop function atum.guest_contact_lock_for_turn(uuid, uuid, text, text);
drop function atum.matrix_agent_owner_attribution(uuid, text[]);
drop function atum.guest_intro_context(uuid, uuid, text);
drop function atum.guest_contact_bind_intro(uuid, uuid, text, text, bigint);
drop function atum.guest_contact_record_intro(uuid, uuid, uuid, text);

alter table atum_private.guest_contacts
  drop constraint guest_contacts_intro_pair,
  drop column intro_event,
  drop column intro_sent_at;

drop function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint);
alter function atum.guest_pre_0601_host_account(uuid, uuid, text, uuid, uuid, bigint) rename to agent_runtime_host_account;
revoke all on function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) from public, anon, authenticated;
grant execute on function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) to service_role;
do $$ begin
  if exists(select 1 from pg_roles where rolname = 'atum_host_bridge') then
    execute 'grant execute on function atum.agent_runtime_host_account(uuid, uuid, text, uuid, uuid, bigint) to atum_host_bridge';
  end if;
end $$;

drop function atum_private.guest_owner_display_name(uuid, text);

notify pgrst, 'reload schema';
commit;
