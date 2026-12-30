-- The agent home: one durable queue, home generation pointer and status outbox per agent
-- (S1 build plan §3.5; contract spec/agent-home/v1). Reserved as 0175 in C0, renumbered
-- 0182 and placed after the device registry (0180) and occurrences (0181) it references.
--
-- One writer, one queue per agent. The controller resource `agent` (POST
-- /api/matrix/v1/cloud/controller/agent) runs enqueue, receipt, wake, take, dispatched,
-- release, commit, learn, abandon, outbox, published and home. Every operation authenticates
-- the controller credential and derives the owner and agent from the trusted enrollment,
-- under the owner serial (0159) taken before any row lock.
--
-- The fence: commit, learn and abandon require the agent's current lease token AND
-- cloud_lease_generations.generation = leaseGeneration (else stale_term), and commit and
-- learn advance the home pointer only from expectedGeneration (else stale_generation). A
-- commit runs, in ONE transaction, atum.cloud_controller_invocation(complete) (or the
-- occurrence completion), the pointer and its history, an outbox row carrying that
-- completion's transaction_id, and the item `done`. A stale controller is refused by this
-- compare-and-swap, not by a lock only one host can see. Every outcome writes an outbox row,
-- so a turn never ends in silence: abandon completes a dispatched item as `uncertain` (a
-- reservation exists) and drops a pre-dispatch one under a DA-minted transaction.
-- Prompt content never lands here: outbox bodies and home bytes live sealed in S3; this
-- stores only their keys and SHA-256.
--
-- Also: switching an agent back to `local` (0179) is refused while an item is taken.
-- Rollback: supabase/rollbacks/0182_cloud_agent_home.down.sql.
begin;

create table atum_private.cloud_agent_queue (
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  seq bigint generated always as identity,
  source text not null check (source in ('matrix','occurrence','followup')),
  room_id text check (room_id ~ '^![!-~]+$' and length(room_id)<=1024),
  event_id text check (event_id ~ '^\$[!-~]+$' and length(event_id)<=1024),
  occurrence_id uuid,
  parent_invocation uuid,
  wait_device_service uuid references atum_private.device_services(device_service_id) on delete restrict,
  request_hash text check (request_hash ~ '^[a-f0-9]{64}$'),
  hash_version smallint not null default 2 check (hash_version=2),
  origin_kind text not null check (origin_kind in ('device','other','schedule')),
  origin_device_service uuid,
  origin_assertion_hash text check (origin_assertion_hash ~ '^[A-Za-z0-9_-]{43}$'),
  origin_receipt_event text check (origin_receipt_event ~ '^\$[!-~]+$' and length(origin_receipt_event)<=1024),
  sender_device text check (sender_device ~ '^[!-~]{1,255}$'),
  enqueued_at timestamptz not null default clock_timestamp(),
  state text not null check (state in ('queued','waiting_device','taken','done','dropped')),
  taken_lease_generation bigint check (taken_lease_generation >= 1),
  taken_lease_token_hash text check (taken_lease_token_hash ~ '^[A-Za-z0-9_-]{43}$'),
  taken_at timestamptz,
  invocation_id uuid,
  dispatched boolean not null default false,
  terminal_reason text check (char_length(terminal_reason) between 1 and 32),
  primary key (agent_principal,seq),
  foreign key (agent_principal,occurrence_id) references atum_private.cloud_occurrences(agent,id),
  check (source<>'matrix' or (room_id is not null and event_id is not null and request_hash is not null and sender_device is not null
    and occurrence_id is null and parent_invocation is null and wait_device_service is null)),
  check (source<>'occurrence' or (occurrence_id is not null and origin_kind='schedule' and event_id is null and request_hash is null
    and parent_invocation is null and wait_device_service is null)),
  check (source<>'followup' or (room_id is not null and event_id is not null and request_hash is not null
    and parent_invocation is not null and wait_device_service is not null and occurrence_id is null)),
  check ((origin_kind='device')=(origin_device_service is not null and origin_assertion_hash is not null)),
  check (state<>'taken' or (taken_lease_generation is not null and taken_lease_token_hash is not null and taken_at is not null)),
  check (state not in ('queued','waiting_device') or (taken_lease_generation is null and taken_lease_token_hash is null and not dispatched)),
  check (not dispatched or invocation_id is not null),
  check ((state in ('done','dropped'))=(terminal_reason is not null))
);
-- Idempotent enqueue keys, per source (a follow-up names the same event as its original).
create unique index cloud_agent_queue_matrix on atum_private.cloud_agent_queue(agent_principal,room_id,event_id) where source='matrix';
create unique index cloud_agent_queue_occurrence on atum_private.cloud_agent_queue(agent_principal,occurrence_id) where source='occurrence';
create unique index cloud_agent_queue_followup on atum_private.cloud_agent_queue(agent_principal,parent_invocation,wait_device_service) where source='followup';
create index cloud_agent_queue_live on atum_private.cloud_agent_queue(agent_principal,state,seq) where state in ('queued','waiting_device','taken');
create index cloud_agent_queue_owner_live on atum_private.cloud_agent_queue(owner_principal) where state in ('queued','waiting_device','taken');

