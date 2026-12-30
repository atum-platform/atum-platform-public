-- Owner-managed DeepSeek foundation. This records sanitized authoritative usage
-- after a managed provider run. Admission, reservation, grants, checkout,
-- payment, and customer-facing projection remain separate server authorities.

create table atum.commercial_shadow_runs (
  id uuid primary key default gen_random_uuid(),
  idempotency_key text not null unique
    check (char_length(idempotency_key) between 16 and 200 and idempotency_key !~ '[[:space:]]'),
  internal_subject_id uuid not null,
  owner_reservation_id uuid,
  run_mode text not null check (run_mode in ('fixture','live')),
  gateway text not null check (gateway = 'litellm'),
  access_alias text not null check (access_alias ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  alias_version text not null check (char_length(alias_version) between 1 and 100),
  provider text not null check (provider ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  provider_model text not null check (char_length(provider_model) between 1 and 200),
  provider_price_book_version text not null check (char_length(provider_price_book_version) between 1 and 200),
  rate_cache_hit_100_picodollars bigint not null check (rate_cache_hit_100_picodollars >= 0),
  rate_cache_miss_100_picodollars bigint not null check (rate_cache_miss_100_picodollars >= 0),
  rate_output_100_picodollars bigint not null check (rate_output_100_picodollars >= 0),
  wholesale_cost_100_picodollars bigint not null check (wholesale_cost_100_picodollars >= 0),
  input_tokens bigint not null check (input_tokens >= 0),
  output_tokens bigint not null check (output_tokens >= 0),
  cache_read_tokens bigint not null check (cache_read_tokens >= 0),
  cache_write_tokens bigint not null check (cache_write_tokens >= 0),
  reasoning_tokens bigint not null check (reasoning_tokens >= 0 and reasoning_tokens <= output_tokens),
  prompt_tokens bigint not null check (prompt_tokens >= 0),
  total_tokens bigint not null check (total_tokens >= 0),
  api_calls integer not null check (api_calls between 1 and 20),
  tool_call_count integer not null check (tool_call_count between 1 and 100),
  raw_provider_usage jsonb not null check (
    jsonb_typeof(raw_provider_usage) = 'array'
    and jsonb_array_length(raw_provider_usage) between 1 and 20
    and pg_column_size(raw_provider_usage) <= 32768
  ),
  result_sha256 text not null check (result_sha256 ~ '^[0-9a-f]{64}$'),
  hermes_source_commit text not null check (hermes_source_commit ~ '^[0-9a-f]{40}$'),
  provider_observed_at timestamptz not null,
  recorded_at timestamptz not null default now(),
  evidence_digest bytea not null check (octet_length(evidence_digest) = 32),
  evidence_payload jsonb not null check (
    jsonb_typeof(evidence_payload) = 'object' and pg_column_size(evidence_payload) <= 65536
  ),
  constraint commercial_shadow_prompt_arithmetic check (
    prompt_tokens = input_tokens + cache_read_tokens + cache_write_tokens
  ),
  constraint commercial_shadow_total_arithmetic check (total_tokens = prompt_tokens + output_tokens),
  constraint commercial_shadow_deepseek_cache_write check (cache_write_tokens = 0)
);

create index commercial_shadow_runs_subject_time_idx
  on atum.commercial_shadow_runs(internal_subject_id,provider_observed_at desc,id desc);
create index commercial_shadow_runs_price_book_idx
  on atum.commercial_shadow_runs(provider_price_book_version,provider_observed_at desc);

alter table atum.commercial_shadow_runs enable row level security;
revoke all on atum.commercial_shadow_runs from public,anon,authenticated,service_role;

create trigger commercial_shadow_runs_append_only
  before update or delete on atum.commercial_shadow_runs
  for each row execute function atum.guard_action_append_only();

create function atum.record_commercial_shadow_run(payload jsonb)
returns uuid
language plpgsql
security definer
set search_path = ''
set timezone = 'UTC'
as $$
declare
  allowed_payload_keys constant text[] := array[
    'idempotency_key','internal_subject_id','owner_reservation_id','run_mode','gateway','access_alias','alias_version',
    'provider','provider_model','provider_price_book_version','rates_100_picodollars_per_token',
    'wholesale_cost_100_picodollars','canonical_usage','tool_call_count','raw_provider_usage',
    'result_sha256','hermes_source_commit','provider_observed_at','evidence_digest_sha256'
  ];
  allowed_attempt_keys constant text[] := array['provider_request_id','provider_model','raw_usage'];
  allowed_usage_keys constant text[] := array[
    'prompt_tokens','prompt_cache_hit_tokens','prompt_cache_miss_tokens','completion_tokens',
    'completion_tokens_details','total_tokens'
  ];
  allowed_canonical_keys constant text[] := array[
    'input_tokens','output_tokens','cache_read_tokens','cache_write_tokens','reasoning_tokens',
    'prompt_tokens','total_tokens','request_count'
  ];
  allowed_rate_keys constant text[] := array['cache_hit_input','cache_miss_input','output'];
  existing atum.commercial_shadow_runs%rowtype;
  attempt jsonb;
  usage jsonb;
  details jsonb;
  payload_digest bytea;
  attempt_prompt bigint;
  attempt_hit bigint;
  attempt_miss bigint;
  attempt_output bigint;
  attempt_reasoning bigint;
  attempt_total bigint;
  sum_input bigint := 0;
  sum_output bigint := 0;
  sum_cache_read bigint := 0;
  sum_reasoning bigint := 0;
  sum_prompt bigint := 0;
  sum_total bigint := 0;
  input_count bigint;
  output_count bigint;
  cache_read_count bigint;
  cache_write_count bigint;
  reasoning_count bigint;
  prompt_count bigint;
  total_count bigint;
  request_count integer;
  hit_rate bigint;
  miss_rate bigint;
  output_rate bigint;
  stated_cost bigint;
  calculated_cost numeric;
  inserted_id uuid;
begin
  if jsonb_typeof(payload) <> 'object'
     or exists(select 1 from jsonb_object_keys(payload) key where not (key = any(allowed_payload_keys)))
     or exists(select 1 from unnest(allowed_payload_keys) key where not (payload ? key)) then
    raise exception 'commercial_shadow_payload_invalid' using errcode = '22023';
  end if;

  if jsonb_typeof(payload->'canonical_usage') <> 'object'
     or exists(select 1 from jsonb_object_keys(payload->'canonical_usage') key where not (key = any(allowed_canonical_keys)))
     or exists(select 1 from unnest(allowed_canonical_keys) key where not (payload->'canonical_usage' ? key))
     or jsonb_typeof(payload->'rates_100_picodollars_per_token') <> 'object'
     or exists(select 1 from jsonb_object_keys(payload->'rates_100_picodollars_per_token') key where not (key = any(allowed_rate_keys)))
     or exists(select 1 from unnest(allowed_rate_keys) key where not (payload->'rates_100_picodollars_per_token' ? key))
     or jsonb_typeof(payload->'raw_provider_usage') <> 'array'
     or jsonb_array_length(payload->'raw_provider_usage') not between 1 and 20
     or payload->>'evidence_digest_sha256' !~ '^[0-9a-f]{64}$' then
    raise exception 'commercial_shadow_payload_invalid' using errcode = '22023';
  end if;

  begin
    input_count := (payload->'canonical_usage'->>'input_tokens')::bigint;
    output_count := (payload->'canonical_usage'->>'output_tokens')::bigint;
    cache_read_count := (payload->'canonical_usage'->>'cache_read_tokens')::bigint;
    cache_write_count := (payload->'canonical_usage'->>'cache_write_tokens')::bigint;
    reasoning_count := (payload->'canonical_usage'->>'reasoning_tokens')::bigint;
    prompt_count := (payload->'canonical_usage'->>'prompt_tokens')::bigint;
    total_count := (payload->'canonical_usage'->>'total_tokens')::bigint;
    request_count := (payload->'canonical_usage'->>'request_count')::integer;
    hit_rate := (payload->'rates_100_picodollars_per_token'->>'cache_hit_input')::bigint;
    miss_rate := (payload->'rates_100_picodollars_per_token'->>'cache_miss_input')::bigint;
    output_rate := (payload->'rates_100_picodollars_per_token'->>'output')::bigint;
    stated_cost := (payload->>'wholesale_cost_100_picodollars')::bigint;
  exception when others then
    raise exception 'commercial_shadow_numeric_invalid' using errcode = '22023';
  end;

  if least(input_count,output_count,cache_read_count,cache_write_count,reasoning_count,
           prompt_count,total_count,request_count,hit_rate,miss_rate,output_rate,stated_cost) < 0
     or request_count not between 1 and 20
     or reasoning_count > output_count
     or cache_write_count <> 0
     or prompt_count <> input_count + cache_read_count + cache_write_count
     or total_count <> prompt_count + output_count then
    raise exception 'commercial_shadow_usage_invalid' using errcode = '22023';
  end if;

  for attempt in select value from jsonb_array_elements(payload->'raw_provider_usage') loop
    if jsonb_typeof(attempt) <> 'object'
       or exists(select 1 from jsonb_object_keys(attempt) key where not (key = any(allowed_attempt_keys)))
       or exists(select 1 from unnest(allowed_attempt_keys) key where not (attempt ? key))
       or jsonb_typeof(attempt->'raw_usage') <> 'object'
       or exists(select 1 from jsonb_object_keys(attempt->'raw_usage') key where not (key = any(allowed_usage_keys)))
       or exists(select 1 from unnest(allowed_usage_keys) key where not (attempt->'raw_usage' ? key))
       or jsonb_typeof(attempt->'raw_usage'->'completion_tokens_details') <> 'object'
       or (select array_agg(key order by key) from jsonb_object_keys(attempt->'raw_usage'->'completion_tokens_details') key)
          is distinct from array['reasoning_tokens']::text[]
       or char_length(attempt->>'provider_request_id') not between 1 and 200
       or char_length(attempt->>'provider_model') not between 1 and 200
       or attempt->>'provider_model' <> payload->>'provider_model' then
      raise exception 'commercial_shadow_attempt_invalid' using errcode = '22023';
    end if;
    usage := attempt->'raw_usage';
    details := usage->'completion_tokens_details';
    begin
      attempt_prompt := (usage->>'prompt_tokens')::bigint;
      attempt_hit := (usage->>'prompt_cache_hit_tokens')::bigint;
      attempt_miss := (usage->>'prompt_cache_miss_tokens')::bigint;
      attempt_output := (usage->>'completion_tokens')::bigint;
      attempt_reasoning := (details->>'reasoning_tokens')::bigint;
      attempt_total := (usage->>'total_tokens')::bigint;
    exception when others then
      raise exception 'commercial_shadow_attempt_numeric_invalid' using errcode = '22023';
    end;
    if least(attempt_prompt,attempt_hit,attempt_miss,attempt_output,attempt_reasoning,attempt_total) < 0
       or attempt_prompt <> attempt_hit + attempt_miss
       or attempt_total <> attempt_prompt + attempt_output
       or attempt_reasoning > attempt_output then
      raise exception 'commercial_shadow_attempt_usage_invalid' using errcode = '22023';
    end if;
    sum_input := sum_input + attempt_miss;
    sum_output := sum_output + attempt_output;
    sum_cache_read := sum_cache_read + attempt_hit;
    sum_reasoning := sum_reasoning + attempt_reasoning;
    sum_prompt := sum_prompt + attempt_prompt;
    sum_total := sum_total + attempt_total;
  end loop;

  if request_count <> jsonb_array_length(payload->'raw_provider_usage')
     or row(input_count,output_count,cache_read_count,reasoning_count,prompt_count,total_count)
        is distinct from row(sum_input,sum_output,sum_cache_read,sum_reasoning,sum_prompt,sum_total) then
    raise exception 'commercial_shadow_provider_aggregate_mismatch' using errcode = '22023';
  end if;

  calculated_cost := cache_read_count::numeric * hit_rate::numeric
    + input_count::numeric * miss_rate::numeric
    + output_count::numeric * output_rate::numeric;
  if calculated_cost > 9223372036854775807::numeric or calculated_cost <> stated_cost::numeric then
    raise exception 'commercial_shadow_cost_mismatch' using errcode = '22023';
  end if;

  payload_digest := decode(payload->>'evidence_digest_sha256','hex');
  select * into existing from atum.commercial_shadow_runs
    where idempotency_key = payload->>'idempotency_key';
  if existing.id is not null then
    if existing.evidence_digest <> payload_digest
       or existing.evidence_payload <> payload - 'evidence_digest_sha256' then
      raise exception 'commercial_shadow_idempotency_conflict' using errcode = '22023';
    end if;
    return existing.id;
  end if;

  insert into atum.commercial_shadow_runs(
    idempotency_key,internal_subject_id,owner_reservation_id,run_mode,gateway,access_alias,alias_version,
    provider,provider_model,provider_price_book_version,
    rate_cache_hit_100_picodollars,rate_cache_miss_100_picodollars,rate_output_100_picodollars,
    wholesale_cost_100_picodollars,input_tokens,output_tokens,cache_read_tokens,cache_write_tokens,
    reasoning_tokens,prompt_tokens,total_tokens,api_calls,tool_call_count,raw_provider_usage,
    result_sha256,hermes_source_commit,provider_observed_at,evidence_digest,evidence_payload
  ) values (
    payload->>'idempotency_key',(payload->>'internal_subject_id')::uuid,
    nullif(payload->>'owner_reservation_id','')::uuid,payload->>'run_mode',
    payload->>'gateway',payload->>'access_alias',payload->>'alias_version',payload->>'provider',
    payload->>'provider_model',payload->>'provider_price_book_version',hit_rate,miss_rate,output_rate,
    stated_cost,input_count,output_count,cache_read_count,cache_write_count,reasoning_count,prompt_count,
    total_count,request_count,(payload->>'tool_call_count')::integer,payload->'raw_provider_usage',
    payload->>'result_sha256',payload->>'hermes_source_commit',(payload->>'provider_observed_at')::timestamptz,
    payload_digest,payload - 'evidence_digest_sha256'
  )
  on conflict (idempotency_key) do nothing
  returning id into inserted_id;

  if inserted_id is not null then return inserted_id; end if;
  select * into existing from atum.commercial_shadow_runs
    where idempotency_key = payload->>'idempotency_key';
  if existing.evidence_digest <> payload_digest
     or existing.evidence_payload <> payload - 'evidence_digest_sha256' then
    raise exception 'commercial_shadow_idempotency_conflict' using errcode = '22023';
  end if;
  return existing.id;
exception
  when invalid_text_representation or datetime_field_overflow then
    raise exception 'commercial_shadow_payload_invalid' using errcode = '22023';
end;
$$;

revoke all on function atum.record_commercial_shadow_run(jsonb)
  from public,anon,authenticated;
grant execute on function atum.record_commercial_shadow_run(jsonb) to service_role;
