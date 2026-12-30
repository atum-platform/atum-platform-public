-- Verify that a populated upgrade preserves every pre-existing app row while
-- allowing only the reviewed, inactive Skinexa candidate seed from 0266.
create temporary table populated_upgrade_app_baseline (
  id uuid primary key,
  slug text not null,
  display_name text not null,
  verification_tier text not null,
  status text not null,
  active_version_id uuid,
  disabled_at timestamptz,
  disabled_reason text,
  created_at timestamptz not null,
  updated_at timestamptz not null
) on commit preserve rows;

insert into populated_upgrade_app_baseline
select * from jsonb_to_recordset(:'app_baseline'::jsonb) as baseline(
  id uuid,
  slug text,
  display_name text,
  verification_tier text,
  status text,
  active_version_id uuid,
  disabled_at timestamptz,
  disabled_reason text,
  created_at timestamptz,
  updated_at timestamptz
);

do $verify$
declare
  skinexa_id constant uuid := '337ead93-5add-4977-b4c9-88a6cdc531bc';
  moon_id constant uuid := '00000000-0000-4000-8000-000000000002';
  changed_or_deleted text;
  unexpected_metadata text;
  unexpected_new text;
  documented_backfill_count integer;
  inert_candidate_count integer;
  active_authority_count integer;
begin
  if not exists(select 1 from populated_upgrade_app_baseline) then
    raise exception 'populated_upgrade_app_baseline_empty';
  end if;

  select string_agg(baseline.id::text,',' order by baseline.id)
  into changed_or_deleted
  from populated_upgrade_app_baseline baseline
  left join atum.apps current on current.id=baseline.id
  where current.id is null
    or row(current.slug,current.display_name,current.verification_tier,current.status,
      current.active_version_id,current.disabled_at,current.disabled_reason,
      current.created_at)
      is distinct from
      row(baseline.slug,baseline.display_name,baseline.verification_tier,baseline.status,
        baseline.active_version_id,baseline.disabled_at,baseline.disabled_reason,
        baseline.created_at)
    or (current.updated_at is distinct from baseline.updated_at and not (
      current.id=moon_id
      and current.updated_at>baseline.updated_at
      and current.room_context_profile='atum.turn-room/1'
      and current.room_avatar='☾'
      and current.advisory_context_profile='atum.turn-advisory/1'
    ));
  if changed_or_deleted is not null then
    raise exception 'populated_upgrade_preexisting_app_changed_or_deleted:%',changed_or_deleted;
  end if;

  select count(*) into documented_backfill_count
  from populated_upgrade_app_baseline baseline
  join atum.apps current on current.id=baseline.id
  where baseline.id=moon_id and baseline.slug='moon'
    and current.updated_at>baseline.updated_at
    and current.room_context_profile='atum.turn-room/1'
    and current.room_avatar='☾'
    and current.advisory_context_profile='atum.turn-advisory/1';
  if documented_backfill_count<>1 then
    raise exception 'populated_upgrade_moon_metadata_backfill_missing';
  end if;

  select string_agg(current.id::text,',' order by current.id)
  into unexpected_metadata
  from populated_upgrade_app_baseline baseline
  join atum.apps current on current.id=baseline.id
  where current.id<>moon_id and (
    current.room_context_profile is not null
    or current.room_avatar<>''
    or current.advisory_context_profile is not null
  );
  if unexpected_metadata is not null then
    raise exception 'populated_upgrade_unexpected_app_metadata:%',unexpected_metadata;
  end if;

  select string_agg(current.id::text||':'||current.status,',' order by current.id)
  into unexpected_new
  from atum.apps current
  where not exists(select 1 from populated_upgrade_app_baseline baseline where baseline.id=current.id)
    and current.id<>skinexa_id;
  if unexpected_new is not null then
    raise exception 'populated_upgrade_unexpected_new_app:%',unexpected_new;
  end if;

  select count(*) into inert_candidate_count
  from atum.apps current
  where current.id=skinexa_id
    and not exists(select 1 from populated_upgrade_app_baseline baseline where baseline.id=current.id)
    and current.status='disabled'
    and current.active_version_id is null
    and current.launch_policy='disabled'
    and not current.connection_required;
  if inert_candidate_count<>1 then
    raise exception 'populated_upgrade_skinexa_candidate_not_inert';
  end if;

  select
    (select count(*) from atum.app_versions where app_id=skinexa_id and status='approved')
    + (select count(*) from atum.app_service_credentials where app_id=skinexa_id
        and revoked_at is null and not_before<=clock_timestamp()
        and (expires_at is null or expires_at>clock_timestamp()))
    + (select count(*) from atum.app_launch_eligible_apps where app_id=skinexa_id)
    + (select count(*) from atum.app_launch_endpoints where app_id=skinexa_id and enabled)
    + (select count(*) from atum.app_claims where app_id=skinexa_id and status in ('pending','redeemed'))
    + (select count(*) from atum.app_installations where app_id=skinexa_id and status='active')
    + (select count(*) from atum.app_account_links where app_id=skinexa_id
        and authority_state in ('provisional','active'))
    + (select count(*) from atum.app_link_initiations where app_id=skinexa_id
        and state in ('issued','bound'))
    + (select count(*) from atum.app_launch_codes where app_id=skinexa_id
        and state in ('prepared','signed','redeemed') and expires_at>clock_timestamp())
    + (select count(*) from atum_private.app_bots where app_id=skinexa_id
        and state in ('acceptance','active'))
    + (select count(*) from atum_private.app_bot_devices where app_id=skinexa_id
        and published_at is not null)
  into active_authority_count;
  if active_authority_count<>0 then
    raise exception 'populated_upgrade_skinexa_active_authority:%',active_authority_count;
  end if;
end
$verify$;

select 'APP_REGISTRY_POPULATED_UPGRADE_OK preexisting_rows_preserved=true moon_metadata_backfill=verified skinexa_candidate_inert=true';