create table atum_private.cloud_agent_home (
  agent_principal uuid primary key references atum.principals(id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  generation bigint not null check (generation >= 1),
  manifest_key text not null check (length(manifest_key)<=200),
  manifest_sha256 text not null check (manifest_sha256 ~ '^[a-f0-9]{64}$'),
  size_bytes bigint not null check (size_bytes between 0 and 536870912),
  image_digest text not null check (image_digest ~ '^sha256:[a-f0-9]{64}$'),
  config_digest text not null check (config_digest ~ '^sha256:[a-f0-9]{64}$'),
  quiesced boolean not null,
  parent_generation bigint not null check (parent_generation=generation-1),
  committed_lease_generation bigint not null check (committed_lease_generation >= 1),
  committed_invocation uuid,
  committed_at timestamptz not null default clock_timestamp()
);
create table atum_private.cloud_agent_home_history (
  like atum_private.cloud_agent_home including defaults including constraints,
  primary key (agent_principal,generation)
);

create table atum_private.cloud_agent_outbox (
  outbox_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  queue_seq bigint,
  invocation_id uuid,
  occurrence_id uuid,
  kind text not null check (kind in ('answer','status','file')),
  status_code text check (status_code in ('stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full',
    'memory_not_saved','couldnt_verify_mac','resuming_on_device','attachment_unsupported','thread_unsupported','saved_to_drive',
    'saved_as_copy','save_unconfirmed','reply_unreadable')),
  body_sha256 text not null check (body_sha256 ~ '^[a-f0-9]{64}$'),
  body_key text not null check (length(body_key)<=200),
  transaction_id uuid not null unique,
  home_generation bigint check (home_generation >= 0),
  lease_generation bigint not null check (lease_generation >= 1),
  room_id text,
  event_id text,
  state text not null check (state in ('committed','published')),
  published_event text check (published_event ~ '^\$[!-~]+$' and length(published_event)<=1024),
  created_at timestamptz not null default clock_timestamp(),
  published_at timestamptz,
  foreign key (agent_principal,queue_seq) references atum_private.cloud_agent_queue(agent_principal,seq),
  check (kind<>'status' or status_code is not null),
  check (kind<>'answer' or status_code is null or status_code in ('memory_not_saved','saved_to_drive','saved_as_copy','save_unconfirmed')),
  check (kind<>'file' or status_code is null),
  check ((state='published')=(published_event is not null and published_at is not null))
);
create index cloud_agent_outbox_pending on atum_private.cloud_agent_outbox(agent_principal,created_at) where state='committed';

alter table atum_private.cloud_agent_queue enable row level security;
alter table atum_private.cloud_agent_home enable row level security;
alter table atum_private.cloud_agent_home_history enable row level security;
alter table atum_private.cloud_agent_outbox enable row level security;
revoke all on atum_private.cloud_agent_queue,atum_private.cloud_agent_home,atum_private.cloud_agent_home_history,atum_private.cloud_agent_outbox
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

-- ── Helpers ───────────────────────────────────────────────────────────────────────────
-- True when an object has every required key and no key outside required ∪ optional.
create function atum_private.json_keys_exact(p jsonb,p_required text[],p_optional text[] default '{}') returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p)='object'
    and not exists(select 1 from jsonb_object_keys(p) k where k<>all(p_required||p_optional))
    and not exists(select 1 from unnest(p_required) r where not p ? r)
