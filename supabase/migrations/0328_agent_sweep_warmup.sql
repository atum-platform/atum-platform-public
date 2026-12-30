-- 0328: first-48-hour warm-up cadence for the built-in follow-up sweep.
--
-- Anchor: `atum.assistants.created_at`. It is the one durable timestamp written in the same
-- transaction that makes a personal assistant definition available; the platform has no universal
-- first-run-completed timestamp. `warmup_cutover_at` is persisted below. Existing agents keep a
-- NULL anchor, so applying this migration never starts a warm-up for them.
--
-- Wire compatibility: `atum.agent-sweep/1` remains byte-shaped as frozen by spec/agent-sweep/v1.
-- A runtime that sends `atum.agent-sweep/1.1` receives server-derived `occurrenceKind`,
-- `effectiveDueAt`, and (for a nudge) `warmupNudgeIndex`. A v1 runtime continues normal sweeps and
-- cannot claim a nudge it does not understand.
--
-- Warm-up schedule: +5, +15, +35, +60 minutes. If a due instant is outside [08:00,21:00) in the
-- owner's IANA zone, it moves to the next 08:00 and later nudges retain their 10/20/25-minute gaps.
-- A nudge can never be claimed at or after anchor+48h: a late owner zone, a re-enablement and a
-- device that was offline past the window retire the remaining index instead of firing a stale
-- nudge. The extra day-one/day-two normal sweeps already fall back to the 0316 boundary scheduler
-- at anchor+48h through `agent_sweep_effective_limits`/`agent_sweep_next_normal_due`.
-- A nudge claim holder can `release` an unusable claim: the first two releases retry the same index
-- after a short backoff, and a later release records a terminal `none` so the index cannot loop.
-- Normal sweeps then use one hour through anchor+24h, linearly taper to two hours at anchor+48h,
-- and use the exact 0316 boundary scheduler thereafter. Source/model caps scale with that interval.
--
-- Rollback: supabase/rollbacks/0328_agent_sweep_warmup.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.agent_sweep_state') is null
    or to_regclass('atum_private.agent_sweep_policy') is null
    or to_regprocedure('atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)') is null
    or to_regprocedure('atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean)') is null
  then raise exception '0328 refused: apply 0316 first'; end if;
  if exists(select 1 from information_schema.columns where table_schema='atum_private'
      and table_name='agent_sweep_state' and column_name='warmup_anchor_at')
  then raise exception '0328 refused: already applied or partial 0328 state'; end if;
end
$guard$;

alter table atum_private.agent_sweep_policy
  drop constraint agent_sweep_policy_version_check,
  add column warmup_cutover_at timestamptz not null default transaction_timestamp(),
  add column warmup_offsets_ms integer[] not null default array[300000,900000,2100000,3600000],
  add column warmup_active_compute_seconds integer not null default 1800,
  add column warmup_release_limit smallint not null default 2,
  add column warmup_release_backoff_ms integer not null default 120000,
  add constraint agent_sweep_policy_warmup_offsets_check check(
    warmup_offsets_ms=array[300000,900000,2100000,3600000]),
  add constraint agent_sweep_policy_warmup_compute_check check(warmup_active_compute_seconds=1800),
  add constraint agent_sweep_policy_warmup_release_check check(
    warmup_release_limit=2 and warmup_release_backoff_ms between 30000 and 600000);

update atum_private.agent_sweep_policy set version=2,
  definition_digest='5ebb4fd5b0da231665b54b23006bd163be8c579fb76e854c7c430d77bf0c5769',
  policy_digest=encode(extensions.digest(convert_to(
    'atum.agent-sweep/1.1|08-21|7200000|300000,900000,2100000,3600000|1800|2|120000|24,16|12,8|2','utf8'),
    'sha256'),'hex'),updated_at=clock_timestamp()
where singleton;
alter table atum_private.agent_sweep_policy
  add constraint agent_sweep_policy_version_check check(version=2);

alter table atum_private.agent_sweep_state
  add column warmup_anchor_at timestamptz,
  add column warmup_next_index smallint,
  add column warmup_next_due_at timestamptz,
  add column warmup_release_count smallint not null default 0,
  add constraint agent_sweep_state_warmup_shape_check check(
    (warmup_anchor_at is null and warmup_next_index is null and warmup_next_due_at is null)
    or (warmup_anchor_at is not null and warmup_next_index between 1 and 4 and warmup_next_due_at is not null)
    or (warmup_anchor_at is not null and warmup_next_index=5 and warmup_next_due_at is null)),
  add constraint agent_sweep_state_warmup_release_check check(warmup_release_count between 0 and 2);

-- 0316's column and aggregate checks were deliberately fixed to its baseline. The warm-up peak is
-- exactly double for source/model work; offers remain fixed at two because nudges are exempt rather
-- than widening the ordinary offer budget.
do $caps$
declare c record;
begin
  for c in select conname from pg_constraint
    where conrelid='atum_private.agent_sweep_state'::regclass and contype='c'
      and (pg_get_constraintdef(oid) like '%checks_held%'
        or pg_get_constraintdef(oid) like '%checks_used%'
        or pg_get_constraintdef(oid) like '%models_held%'
        or pg_get_constraintdef(oid) like '%models_used%')
  loop execute format('alter table atum_private.agent_sweep_state drop constraint %I',c.conname); end loop;
end
$caps$;
alter table atum_private.agent_sweep_state
  add constraint agent_sweep_state_checks_held_warmup_check check(checks_held between 0 and 24),
  add constraint agent_sweep_state_checks_used_warmup_check check(checks_used between 0 and 24),
  add constraint agent_sweep_state_models_held_warmup_check check(models_held between 0 and 16),
  add constraint agent_sweep_state_models_used_warmup_check check(models_used between 0 and 16),
  add constraint agent_sweep_state_checks_total_warmup_check check(checks_held+checks_used<=24),
  add constraint agent_sweep_state_models_total_warmup_check check(models_held+models_used<=16);

alter table atum_private.cloud_occurrences
  drop constraint cloud_occurrences_kind_check,
  drop constraint cloud_occurrences_sweep_identity_check,
  drop constraint cloud_occurrences_scheduled_namespace_check,
  drop constraint cloud_occurrences_sweep_policy_version_check,
  drop constraint cloud_occurrences_sweep_result_check,
  drop constraint cloud_occurrences_skip_reason_check,
  add column sweep_protocol_profile text,
  add column sweep_warmup_index smallint,
  add column sweep_release_result jsonb,
  add constraint cloud_occurrences_kind_check check(kind in ('scheduled','followup_sweep','warmup_nudge')),
  add constraint cloud_occurrences_sweep_identity_check check(
    (kind in ('followup_sweep','warmup_nudge'))=(schedule_id='sys_followup_sweep_v1' and execution_home is not null)),
  add constraint cloud_occurrences_scheduled_namespace_check check(
    kind in ('followup_sweep','warmup_nudge') or schedule_id not like 'sys\_%' escape '\'),
  add constraint cloud_occurrences_sweep_policy_version_check check(sweep_policy_version in (1,2));
update atum_private.cloud_occurrences set sweep_protocol_profile='atum.agent-sweep/1'
  where kind='followup_sweep';
alter table atum_private.cloud_occurrences
  add constraint cloud_occurrences_sweep_protocol_check check(
    (kind not in ('followup_sweep','warmup_nudge') and sweep_protocol_profile is null)
    or (kind in ('followup_sweep','warmup_nudge') and sweep_protocol_profile in ('atum.agent-sweep/1','atum.agent-sweep/1.1'))),
  add constraint cloud_occurrences_warmup_index_check check(
    (kind='warmup_nudge')=(sweep_warmup_index between 1 and 4)),
  add constraint cloud_occurrences_skip_reason_check check(
    skip_reason in ('missed','unfunded','capacity_unavailable','stopped','revoked','access_ended','released')),
  add constraint cloud_occurrences_sweep_release_check check(
    sweep_release_result is null or kind='warmup_nudge'),
  add constraint cloud_occurrences_sweep_result_check check(
    kind not in ('followup_sweep','warmup_nudge') or
    (sweep_settings_revision is not null and sweep_policy_version in (1,2)
      and sweep_claim_request is not null and sweep_claim_fingerprint is not null
      and (state not in ('completed','skipped') or state='skipped' or
        sweep_result_fingerprint is not null and sweep_settlement_request_hash is not null
        and sweep_terminal_disposition is not null and sweep_receipt_id is not null
        and sweep_settlement_result is not null)));

create function atum_private.agent_sweep_occurrence_profile() returns trigger
language plpgsql set search_path=pg_catalog,pg_temp as $$
begin
  if new.kind in ('followup_sweep','warmup_nudge') and new.sweep_protocol_profile is null then
    new.sweep_protocol_profile:='atum.agent-sweep/1';
  end if;
  return new;
end $$;
create trigger agent_sweep_occurrence_profile before insert on atum_private.cloud_occurrences
  for each row execute function atum_private.agent_sweep_occurrence_profile();

drop index atum_private.cloud_occurrences_live_sweep_per_agent;
drop index atum_private.cloud_occurrences_sweep_claim_request;
create unique index cloud_occurrences_live_sweep_per_agent
  on atum_private.cloud_occurrences(agent)
  where kind in ('followup_sweep','warmup_nudge') and state in ('claimed','dispatched');
create unique index cloud_occurrences_sweep_claim_request
  on atum_private.cloud_occurrences(agent,sweep_claim_request)
  where kind in ('followup_sweep','warmup_nudge');
create unique index cloud_occurrences_warmup_offer_once
  on atum_private.cloud_occurrences(agent,sweep_warmup_index)
  where kind='warmup_nudge' and state='completed' and sweep_terminal_disposition='offer';

alter table atum_private.cloud_occurrences drop constraint cloud_occurrences_delivery_record_check;
alter table atum_private.cloud_occurrences add constraint cloud_occurrences_delivery_record_check check (
  (delivery_disposition is null and delivery_queue_seq is null and delivery_home_generation is null)
  or (delivery_disposition is not null
    and kind in ('followup_sweep','warmup_nudge') and execution_home='mac' and delivery_disposition='silent'
    and delivery_queue_seq is null and delivery_home_generation is null
    and state='completed' and outcome='answered' and published_event is null)
  or (delivery_disposition is not null and delivery_queue_seq is not null and delivery_home_generation is not null
    and state='completed' and transaction_id is not null
    and (delivery_disposition<>'silent' or (outcome='answered' and published_event is null)))
);

create function atum_private.agent_sweep_local_window(p_due timestamptz,p_zone text,p_start integer,p_end integer)
returns timestamptz language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare v_local timestamp; v_day date; v_hour integer;
begin
  -- Owner-zone reporting owns validation. A legacy/repair row with an invalid zone must not make
  -- assistant creation or an unrelated zone update fail; keep the nominal instant until repaired.
  if p_zone is null or not exists(select 1 from pg_timezone_names where name=p_zone) then return p_due; end if;
  v_local:=p_due at time zone p_zone; v_day:=v_local::date; v_hour:=extract(hour from v_local);
  if v_hour<p_start then return (v_day::timestamp+make_interval(hours=>p_start)) at time zone p_zone; end if;
  if v_hour>=p_end then return ((v_day+1)::timestamp+make_interval(hours=>p_start)) at time zone p_zone; end if;
  return p_due;
end $$;

create function atum_private.agent_sweep_warmup_setting_change() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o record; v_normal_due timestamptz:=new.next_due_at; v_zone text;
begin
  if old.enabled is not distinct from new.enabled or new.warmup_anchor_at is null then return new; end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=new.owner;
  if not new.enabled then
    for o in select id,state from atum_private.cloud_occurrences
      where agent=new.agent and kind='warmup_nudge' and state in ('claimed','dispatched') for update
    loop
      if o.state='claimed' then
        perform atum_private.agent_sweep_cancel_claim_v11(o.id,'disabled',clock_timestamp()+interval '10 minutes');
      else
        update atum_private.cloud_occurrences set expires_at=least(expires_at,clock_timestamp()) where id=o.id;
        perform atum_private.agent_sweep_recover_expired(new.agent);
        update atum_private.agent_sweep_state set next_due_at=v_normal_due,
          warmup_next_due_at=atum_private.agent_sweep_local_window(
            clock_timestamp()+interval '10 minutes',coalesce(v_zone,'UTC'),8,21),updated_at=clock_timestamp()
          where agent=new.agent;
      end if;
    end loop;
    for o in select id from atum_private.cloud_occurrences
      where agent=new.agent and kind='warmup_nudge' and state='completed'
        and sweep_terminal_disposition='offer' and published_event is null for update
    loop perform atum_private.agent_sweep_suppress_offer(o.id,'disabled'); end loop;
  elsif new.warmup_next_index between 1 and 4 then
    if clock_timestamp()<new.warmup_anchor_at+interval '48 hours' then
      update atum_private.agent_sweep_state set warmup_next_due_at=greatest(warmup_next_due_at,
        clock_timestamp()+interval '10 minutes'),updated_at=clock_timestamp() where agent=new.agent;
    else
      -- Re-enabling a long-dormant agent must not replay a nudge whose 48-hour window has closed.
      update atum_private.agent_sweep_state set warmup_next_index=5,warmup_next_due_at=null,
        updated_at=clock_timestamp() where agent=new.agent;
    end if;
  end if;
  return new;
end $$;
create trigger agent_sweep_warmup_setting_change after update of enabled on atum_private.agent_sweep_state
  for each row execute function atum_private.agent_sweep_warmup_setting_change();

alter function atum.agent_sweep_erase(uuid,uuid) set schema atum_private;
alter function atum_private.agent_sweep_erase(uuid,uuid) rename to agent_sweep_erase_pre_0328;
create function atum.agent_sweep_erase(p_owner uuid,p_agent uuid)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o record;
begin
  if p_owner is null or p_agent is null then raise exception 'matrix_invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  for o in select id,state from atum_private.cloud_occurrences where owner=p_owner and agent=p_agent
    and kind='warmup_nudge' and state in ('claimed','dispatched') for update
  loop
    if o.state='claimed' then
      perform atum_private.agent_sweep_cancel_claim_v11(o.id,'erased',clock_timestamp()+interval '100 years');
    else
      update atum_private.cloud_occurrences set expires_at=least(expires_at,clock_timestamp()) where id=o.id;
      perform atum_private.agent_sweep_recover_expired(p_agent);
    end if;
  end loop;
  return atum_private.agent_sweep_erase_pre_0328(p_owner,p_agent);
end $$;

create function atum_private.agent_sweep_warmup_retire() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_agent uuid:=case when tg_op='DELETE' then old.principal else new.principal end;
begin
  if tg_op='DELETE' or new.status<>'active' then
    update atum_private.cloud_occurrences set state=case when state='claimed' then 'skipped' else state end,
      skip_reason=case when state='claimed' then 'revoked' else skip_reason end,
      expires_at=case when state='dispatched' then least(expires_at,clock_timestamp()) else expires_at end,
      lease_token=case when state='claimed' then null else lease_token end,updated_at=clock_timestamp()
      where agent=v_agent and kind='warmup_nudge' and state in ('claimed','dispatched');
    delete from atum_private.agent_sweep_native_authorizations where agent=v_agent
      and occurrence in (select id from atum_private.cloud_occurrences where agent=v_agent and kind='warmup_nudge');
  end if;
  return case when tg_op='DELETE' then old else new end;
end $$;
create trigger assistant_sweep_00_warmup_retire after update of status or delete on atum.assistants
  for each row execute function atum_private.agent_sweep_warmup_retire();

alter function atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean) set schema atum_private;
alter function atum_private.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean)
  rename to agent_home_authority_admit_pre_0328;
