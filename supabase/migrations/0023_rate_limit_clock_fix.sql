-- Forward repair for deployments that applied 0008 with a PL/pgSQL variable
-- named current_time, which collides with PostgreSQL's CURRENT_TIME keyword.
create or replace function atum.check_rate_limit(
  bucket_key text,
  limit_count integer,
  window_seconds integer
)
returns table (allowed boolean, remaining integer, retry_after_seconds integer)
language plpgsql
security definer
set search_path = ''
as $$
declare
  observed_at timestamptz := clock_timestamp();
  current_window timestamptz;
  next_count integer;
begin
  if bucket_key is null or bucket_key = '' or char_length(bucket_key) > 256 then
    raise exception 'invalid rate-limit bucket' using errcode = '22023';
  end if;
  if limit_count < 1 or window_seconds < 1 or window_seconds > 86400 then
    raise exception 'invalid rate-limit configuration' using errcode = '22023';
  end if;

  current_window := to_timestamp(
    floor(extract(epoch from observed_at) / window_seconds) * window_seconds
  );

  insert into atum.rate_limits as rate_limit (bucket, window_start, count)
  values (bucket_key, current_window, 1)
  on conflict (bucket, window_start)
  do update set count = rate_limit.count + 1
  returning count into next_count;

  delete from atum.rate_limits as expired
  where expired.window_start < observed_at - interval '1 day';

  allowed := next_count <= limit_count;
  remaining := greatest(limit_count - next_count, 0);
  retry_after_seconds := greatest(
    1,
    ceil(extract(epoch from current_window + make_interval(secs => window_seconds) - observed_at))::integer
  );
  return next;
end;
$$;

revoke all on function atum.check_rate_limit(text, integer, integer) from public, anon, authenticated;
grant execute on function atum.check_rate_limit(text, integer, integer) to service_role;