$$;
-- A JSON number that is a safe integer in [p_min, p_max], or null.
create function atum_private.json_int(p jsonb,p_min bigint,p_max bigint) returns bigint
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case when jsonb_typeof(p)='number' and p::text ~ '^-?[0-9]{1,16}$' and p::text::bigint between p_min and p_max then p::text::bigint end
$$;
create function atum_private.json_uuid(p jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p)='string' and p#>>'{}' ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
$$;
create function atum_private.json_text(p jsonb,p_pattern text,p_max integer) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select jsonb_typeof(p)='string' and p#>>'{}' ~ p_pattern and length(p#>>'{}')<=p_max
$$;
-- leaseTokenHash (spec/agent-home/v1, spec/device-service/v1): b64u(sha256(utf8(token))).
create function atum_private.lease_token_hash(p_token text) returns text
language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select atum_private.b64u(extensions.digest(convert_to(p_token,'UTF8'),'sha256'))
$$;
-- An origin: {kind:'device',deviceServiceId,assertionHash} | {kind:'other'} | {kind:'schedule'}.
create function atum_private.cloud_agent_origin_valid(p jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case p->>'kind'
    when 'device' then atum_private.json_keys_exact(p,array['kind','deviceServiceId','assertionHash'])
      and atum_private.json_uuid(p->'deviceServiceId') and atum_private.json_text(p->'assertionHash','^[A-Za-z0-9_-]{43}$',43)
    when 'other' then atum_private.json_keys_exact(p,array['kind'])
    when 'schedule' then atum_private.json_keys_exact(p,array['kind'])
    else false end
$$;
create function atum_private.cloud_agent_home_ref_valid(p jsonb,p_owner uuid,p_agent uuid,p_generation bigint) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select atum_private.json_keys_exact(p,array['generation','manifestKey','manifestSha256','sizeBytes','imageDigest','configDigest','quiesced'])
    and atum_private.json_int(p->'generation',1,9007199254740991)=p_generation
    and p->>'manifestKey'='v1/'||p_owner::text||'/'||p_agent::text||'/generations/'||p_generation::text||'.manifest'
    and atum_private.json_text(p->'manifestSha256','^[a-f0-9]{64}$',64)
    and atum_private.json_int(p->'sizeBytes',0,536870912) is not null
    and atum_private.json_text(p->'imageDigest','^sha256:[a-f0-9]{64}$',71)
    and atum_private.json_text(p->'configDigest','^sha256:[a-f0-9]{64}$',71)
    and jsonb_typeof(p->'quiesced')='boolean'
$$;
create function atum_private.cloud_agent_outbox_ref_valid(p jsonb,p_owner uuid,p_agent uuid) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $$
  select case p->>'kind'
      when 'answer' then atum_private.json_keys_exact(p,array['outboxId','kind','bodySha256','bodyKey'],array['statusCode'])
        and (not p ? 'statusCode' or p->>'statusCode' in ('memory_not_saved','saved_to_drive','saved_as_copy','save_unconfirmed'))
      when 'status' then atum_private.json_keys_exact(p,array['outboxId','kind','statusCode','bodySha256','bodyKey'])
        and p->>'statusCode' in ('stopped','failed','deadline','couldnt_confirm','unfunded','trial_expired','queue_full','memory_not_saved',
          'couldnt_verify_mac','resuming_on_device','attachment_unsupported','thread_unsupported','saved_to_drive','saved_as_copy','save_unconfirmed','reply_unreadable')
      when 'file' then atum_private.json_keys_exact(p,array['outboxId','kind','bodySha256','bodyKey'])
      else false end
    and atum_private.json_uuid(p->'outboxId') and atum_private.json_text(p->'bodySha256','^[a-f0-9]{64}$',64)
    and p->>'bodyKey'='v1/'||p_owner::text||'/'||p_agent::text||'/outbox/'||(p->>'outboxId')
$$;
create function atum_private.cloud_agent_item_json(q atum_private.cloud_agent_queue) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_strip_nulls(jsonb_build_object('seq',q.seq,'source',q.source,'roomId',q.room_id,'eventId',q.event_id,
    'occurrenceId',q.occurrence_id,'parentInvocationId',q.parent_invocation,'waitDeviceServiceId',q.wait_device_service,
    'requestHash',q.request_hash,'senderDevice',q.sender_device,'originReceiptEvent',q.origin_receipt_event,
    'enqueuedAt',floor(extract(epoch from q.enqueued_at)*1000),'takenLeaseGeneration',q.taken_lease_generation))
    || jsonb_build_object('hashVersion',2,'origin',case q.origin_kind when 'device' then jsonb_build_object('kind','device',
      'deviceServiceId',q.origin_device_service,'assertionHash',q.origin_assertion_hash) else jsonb_build_object('kind',q.origin_kind) end)
$$;
create function atum_private.cloud_agent_home_json(h atum_private.cloud_agent_home) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select case when h.agent_principal is null then jsonb_build_object('generation',0,'manifestKey',null,'manifestSha256',null,'committedAt',null)
    else jsonb_build_object('generation',h.generation,'manifestKey',h.manifest_key,'manifestSha256',h.manifest_sha256,'sizeBytes',h.size_bytes,
      'imageDigest',h.image_digest,'configDigest',h.config_digest,'quiesced',h.quiesced,'parentGeneration',h.parent_generation,
      'committedAt',floor(extract(epoch from h.committed_at)*1000)) end
$$;
-- Advance the pointer by exactly one generation and keep it in the history.
create function atum_private.cloud_agent_home_write(p_owner uuid,p_agent uuid,p_home jsonb,p_lease_generation bigint,p_invocation uuid) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare h atum_private.cloud_agent_home;
begin
  insert into atum_private.cloud_agent_home(agent_principal,owner_principal,generation,manifest_key,manifest_sha256,size_bytes,image_digest,config_digest,
      quiesced,parent_generation,committed_lease_generation,committed_invocation,committed_at)
    values(p_agent,p_owner,(p_home->>'generation')::bigint,p_home->>'manifestKey',p_home->>'manifestSha256',(p_home->>'sizeBytes')::bigint,
      p_home->>'imageDigest',p_home->>'configDigest',(p_home->>'quiesced')::boolean,(p_home->>'generation')::bigint-1,p_lease_generation,p_invocation,clock_timestamp())
    on conflict(agent_principal) do update set generation=excluded.generation,manifest_key=excluded.manifest_key,manifest_sha256=excluded.manifest_sha256,
      size_bytes=excluded.size_bytes,image_digest=excluded.image_digest,config_digest=excluded.config_digest,quiesced=excluded.quiesced,
      parent_generation=excluded.parent_generation,committed_lease_generation=excluded.committed_lease_generation,
      committed_invocation=excluded.committed_invocation,committed_at=excluded.committed_at
    returning * into h;
  insert into atum_private.cloud_agent_home_history select h.*;
  return h.generation;
end $$;

-- ── POST /api/matrix/v1/cloud/controller/agent ───────────────────────────────────────
create function atum.cloud_controller_agent(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare op text:=p_input->>'operation'; e atum_private.cloud_enrollments; a atum.matrix_agents; l atum_private.matrix_executor_leases;
  q atum_private.cloud_agent_queue; h atum_private.cloud_agent_home; ob atum_private.cloud_agent_outbox; i atum.matrix_invocations;
  o atum_private.cloud_occurrences; v_gen bigint; v_hash text; v_now timestamptz:=clock_timestamp(); v_ok boolean; v_origin jsonb:=p_input->'origin';
  v_seqs jsonb; v_stale jsonb; v_stale_items jsonb; r jsonb; v_tx uuid; v_home bigint; v_outcome text; v_compute integer; v_room text; v_event text; v_detail text;
begin
  -- 1. The exact shape of each operation (spec/agent-home/v1 messages).
  if p_input is null or jsonb_typeof(p_input) is distinct from 'object' or op is null
    or p_input->>'executorId' is distinct from p_executor::text then raise exception 'matrix_invalid' using detail='invalid'; end if;
  v_ok:=case op
    when 'enqueue' then case p_input->>'source'
      when 'matrix' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','roomId','eventId','requestHash','hashVersion','senderDevice','origin'])
        and atum_private.json_text(p_input->'senderDevice','^[!-~]+$',255)
      when 'followup' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','roomId','eventId','requestHash','hashVersion',
          'parentInvocationId','waitDeviceServiceId','origin'],array['senderDevice'])
        and atum_private.json_uuid(p_input->'parentInvocationId') and atum_private.json_uuid(p_input->'waitDeviceServiceId')
        and (not p_input ? 'senderDevice' or atum_private.json_text(p_input->'senderDevice','^[!-~]+$',255))
      when 'occurrence' then atum_private.json_keys_exact(p_input,array['executorId','operation','source','occurrenceId','origin'],array['roomId'])
        and atum_private.json_uuid(p_input->'occurrenceId') and v_origin->>'kind'='schedule'
        and (not p_input ? 'roomId' or atum_private.json_text(p_input->'roomId','^![!-~]+$',1024))
      else false end
      and (p_input->>'source'='occurrence' or (atum_private.json_text(p_input->'roomId','^![!-~]+$',1024)
        and atum_private.json_text(p_input->'eventId','^\$[!-~]+$',1024) and atum_private.json_text(p_input->'requestHash','^[a-f0-9]{64}$',64)
        and atum_private.json_int(p_input->'hashVersion',2,2) is not null))
      and atum_private.cloud_agent_origin_valid(v_origin)
    when 'receipt' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','originReceiptEvent'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_text(p_input->'originReceiptEvent','^\$[!-~]+$',1024)
    when 'wake' then atum_private.json_keys_exact(p_input,array['executorId','operation','deviceServiceId']) and atum_private.json_uuid(p_input->'deviceServiceId')
    when 'take' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken']) and atum_private.json_uuid(p_input->'leaseToken')
    when 'dispatched' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','invocationId'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_uuid(p_input->'invocationId')
    when 'release' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
    when 'commit' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','outcome','usage','expectedGeneration','outbox',
        case when p_input ? 'occurrenceId' then 'occurrenceId' else 'invocationId' end],array['home'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_uuid(coalesce(p_input->'invocationId',p_input->'occurrenceId'))
      and p_input->>'outcome' in ('answered','stopped','failed','uncertain')
      and atum_private.json_keys_exact(p_input->'usage',array['computeSeconds']) and atum_private.json_int(p_input->'usage'->'computeSeconds',0,86400) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null
      and jsonb_typeof(p_input->'outbox')='object' and (not p_input ? 'home' or jsonb_typeof(p_input->'home')='object')
    when 'learn' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken','leaseGeneration','expectedGeneration','home'])
      and atum_private.json_uuid(p_input->'leaseToken') and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and atum_private.json_int(p_input->'expectedGeneration',0,9007199254740990) is not null and jsonb_typeof(p_input->'home')='object'
    when 'abandon' then atum_private.json_keys_exact(p_input,array['executorId','operation','seq','leaseToken','leaseGeneration','reason','outbox'])
      and atum_private.json_int(p_input->'seq',1,9007199254740991) is not null and atum_private.json_uuid(p_input->'leaseToken')
      and atum_private.json_int(p_input->'leaseGeneration',1,9007199254740991) is not null
      and p_input->>'reason' in ('stale','unfunded','trial_expired','unverified_origin','unsupported','failed') and jsonb_typeof(p_input->'outbox')='object'
    when 'outbox' then atum_private.json_keys_exact(p_input,array['executorId','operation','leaseToken']) and atum_private.json_uuid(p_input->'leaseToken')
    when 'published' then atum_private.json_keys_exact(p_input,array['executorId','operation','outboxId','publishedEvent'])
      and atum_private.json_uuid(p_input->'outboxId') and atum_private.json_text(p_input->'publishedEvent','^\$[!-~]+$',1024)
    when 'home' then atum_private.json_keys_exact(p_input,array['executorId','operation'])
    else false end;
  if v_ok is not true then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 2. The controller, then the owner serial before any row lock, then the trusted enrollment.
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  if not atum_private.cloud_owner_serial((select owner from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller))
    then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for update;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  select * into a from atum.matrix_agents where principal=e.agent and owner=e.owner and app_id is null;
  if not found then raise exception 'matrix_denied' using detail='not_eligible'; end if;
  if (op='commit' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))
    or (op='abandon' and not atum_private.cloud_agent_outbox_ref_valid(p_input->'outbox',e.owner,e.agent))
    or (op='commit' and p_input ? 'home' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',e.owner,e.agent,(p_input->>'expectedGeneration')::bigint+1))
    or (op='learn' and not atum_private.cloud_agent_home_ref_valid(p_input->'home',e.owner,e.agent,(p_input->>'expectedGeneration')::bigint+1))
  then raise exception 'matrix_invalid' using detail='invalid'; end if;

  -- 3. Operations that need no lease.
  if op='home' then
    select * into h from atum_private.cloud_agent_home where agent_principal=e.agent;
    return atum_private.cloud_agent_home_json(h);
  end if;
  if op='published' then
    select * into ob from atum_private.cloud_agent_outbox where outbox_id=(p_input->>'outboxId')::uuid and agent_principal=e.agent for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if ob.state='published' then
      if ob.published_event<>p_input->>'publishedEvent' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      return '{"ok":true}'::jsonb;
    end if;
    update atum_private.cloud_agent_outbox set state='published',published_event=p_input->>'publishedEvent',published_at=v_now where outbox_id=ob.outbox_id;
    -- The ledger's own record of the turn's publication, as the invocation `published` makes it.
    update atum.matrix_invocations set published_event=p_input->>'publishedEvent'
      where fence=coalesce(ob.invocation_id,ob.occurrence_id) and agent=e.agent and state='completed' and published_event is null;
    update atum_private.cloud_occurrences set published_event=p_input->>'publishedEvent',updated_at=v_now
      where id=ob.occurrence_id and agent=e.agent and state='completed' and published_event is null;
    return '{"ok":true}'::jsonb;
  end if;
  if op='receipt' then
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=(p_input->>'seq')::bigint for update;
    if not found then raise exception 'matrix_not_found'; end if;
    if q.origin_kind<>'device' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if q.origin_receipt_event is not null and q.origin_receipt_event<>p_input->>'originReceiptEvent' then
      raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
    end if;
    update atum_private.cloud_agent_queue set origin_receipt_event=p_input->>'originReceiptEvent' where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op in ('enqueue','wake') then
    -- Only an agent that answers in the cloud has a cloud queue (0179).
    if a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    if op='wake' then
      if not exists(select 1 from atum_private.device_services d where d.device_service_id=(p_input->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
        then raise exception 'matrix_not_found'; end if;
      with woken as (update atum_private.cloud_agent_queue set state='queued'
          where agent_principal=e.agent and state='waiting_device' and wait_device_service=(p_input->>'deviceServiceId')::uuid returning seq)
        select coalesce(jsonb_agg(seq order by seq),'[]'::jsonb) into v_seqs from woken;
      return jsonb_build_object('woken',v_seqs);
    end if;
    -- An idempotent repeat returns the item it made; a different request under its key is invalid.
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and source=p_input->>'source' and case p_input->>'source'
      when 'matrix' then room_id=p_input->>'roomId' and event_id=p_input->>'eventId'
      when 'occurrence' then occurrence_id=(p_input->>'occurrenceId')::uuid
      else parent_invocation=(p_input->>'parentInvocationId')::uuid and wait_device_service=(p_input->>'waitDeviceServiceId')::uuid end;
    if found then
      if q.request_hash is distinct from p_input->>'requestHash' or (q.source='followup' and (q.room_id<>p_input->>'roomId' or q.event_id<>p_input->>'eventId'))
        then raise exception 'matrix_invalid' using detail='invalid'; end if;
      return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',true);
    end if;
    if (select count(*) from atum_private.cloud_agent_queue where agent_principal=e.agent and state in ('queued','waiting_device','taken'))>=100
      or (select count(*) from atum_private.cloud_agent_queue where owner_principal=e.owner and state in ('queued','waiting_device','taken'))>=200
    then raise exception 'matrix_conflict' using errcode='PT409',detail='queue_full'; end if;
    -- A device origin names one of this owner's registered device services (0180).
    if v_origin->>'kind'='device' and not exists(select 1 from atum_private.device_services d
        where d.device_service_id=(v_origin->>'deviceServiceId')::uuid and d.owner_principal=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    if p_input->>'source'='occurrence' then
      select * into o from atum_private.cloud_occurrences where agent=e.agent and id=(p_input->>'occurrenceId')::uuid;
      if not found then raise exception 'matrix_invalid' using detail='invalid'; end if;
      if o.state not in ('claimed','dispatched') then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
      if p_input ? 'roomId' and p_input->>'roomId'<>o.room then raise exception 'matrix_invalid' using detail='invalid'; end if;
    elsif p_input->>'source'='followup' then
      if not exists(select 1 from atum_private.device_services d where d.device_service_id=(p_input->>'waitDeviceServiceId')::uuid
          and d.owner_principal=e.owner and d.state='active')
        or not exists(select 1 from atum.matrix_invocations x where x.fence=(p_input->>'parentInvocationId')::uuid and x.agent=e.agent and x.owner=e.owner)
      then raise exception 'matrix_invalid' using detail='invalid'; end if;
    end if;
    insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,occurrence_id,parent_invocation,wait_device_service,
        request_hash,origin_kind,origin_device_service,origin_assertion_hash,sender_device,state)
      values(e.owner,e.agent,p_input->>'source',coalesce(p_input->>'roomId',o.room),p_input->>'eventId',(p_input->>'occurrenceId')::uuid,
        (p_input->>'parentInvocationId')::uuid,(p_input->>'waitDeviceServiceId')::uuid,p_input->>'requestHash',v_origin->>'kind',
        (v_origin->>'deviceServiceId')::uuid,v_origin->>'assertionHash',p_input->>'senderDevice',
        case when p_input->>'source'='followup' then 'waiting_device' else 'queued' end)
      returning * into q;
    return jsonb_build_object('seq',q.seq,'state',q.state,'duplicate',false);
  end if;

  -- 4. Idempotent repeats of a terminal commit or abandon return what was recorded.
  if op in ('commit','abandon') then
    select ob2.* into ob from atum_private.cloud_agent_outbox ob2 where ob2.outbox_id=(p_input->'outbox'->>'outboxId')::uuid;
    if found then
      if ob.agent_principal<>e.agent or ob.queue_seq is distinct from (p_input->>'seq')::bigint then
        raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state';
      end if;
      select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=ob.queue_seq;
      if op='commit' then return jsonb_build_object('transactionId',ob.transaction_id,'homeGeneration',ob.home_generation); end if;
      return jsonb_build_object('transactionId',ob.transaction_id,'state',q.state,'outcome',case when q.state='done' then 'uncertain' end);
    end if;
  end if;

  -- 5. The writer fence: the current lease term, and for writes its generation.
  select * into l from atum_private.matrix_executor_leases where agent=e.agent for share;
  select g.generation into v_gen from atum_private.cloud_lease_generations g where g.agent=e.agent;
  if l.executor is distinct from e.executor or l.token::text is distinct from p_input->>'leaseToken' or l.expires_at<=v_now
    or (op in ('commit','learn','abandon') and v_gen is distinct from (p_input->>'leaseGeneration')::bigint)
  then raise exception 'matrix_denied' using detail='stale_term'; end if;
  v_hash:=atum_private.lease_token_hash(p_input->>'leaseToken');

  if op='outbox' then
    select coalesce(jsonb_agg(jsonb_build_object('outboxId',x.outbox_id,'kind',x.kind,'statusCode',x.status_code,'bodySha256',x.body_sha256,'bodyKey',x.body_key,
        'transactionId',x.transaction_id,'queueSeq',x.queue_seq,'invocationId',x.invocation_id,'occurrenceId',x.occurrence_id,'roomId',x.room_id,
        'eventId',x.event_id,'createdAt',floor(extract(epoch from x.created_at)*1000)) order by x.created_at,x.outbox_id),'[]'::jsonb) into r
      from (select * from atum_private.cloud_agent_outbox where agent_principal=e.agent and state='committed' order by created_at,outbox_id limit 100) x;
    return jsonb_build_object('rows',r);
  end if;
  if op='learn' then
    select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for update;
    if coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation'; end if;
    return jsonb_build_object('homeGeneration',atum_private.cloud_agent_home_write(e.owner,e.agent,p_input->'home',v_gen,null));
  end if;
  if op='take' then
    if a.answering_mode<>'cloud' then raise exception 'matrix_denied' using detail='not_eligible'; end if;
    -- Both lists come from the same ordered rows. Keep old consumers' seq list while
    -- giving 1.1 consumers the identities needed to publish and abandon every stale turn.
    select coalesce(jsonb_agg(seq order by seq),'[]'::jsonb),
      coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('seq',seq,'source',source,
        'takenLeaseGeneration',taken_lease_generation,'dispatched',dispatched,'roomId',room_id,'eventId',event_id,
        'occurrenceId',occurrence_id,'parentInvocationId',parent_invocation,'waitDeviceServiceId',wait_device_service,
        'invocationId',invocation_id)) order by seq),'[]'::jsonb)
      into v_stale,v_stale_items from (select * from atum_private.cloud_agent_queue
        where agent_principal=e.agent and state='taken' and (taken_lease_generation<>v_gen or taken_lease_token_hash<>v_hash)
        order by seq limit 100) s;
    -- One turn at a time per agent (S1): the current term's taken item comes back first.
    select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and state='taken'
      and taken_lease_generation=v_gen and taken_lease_token_hash=v_hash order by seq limit 1 for update;
    if not found then
      select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and state='queued' order by seq limit 1 for update;
      if found then
        update atum_private.cloud_agent_queue set state='taken',taken_lease_generation=v_gen,taken_lease_token_hash=v_hash,taken_at=v_now
          where agent_principal=e.agent and seq=q.seq returning * into q;
      end if;
    end if;
    return jsonb_build_object('item',case when q.seq is null then null else atum_private.cloud_agent_item_json(q) end,'stale',v_stale,'staleItems',v_stale_items);
  end if;

  -- 6. Operations on one item.
  select * into q from atum_private.cloud_agent_queue where agent_principal=e.agent and seq=(p_input->>'seq')::bigint for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if q.state in ('queued','waiting_device') then raise exception 'matrix_conflict' using errcode='PT409',detail='not_taken'; end if;
  if q.state<>'taken' then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
  if op in ('dispatched','release','commit') and (q.taken_lease_generation<>v_gen or q.taken_lease_token_hash<>v_hash) then
    raise exception 'matrix_denied' using detail='stale_term';
  end if;
  if op='dispatched' then
    if q.dispatched then
      if q.invocation_id<>(p_input->>'invocationId')::uuid then raise exception 'matrix_conflict' using errcode='PT409',detail='already_dispatched'; end if;
      return '{"ok":true}'::jsonb;
    end if;
    select * into i from atum.matrix_invocations x where x.fence=(p_input->>'invocationId')::uuid and x.agent=e.agent and x.owner=e.owner
      and x.state in ('dispatched','completed');
    if not found or (q.source='matrix' and (i.room<>q.room_id or i.event<>q.event_id))
      or (q.source='occurrence' and i.fence<>q.occurrence_id) then raise exception 'matrix_invalid' using detail='invalid'; end if;
    update atum_private.cloud_agent_queue set dispatched=true,invocation_id=i.fence where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op='release' then
    if q.dispatched then raise exception 'matrix_conflict' using errcode='PT409',detail='already_dispatched'; end if;
    update atum_private.cloud_agent_queue set state='queued',taken_lease_generation=null,taken_lease_token_hash=null,taken_at=null
      where agent_principal=e.agent and seq=q.seq;
    return '{"ok":true}'::jsonb;
  end if;
  if op='commit' then
    -- A turn that was never dispatched has no reservation to complete: abandon it instead.
    if not q.dispatched then raise exception 'matrix_conflict' using errcode='PT409',detail='wrong_state'; end if;
    if (q.source='occurrence') <> (p_input ? 'occurrenceId')
      or coalesce(p_input->>'invocationId',p_input->>'occurrenceId')<>coalesce(q.invocation_id,q.occurrence_id)::text
    then raise exception 'matrix_invalid' using detail='invalid'; end if;
    v_outcome:=p_input->>'outcome'; v_compute:=(p_input->'usage'->>'computeSeconds')::integer;
  else
    v_outcome:='uncertain'; v_compute:=0;
  end if;
  select * into h from atum_private.cloud_agent_home where agent_principal=e.agent for update;
  if op='commit' and coalesce(h.generation,0)<>(p_input->>'expectedGeneration')::bigint then
    raise exception 'matrix_conflict' using errcode='PT409',detail='stale_generation';
  end if;
  if q.dispatched then
    if q.source='occurrence' then select room into v_room from atum_private.cloud_occurrences where id=q.occurrence_id;
    else v_room:=q.room_id; v_event:=q.event_id; end if;
    -- The invocation ledger's own completion, in this transaction: funding settles and the
    -- transaction_id is minted where every other completion mints it.
    begin
      if q.source='occurrence' then
        r:=atum_private.cloud_occurrence_complete(e.agent,q.occurrence_id,v_outcome,v_compute);
      else
        select * into i from atum.matrix_invocations x where x.fence=q.invocation_id and x.agent=e.agent;
        r:=atum.cloud_controller_invocation(p_controller,jsonb_build_object('operation','complete','executorId',e.executor,'protocol',3,
          'admission','automatic','leaseToken',p_input->>'leaseToken','roomId',i.room,'eventId',i.event,'requestHash',i.request_hash,
          'senderDevice',i.sender_device,'invocationId',i.fence,'outcome',v_outcome,'usage',jsonb_build_object('computeSeconds',v_compute)));
      end if;
      v_tx:=(r->>'transactionId')::uuid;
    exception when raise_exception then
      -- An abandon still reaches the owner when the ledger refuses the completion because
      -- access ended mid-turn: the reservation then expires on its own (0158) and the
      -- invocation lapses with its claim. A commit, or any other refusal, stays an error.
      get stacked diagnostics v_detail=pg_exception_detail;
      if op<>'abandon' or coalesce(v_detail,'') not in ('entitlement_required','trial_expired','trial_not_accepted','paid_lapsed','no_offer','consent_required')
        then raise; end if;
      v_tx:=gen_random_uuid();
    end;
    if v_tx is null then raise exception 'matrix_denied' using detail='wrong_state'; end if;
  else
    v_tx:=gen_random_uuid(); v_room:=q.room_id; v_event:=q.event_id;
  end if;
  v_home:=case when op='commit' and p_input ? 'home'
    then atum_private.cloud_agent_home_write(e.owner,e.agent,p_input->'home',v_gen,q.invocation_id) else coalesce(h.generation,0) end;
  insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,occurrence_id,kind,status_code,body_sha256,
      body_key,transaction_id,home_generation,lease_generation,room_id,event_id,state,created_at)
    values((p_input->'outbox'->>'outboxId')::uuid,e.owner,e.agent,q.seq,case when q.source<>'occurrence' then q.invocation_id end,q.occurrence_id,
      p_input->'outbox'->>'kind',p_input->'outbox'->>'statusCode',p_input->'outbox'->>'bodySha256',p_input->'outbox'->>'bodyKey',v_tx,v_home,v_gen,
      v_room,v_event,'committed',v_now);
  update atum_private.cloud_agent_queue set state=case when q.dispatched then 'done' else 'dropped' end,
      terminal_reason=case when op='commit' then v_outcome else p_input->>'reason' end
    where agent_principal=e.agent and seq=q.seq;
  if op='commit' then return jsonb_build_object('transactionId',v_tx,'homeGeneration',v_home); end if;
  return jsonb_build_object('transactionId',v_tx,'state',case when q.dispatched then 'done' else 'dropped' end,
    'outcome',case when q.dispatched then 'uncertain' end);
