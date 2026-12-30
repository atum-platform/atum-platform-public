-- Operator-only, atomic provisioning/rotation. Render with bridge-password.py --login billing.
-- Only a client-side SCRAM verifier enters SQL; apply with supabase db query --linked -f.
-- Direct SQL in usage_billing.py requires these table ACLs and role-scoped RLS policies.
-- No dependency on service_role, ledger_service, ledger_operator, or held migrations.
begin;
do $$
declare
  billing_verifier text := '__BILLING_VERIFIER__';
  signature text;
  f regprocedure;
  wanted text[] := array[
    'atum_private.hermes_wallet_lock(uuid)',
    'atum_private.video_consent_current(uuid)',
    'atum_private.video_funding_current(uuid)',
    'atum_private.host_media_allowed(uuid,uuid,text,uuid,uuid,bigint)',
    'ledger.release(uuid,text)',
    'ledger.charge(uuid,bigint,text,text,text)',
    'ledger.hold(uuid,bigint,text,text)',
    'ledger.settle_purchase(uuid,uuid,text,text)',
    'atum.hermes_wallet_notice(text,boolean)',
    'atum_private.hermes_renew_seat(text,uuid,integer,bigint)',
    'atum.company_wallet_fund_from_member(uuid,uuid,jsonb)',
    'atum.agent_hire_renew(uuid,uuid,uuid)',
    'atum_private.hermes_due_seats(text)',
    'atum_private.hermes_seat_shortfall(text,uuid)',
    'atum_private.hermes_provision_notice(uuid,uuid,boolean)',
    'atum.guest_usage_ceiling(uuid,uuid,uuid,text)',
    'atum.guest_contact_lock_for_turn(uuid,uuid,text,text)',
    'atum.audience_scope_compile(uuid,uuid,text,text,text,text,bigint,text,text)',
    'atum.audience_turn_check(uuid,uuid,uuid,bigint,text)',
    'atum.audience_turn_running(uuid,uuid,uuid,bigint,text)',
    'atum.audience_turn_complete(uuid,uuid,uuid,bigint,text,jsonb)',
    'atum.audience_delivery_list(uuid,uuid,uuid,bigint,text)',
    'atum.audience_delivery_claim(uuid,uuid,uuid,bigint,text,uuid)',
    'atum.audience_reply_pending(uuid,uuid,bigint)',
    'atum.peer_bot_room_classify(uuid,uuid,text)',
    'atum.peer_bot_turn_admit(uuid,uuid,text,text,text)',
    'atum.peer_bot_turn_check(uuid,uuid,text,text,bigint)',
    'atum.peer_bot_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb,text,boolean)',
    'atum.stranger_usage_ceiling(uuid,uuid,text)',
    'atum.stranger_turn_admit(uuid,uuid,text,text,text)',
    'atum.stranger_turn_check(uuid,uuid,text,text,bigint)',
    'atum.stranger_turn_complete(uuid,uuid,text,text,bigint,text,text,jsonb)',
    'atum_private.s2_company_turn_expire_one()',
    'atum.company_pilot_key_ready(uuid,uuid)',
    'atum.company_usage_ceiling(uuid,uuid)',
    'atum.company_key_recovery_name(uuid,uuid)',
    'atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)',
    'atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)' ];
  allowed oid[] := '{}';
