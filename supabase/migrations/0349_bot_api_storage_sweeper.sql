-- 0349: bounded Bot API object-retention authority.
--
-- The database selects only objects older than 31 days in the two Bot API prefixes and excludes
-- objects still needed by active webhook or outbound delivery. The Shell performs the destructive
-- step through the supported Supabase Storage API; this migration never deletes storage.objects.
begin;
set local lock_timeout='5s';

do $$ begin
  if to_regclass('storage.objects') is null
    or to_regclass('storage.buckets') is null
    or to_regclass('atum_private.bot_api_media') is null
    or to_regclass('atum_private.bot_api_deliveries') is null
    or to_regclass('atum_private.bot_api_outbound') is null
    or to_regclass('atum_private.bot_api_admissions') is null
    or not exists(select 1 from storage.buckets where id='atum-messaging-v1' and not public) then
    raise exception '0349 refused: Bot API storage predecessors are absent';
  end if;
  if not exists(select 1 from information_schema.columns
      where table_schema='storage' and table_name='objects' and column_name='created_at') then
    raise exception '0349 refused: storage.objects.created_at is absent';
  end if;
end $$;

create function atum.bot_api_storage_sweep_candidates(
  p_now timestamptz default clock_timestamp(),
  p_limit integer default 1000
) returns text[]
language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare paths text[];
begin
  if p_now is null or p_limit not between 1 and 1000 then
    raise exception 'bot_api_invalid' using errcode='22023';
  end if;

  select coalesce(array_agg(candidate.name order by candidate.created_at,candidate.name),'{}'::text[])
  into paths
  from (
    with protected_refs(object_ref) as materialized (
      select photo->>'object_ref'
      from atum_private.bot_api_outbound outbound,
        lateral jsonb_array_elements(case
          when jsonb_typeof(outbound.request->'photo_sizes')='array'
            then outbound.request->'photo_sizes'
          else '[]'::jsonb end) photo
      where outbound.state in('reserved','leased','unknown')
      union
      select media.object_ref
      from atum_private.bot_api_media media
      join atum_private.bot_api_deliveries delivery
        on delivery.app_id=media.app_id and delivery.chat_id=media.chat_id
      join atum_private.bot_api_admissions admission on admission.id=delivery.admission_id,
        lateral jsonb_array_elements(case
          when jsonb_typeof(admission.public_update#>'{message,photo}')='array'
            then admission.public_update#>'{message,photo}'
          else '[]'::jsonb end) photo
      where delivery.state in('pending','retry','leased','paused')
        and photo->>'file_id'=media.file_id
    )
    select object.name,object.created_at
    from storage.objects object
    where object.bucket_id='atum-messaging-v1'
      and (object.name like 'bot-api-objects/%' or object.name like 'bot-api-ingress/%')
      and object.created_at<p_now-interval '31 days'
      and not exists(select 1 from protected_refs protected where protected.object_ref=object.name)
    order by object.created_at,object.name
    limit p_limit
  ) candidate;
  return paths;
end $$;

create function atum.bot_api_storage_retention_receipt() returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object(
    'bucket','atum-messaging-v1',
    'bot-api-objects/',31,
    'bot-api-ingress/',31,
    'batch_limit',1000,
    'schedule_utc','17 3 * * *',
    'mechanism','vercel-cron-storage-api',
    'migration','0349'
  )
$$;

revoke all on function atum.bot_api_storage_sweep_candidates(timestamptz,integer),
  atum.bot_api_storage_retention_receipt()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function atum.bot_api_storage_sweep_candidates(timestamptz,integer),
  atum.bot_api_storage_retention_receipt() to service_role;

commit;