create function atum.agent_home_authority_admit(p_owner uuid,p_agent uuid,p_kind text,p_fence jsonb,
  p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_operation uuid;
begin
  result:=atum_private.agent_home_authority_admit_pre_0328(
    p_owner,p_agent,p_kind,p_fence,p_signer_key_id,p_signature_valid);
  if result->>'outcome'='accepted' or p_kind not in ('work_admission','matrix_publication')
    or result->>'reason'<>'wrong_operation' or p_fence->'operation'->>'kind'<>'job'
    or not atum_private.json_uuid(p_fence->'operation'->'id') then return result; end if;
  v_operation:=(p_fence->'operation'->>'id')::uuid;
  if not exists(select 1 from atum_private.cloud_occurrences where id=v_operation
      and owner=p_owner and agent=p_agent and kind='warmup_nudge' and state='dispatched') then return result; end if;
  return atum_private.agent_home_authority_admit_pre_0316(
    p_owner,p_agent,'checkpoint',p_fence,p_signer_key_id,p_signature_valid);
end $$;

alter function atum.cloud_controller_agent(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_agent(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent_pre_0328;
create function atum.cloud_controller_agent(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; v_occurrence uuid; v_index integer;
begin
  if p_input->>'operation'='commit' and atum_private.json_uuid(p_input->'occurrenceId') then
    v_occurrence:=(p_input->>'occurrenceId')::uuid;
    select sweep_warmup_index into v_index from atum_private.cloud_occurrences
      where id=v_occurrence and kind='warmup_nudge' for update;
    if found then
      update atum_private.cloud_occurrences set kind='followup_sweep',sweep_warmup_index=null where id=v_occurrence;
      result:=atum_private.cloud_controller_agent_pre_0328(
        p_controller,p_credential_digest,p_executor,p_input);
      update atum_private.cloud_occurrences set kind='warmup_nudge',sweep_warmup_index=v_index where id=v_occurrence;
      return result;
    end if;
  end if;
  if p_input->>'operation'='published' and atum_private.json_uuid(p_input->'outboxId')
    and exists(select 1 from atum_private.cloud_agent_outbox outbox
      join atum_private.cloud_occurrences occurrence on occurrence.id=outbox.occurrence_id
      where outbox.outbox_id=(p_input->>'outboxId')::uuid and occurrence.kind='warmup_nudge'
        and (occurrence.state<>'completed' or occurrence.sweep_terminal_disposition<>'offer'))
  then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  result:=atum_private.cloud_controller_agent_pre_0328(
    p_controller,p_credential_digest,p_executor,p_input);
  if p_input->>'operation'='outbox' then
    result:=jsonb_set(result,'{rows}',coalesce((select jsonb_agg(row_value order by ordinal)
      from jsonb_array_elements(result->'rows') with ordinality rows(row_value,ordinal)
      where not exists(select 1 from atum_private.cloud_agent_outbox outbox
        join atum_private.cloud_occurrences occurrence on occurrence.id=outbox.occurrence_id
        where outbox.outbox_id=(row_value->>'outboxId')::uuid and occurrence.kind='warmup_nudge'
          and (occurrence.state<>'completed' or occurrence.sweep_terminal_disposition<>'offer'))),'[]'::jsonb),false);
  end if;
  return result;
end $$;

alter function atum.cloud_controller_occurrence(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_occurrence(uuid,text,uuid,jsonb)
  rename to cloud_controller_occurrence_pre_0328;
create function atum.cloud_controller_occurrence(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if p_input->>'operation' in ('dispatch','complete','published')
    and atum_private.json_uuid(p_input->'occurrenceId')
    and exists(select 1 from atum_private.cloud_occurrences
      where id=(p_input->>'occurrenceId')::uuid and kind='warmup_nudge')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  return atum_private.cloud_controller_occurrence_pre_0328(
    p_controller,p_credential_digest,p_executor,p_input);
end $$;

alter function atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid) set schema atum_private;
alter function atum_private.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid)
  rename to agent_sweep_native_publication_stage_allowed_pre_0328;
create function atum.agent_sweep_native_publication_stage_allowed(
  p_owner uuid,p_agent uuid,p_occurrence uuid)
returns boolean language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select exists(select 1 from atum_private.cloud_occurrences occurrence
    where occurrence.id=p_occurrence and occurrence.owner=p_owner and occurrence.agent=p_agent
      and occurrence.kind in ('followup_sweep','warmup_nudge') and occurrence.execution_home='mac'
      and occurrence.state='dispatched')
$$;

create function atum_private.agent_sweep_hold_native_warmup_publication()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.operation_kind='job' and exists(select 1 from atum_private.cloud_occurrences occurrence
      where occurrence.id=new.operation_id and occurrence.owner=new.owner_principal
        and occurrence.agent=new.agent_principal and occurrence.kind='warmup_nudge'
        and occurrence.execution_home='mac' and occurrence.state='dispatched') then
    new.next_attempt_at:='infinity'::timestamptz;
  end if;
  return new;
end $$;
create trigger hold_native_warmup_publication before insert on atum_private.agent_home_publication_outbox
  for each row execute function atum_private.agent_sweep_hold_native_warmup_publication();

alter function atum_private.agent_sweep_suppress_offer(uuid,text)
  rename to agent_sweep_suppress_offer_pre_0328;
create function atum_private.agent_sweep_suppress_offer(p_occurrence uuid,p_reason text)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; v_index integer;
begin
  select * into o from atum_private.cloud_occurrences where id=p_occurrence for update;
  if not found or o.kind<>'warmup_nudge' then
    perform atum_private.agent_sweep_suppress_offer_pre_0328(p_occurrence,p_reason); return;
  end if;
  if o.sweep_terminal_disposition<>'offer' or o.published_event is not null then return; end if;
  delete from atum_private.cloud_agent_outbox where outbox_id=o.sweep_outbox_id and state='committed';
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
      lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=clock_timestamp()
    where outbox_id=o.sweep_outbox_id and state in ('queued','admitted');
  delete from atum_private.agent_home_publication_payloads where outbox_id=o.sweep_outbox_id
    and exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.outbox_id=o.sweep_outbox_id and publication.state='refused');
  delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
  update atum_private.cloud_occurrences set sweep_terminal_disposition='silent',sweep_outbox_id=null,
      sweep_body_sha256=null,delivery_disposition=case when execution_home='cloud' then 'silent' else delivery_disposition end,
      updated_at=clock_timestamp(),sweep_settlement_result=jsonb_set(
        jsonb_set(sweep_settlement_result,'{disposition}','"silent"'::jsonb,false),
        '{publication}',jsonb_build_object('state','none'),false) where id=o.id;
end $$;

alter function atum.agent_sweep_pending_publications(integer) set schema atum_private;
alter function atum_private.agent_sweep_pending_publications(integer)
  rename to agent_sweep_pending_publications_pre_0328;
create function atum.agent_sweep_pending_publications(p_limit integer default 8)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_rows jsonb;
begin
  if p_limit is null or p_limit not between 1 and 32 then raise exception 'matrix_invalid' using detail='invalid'; end if;
  select coalesce(jsonb_agg(candidate.outbox_id order by candidate.next_attempt_at,candidate.outbox_id),'[]'::jsonb)
    into v_rows from (
    select publication.outbox_id,publication.next_attempt_at
    from atum_private.agent_home_publication_outbox publication
    join atum_private.cloud_occurrences occurrence on occurrence.id=publication.operation_id
    where publication.operation_kind='job' and occurrence.kind in ('followup_sweep','warmup_nudge')
      and occurrence.execution_home='mac' and occurrence.state='completed'
      and occurrence.sweep_terminal_disposition='offer' and occurrence.published_event is null
      and publication.owner_principal=occurrence.owner and publication.agent_principal=occurrence.agent
      and publication.state in ('queued','admitted','sending') and publication.attempt_count<12
      and (publication.lease_expires_at is null or publication.lease_expires_at<=clock_timestamp())
      and (publication.next_attempt_at<=clock_timestamp() or publication.state in ('queued','admitted')
        and publication.created_at<=clock_timestamp()-interval '24 hours')
      and exists(select 1 from atum_private.agent_sweep_findings finding
        where finding.occurrence=occurrence.id and finding.state='pending' and finding.expires_at>clock_timestamp())
    order by publication.next_attempt_at,publication.outbox_id limit p_limit) candidate;
  return v_rows;
end $$;

create function atum_private.agent_sweep_warmup_publication_receipt() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_occurrence uuid; v_event text;
begin
  if tg_table_name='cloud_agent_outbox' then
    if new.state<>'published' or old.state='published' then return new; end if;
    v_occurrence:=new.occurrence_id; v_event:=new.published_event;
  else
    if new.operation_kind<>'job' or new.state<>'published' or old.state='published' then return new; end if;
    v_occurrence:=new.operation_id; v_event:=new.event_id;
  end if;
  update atum_private.cloud_occurrences set published_event=v_event,updated_at=clock_timestamp()
    where id=v_occurrence and kind='warmup_nudge' and state='completed'
      and sweep_terminal_disposition='offer' and published_event is null;
  if found then update atum_private.agent_sweep_findings set state='sent',published_event=v_event,
    expires_at=clock_timestamp()+interval '30 days',updated_at=clock_timestamp()
    where occurrence=v_occurrence and state in ('pending','uncertain'); end if;
  return new;
end $$;
create trigger cloud_warmup_publication_receipt after update of state on atum_private.cloud_agent_outbox
  for each row execute function atum_private.agent_sweep_warmup_publication_receipt();
create trigger native_warmup_publication_receipt after update of state on atum_private.agent_home_publication_outbox
  for each row execute function atum_private.agent_sweep_warmup_publication_receipt();

alter function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb) set schema atum_private;
alter function atum_private.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)
  rename to cloud_controller_agent_sweep_pre_0328;
create function atum.cloud_controller_agent_sweep(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; l atum_private.matrix_executor_leases;
  a atum.assistants; placement atum_private.agent_home_placements; generation bigint; op text:=p_input->>'operation';
begin
  if p_input->>'profile'='atum.agent-sweep/1' then
    return atum_private.cloud_controller_agent_sweep_pre_0328(
      p_controller,p_credential_digest,p_executor,p_input);
  end if;
  if p_input is null or jsonb_typeof(p_input)<>'object' or p_input->>'profile'<>'atum.agent-sweep/1.1'
    or op not in ('claim','dispatch','settle','release') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if op='dispatch' then return atum_private.agent_sweep_cloud_dispatch_v11(
    p_controller,p_credential_digest,p_executor,p_input); end if;
  if op='release' then return atum_private.agent_sweep_cloud_release_v11(
    p_controller,p_credential_digest,p_executor,p_input); end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller
    and kind='cloud' and state='active' and trust='trusted';
  if not found or not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and state='active' for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  if x.id is null or x.expires_at<=clock_timestamp() or l.expires_at<=clock_timestamp()
    or l.token::text is distinct from p_input->>'leaseToken' then
    raise exception 'matrix_denied' using detail='stale_lease'; end if;
  select * into placement from atum_private.agent_home_placements where owner_principal=e.owner and agent_principal=e.agent;
  if placement.home_id is not null and (placement.state<>'active' or placement.location_kind<>'cloud'
      or placement.active_move_id is not null) then
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','home_unavailable',
      'notBefore',floor(extract(epoch from clock_timestamp()+interval '30 seconds')*1000)::bigint); end if;
  select * into a from atum.assistants where owner_principal=e.owner and principal=e.agent and status='active';
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if op='claim' then
    perform atum_private.agent_sweep_ensure_v11(e.owner,a.id);
    select g.generation into generation from atum_private.cloud_lease_generations g where g.agent=e.agent;
    return atum_private.agent_sweep_claim_v11(e.owner,e.agent,a.id,e.executor,'cloud',l.token,
      least(l.expires_at,x.expires_at),jsonb_build_object('kind','cloud','executorId',e.executor,
        'leaseGeneration',generation),p_input,true);
  end if;
  return atum_private.agent_sweep_settle_v11(e.owner,e.agent,'cloud',p_input);
end $$;

alter function atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean) set schema atum_private;
alter function atum_private.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean)
  rename to matrix_agent_sweep_executor_pre_0328;