begin
  if billing_verifier !~ '^SCRAM-SHA-256\$4096:[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=:[A-Za-z0-9+/]{43}=$' then
    raise exception 'BILLING_PW client verifier missing or invalid; render with bridge-password.py --login billing';
  end if;
  if not exists (select 1 from pg_roles where rolname='atum_gateway_billing') then
    create role atum_gateway_billing login noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls connection limit 10;
  end if;
  if exists (select 1 from pg_roles where rolname='atum_gateway_billing'
      and (rolsuper or rolinherit or rolcreatedb or rolcreaterole or rolreplication or rolbypassrls))
     or exists (select 1 from pg_auth_members where member='atum_gateway_billing'::regrole) then
    raise exception 'unsafe billing role attributes or memberships';
  end if;
  alter role atum_gateway_billing login connection limit 10;
  execute format('alter role atum_gateway_billing password %L', billing_verifier);
  grant usage on schema atum, atum_private, ledger to atum_gateway_billing;
  if to_regprocedure('atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text)') is not null then
    wanted := array_append(wanted,'atum_private.hermes_runtime_enrollment_allowed(uuid,uuid,text)');
  end if;
  if to_regprocedure('atum.company_bot_key_ready(uuid,uuid)') is not null then
    wanted := array_append(wanted,'atum.company_bot_key_ready(uuid,uuid)');
  end if;
  foreach signature in array wanted loop
    f := to_regprocedure(signature);
    if f is null then raise exception 'missing billing function: %', signature; end if;
    if not (select prosecdef from pg_proc where oid=f) then raise exception 'not security definer: %', f; end if;
    if not coalesce((select proconfig @> array['search_path=pg_catalog, pg_temp'] from pg_proc where oid=f),false) then
      raise exception 'unsafe search_path: %', f;
    end if;
    execute format('grant execute on function %s to atum_gateway_billing',f);
    allowed := array_append(allowed,f::oid);
  end loop;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace,
      lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
      where p.oid=any(allowed) and a.grantee=0 and a.privilege_type='EXECUTE') then
    raise exception 'PUBLIC executable billing function';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where n.nspname in ('atum','atum_private','ledger')
      and has_function_privilege('atum_gateway_billing',p.oid,'execute') and not(p.oid=any(allowed))) then
    raise exception 'unexpected executable function for atum_gateway_billing: %',
      (select string_agg(p.oid::regprocedure::text, ', ') from pg_proc p join pg_namespace n on n.oid=p.pronamespace
       where n.nspname in ('atum','atum_private','ledger')
       and has_function_privilege('atum_gateway_billing',p.oid,'execute') and not(p.oid=any(allowed)));
  end if;
