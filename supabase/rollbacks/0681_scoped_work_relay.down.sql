begin;
set local lock_timeout = '5s';
-- Never discard the audit trail or invent a ledger hold during rollback.
do $check$
begin
  if exists (select 1 from atum_private.company_turns where admitted and ceiling = 0) then
    raise exception 'work-only settlement history requires a forward migration';
  end if;
end $check$;
drop function atum.scoped_work_reserve(text,text,text,jsonb,jsonb);
alter table atum_private.company_turns
  drop constraint scoped_turn_funding,
  add constraint company_turns_ceiling_check check (ceiling between 1 and 9007199254740991),
  add check (admitted = (hold is not null and funding_reservation is not null and ceiling is not null
    and policy_revision is not null and expires_at is not null));
-- Reuse the existing binding, settlement and readiness functions. Each edit
-- needs exactly one matching predecessor, including during rollback.
do $patch$
declare
  row record;
  definition text;
begin
  for row in select * from (values
    ('atum_private.company_s2_binding(uuid,boolean)',
      $before$select * into e from atum_private.cloud_enrollments where owner=r.owner and agent=r.agent$before$,
      $after$-- Membership removal takes the membership before it retires the pair and enrollment.
  -- Take that lock first on the member path, including reads through the host snapshot.
  -- The binding below still checks the pair, actual member, role and admission epoch.
  if c.kind='member' then
    perform 1 from atum_private.company_memberships
      where company=c.company and member=c.member and state='active' for share;
    if not found then raise exception 'matrix_denied'; end if;
  end if;
  select * into e from atum_private.cloud_enrollments where owner=r.owner and agent=r.agent$after$),
    ('atum_private.company_turn_finish(uuid)',
      $before$v_result := ledger.settle_usage(r.hold, v_total, v_key);$before$,
      $after$if r.ceiling = 0 and r.hold is null and v_total = 0 then
    v_result := jsonb_build_object('charged',0,'released',0);
  else
    v_result := ledger.settle_usage(r.hold, v_total, v_key);
  end if;$after$),
    ('atum_private.company_base_mac_status_json(uuid,atum_private.company_base_macs,integer)',
      $before$v_ready := (p_row.state = 'active' and not v_expired and v_heartbeat_fresh);$before$,
      $after$v_ready := (p_row.state = 'active' and not v_expired and v_heartbeat_fresh
    and atum_private.scoped_work_source(p_row) is not null);$after$),
    ('atum.company_owner_dm_onboarding_claim(text,integer,integer,uuid,uuid)',
      $before$execute 'select exists (select 1 from atum_private.company_base_macs where company_id = $1 and state = ''active'' and expires_at > pg_catalog.clock_timestamp())'
        into v_base_mac_ready using i.company_id;$before$,
      $after$v_base_mac_ready := atum_private.scoped_work_dm_ready(i.company_id, i.target_owner_principal);$after$),
    ('atum.company_owner_dm_onboarding_status(uuid,uuid)',
      $before$execute 'select exists (select 1 from atum_private.company_base_macs where company_id = $1 and state = ''active'' and expires_at > pg_catalog.clock_timestamp())'
      into v_base_mac_ready using p_company;$before$,
      $after$v_base_mac_ready := atum_private.scoped_work_dm_ready(p_company, p_actor);$after$)
  ) as edits(signature,replacement,original)
  loop
    definition := pg_catalog.pg_get_functiondef(row.signature::regprocedure);
    if pg_catalog.array_length(pg_catalog.string_to_array(definition,row.original),1) <> 2 then
      raise exception 'unexpected definition: %', row.signature;
    end if;
    execute pg_catalog.replace(definition,row.original,row.replacement);
  end loop;
end $patch$;
drop function atum.scoped_work_route(text,text,text,text,uuid,text,text);
drop trigger work_base_selected on atum_private.company_base_macs;
drop function atum_private.work_base_selected();
drop function atum_private.scoped_work_dm_ready(uuid,uuid);
drop function atum_private.scoped_work_source(atum_private.company_base_macs,text);
drop trigger work_base_liveness on atum_private.work_device_liveness;
drop function atum_private.work_base_liveness();
alter table atum_private.company_base_mac_grants drop constraint scoped_work_target, drop column work_thread, drop column work_run;
commit;