create function atum.matrix_agent_sweep_executor(
  p_owner uuid,p_assistant uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; meta jsonb:=p_input->'meta'; req jsonb:=p_input->'request';
  admitted jsonb; replay text; v_replay jsonb; v_hash text; prior atum_private.agent_sweep_native_requests;
  v_device uuid; v_command uuid; result jsonb; op text;
begin
  if req->>'profile'='atum.agent-sweep/1' then
    return atum_private.matrix_agent_sweep_executor_pre_0328(
      p_owner,p_assistant,p_input,p_signer_key_id,p_signature_valid);
  end if;
  if p_input is null or not atum_private.json_keys_exact(p_input,
      case when req->>'operation' in ('claim','release') then array['meta','home','request']
        else array['meta','fence','request'] end)
    or req->>'profile'<>'atum.agent-sweep/1.1'
    or not atum_private.json_keys_exact(meta,array[
      'requestId','commandId','signer','signerKeyId','deviceServiceId','sequence','issuedAt','expiresAt','nonce','signature'])
    or meta->>'signer'<>'mac_executor' or meta->>'signerKeyId' is distinct from p_signer_key_id
    or not atum_private.json_uuid(meta->'deviceServiceId') or not atum_private.json_uuid(meta->'commandId')
    or not coalesce(p_signature_valid,false) then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  s:=atum_private.agent_sweep_ensure_v11(p_owner,p_assistant); op:=req->>'operation';
  if op not in ('claim','dispatch','settle','release') then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_device:=(meta->>'deviceServiceId')::uuid; v_command:=(meta->>'commandId')::uuid;
  v_hash:=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex');
  select * into prior from atum_private.agent_sweep_native_requests
    where device_service_id=v_device and command_id=v_command;
  if found then
    if prior.request_hash<>v_hash then raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    return prior.result;
  end if;
  v_replay:=jsonb_build_object('commandId',meta->>'commandId','sequence',(meta->>'sequence')::bigint,
    'issuedAt',(meta->>'issuedAt')::bigint,'expiresAt',(meta->>'expiresAt')::bigint,'nonce',meta->>'nonce');
  replay:=atum_private.agent_home_replay_admit(v_device,p_signer_key_id,v_replay);
  if replay<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  if op='claim' then
    admitted:=atum_private.agent_sweep_native_home_admit(
      p_owner,s.agent,meta,p_input->'home',p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then
      result:=jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','stale_lease',
        'notBefore',floor(extract(epoch from clock_timestamp()+interval '30 seconds')*1000)::bigint);
    else
      result:=atum_private.agent_sweep_claim_v11(p_owner,s.agent,p_assistant,(admitted->>'executor')::uuid,'mac',
        (admitted->>'leaseId')::uuid,to_timestamp((admitted->>'leaseExpiresAt')::bigint/1000.0),
        p_input->'home',req,false);
    end if;
  elsif op='dispatch' then
    result:=atum_private.agent_sweep_native_dispatch_v11(
      p_owner,s.agent,p_input,p_signer_key_id,p_signature_valid);
  elsif op='release' then
    admitted:=atum_private.agent_sweep_native_home_admit(
      p_owner,s.agent,meta,p_input->'home',p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
    result:=atum_private.agent_sweep_release_v11(p_owner,s.agent,'mac',
      (admitted->>'leaseId')::uuid,req);
  else
    admitted:=atum.agent_home_authority_admit(p_owner,s.agent,'work_admission',p_input->'fence',
      p_signer_key_id,p_signature_valid);
    if admitted->>'outcome'<>'accepted' then raise exception 'matrix_denied' using detail='stale_authority'; end if;
    result:=atum_private.agent_sweep_settle_v11(p_owner,s.agent,'mac',req);
  end if;
  insert into atum_private.agent_sweep_native_requests(device_service_id,command_id,request_hash,result)
    values(v_device,v_command,v_hash,result);
  return result;
end $$;

create function atum_private.agent_sweep_native_dispatch_v11(
  p_owner uuid,p_agent uuid,p_input jsonb,p_signer_key_id text,p_signature_valid boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare req jsonb:=p_input->'request'; fence jsonb:=p_input->'fence';
  admitted jsonb; o atum_private.cloud_occurrences; s atum_private.agent_sweep_state;
  p atum_private.agent_sweep_policy; placement atum_private.agent_home_placements; e record; limits record;
  choice atum_private.matrix_model_destination_choices; v_now timestamptz:=clock_timestamp();
  v_zone text; v_day date; v_google text; v_call bigint:=0; v_daily bigint; v_lane text; v_compute integer;
  v_destination jsonb; v_protection jsonb; v_auth uuid:=gen_random_uuid(); v_attribution uuid:=gen_random_uuid();
  v_owner_event text; v_owner_event_at bigint; v_expiry timestamptz;
begin
  if req is null or not atum_private.json_keys_exact(req,
      array['profile','operation','occurrenceId','leaseToken','activity'])
    or req->>'profile'<>'atum.agent-sweep/1.1' or req->>'operation'<>'dispatch'
    or not atum_private.json_uuid(req->'occurrenceId') or not atum_private.json_uuid(req->'leaseToken')
    or not atum_private.agent_sweep_activity_valid(req->'activity')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  admitted:=atum.agent_home_authority_admit(p_owner,p_agent,'work_admission',fence,
    p_signer_key_id,p_signature_valid);
  if admitted->>'outcome'<>'accepted' then return jsonb_build_object('profile','atum.agent-sweep/1.1',
    'decision','defer','reason','stale_lease','notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  select * into placement from atum_private.agent_home_placements
    where owner_principal=p_owner and agent_principal=p_agent for share;
  select * into e from atum_private.agent_home_current_executor(p_owner,p_agent);
  if placement.location_kind<>'mac' or placement.location_device_service_id is null
    or e.location_kind<>'mac' or e.device_service is distinct from placement.location_device_service_id
    or e.lease_id::text is distinct from req->>'leaseToken' then
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  select * into o from atum_private.cloud_occurrences where id=(req->>'occurrenceId')::uuid
    and owner=p_owner and agent=p_agent and executor=e.executor
    and kind in ('followup_sweep','warmup_nudge') and sweep_protocol_profile='atum.agent-sweep/1.1';
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='dispatched' then return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer',
    'reason','active_occurrence','notBefore',floor(extract(epoch from o.expires_at)*1000)::bigint); end if;
  if o.state<>'claimed' then return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer',
    'reason','not_due','notBefore',floor(extract(epoch from v_now+interval '2 hours')*1000)::bigint); end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
  if v_zone is null then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'missing_time_zone',v_now+interval '5 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','missing_time_zone',
      'notBefore',floor(extract(epoch from v_now+interval '5 minutes')*1000)::bigint); end if;
  v_day:=(v_now at time zone v_zone)::date;
  v_google:=atum_private.google_route_state(p_owner,p_agent);
  select * into choice from atum_private.matrix_model_destination_choices
    where owner=p_owner and agent=p_agent and destination='mac:'||placement.location_device_service_id::text;
  if choice.owner is null or choice.source='atum' then
    v_destination:=jsonb_build_object('destination','mac:'||placement.location_device_service_id::text,
      'source','atum','model','nguyet-thuc','effort','medium');
    v_lane:='atum_managed'; v_call:=p.managed_call_ceiling_micro_protons;
  else
    v_destination:=jsonb_build_object('destination',choice.destination,'source',choice.source,
      'model',choice.model,'effort',choice.effort);
    v_lane:='connected_provider'; v_call:=0;
  end if;
  if v_google<>'none' then
    v_lane:='atum_managed'; v_call:=p.google_call_ceiling_micro_protons;
    v_protection:=jsonb_build_object('kind','google_protected','googlePolicy','limited_use_v1','latchState',v_google);
  else v_protection:=jsonb_build_object('kind','standard'); end if;
  v_compute:=case when o.kind='warmup_nudge' then p.warmup_active_compute_seconds else p.active_compute_seconds end;
  if v_lane='atum_managed' then
    perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:'||p_agent::text||':'||to_char(
      (v_now at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD'),0));
    if atum_private.matrix_model_daily_cap_refusal(p_owner,p_agent,
        (v_now at time zone 'Asia/Ho_Chi_Minh')::date) is not null then
      perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',v_now+interval '2 hours');
      return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
        'notBefore',floor(extract(epoch from v_now+interval '2 hours')*1000)::bigint); end if;
  end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into o from atum_private.cloud_occurrences where id=o.id for update;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'disabled',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','disabled',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  if p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>p_owner or p.canary_expires_at<=v_now) then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'policy_off',v_now+interval '30 seconds');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','policy_off',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  if o.state<>'claimed' or o.lease_token<>e.lease_id or o.expires_at<=v_now then
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  if (req->'activity'->>'busy')::boolean or (req->'activity'->>'typing')::boolean then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'busy',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','busy',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  if (req->'activity'->>'pendingWork')::boolean or (req->'activity'->>'pendingApproval')::boolean then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'pending_work',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','pending_work',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  if req->'activity'->'lastOwnerEvent'<>'null'::jsonb then
    v_owner_event:=req->'activity'->'lastOwnerEvent'->>'eventId';
    v_owner_event_at:=(req->'activity'->'lastOwnerEvent'->>'at')::bigint;
  end if;
  if v_owner_event is distinct from o.sweep_claim_owner_event
    or v_owner_event_at is distinct from o.sweep_claim_owner_event_at_ms
    or req->'activity'->'lastDialogueAt'='null'::jsonb
    or (req->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'owner_active',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','owner_active',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  s:=atum_private.agent_sweep_roll_budget_day(s,v_zone,v_now);
  select * into limits from atum_private.agent_sweep_effective_limits(s.warmup_anchor_at,v_now);
  if s.budget_day<>v_day or s.checks_held+s.checks_used>=limits.source_checks
    or s.models_held+s.models_used>=limits.model_attempts then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',
      atum_private.agent_sweep_next_normal_due(p_agent,s.warmup_anchor_at,v_now));
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
      'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
        p_agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
  if v_call>0 then
    if s.daily_call_ceiling_micro_protons is null then
      update atum_private.agent_sweep_state set daily_call_ceiling_micro_protons=v_call where agent=p_agent returning * into s;
    elsif v_call>s.daily_call_ceiling_micro_protons then
      perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',
        atum_private.agent_sweep_next_normal_due(p_agent,s.warmup_anchor_at,v_now));
      return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
        'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
          p_agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
    v_daily:=s.daily_call_ceiling_micro_protons*limits.model_attempts;
    if s.model_micro_protons_held+s.model_micro_protons_used+v_call>v_daily then
      perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',
        atum_private.agent_sweep_next_normal_due(p_agent,s.warmup_anchor_at,v_now));
      return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
        'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
          p_agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
  end if;
  v_expiry:=least(e.lease_expires,v_now+make_interval(secs=>v_compute));
  insert into atum_private.agent_sweep_native_authorizations(
    authorization_id,occurrence,owner,agent,device_service_id,attribution_id,lane,destination,
    protection,max_model_micro_protons,expires_at)
  values(v_auth,o.id,p_owner,p_agent,placement.location_device_service_id,v_attribution,v_lane,
    v_destination,v_protection,case when v_call>0 then v_call end,v_expiry);
  update atum_private.cloud_occurrences set state='dispatched',expires_at=v_expiry,
    sweep_funding_lane=case v_lane when 'atum_managed' then 'native_atum' else 'native_connected' end,
    sweep_model_hold_micro_protons=v_call,sweep_authority=fence,updated_at=v_now where id=o.id;
  update atum_private.agent_sweep_state set checks_held=checks_held+1,models_held=models_held+1,
    model_micro_protons_held=model_micro_protons_held+v_call,updated_at=v_now where agent=p_agent;
  return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','dispatched','occurrenceId',o.id,
    'occurrenceKind',o.kind,'warmupNudgeIndex',o.sweep_warmup_index,
    'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'settingsRevision',o.sweep_settings_revision,
    'authorization',jsonb_build_object('kind','native','authorizationId',v_auth,
      'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'destination',v_destination,
      'protection',v_protection,'attribution',jsonb_build_object('id',v_attribution,'lane',v_lane),
      'limits',jsonb_build_object('activeComputeSeconds',v_compute,'calls',1,'inputTokens',8000,
        'outputTokens',1000,'maxModelMicroProtons',case when v_call>0 then to_jsonb(v_call) else 'null'::jsonb end)));