end $$;
grant select, insert, update on table atum_private.chat_key_policy_attestations to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.chat_key_policy_attestations;
create policy atum_gateway_billing_select on atum_private.chat_key_policy_attestations for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.chat_key_policy_attestations;
create policy atum_gateway_billing_insert on atum_private.chat_key_policy_attestations for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_update on atum_private.chat_key_policy_attestations;
create policy atum_gateway_billing_update on atum_private.chat_key_policy_attestations for update to atum_gateway_billing using (true) with check (true);
grant select, insert, update on table atum_private.hermes_usage_keys to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_usage_keys;
create policy atum_gateway_billing_select on atum_private.hermes_usage_keys for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_usage_keys;
create policy atum_gateway_billing_insert on atum_private.hermes_usage_keys for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_update on atum_private.hermes_usage_keys;
create policy atum_gateway_billing_update on atum_private.hermes_usage_keys for update to atum_gateway_billing using (true) with check (true);
grant select, insert, update on table atum_private.hermes_cap_outbox to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_cap_outbox;
create policy atum_gateway_billing_select on atum_private.hermes_cap_outbox for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_cap_outbox;
create policy atum_gateway_billing_insert on atum_private.hermes_cap_outbox for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_update on atum_private.hermes_cap_outbox;
create policy atum_gateway_billing_update on atum_private.hermes_cap_outbox for update to atum_gateway_billing using (true) with check (true);
grant select, insert on table atum_private.hermes_payer_stops to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_payer_stops;
create policy atum_gateway_billing_select on atum_private.hermes_payer_stops for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_payer_stops;
create policy atum_gateway_billing_insert on atum_private.hermes_payer_stops for insert to atum_gateway_billing with check (true);
grant select, insert on table atum_private.usage_overruns to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.usage_overruns;
create policy atum_gateway_billing_select on atum_private.usage_overruns for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.usage_overruns;
create policy atum_gateway_billing_insert on atum_private.usage_overruns for insert to atum_gateway_billing with check (true);
grant select on table atum_private.agent_runtime to atum_gateway_billing;
-- usage_billing.py and billing-smoke.sh join atum.principals (id, kind) to tell company payers from people.
grant select (id, kind) on table atum.principals to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum.principals;
create policy atum_gateway_billing_select on atum.principals for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_select on atum_private.agent_runtime;
create policy atum_gateway_billing_select on atum_private.agent_runtime for select to atum_gateway_billing using (true);
grant select, insert on table atum_private.hermes_usage_receipts to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_usage_receipts;
create policy atum_gateway_billing_select on atum_private.hermes_usage_receipts for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_usage_receipts;
create policy atum_gateway_billing_insert on atum_private.hermes_usage_receipts for insert to atum_gateway_billing with check (true);
grant select, insert, delete on table atum_private.hermes_key_writes to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_key_writes;
create policy atum_gateway_billing_select on atum_private.hermes_key_writes for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_key_writes;
create policy atum_gateway_billing_insert on atum_private.hermes_key_writes for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_delete on atum_private.hermes_key_writes;
create policy atum_gateway_billing_delete on atum_private.hermes_key_writes for delete to atum_gateway_billing using (true);
grant select, insert on table atum_private.hermes_provision_writes to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_provision_writes;
create policy atum_gateway_billing_select on atum_private.hermes_provision_writes for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_provision_writes;
create policy atum_gateway_billing_insert on atum_private.hermes_provision_writes for insert to atum_gateway_billing with check (true);
grant select, insert on table atum_private.hermes_consumer_holds to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_consumer_holds;
create policy atum_gateway_billing_select on atum_private.hermes_consumer_holds for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_consumer_holds;
create policy atum_gateway_billing_insert on atum_private.hermes_consumer_holds for insert to atum_gateway_billing with check (true);
grant select, insert, update on table atum_private.hermes_gateway_refills to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_gateway_refills;
create policy atum_gateway_billing_select on atum_private.hermes_gateway_refills for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_gateway_refills;
create policy atum_gateway_billing_insert on atum_private.hermes_gateway_refills for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_update on atum_private.hermes_gateway_refills;
create policy atum_gateway_billing_update on atum_private.hermes_gateway_refills for update to atum_gateway_billing using (true) with check (true);
grant select, insert on table atum_private.hermes_billing_pages to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.hermes_billing_pages;
create policy atum_gateway_billing_select on atum_private.hermes_billing_pages for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.hermes_billing_pages;
create policy atum_gateway_billing_insert on atum_private.hermes_billing_pages for insert to atum_gateway_billing with check (true);
grant select on table atum_private.guest_contacts to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.guest_contacts;
create policy atum_gateway_billing_select on atum_private.guest_contacts for select to atum_gateway_billing using (true);
grant select, insert, update on table atum_private.guest_events to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.guest_events;
create policy atum_gateway_billing_select on atum_private.guest_events for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.guest_events;
create policy atum_gateway_billing_insert on atum_private.guest_events for insert to atum_gateway_billing with check (true);
drop policy if exists atum_gateway_billing_update on atum_private.guest_events;
create policy atum_gateway_billing_update on atum_private.guest_events for update to atum_gateway_billing using (true) with check (true);
grant select, insert on table atum_private.guest_declines to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.guest_declines;
create policy atum_gateway_billing_select on atum_private.guest_declines for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.guest_declines;
create policy atum_gateway_billing_insert on atum_private.guest_declines for insert to atum_gateway_billing with check (true);
grant select, insert on table atum_private.guest_key_months to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.guest_key_months;
create policy atum_gateway_billing_select on atum_private.guest_key_months for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.guest_key_months;
create policy atum_gateway_billing_insert on atum_private.guest_key_months for insert to atum_gateway_billing with check (true);
grant select on table atum_private.agent_public_access to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.agent_public_access;
create policy atum_gateway_billing_select on atum_private.agent_public_access for select to atum_gateway_billing using (true);
grant select, insert on table atum_private.stranger_key_months to atum_gateway_billing;
drop policy if exists atum_gateway_billing_select on atum_private.stranger_key_months;
create policy atum_gateway_billing_select on atum_private.stranger_key_months for select to atum_gateway_billing using (true);
drop policy if exists atum_gateway_billing_insert on atum_private.stranger_key_months;
create policy atum_gateway_billing_insert on atum_private.stranger_key_months for insert to atum_gateway_billing with check (true);
-- Existing out-of-band object grants must be investigated before rotation.
do $$
declare
  r record;
  privilege text;
  allowed text[] := array[
    'atum_private.chat_key_policy_attestations:SELECT','atum_private.chat_key_policy_attestations:INSERT','atum_private.chat_key_policy_attestations:UPDATE',
    'atum_private.agent_public_access:SELECT',
    'atum_private.stranger_key_months:SELECT',
    'atum_private.stranger_key_months:INSERT',
    'atum_private.guest_contacts:SELECT',
    'atum_private.guest_events:SELECT',
    'atum_private.guest_events:INSERT',
    'atum_private.guest_events:UPDATE',
    'atum_private.guest_declines:SELECT',
    'atum_private.guest_declines:INSERT',
    'atum_private.guest_key_months:SELECT',
    'atum_private.guest_key_months:INSERT',
    'atum_private.hermes_usage_keys:SELECT',
    'atum_private.hermes_usage_keys:INSERT',
    'atum_private.hermes_usage_keys:UPDATE',
    'atum_private.hermes_cap_outbox:SELECT',
    'atum_private.hermes_cap_outbox:INSERT',
    'atum_private.hermes_cap_outbox:UPDATE',
    'atum_private.hermes_payer_stops:SELECT',
    'atum_private.hermes_payer_stops:INSERT',
    'atum_private.usage_overruns:SELECT',
    'atum_private.usage_overruns:INSERT',
    'atum_private.agent_runtime:SELECT',
    'atum_private.hermes_usage_receipts:SELECT',
    'atum_private.hermes_usage_receipts:INSERT',
    'atum_private.hermes_key_writes:SELECT',
    'atum_private.hermes_key_writes:INSERT',
    'atum_private.hermes_key_writes:DELETE',
    'atum_private.hermes_provision_writes:SELECT',
    'atum_private.hermes_provision_writes:INSERT',
    'atum_private.hermes_consumer_holds:SELECT',
    'atum_private.hermes_consumer_holds:INSERT',
    'atum_private.hermes_gateway_refills:SELECT',
    'atum_private.hermes_gateway_refills:INSERT',
    'atum_private.hermes_gateway_refills:UPDATE',
    'atum_private.hermes_billing_pages:SELECT',
    'atum_private.hermes_billing_pages:INSERT'];