end $$;

-- ── Switching back to local waits for the queue (0179's switch, plus queue_busy) ───────
create or replace function atum.matrix_agent_set_answering_mode(p_owner uuid,p_agent uuid,p_mode text,p_expected text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.matrix_agents; v_now timestamptz; v_revoked integer:=0;
begin
  if p_owner is null or p_agent is null or p_mode is null or p_expected is null
    or p_mode not in ('local','cloud') or p_expected not in ('local','cloud') then raise exception 'matrix_invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.answering:'||p_agent::text,0));
  if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
  select m.* into a from atum.matrix_agents m where m.principal=p_agent and m.owner=p_owner and m.app_id is null for update;
  if not found then raise exception 'matrix_not_found'; end if;
  if not exists(select 1 from atum.assistants s join atum.principals p on p.id=s.principal and p.state='active'
      where s.principal=a.principal and s.owner_principal=p_owner and s.status='active') then
    raise exception 'matrix_denied' using detail='agent_inactive';
  end if;
  v_now:=clock_timestamp();
  if a.answering_mode<>p_mode then
    if a.answering_mode<>p_expected then raise exception 'matrix_conflict' using errcode='PT409',detail='answering_conflict'; end if;
    if p_mode='cloud' then
      if not exists(select 1 from atum_private.cloud_enrollments e where e.owner=p_owner and e.agent=p_agent
          and e.kind='cloud' and e.state='active' and e.trust='trusted') then
        raise exception 'matrix_denied' using detail='cloud_enrollment_required';
      end if;
      delete from atum_private.matrix_executor_leases where agent=p_agent;
      update atum.matrix_executors set state='revoking',expires_at=null,updated_at=v_now
        where agent=p_agent and owner=p_owner and kind='local' and state not in ('revoking','revoked');
      get diagnostics v_revoked=row_count;
    else
      -- 0182: a cloud turn in flight must finish or be abandoned first.
      if exists(select 1 from atum_private.cloud_agent_queue q where q.agent_principal=p_agent and q.state='taken') then
        raise exception 'matrix_conflict' using errcode='PT409',detail='queue_busy';
      end if;
      delete from atum_private.matrix_executor_leases l using atum.matrix_executors x
        where l.agent=p_agent and x.id=l.executor and x.kind='cloud';
    end if;
    update atum.matrix_agents set answering_mode=p_mode,answering_mode_changed_at=v_now where principal=p_agent
      returning * into a;
    insert into atum_private.matrix_answering_changes(owner,agent,from_mode,to_mode,revoked_executors,changed_at)
      values(p_owner,p_agent,case when p_mode='cloud' then 'local' else 'cloud' end,p_mode,v_revoked,v_now);
  end if;
  return jsonb_build_object('agentPrincipal',a.principal,'mode',a.answering_mode,
    'changedAt',floor(extract(epoch from coalesce(a.answering_mode_changed_at,v_now))*1000),
    '_revocations',jsonb_build_object(
      'executors',coalesce((select jsonb_agg(id order by id) from (select x.id from atum.matrix_executors x
        where x.agent=p_agent and x.owner=p_owner and x.kind='local' and x.state='revoking' and x.session_id is not null
        order by x.id limit 8) batch),'[]'::jsonb),
      'knownPending',(select count(*) from atum.matrix_executors x
        where x.agent=p_agent and x.owner=p_owner and x.kind='local' and x.state='revoking' and x.session_id is not null)));
end $$;

revoke all on function atum_private.json_keys_exact(jsonb,text[],text[]),atum_private.json_int(jsonb,bigint,bigint),atum_private.json_uuid(jsonb),
  atum_private.json_text(jsonb,text,integer),atum_private.lease_token_hash(text),atum_private.cloud_agent_origin_valid(jsonb),
  atum_private.cloud_agent_home_ref_valid(jsonb,uuid,uuid,bigint),atum_private.cloud_agent_outbox_ref_valid(jsonb,uuid,uuid),
  atum_private.cloud_agent_item_json(atum_private.cloud_agent_queue),atum_private.cloud_agent_home_json(atum_private.cloud_agent_home),
  atum_private.cloud_agent_home_write(uuid,uuid,jsonb,bigint,uuid) from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.cloud_controller_agent(uuid,text,uuid,jsonb) to service_role;
commit;