end $$;

create function atum_private.agent_sweep_cancel_claim_v11(
  p_occurrence uuid,p_reason text,p_next timestamptz)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences;
begin
  select * into o from atum_private.cloud_occurrences where id=p_occurrence
    and kind in ('followup_sweep','warmup_nudge') for update;
  if not found or o.state<>'claimed' then return; end if;
  if o.kind='followup_sweep' then
    perform atum_private.agent_sweep_cancel_claim(o.id,p_reason,p_next); return;
  end if;
  update atum_private.cloud_occurrences set state='skipped',skip_reason='revoked',lease_token=null,
    updated_at=clock_timestamp() where id=o.id;
  update atum_private.cloud_agent_queue set state='dropped',terminal_reason=left(p_reason,32)
    where occurrence_id=o.id and state in ('queued','waiting_device','taken');
  update atum_private.agent_sweep_state set active_occurrence=null,warmup_next_due_at=p_next,
    updated_at=clock_timestamp() where agent=o.agent and active_occurrence=o.id;
end $$;

create function atum_private.agent_sweep_cloud_dispatch_v11(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; l atum_private.matrix_executor_leases;
  o atum_private.cloud_occurrences; s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  q atum_private.cloud_agent_queue; g bigint; b jsonb; v_now timestamptz:=clock_timestamp(); limits record;
  v_zone text; v_day date; v_call bigint; v_daily bigint; v_google text; v_alias text;
  v_token text; v_raw bytea; v_expiry timestamptz; v_funding_lane text; v_grant jsonb;
  v_owner_event text; v_owner_event_at bigint; v_hash text; v_compute integer;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','occurrenceId','leaseToken','activity'])
    or p_input->>'profile'<>'atum.agent-sweep/1.1' or p_input->>'operation'<>'dispatch'
    or not atum_private.json_uuid(p_input->'occurrenceId') or not atum_private.json_uuid(p_input->'leaseToken')
    or not atum_private.agent_sweep_activity_valid(p_input->'activity')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud';
  if not found or not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and state='active' for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  if e.state<>'active' or e.trust<>'trusted' or x.id is null or x.expires_at<=v_now
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now
  then raise exception 'matrix_denied' using detail='stale_lease'; end if;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
    and owner=e.owner and agent=e.agent and executor=e.executor
    and kind in ('followup_sweep','warmup_nudge') and sweep_protocol_profile='atum.agent-sweep/1.1';
  if not found then raise exception 'matrix_not_found'; end if;
  if o.state='dispatched' then return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer',
    'reason','active_occurrence','notBefore',floor(extract(epoch from o.expires_at)*1000)::bigint); end if;
  if o.state<>'claimed' then return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer',
    'reason','not_due','notBefore',floor(extract(epoch from v_now+interval '2 hours')*1000)::bigint); end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=e.owner;
  if v_zone is null then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'missing_time_zone',v_now+interval '5 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','missing_time_zone',
      'notBefore',floor(extract(epoch from v_now+interval '5 minutes')*1000)::bigint);
  end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  v_google:=atum_private.google_route_state(e.owner,e.agent);
  v_call:=case when v_google='none' then p.managed_call_ceiling_micro_protons else p.google_call_ceiling_micro_protons end;
  v_alias:=case when v_google='none' then 'nguyet-thuc' else 'google-protected' end;
  v_compute:=case when o.kind='warmup_nudge' then p.warmup_active_compute_seconds else p.active_compute_seconds end;
  v_day:=(v_now at time zone v_zone)::date;
  perform pg_advisory_xact_lock(hashtextextended('matrix_model_daily_cap:'||e.agent::text||':'||to_char(
    (v_now at time zone 'Asia/Ho_Chi_Minh')::date,'YYYY-MM-DD'),0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission:sweep:'||o.id::text,0));
  perform pg_advisory_xact_lock(hashtextextended('cloud_admission_owner:'||e.owner::text,0));
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||e.agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=e.agent for update;
  select * into o from atum_private.cloud_occurrences where id=o.id for update;
  if not s.enabled or s.settings_revision<>o.sweep_settings_revision then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'disabled',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','disabled',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  if p.mode='off' or p.mode='owner_canary' and (p.canary_owner<>e.owner or p.canary_expires_at<=v_now) then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'policy_off',v_now+interval '30 seconds');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','policy_off',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  if o.state<>'claimed' or o.lease_token<>l.token or o.expires_at<=v_now then
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','stale_lease',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  if (p_input->'activity'->>'busy')::boolean or (p_input->'activity'->>'typing')::boolean then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'busy',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','busy',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  if (p_input->'activity'->>'pendingWork')::boolean or (p_input->'activity'->>'pendingApproval')::boolean then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'pending_work',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','pending_work',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  if p_input->'activity'->'lastOwnerEvent'<>'null'::jsonb then
    v_owner_event:=p_input->'activity'->'lastOwnerEvent'->>'eventId';
    v_owner_event_at:=(p_input->'activity'->'lastOwnerEvent'->>'at')::bigint;
  end if;
  if v_owner_event is distinct from o.sweep_claim_owner_event
    or v_owner_event_at is distinct from o.sweep_claim_owner_event_at_ms
    or p_input->'activity'->'lastDialogueAt'='null'::jsonb
    or (p_input->'activity'->>'lastDialogueAt')::bigint>floor(extract(epoch from v_now-interval '10 minutes')*1000)::bigint then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'owner_active',v_now+interval '10 minutes');
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','owner_active',
      'notBefore',floor(extract(epoch from v_now+interval '10 minutes')*1000)::bigint); end if;
  select generation into g from atum_private.cloud_lease_generations where agent=e.agent;
  select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and occurrence_id=o.id for update;
  v_hash:=atum_private.lease_token_hash(l.token::text);
  if not found or q.state<>'taken' or q.taken_lease_generation is distinct from g
    or q.taken_lease_token_hash is distinct from v_hash or q.dispatched then
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','pending_work',
      'notBefore',floor(extract(epoch from v_now+interval '30 seconds')*1000)::bigint); end if;
  s:=atum_private.agent_sweep_roll_budget_day(s,v_zone,v_now);
  select * into limits from atum_private.agent_sweep_effective_limits(s.warmup_anchor_at,v_now);
  if s.budget_day<>v_day or s.checks_held+s.checks_used>=limits.source_checks
    or s.models_held+s.models_used>=limits.model_attempts then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',
      atum_private.agent_sweep_next_normal_due(e.agent,s.warmup_anchor_at,v_now));
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
      'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
        e.agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
  if s.daily_call_ceiling_micro_protons is null then
    update atum_private.agent_sweep_state set daily_call_ceiling_micro_protons=v_call where agent=e.agent returning * into s;
  elsif v_call>s.daily_call_ceiling_micro_protons then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',
      atum_private.agent_sweep_next_normal_due(e.agent,s.warmup_anchor_at,v_now));
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
      'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
        e.agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
  v_daily:=s.daily_call_ceiling_micro_protons*limits.model_attempts;
  if s.model_micro_protons_held+s.model_micro_protons_used+v_call>v_daily then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,'cap_exhausted',
      atum_private.agent_sweep_next_normal_due(e.agent,s.warmup_anchor_at,v_now));
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason','cap_exhausted',
      'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
        e.agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
  b:=atum.cloud_admission_reserve(e.owner,e.agent,
    jsonb_build_object('kind',o.kind,'occurrenceId',o.id,'scheduleId','sys_followup_sweep_v1'),
    'sweep:'||o.id::text,v_call,v_compute);
  if b->>'state'<>'reserved' then
    perform atum_private.agent_sweep_cancel_claim_v11(o.id,coalesce(b->>'reason','unfunded'),
      atum_private.agent_sweep_next_normal_due(e.agent,s.warmup_anchor_at,v_now));
    return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','defer','reason',
      case coalesce(b->>'reason','') when 'busy' then 'busy' when 'daily_cap_exhausted' then 'cap_exhausted'
        when 'entitlement_required' then 'entitlement_required' when 'hire_paused' then 'hire_paused' else 'unfunded' end,
      'notBefore',floor(extract(epoch from atum_private.agent_sweep_next_normal_due(
        e.agent,s.warmup_anchor_at,v_now))*1000)::bigint); end if;
  v_expiry:=least(x.expires_at,l.expires_at,v_now+make_interval(secs=>v_compute));
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,
      agent_device,fence,state,expires_at,admission,lease_token)
    values(o.room,'$atum-occurrence-'||o.id::text,e.agent,e.owner,e.executor,o.definition_digest,
      'ATUM_SWEEP',x.device,o.id,'dispatched',v_expiry,'automatic',l.token);
  v_raw:=extensions.gen_random_bytes(32);
  v_token:=replace(translate(encode(v_raw,'base64'),'+/','-_'),'=','');
  insert into atum_private.cloud_model_grants(token_digest,owner,agent,enrollment,executor,controller,
      invocation,reservation,lease_token,aliases,ceiling_micro_protons,funding,expires_at,
      model_alias,model_choice,model_effort,model_policy_digest,model_context_tokens,
      model_output_tokens,model_max_turn_micro_protons,task_kind)
  select encode(extensions.digest(v_token,'sha256'),'hex'),e.owner,e.agent,e.id,e.executor,e.controller,
      o.id,(b->>'reservationId')::uuid,l.token,jsonb_build_array(v_alias),v_call,b->>'funding',v_expiry,
      v_alias,v_alias,'medium',case when v_google='none' then mp.policy_digest
        else 'ec29ded74774b309aebda8ab979bb2c77a827965d9be34eec92612f8a9af520c' end,
      case when v_google='none' then c.context_tokens else 1032192 end,
      case when v_google='none' then c.max_output_tokens else 16384 end,v_call,'followup_sweep'
    from atum_private.matrix_model_policy mp
    left join atum_private.matrix_model_catalog c on c.alias='nguyet-thuc' and c.active
    where mp.singleton and mp.active;
  if not found then raise exception 'unavailable'; end if;
  v_funding_lane:=case b->>'funding' when 'trial' then 'cloud_trial' else 'cloud_wallet' end;
  update atum_private.cloud_occurrences set state='dispatched',reservation=(b->>'reservationId')::uuid,
    expires_at=v_expiry,sweep_funding_lane=v_funding_lane,sweep_model_hold_micro_protons=v_call,
    updated_at=v_now where id=o.id;
  update atum_private.cloud_agent_queue set dispatched=true,invocation_id=o.id
    where agent_principal=e.agent and seq=q.seq;
  update atum_private.agent_sweep_state set checks_held=checks_held+1,models_held=models_held+1,
    model_micro_protons_held=model_micro_protons_held+v_call,updated_at=v_now where agent=e.agent;
  v_grant:=case when v_google='none' then jsonb_build_object(
      'kind','managed','token',v_token,'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,
      'contextBudget',8000,'outputBudget',1000,'maxTurnMicroProtons',v_call,
      'ceilingMicroProtons',v_call,'funding',b->>'funding','alias','nguyet-thuc','model','nguyet-thuc',
      'effort','medium','policyDigest',(select policy_digest from atum_private.matrix_model_policy where singleton))
    else jsonb_build_object('kind','google_protected','token',v_token,
      'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'contextBudget',8000,'outputBudget',1000,
      'maxTurnMicroProtons',v_call,'ceilingMicroProtons',v_call,'funding',b->>'funding',
      'alias','google-protected','model','google-protected','googlePolicy','limited_use_v1','latchState',v_google) end;
  return jsonb_build_object('profile','atum.agent-sweep/1.1','decision','dispatched','occurrenceId',o.id,
    'occurrenceKind',o.kind,'warmupNudgeIndex',o.sweep_warmup_index,
    'expiresAt',floor(extract(epoch from v_expiry)*1000)::bigint,'settingsRevision',o.sweep_settings_revision,
    'authorization',jsonb_build_object('kind','cloud','budget',jsonb_build_object(
      'reservationId',b->>'reservationId','funding',b->>'funding','ceilingMicroProtons',v_call,
      'computeSeconds',v_compute,'firstAdmission',(b->>'firstAdmission')::boolean),'grant',v_grant));