begin
  if exists (select 1 from pg_namespace where nspname in ('atum','atum_private','ledger')
      and has_schema_privilege('atum_gateway_billing',oid,'CREATE')) then
    raise exception 'unexpected schema CREATE for atum_gateway_billing';
  end if;
  for r in select c.oid,n.nspname||'.'||c.relname as name,c.relkind
      from pg_class c join pg_namespace n on n.oid=c.relnamespace
      where n.nspname in ('atum','atum_private','ledger')
      and c.relkind in ('r','p','v','m','f','S') loop
    if r.relkind='S' then
      if has_sequence_privilege('atum_gateway_billing',r.oid,'USAGE,SELECT,UPDATE') then
        raise exception 'unexpected sequence privilege: %',r.name;
      end if;
    else
      foreach privilege in array array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'] loop
        if r.name = 'atum.principals' and privilege = 'SELECT' then
          if has_table_privilege('atum_gateway_billing',r.oid,'SELECT')
              or exists (
                select 1 from pg_attribute a
                where a.attrelid = r.oid and a.attnum > 0 and not a.attisdropped
                  and a.attname not in ('id','kind')
                  and has_column_privilege('atum_gateway_billing',r.oid,a.attname,'SELECT')
              ) then
            raise exception 'unexpected table privilege: % %',r.name,privilege;
          end if;
        elsif (has_table_privilege('atum_gateway_billing',r.oid,privilege)
            or (privilege in ('SELECT','INSERT','UPDATE','REFERENCES')
              and has_any_column_privilege('atum_gateway_billing',r.oid,privilege)))
            and not (r.name||':'||privilege=any(allowed)) then
          raise exception 'unexpected table privilege: % %',r.name,privilege;
        end if;
      end loop;
    end if;
  end loop;
end $$;
commit;