end $$;

create function atum_private.agent_sweep_release_valid_v11(p_input jsonb)
returns boolean language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','occurrenceId','leaseToken','reason'],array['usage'])
    or p_input->>'profile'<>'atum.agent-sweep/1.1' or p_input->>'operation'<>'release'
    or not atum_private.json_uuid(p_input->'occurrenceId')
    or not atum_private.json_uuid(p_input->'leaseToken')
    or p_input->>'reason' not in ('invalid_result','ambiguous_submission','unusable_claim')
  then return false; end if;
  if p_input ? 'usage' then
    if not atum_private.json_keys_exact(p_input->'usage',array[
        'computeSeconds','modelAttempts','inputTokens','outputTokens','modelMicroProtons'])
      or atum_private.json_int(p_input->'usage'->'computeSeconds',0,1800) is null
      or atum_private.json_int(p_input->'usage'->'modelAttempts',0,1) is null
      or atum_private.json_int(p_input->'usage'->'inputTokens',0,8000) is null
      or atum_private.json_int(p_input->'usage'->'outputTokens',0,1000) is null
      or atum_private.json_int(p_input->'usage'->'modelMicroProtons',0,9007199254740991) is null
      or ((p_input->'usage'->>'modelAttempts')::integer=0 and (
        (p_input->'usage'->>'inputTokens')::integer<>0
        or (p_input->'usage'->>'outputTokens')::integer<>0
        or (p_input->'usage'->>'modelMicroProtons')::bigint<>0))
    then return false; end if;
  end if;
  return true;
end $$;

-- Return an unusable nudge claim. The first release limit retries the same index after the policy
-- backoff; one more release records a terminal `none` and advances the index. Only metered usage is
-- charged, and a dispatched Mac managed run is charged its minted hold exactly as settlement does.
create function atum_private.agent_sweep_release_v11(
  p_owner uuid,p_agent uuid,p_execution_home text,p_lease_id uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy;
  o atum_private.cloud_occurrences; v_now timestamptz:=clock_timestamp();
  v_usage jsonb; v_held boolean; v_checks integer:=0; v_attempt integer:=0; v_model bigint:=0;
  v_compute integer:=0; v_count integer; v_index integer; v_zone text; v_retry timestamptz;
  v_next timestamptz; v_receipt uuid:=gen_random_uuid(); v_tx uuid:=gen_random_uuid();
  v_fingerprint text; v_reservation_state text; receipts jsonb:='[]'::jsonb; v_result jsonb;
begin
  if not atum_private.agent_sweep_release_valid_v11(p_input)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if p_execution_home not in ('cloud','mac') or p_lease_id is null
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into o from atum_private.cloud_occurrences
    where id=(p_input->>'occurrenceId')::uuid and owner=p_owner and agent=p_agent
      and kind in ('followup_sweep','warmup_nudge') and execution_home=p_execution_home
      and sweep_protocol_profile='atum.agent-sweep/1.1' for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if o.sweep_release_result is not null then return o.sweep_release_result; end if;
  if o.kind<>'warmup_nudge' then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if o.state not in ('claimed','dispatched') or o.lease_token is distinct from p_lease_id
    or (p_input->>'leaseToken')::uuid is distinct from p_lease_id
    or s.active_occurrence is distinct from o.id
  then raise exception 'matrix_denied' using detail='stale_authority'; end if;
  select * into p from atum_private.agent_sweep_policy where singleton for share;
  v_usage:=coalesce(p_input->'usage',jsonb_build_object('computeSeconds',0,'modelAttempts',0,
    'inputTokens',0,'outputTokens',0,'modelMicroProtons',0));
  if o.state='claimed' and ((v_usage->>'computeSeconds')::integer<>0
      or (v_usage->>'modelAttempts')::integer<>0 or (v_usage->>'inputTokens')::integer<>0
      or (v_usage->>'outputTokens')::integer<>0 or (v_usage->>'modelMicroProtons')::bigint<>0)
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if (v_usage->>'modelMicroProtons')::bigint>coalesce(o.sweep_model_hold_micro_protons,0)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_held:=o.state='dispatched';
  v_compute:=case when v_held then (v_usage->>'computeSeconds')::integer else 0 end;
  v_checks:=case when v_held then 1 else 0 end;
  v_attempt:=case when v_held and p_execution_home='mac' and o.sweep_funding_lane='native_atum' then 1
    when v_held then (v_usage->>'modelAttempts')::integer else 0 end;
  v_model:=case when v_held and p_execution_home='mac' and o.sweep_funding_lane='native_atum'
      then coalesce(o.sweep_model_hold_micro_protons,0)
    when v_held then (v_usage->>'modelMicroProtons')::bigint else 0 end;
  update atum_private.agent_sweep_state set
    checks_held=greatest(0,checks_held-v_checks),checks_used=least(24,checks_used+v_checks),
    models_held=greatest(0,models_held-v_checks),models_used=least(16,models_used+v_attempt),
    model_micro_protons_held=greatest(0,
      model_micro_protons_held-coalesce(o.sweep_model_hold_micro_protons,0)),
    model_micro_protons_used=least(9007199254740991,model_micro_protons_used+v_model),
    updated_at=v_now where agent=p_agent returning * into s;
  update atum_private.cloud_model_grants set stopped_at=coalesce(stopped_at,v_now)
    where invocation=o.id and task_kind='followup_sweep';
  if o.execution_home='cloud' and o.reservation is not null then
    select state into v_reservation_state from atum.cloud_admission_reservations
      where id=o.reservation for update;
    if found and v_reservation_state<>'settled' then
      select coalesce(jsonb_agg(jsonb_build_object('requestKey',request_key,
        'chargedMicroProtons',charged_micro_protons) order by request_key),'[]'::jsonb)
        into receipts from atum.cloud_admission_model_calls where reservation=o.reservation;
      perform atum.cloud_admission_settle(o.reservation,'sweep-release:'||o.id::text,receipts,v_compute);
    end if;
  end if;
  if o.execution_home='cloud' then
    if exists(select 1 from atum.matrix_invocations where fence=o.id) then
      insert into atum_private.cloud_invocation_outcomes(invocation,outcome,compute_seconds)
        values(o.id,'uncertain',v_compute) on conflict(invocation) do nothing;
      update atum.matrix_invocations set state='completed',
        transaction_id=coalesce(transaction_id,v_tx),expires_at=least(expires_at,v_now)
        where fence=o.id returning transaction_id into v_tx;
    end if;
    update atum_private.cloud_agent_queue set state='dropped',terminal_reason='released'
      where occurrence_id=o.id and agent_principal=p_agent
        and state in ('queued','waiting_device','taken');
  end if;
  v_tx:=coalesce(v_tx,gen_random_uuid());
  delete from atum_private.agent_sweep_native_authorizations where occurrence=o.id;
  delete from atum_private.cloud_agent_outbox where occurrence_id=o.id and state='committed';
  update atum_private.agent_home_publication_outbox set state='refused',refusal_reason='stale_authority',
      lease_token=null,lease_owner=null,lease_expires_at=null,updated_at=v_now
    where operation_kind='job' and operation_id=o.id and state in ('queued','admitted');
  delete from atum_private.agent_home_publication_payloads payload
    where exists(select 1 from atum_private.agent_home_publication_outbox publication
      where publication.outbox_id=payload.outbox_id and publication.operation_kind='job'
        and publication.operation_id=o.id and publication.state='refused');
  delete from atum_private.agent_sweep_findings where occurrence=o.id and state='pending';
  v_index:=o.sweep_warmup_index;
  if s.warmup_release_count<p.warmup_release_limit then
    v_count:=s.warmup_release_count+1;
    select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
    v_retry:=atum_private.agent_sweep_local_window(
      v_now+make_interval(secs=>p.warmup_release_backoff_ms/1000.0),coalesce(v_zone,'UTC'),8,21);
    update atum_private.agent_sweep_state set warmup_release_count=v_count,
      warmup_next_due_at=v_retry,active_occurrence=null,updated_at=v_now
      where agent=p_agent returning * into s;
    v_result:=jsonb_build_object('profile','atum.agent-sweep/1.1','decision','released',
      'occurrenceId',o.id,'occurrenceKind','warmup_nudge','warmupNudgeIndex',v_index,
      'releaseCount',v_count,'retryAt',floor(extract(epoch from v_retry)*1000)::bigint);
    update atum_private.cloud_occurrences set state='skipped',skip_reason='released',
      lease_token=null,expires_at=least(expires_at,v_now),updated_at=v_now,
      sweep_release_result=v_result where id=o.id;
    return v_result;
  end if;
  v_count:=s.warmup_release_count;
  v_fingerprint:=encode(extensions.digest(convert_to(
    'atum.warmup-release/1:'||p_agent::text||':'||v_index::text,'utf8'),'sha256'),'hex');
  select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
  update atum_private.agent_sweep_state set
    warmup_next_index=case when v_index<4 then v_index+1 else 5 end,
    warmup_next_due_at=case when v_index<4 then atum_private.agent_sweep_warmup_due(
      warmup_anchor_at,v_index+1,coalesce(v_zone,'UTC')) end,
    warmup_release_count=0,active_occurrence=null,updated_at=v_now
    where agent=p_agent returning * into s;
  v_next:=coalesce(s.warmup_next_due_at,s.next_due_at);
  v_result:=jsonb_build_object('profile','atum.agent-sweep/1.1','decision','retired',
    'occurrenceId',o.id,'occurrenceKind','warmup_nudge','warmupNudgeIndex',v_index,
    'releaseCount',v_count,'outcome','uncertain','disposition','none','receiptId',v_receipt,
    'settingsRevision',o.sweep_settings_revision,
    'nextDueAt',floor(extract(epoch from v_next)*1000)::bigint,
    'publication',jsonb_build_object('state','none'));
  update atum_private.cloud_occurrences set state='completed',outcome='uncertain',
    transaction_id=coalesce(transaction_id,v_tx),lease_token=null,expires_at=least(expires_at,v_now),
    sweep_result_fingerprint=v_fingerprint,
    sweep_settlement_request_hash=encode(extensions.digest(convert_to(p_input::text,'utf8'),'sha256'),'hex'),
    sweep_requested_disposition='none',sweep_terminal_disposition='none',
    sweep_source_digest=coalesce(sweep_source_digest,repeat('0',64)),
    sweep_source_status=coalesce(sweep_source_status,'[]'::jsonb),
    sweep_finding_hashes='[]'::jsonb,sweep_receipt_id=v_receipt,
    sweep_settlement_result=v_result,sweep_release_result=v_result,updated_at=v_now where id=o.id;
  return v_result;
end $$;

create function atum_private.agent_sweep_cloud_release_v11(
  p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare e atum_private.cloud_enrollments; x atum.matrix_executors; l atum_private.matrix_executor_leases;
  v_now timestamptz:=clock_timestamp();
begin
  if not atum_private.agent_sweep_release_valid_v11(p_input)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments
    where executor=p_executor and controller=p_controller and kind='cloud';
  if not found or not atum_private.cloud_owner_serial(e.owner) then raise exception 'matrix_denied'; end if;
  select * into x from atum.matrix_executors where id=e.executor and state='active' for share;
  select * into l from atum_private.matrix_executor_leases where agent=e.agent and executor=e.executor for share;
  if e.state<>'active' or e.trust<>'trusted' or x.id is null or x.expires_at<=v_now
    or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now
  then raise exception 'matrix_denied' using detail='stale_lease'; end if;
  return atum_private.agent_sweep_release_v11(e.owner,e.agent,'cloud',l.token,p_input);
end $$;

create function atum_private.agent_sweep_warmup_due(
  p_anchor timestamptz,p_index integer,p_zone text,p_start integer default 8,p_end integer default 21)
returns timestamptz language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare v_due timestamptz:=p_anchor; v_prior integer:=0; v_offset integer; i integer;
  offsets integer[]:=array[300000,900000,2100000,3600000];
begin
  if p_anchor is null or p_index not between 1 and 4 or p_zone is null then return null; end if;
  for i in 1..p_index loop
    v_offset:=offsets[i];
    v_due:=v_due+make_interval(secs=>(v_offset-v_prior)/1000.0);
    v_due:=atum_private.agent_sweep_local_window(v_due,p_zone,p_start,p_end);
    v_prior:=v_offset;
  end loop;
  return v_due;
end $$;

create function atum_private.agent_sweep_effective_limits(p_anchor timestamptz,p_at timestamptz)
returns table(source_interval_ms integer,source_checks integer,model_attempts integer)
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare v_age numeric; v_interval numeric;
begin
  if p_anchor is null or p_at>=p_anchor+interval '48 hours' then
    return query select 7200000,12,8; return;
  end if;
  if p_at<p_anchor+interval '24 hours' then v_interval:=3600000;
  else
    v_age:=extract(epoch from (p_at-(p_anchor+interval '24 hours')))*1000;
    v_interval:=3600000+(v_age/86400000)*3600000;
  end if;
  return query select round(v_interval)::integer,
    ceil(12*7200000/v_interval)::integer,ceil(8*7200000/v_interval)::integer;
end $$;

create function atum_private.agent_sweep_next_normal_due(p_agent uuid,p_anchor timestamptz,p_now timestamptz)
returns timestamptz language plpgsql stable set search_path=pg_catalog,pg_temp as $$
declare limits record;
begin
  if p_anchor is null or p_now>=p_anchor+interval '48 hours' then
    return atum_private.agent_sweep_next_boundary(p_agent,p_now);
  end if;
  select * into limits from atum_private.agent_sweep_effective_limits(p_anchor,p_now);
  return p_now+make_interval(secs=>limits.source_interval_ms/1000.0);
end $$;

create function atum_private.agent_sweep_policy_json_v11(
  p_policy atum_private.agent_sweep_policy,p_anchor timestamptz,p_now timestamptz)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare limits record;
begin
  select * into limits from atum_private.agent_sweep_effective_limits(p_anchor,p_now);
  return jsonb_build_object('version',2,'definitionDigest',p_policy.definition_digest,
    'policyDigest',p_policy.policy_digest,'normalWindow',jsonb_build_object('startHour',8,'endHour',21),
    'sourceIntervalMs',p_policy.source_interval_ms,'effectiveSourceIntervalMs',limits.source_interval_ms,
    'quietMs',p_policy.quiet_ms,'claimLeaseMs',p_policy.claim_lease_ms,
    'activeComputeSeconds',p_policy.active_compute_seconds,
    'warmupActiveComputeSeconds',p_policy.warmup_active_compute_seconds,
    'warmupOffsetsMs',to_jsonb(p_policy.warmup_offsets_ms),
    'inputTokens',p_policy.input_tokens,'outputTokens',p_policy.output_tokens,
    'resultCharacters',p_policy.result_characters,
    'sourceChecksPerLocalDay',p_policy.source_checks_per_day,
    'effectiveSourceChecksPerLocalDay',limits.source_checks,
    'modelAttemptsPerLocalDay',p_policy.model_attempts_per_day,
    'effectiveModelAttemptsPerLocalDay',limits.model_attempts,
    'nonurgentOffersPerLocalDay',p_policy.nonurgent_offers_per_day,
    'everydayModel',p_policy.everyday_model,
    'warmupReleaseLimit',p_policy.warmup_release_limit,
    'warmupReleaseBackoffMs',p_policy.warmup_release_backoff_ms);
end $$;

create function atum_private.agent_sweep_response_v11(
  p_result jsonb,p_kind text,p_index integer,p_due timestamptz,p_anchor timestamptz)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare p atum_private.agent_sweep_policy; result jsonb;
begin
  result:=jsonb_set(p_result,'{profile}','"atum.agent-sweep/1.1"'::jsonb,false);
  if result->>'decision'='claimed' then
    select * into p from atum_private.agent_sweep_policy where singleton;
    result:=result||jsonb_build_object('occurrenceKind',p_kind,
      'effectiveDueAt',floor(extract(epoch from p_due)*1000)::bigint,
      'policy',atum_private.agent_sweep_policy_json_v11(p,p_anchor,clock_timestamp()));
    if p_kind='warmup_nudge' then result:=result||jsonb_build_object('warmupNudgeIndex',p_index); end if;
  elsif result->>'state'='settled' then
    result:=result||jsonb_build_object('occurrenceKind',p_kind);
    if p_kind='warmup_nudge' then result:=result||jsonb_build_object('warmupNudgeIndex',p_index); end if;
  end if;
  return result;
end $$;

create function atum_private.agent_sweep_warmup_activate(p_agent uuid)
returns atum_private.agent_sweep_state
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; a atum.assistants; p atum_private.agent_sweep_policy; v_zone text;
begin
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  if not found then return null; end if;
  select * into a from atum.assistants where principal=p_agent and status='active';
  select * into p from atum_private.agent_sweep_policy where singleton;
  if a.id is null or a.created_at<p.warmup_cutover_at or s.warmup_anchor_at is not null then return s; end if;
  select zone into v_zone from atum_private.owner_time_zones where owner=s.owner;
  update atum_private.agent_sweep_state set warmup_anchor_at=a.created_at,warmup_next_index=1,
    warmup_next_due_at=case when v_zone is null then a.created_at+interval '5 minutes'
      else atum_private.agent_sweep_warmup_due(a.created_at,1,v_zone) end,
    warmup_release_count=0,
    next_due_at=greatest(next_due_at,a.created_at+interval '2 hours'),updated_at=clock_timestamp()
    where agent=p_agent returning * into s;
  return s;
end $$;

create function atum_private.agent_sweep_warmup_lifecycle() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_op<>'DELETE' and new.status='active' and new.principal is not null then
    perform atum_private.agent_sweep_warmup_activate(new.principal);
  end if;
  return case when tg_op='DELETE' then old else new end;
end $$;
create trigger assistant_sweep_warmup_lifecycle after insert or update of status on atum.assistants
  for each row execute function atum_private.agent_sweep_warmup_lifecycle();

create function atum_private.agent_sweep_warmup_zone_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  update atum_private.agent_sweep_state set
      warmup_next_index=case when clock_timestamp()<warmup_anchor_at+interval '48 hours'
        then warmup_next_index else 5 end,
      warmup_next_due_at=case when clock_timestamp()<warmup_anchor_at+interval '48 hours'
        then atum_private.agent_sweep_warmup_due(warmup_anchor_at,warmup_next_index,new.zone)
        else null end,
      updated_at=clock_timestamp()
    where owner=new.owner and warmup_next_index between 1 and 4;
  return new;
end $$;
create trigger owner_time_zone_sweep_warmup_reschedule after insert or update of zone on atum_private.owner_time_zones
  for each row execute function atum_private.agent_sweep_warmup_zone_changed();

create function atum_private.agent_sweep_ensure_v11(p_owner uuid,p_assistant uuid)
returns atum_private.agent_sweep_state
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state;
begin
  s:=atum_private.agent_sweep_ensure(p_owner,p_assistant);
  return atum_private.agent_sweep_warmup_activate(s.agent);
end $$;

create function atum_private.agent_sweep_claim_v11(
  p_owner uuid,p_agent uuid,p_assistant uuid,p_executor uuid,p_execution_home text,
  p_lease_token uuid,p_lease_expires timestamptz,p_authority jsonb,p_input jsonb,p_queue boolean)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_sweep_state; p atum_private.agent_sweep_policy; result jsonb;
  prior atum_private.cloud_occurrences; v_converted jsonb; v_hash text; v_prior_index integer;
  v_now timestamptz:=clock_timestamp(); v_zone text; v_warm_due timestamptz; v_due timestamptz;
  v_kind text:='followup_sweep'; v_index integer; v_normal_due timestamptz; v_judgment timestamptz; v_occurrence uuid;
begin
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['profile','operation','requestId','leaseToken','activity'])
    or p_input->>'profile'<>'atum.agent-sweep/1.1' or p_input->>'operation'<>'claim'
    or not atum_private.json_uuid(p_input->'requestId') or not atum_private.json_uuid(p_input->'leaseToken')
    or not atum_private.agent_sweep_activity_valid(p_input->'activity')
  then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_converted:=jsonb_set(p_input,'{profile}','"atum.agent-sweep/1"'::jsonb,false);
  v_hash:=encode(extensions.digest(convert_to(v_converted::text,'utf8'),'sha256'),'hex');
  s:=atum_private.agent_sweep_ensure_v11(p_owner,p_assistant);
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into prior from atum_private.cloud_occurrences where agent=p_agent
    and sweep_claim_request=(p_input->>'requestId')::uuid for update;
  if found and prior.kind='warmup_nudge' then
    if prior.sweep_claim_fingerprint<>v_hash then
      raise exception 'matrix_conflict' using errcode='PT409',detail='request_conflict'; end if;
    v_prior_index:=prior.sweep_warmup_index;
    update atum_private.cloud_occurrences set kind='followup_sweep',sweep_warmup_index=null where id=prior.id;
    result:=atum_private.agent_sweep_claim(p_owner,p_agent,p_assistant,p_executor,p_execution_home,
      p_lease_token,p_lease_expires,p_authority,v_converted,p_queue);
    update atum_private.cloud_occurrences set kind='warmup_nudge',sweep_warmup_index=v_prior_index where id=prior.id;
    return atum_private.agent_sweep_response_v11(result,'warmup_nudge',v_prior_index,
      to_timestamp(prior.occurrence_at_ms/1000.0),s.warmup_anchor_at);
  end if;
  select * into p from atum_private.agent_sweep_policy where singleton;
  select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
  -- The warm-up exists only inside the first 48 hours. A zone that arrives late, a re-enablement or a
  -- device returning after the window retires the remaining nudges instead of firing a stale one.
  if s.warmup_next_index between 1 and 4 and v_now>=s.warmup_anchor_at+interval '48 hours' then
    update atum_private.agent_sweep_state set warmup_next_index=5,warmup_next_due_at=null,
      updated_at=v_now where agent=p_agent returning * into s;
  end if;
  if s.warmup_next_index between 1 and 4 and v_zone is not null then
    v_warm_due:=greatest(
      atum_private.agent_sweep_warmup_due(s.warmup_anchor_at,s.warmup_next_index,v_zone),
      s.warmup_next_due_at);
    if s.warmup_next_due_at is distinct from v_warm_due then
      update atum_private.agent_sweep_state set warmup_next_due_at=v_warm_due,updated_at=v_now
        where agent=p_agent returning * into s;
    end if;
  end if;
  if v_warm_due is not null and v_warm_due<=v_now
    and (s.next_due_at>v_now or v_warm_due<=s.next_due_at) then
    v_kind:='warmup_nudge'; v_index:=s.warmup_next_index; v_due:=v_warm_due;
    v_normal_due:=s.next_due_at; v_judgment:=s.next_judgment_at;
    update atum_private.agent_sweep_state set next_due_at=v_warm_due,next_judgment_at=null where agent=p_agent;
  else v_due:=s.next_due_at; end if;
  result:=atum_private.agent_sweep_claim(p_owner,p_agent,p_assistant,p_executor,p_execution_home,
    p_lease_token,p_lease_expires,p_authority,v_converted,p_queue);
  if v_kind='warmup_nudge' then
    update atum_private.agent_sweep_state set next_due_at=v_normal_due,next_judgment_at=v_judgment,
      updated_at=v_now where agent=p_agent;
  end if;
  if result->>'decision'='claimed' then
    v_occurrence:=(result->>'occurrenceId')::uuid;
    update atum_private.cloud_occurrences set kind=v_kind,sweep_warmup_index=v_index,
      sweep_protocol_profile='atum.agent-sweep/1.1',sweep_policy_version=2,
      occurrence_at_ms=floor(extract(epoch from v_due)*1000)::bigint where id=v_occurrence;
  end if;
  return atum_private.agent_sweep_response_v11(result,v_kind,v_index,v_due,s.warmup_anchor_at);
end $$;

alter function atum_private.agent_sweep_settle_valid(jsonb)
  rename to agent_sweep_settle_valid_pre_0328;
create function atum_private.agent_sweep_settle_valid(p_input jsonb)
returns boolean language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare normalized jsonb; v_compute bigint;
begin
  if p_input->>'profile'='atum.agent-sweep/1' then
    return atum_private.agent_sweep_settle_valid_pre_0328(p_input);
  end if;
  if p_input->>'profile'<>'atum.agent-sweep/1.1'
    or atum_private.json_int(p_input->'usage'->'computeSeconds',0,1800) is null
  then return false; end if;
  v_compute:=(p_input->'usage'->>'computeSeconds')::bigint;
  normalized:=jsonb_set(p_input,'{profile}','"atum.agent-sweep/1"'::jsonb,false);
  normalized:=jsonb_set(normalized,'{usage,computeSeconds}',to_jsonb(least(v_compute,120)),false);
  if normalized->>'disposition'='offer' and jsonb_array_length(normalized->'findingHashes')=0 then
    normalized:=jsonb_set(normalized,'{findingHashes}',jsonb_build_array(repeat('0',64)),false);
  end if;
  return atum_private.agent_sweep_settle_valid_pre_0328(normalized);
end $$;

create function atum_private.agent_sweep_settle_v11(
  p_owner uuid,p_agent uuid,p_execution_home text,p_input jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare o atum_private.cloud_occurrences; s atum_private.agent_sweep_state; result jsonb; internal_input jsonb:=p_input;
  v_now timestamptz:=clock_timestamp(); v_kind text; v_index integer; v_due timestamptz; v_zone text;
  v_was_completed boolean; v_normal_due timestamptz; v_streak integer; v_judgment timestamptz;
  v_checks_held integer; v_checks_used integer; v_models_held integer; v_models_used integer;
  v_model_held bigint; v_model_used bigint; v_attempt_charge integer; v_model_charge bigint;
begin
  if p_input->>'profile'<>'atum.agent-sweep/1.1' or not atum_private.agent_sweep_settle_valid(p_input)
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.agent-sweep-state:'||p_agent::text,316));
  select * into s from atum_private.agent_sweep_state where agent=p_agent for update;
  select * into o from atum_private.cloud_occurrences where id=(p_input->>'occurrenceId')::uuid
    and owner=p_owner and agent=p_agent and kind in ('followup_sweep','warmup_nudge')
    and execution_home=p_execution_home and sweep_protocol_profile='atum.agent-sweep/1.1' for update;
  if not found then raise exception 'matrix_not_found'; end if;
  v_kind:=o.kind; v_index:=o.sweep_warmup_index; v_was_completed:=o.state='completed';
  if v_kind='warmup_nudge' and (p_input->>'outcome'<>'answered' or p_input->>'disposition'<>'offer') then
    raise exception 'matrix_invalid' using detail='warmup_requires_offer'; end if;
  if v_kind='followup_sweep' and p_input->>'disposition'='offer'
    and jsonb_array_length(p_input->'findingHashes')=0 then
    raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_normal_due:=s.next_due_at; v_streak:=s.silent_streak; v_judgment:=s.next_judgment_at;
  v_checks_held:=s.checks_held; v_checks_used:=s.checks_used;
  v_models_held:=s.models_held; v_models_used:=s.models_used;
  v_model_held:=s.model_micro_protons_held; v_model_used:=s.model_micro_protons_used;
  if v_kind='warmup_nudge' then
    internal_input:=jsonb_set(internal_input,'{urgency}','"harm_before_morning"'::jsonb,true);
    internal_input:=jsonb_set(internal_input,'{findingHashes}',
      jsonb_build_array(encode(extensions.digest(convert_to(
        'atum.warmup-nudge/1:'||p_agent::text||':'||v_index::text,'utf8'),'sha256'),'hex')),false);
    update atum_private.cloud_occurrences set kind='followup_sweep',sweep_warmup_index=null where id=o.id;
  end if;
  result:=atum_private.agent_sweep_settle(p_owner,p_agent,p_execution_home,internal_input);
  if v_kind='warmup_nudge' then
    update atum_private.cloud_occurrences set kind='warmup_nudge',sweep_warmup_index=v_index,
      sweep_protocol_profile='atum.agent-sweep/1.1',sweep_policy_version=2 where id=o.id;
  end if;
  if not v_was_completed then
    v_attempt_charge:=case when p_execution_home='mac' and o.sweep_funding_lane='native_atum'
      then 1 else (p_input->'usage'->>'modelAttempts')::integer end;
    v_model_charge:=case when p_execution_home='mac' and o.sweep_funding_lane='native_atum'
      then coalesce(o.sweep_model_hold_micro_protons,0)
      else (p_input->'usage'->>'modelMicroProtons')::bigint end;
    update atum_private.agent_sweep_state set
      checks_held=greatest(0,v_checks_held-1),checks_used=least(24,v_checks_used+1),
      models_held=greatest(0,v_models_held-1),models_used=least(16,v_models_used+v_attempt_charge),
      model_micro_protons_held=greatest(0,v_model_held-coalesce(o.sweep_model_hold_micro_protons,0)),
      model_micro_protons_used=least(9007199254740991,v_model_used+v_model_charge)
      where agent=p_agent returning * into s;
    if v_kind='warmup_nudge' then
      if result->>'disposition'='offer' then
        update atum_private.agent_sweep_state set next_due_at=v_normal_due,silent_streak=v_streak,
          next_judgment_at=v_judgment,warmup_next_index=v_index+1,warmup_release_count=0,
          warmup_next_due_at=case when v_index<4 then atum_private.agent_sweep_warmup_due(
            warmup_anchor_at,v_index+1,(select zone from atum_private.owner_time_zones where owner=p_owner)) end,
          updated_at=v_now where agent=p_agent returning * into s;
      else
        select zone into v_zone from atum_private.owner_time_zones where owner=p_owner;
        update atum_private.agent_sweep_state set next_due_at=v_normal_due,silent_streak=v_streak,
          next_judgment_at=v_judgment,warmup_next_due_at=atum_private.agent_sweep_local_window(
            v_now+interval '10 minutes',v_zone,8,21),updated_at=v_now where agent=p_agent returning * into s;
      end if;
    else
      v_due:=atum_private.agent_sweep_next_normal_due(p_agent,s.warmup_anchor_at,v_now);
      update atum_private.agent_sweep_state set next_due_at=v_due,updated_at=v_now
        where agent=p_agent returning * into s;
    end if;
  else
    v_due:=case when v_kind='warmup_nudge' then coalesce(s.warmup_next_due_at,s.next_due_at) else s.next_due_at end;
  end if;
  if v_kind='warmup_nudge' then v_due:=coalesce(s.warmup_next_due_at,s.next_due_at); end if;
  result:=atum_private.agent_sweep_response_v11(result,v_kind,v_index,v_due,s.warmup_anchor_at)
    ||jsonb_build_object('nextDueAt',floor(extract(epoch from v_due)*1000)::bigint);
  update atum_private.cloud_occurrences set sweep_settlement_result=result where id=o.id;
  return result;
end $$;

revoke all on function atum_private.agent_sweep_local_window(timestamptz,text,integer,integer),
  atum_private.agent_sweep_warmup_due(timestamptz,integer,text,integer,integer),
  atum_private.agent_sweep_effective_limits(timestamptz,timestamptz),
  atum_private.agent_sweep_next_normal_due(uuid,timestamptz,timestamptz),
  atum_private.agent_sweep_policy_json_v11(atum_private.agent_sweep_policy,timestamptz,timestamptz),
  atum_private.agent_sweep_response_v11(jsonb,text,integer,timestamptz,timestamptz),
  atum_private.agent_sweep_warmup_activate(uuid),atum_private.agent_sweep_warmup_lifecycle(),
  atum_private.agent_sweep_warmup_zone_changed(),atum_private.agent_sweep_ensure_v11(uuid,uuid),
  atum_private.agent_sweep_claim_v11(uuid,uuid,uuid,uuid,text,uuid,timestamptz,jsonb,jsonb,boolean),
  atum_private.agent_sweep_cancel_claim_v11(uuid,text,timestamptz),
  atum_private.agent_sweep_cloud_dispatch_v11(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_native_dispatch_v11(uuid,uuid,jsonb,text,boolean),
  atum_private.agent_sweep_release_valid_v11(jsonb),
  atum_private.agent_sweep_release_v11(uuid,uuid,text,uuid,jsonb),
  atum_private.agent_sweep_cloud_release_v11(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_settle_v11(uuid,uuid,text,jsonb),
  atum_private.agent_sweep_settle_valid_pre_0328(jsonb),
  atum_private.agent_sweep_occurrence_profile(),
  atum_private.agent_sweep_hold_native_warmup_publication(),
  atum_private.agent_sweep_warmup_publication_receipt(),
  atum_private.agent_sweep_warmup_retire(),
  atum_private.agent_sweep_warmup_setting_change(),
  atum_private.cloud_controller_agent_sweep_pre_0328(uuid,text,uuid,jsonb),
  atum_private.matrix_agent_sweep_executor_pre_0328(uuid,uuid,jsonb,text,boolean),
  atum_private.agent_sweep_erase_pre_0328(uuid,uuid),
  atum_private.agent_home_authority_admit_pre_0328(uuid,uuid,text,jsonb,text,boolean),
  atum_private.cloud_controller_agent_pre_0328(uuid,text,uuid,jsonb),
  atum_private.cloud_controller_occurrence_pre_0328(uuid,text,uuid,jsonb),
  atum_private.agent_sweep_suppress_offer_pre_0328(uuid,text)
  ,atum_private.agent_sweep_native_publication_stage_allowed_pre_0328(uuid,uuid,uuid)
  ,atum_private.agent_sweep_pending_publications_pre_0328(integer)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

revoke all on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean),
  atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb),atum.agent_sweep_erase(uuid,uuid),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid),
  atum.agent_sweep_pending_publications(integer)
  from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb),
  atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean),
  atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb),atum.agent_sweep_erase(uuid,uuid),
  atum.agent_home_authority_admit(uuid,uuid,text,jsonb,text,boolean),
  atum.cloud_controller_agent(uuid,text,uuid,jsonb),
  atum.cloud_controller_occurrence(uuid,text,uuid,jsonb),
  atum.agent_sweep_native_publication_stage_allowed(uuid,uuid,uuid),
  atum.agent_sweep_pending_publications(integer)
  to service_role;

commit;
