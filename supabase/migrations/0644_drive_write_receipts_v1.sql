-- RD-9 Drive + Wave W1b (Migration 0644): Durable TUS Upload & Create Receipts.
-- Governing plan: plan-rd9-drive-write-receipts-v1-20261213.md (Rev 3 + Binding Amendments D & E).
--
-- Scope:
--   1. Durable receipt/intent/reservation table `atum_private.drive_write_operations` (RLS on, zero
--      direct table privileges for any client/runtime role; zero file names or content stored).
--   2. Exact 7 `SECURITY DEFINER` (`search_path = pg_catalog, pg_temp`) functions in `atum.*`,
--      granted ONLY to `atum_drive_ingress` (revoked from public, anon, authenticated, service_role,
--      ledger_service, atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner):
--        - atum.drive_write_advance(text,text,jsonb)
--        - atum.drive_write_claim(text,text,jsonb)
--        - atum.drive_write_live_reservations()
--        - atum.drive_write_open(text,text,jsonb)
--        - atum.drive_write_read(text,text,uuid)
--        - atum.drive_write_reap(integer)
--        - atum.drive_write_settle(text,text,jsonb)
--   3. Transactional S10 fence (`FOR SHARE` on `atum_private.drive_mappings` + active principal/mapping
--      re-check), `atum_private.drive_write_erase_principal(uuid)` spliced cleanly after 0642's
--      `chat_memory_erase_principal(p)` (preserving all prior contiguous markers 0617/0635/0636/0641/
--      0642/0643 intact), plus operator-only `atum_private.account_deletion_operator_drive_write_scope(uuid)`
--      and `atum_private.account_deletion_operator_drive_write_attest(uuid,jsonb)` enforcing Binding
--      Amendment E's scoped canonical SHA-256 digest over
--      `(deletion_request_id, current_replay_generation, space_id, sorted_distinct_session_ids)`.
--
-- Rollback: supabase/rollbacks/0644_drive_write_receipts_v1.down.sql
begin;
set local lock_timeout = '5s';

-- ── 1. Predecessor & re-apply guard ──────────────────────────────────────────

do $guard$
begin
  if to_regclass('atum_private.drive_mappings') is null
     or to_regprocedure('atum.drive_ingress_subject_check(text,text)') is null then
    raise exception '0644 predecessor missing: 0160 drive_mappings is required';
  end if;

  if to_regprocedure('atum_private.account_deletion_erase_principal(uuid,uuid,text)') is null
     or to_regprocedure('atum_private.account_deletion_external_request(uuid,text)') is null
     or to_regprocedure('atum_private.chat_memory_erase_principal(uuid)') is null then
    raise exception '0644 predecessor missing: 0573/0642 S10 erasure chain is required';
  end if;

  if to_regclass('atum_private.drive_write_operations') is not null
     or to_regprocedure('atum.drive_write_open(text,text,jsonb)') is not null then
    raise exception '0644 already installed';
  end if;
end $guard$;

-- ── 2. Durable receipts table (no file name, no content) ─────────────────────

create table atum_private.drive_write_operations (
  principal                  uuid        not null references atum.principals(id),
  operation_key              uuid        not null,
  -- Intent (immutable after open)
  fingerprint                bytea       not null check (octet_length(fingerprint) = 32),
  kind                       text        not null check (kind in ('upload', 'document', 'spreadsheet', 'folder')),
  space_id                   text        not null check (length(space_id) between 1 and 256),
  parent_id                  text        not null check (length(parent_id) between 5 and 1024),
  on_conflict                text        not null check (on_conflict in ('fail', 'keep_both')),
  declared_length            bigint      not null check (
    (kind = 'folder' and declared_length = 0)
    or (kind <> 'folder' and declared_length between 1 and 1073741824)
  ),
  checksum                   text        check (
    (kind = 'folder' and checksum is null)
    or (kind <> 'folder' and checksum ~ '^sha1 [0-9a-f]{40}$')
  ),
  template_version           text        check (
    (kind in ('upload', 'folder') and template_version is null)
    or (kind = 'document' and template_version = 'md-empty/1')
    or (kind = 'spreadsheet' and template_version = 'csv-empty/1')
  ),
  -- Decision (written atomically at claim / bind)
  suffix_n                   integer     check (suffix_n is null or (suffix_n between 2 and 50)),
  leaf_key                   bytea       check (leaf_key is null or octet_length(leaf_key) = 32),
  node_id                    text        check (node_id is null or length(node_id) between 5 and 1024),
  -- Machine (forward-only, versioned CAS)
  state                      text        not null default 'pending' check (
    state in ('pending', 'committed', 'conflict', 'failed', 'unknown')
  ),
  phase                      text        not null default 'opened' check (
    phase in (
      'opened', 'reserved', 'dispatched', 'uploading', 'finalizing', 'cancelling',
      'committed', 'conflict', 'failed', 'unknown'
    )
  ),
  sealed                     boolean     not null default false,
  ever_finishable            boolean     not null default false,
  version                    bigint      not null default 1 check (version >= 1),
  reason                     text        check (reason is null or length(reason) between 1 and 64),
  -- Provider correlation (server-only)
  transfer_url               text        check (transfer_url is null or length(transfer_url) between 1 and 4096),
  provider_session_id        text        check (provider_session_id is null or length(provider_session_id) between 1 and 512),
  staging_purged_at          timestamptz,
  staging_purged_generation  text        check (staging_purged_generation is null or length(staging_purged_generation) between 1 and 64),
  staging_purged_request     uuid,
  -- Deadlines
  dispatch_deadline          timestamptz,
  session_deadline           timestamptz,
  finalize_deadline          timestamptz,
  -- Receipt (from provider proof only; never mutated from later observations)
  parent_id_at_creation      text        check (parent_id_at_creation is null or length(parent_id_at_creation) between 5 and 1024),
  published_size             bigint      check (published_size is null or published_size >= 1),
  published_checksum         text        check (published_checksum is null or published_checksum ~ '^sha1 [0-9a-f]{40}$'),
  published_at               timestamptz,
  -- Lifecycle
  created_at                 timestamptz not null default clock_timestamp(),
  updated_at                 timestamptz not null default clock_timestamp(),
  final_at                   timestamptz,
  purge_after                timestamptz,
  primary key (principal, operation_key),
  check (
    (kind = 'upload' and on_conflict = 'keep_both')
    or (kind <> 'upload' and on_conflict = 'fail')
  ),
  check (
    (state = 'pending'   and phase in ('opened', 'reserved', 'dispatched', 'uploading', 'finalizing', 'cancelling') and not sealed)
    or (state = 'committed' and phase = 'committed' and not sealed and transfer_url is null)
    or (state = 'conflict'  and phase = 'conflict'  and not sealed and transfer_url is null)
    or (state = 'failed'    and phase = 'failed'    and not sealed and transfer_url is null)
    or (state = 'unknown'   and phase = 'unknown'   and sealed     and transfer_url is null)
  ),
  check (
    phase not in ('dispatched', 'finalizing') or ever_finishable
  ),
  check (
    staging_purged_at is null or staging_purged_generation is not null
  )
);

-- Unique partial index on leaf_key while the reservation is live (§5.1).
create unique index drive_write_operations_live_leaf_uidx
  on atum_private.drive_write_operations (leaf_key)
  where state = 'pending' and not sealed and phase <> 'opened' and leaf_key is not null;

-- Startup ledger restore & per-owner live reservation checks.
create index drive_write_operations_live_owner_idx
  on atum_private.drive_write_operations (principal, created_at, operation_key)
  where state = 'pending' and not sealed and phase <> 'opened';

-- Pending sweep scan & physical retention purge scan.
create index drive_write_operations_pending_idx
  on atum_private.drive_write_operations (created_at)
  where state = 'pending';

create index drive_write_operations_purge_idx
  on atum_private.drive_write_operations (purge_after)
  where purge_after is not null;

-- S10 unverified staged session lookup.
create index drive_write_operations_s10_sessions_idx
  on atum_private.drive_write_operations (principal)
  where provider_session_id is not null;

alter table atum_private.drive_write_operations enable row level security;

revoke all on atum_private.drive_write_operations
  from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress,
       atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

-- ── 3. Internal private helpers (zero direct grants) ─────────────────────────

create function atum_private.drive_write_row_json(r atum_private.drive_write_operations)
returns jsonb
language sql immutable set search_path = pg_catalog, pg_temp as $$
  -- Never emits principal ID.
  select jsonb_build_object(
    'operationKey',       r.operation_key,
    'fingerprintHex',     encode(r.fingerprint, 'hex'),
    'kind',               r.kind,
    'spaceId',            r.space_id,
    'parentId',           r.parent_id,
    'onConflict',         r.on_conflict,
    'declaredLength',     r.declared_length,
    'checksum',           r.checksum,
    'templateVersion',    r.template_version,
    'suffixN',            r.suffix_n,
    'leafKeyHex',         case when r.leaf_key is not null then encode(r.leaf_key, 'hex') else null end,
    'nodeId',             r.node_id,
    'state',              r.state,
    'phase',              r.phase,
    'sealed',             r.sealed,
    'version',            r.version,
    'reason',             r.reason,
    'transferUrl',        r.transfer_url,
    'providerSessionId',  r.provider_session_id,
    'dispatchDeadlineMs', case when r.dispatch_deadline is not null then floor(extract(epoch from r.dispatch_deadline) * 1000)::bigint else null end,
    'sessionDeadlineMs',  case when r.session_deadline  is not null then floor(extract(epoch from r.session_deadline)  * 1000)::bigint else null end,
    'finalizeDeadlineMs', case when r.finalize_deadline is not null then floor(extract(epoch from r.finalize_deadline) * 1000)::bigint else null end,
    'parentIdAtCreation', r.parent_id_at_creation,
    'publishedSize',      r.published_size,
    'publishedChecksum',  r.published_checksum,
    'publishedAt',        case when r.published_at is not null then to_char(r.published_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') else null end,
    'createdAtMs',        floor(extract(epoch from r.created_at) * 1000)::bigint,
    'updatedAtMs',        floor(extract(epoch from r.updated_at) * 1000)::bigint,
    'finalAtMs',          case when r.final_at is not null then floor(extract(epoch from r.final_at) * 1000)::bigint else null end
  )
$$;

-- Transactional S10 fence (§6):
-- Resolves the principal, takes FOR SHARE on atum_private.drive_mappings (serializing against
-- S10 account_deletion_drive_fence's FOR UPDATE without locking atum.principals first so
-- suspension triggers never AB/BA deadlock), then re-checks principals.state = 'active' and
-- mapping.state = 'active' and rejects agent-bound MAS subjects.
create function atum_private.drive_write_fence_principal(
  p_issuer  text,
  p_subject text,
  out principal uuid,
  out space_id  text
) returns record
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_principal_id uuid;
  v_kind         text;
  v_p_state      text;
  v_mapping      atum_private.drive_mappings;
begin
  if p_issuer is null or length(p_issuer) not between 9 and 2048 or p_issuer !~ '^https://'
     or p_subject is null or p_subject !~ '^[0-9A-HJKMNP-TV-Z]{26}$' then
    raise exception 'drive_write_invalid' using errcode = '22023';
  end if;

  -- Never admit an agent MAS subject.
  if exists (
    select 1 from atum.matrix_agents a
     where a.issuer = p_issuer and a.mas_user = p_subject
  ) then
    return;
  end if;

  select i.principal
    into v_principal_id
    from atum.principal_identities i
   where i.issuer = p_issuer
     and i.subject = p_subject;

  if v_principal_id is null then
    return;
  end if;

  -- Transactional S10 fence: lock the Drive mapping row FOR SHARE.
  select m.*
    into v_mapping
    from atum_private.drive_mappings m
   where m.principal = v_principal_id
     for share;

  if not found
     or v_mapping.issuer is distinct from p_issuer
     or v_mapping.subject is distinct from p_subject
     or v_mapping.state <> 'active'
     or v_mapping.personal_space_id is null then
    return;
  end if;

  -- Re-check principal state AFTER acquiring the mapping FOR SHARE lock.
  select p.kind, p.state
    into v_kind, v_p_state
    from atum.principals p
   where p.id = v_principal_id;

  if not found or v_kind <> 'human' or v_p_state <> 'active' then
    return;
  end if;

  principal := v_principal_id;
  space_id  := v_mapping.personal_space_id;
end $$;

create function atum_private.drive_write_is_personal_node(p_space_id text, p_node_id text)
returns boolean
language sql immutable set search_path = pg_catalog, pg_temp as $$
  select p_space_id is not null
     and p_node_id is not null
     and starts_with(p_node_id, p_space_id || '!')
     and substr(p_node_id, length(p_space_id) + 2) ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
$$;

-- Binding Amendment E: canonical SHA-256 hex digest over
-- (deletion_request_id, current_replay_generation, space_id, sorted_distinct_session_ids).
create function atum_private.drive_write_purge_scope_digest(
  p_request           uuid,
  p_replay_generation text,
  p_space_id          text,
  p_session_ids       text[]
) returns text
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare
  v_sorted text[];
  v_canonical text;
begin
  select coalesce(array_agg(distinct (s collate "C") order by s collate "C"), '{}'::text[])
    into v_sorted
    from unnest(coalesce(p_session_ids, '{}'::text[])) as s
   where s is not null and s <> '';

  v_canonical := 'atum.drive-write.s10-purge/v1' || E'\n'
    || p_request::text || E'\n'
    || coalesce(p_replay_generation, 'initial') || E'\n'
    || coalesce(p_space_id, '') || E'\n'
    || array_to_string(v_sorted, E'\n');

  return encode(extensions.digest(convert_to(v_canonical, 'UTF8'), 'sha256'), 'hex');
end $$;

-- ── 4. Exact 7 Ingress-Only SQL Functions (atum.*, C-order §5.2) ─────────────

-- 4.1 atum.drive_write_open(text,text,jsonb)
create function atum.drive_write_open(p_issuer text, p_subject text, p_input jsonb)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal    uuid;
  v_space_id     text;
  v_op_key       uuid;
  v_fp_hex       text;
  v_fp           bytea;
  v_kind         text;
  v_in_space     text;
  v_parent_id    text;
  v_on_conflict  text;
  v_decl_len     bigint;
  v_checksum     text;
  v_tpl_version  text;
  v_existing     atum_private.drive_write_operations;
  v_inserted     atum_private.drive_write_operations;
  v_intent_count integer;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'drive_write_invalid' using errcode = '22023';
  end if;

  select f.principal, f.space_id
    into v_principal, v_space_id
    from atum_private.drive_write_fence_principal(p_issuer, p_subject) f;

  if v_principal is null then
    return jsonb_build_object('status', 'suspended');
  end if;

  -- Strict input parsing.
  if coalesce(p_input->>'operationKey', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'drive_write_invalid_operation_key' using errcode = '22023';
  end if;
  v_op_key := (p_input->>'operationKey')::uuid;

  v_fp_hex := p_input->>'fingerprintHex';
  if v_fp_hex is null or v_fp_hex !~ '^[0-9a-f]{64}$' then
    raise exception 'drive_write_invalid_fingerprint' using errcode = '22023';
  end if;
  v_fp := decode(v_fp_hex, 'hex');

  v_kind        := p_input->>'kind';
  v_in_space    := p_input->>'spaceId';
  v_parent_id   := p_input->>'parentId';
  v_on_conflict := p_input->>'onConflict';
  v_checksum    := p_input->>'checksum';
  v_tpl_version := p_input->>'templateVersion';

  if v_kind not in ('upload', 'document', 'spreadsheet', 'folder') then
    raise exception 'drive_write_invalid_kind' using errcode = '22023';
  end if;
  if v_in_space is distinct from v_space_id then
    raise exception 'drive_write_space_mismatch' using errcode = '42501';
  end if;
  if not atum_private.drive_write_is_personal_node(v_space_id, v_parent_id) then
    raise exception 'drive_write_invalid_parent' using errcode = '42501';
  end if;
  if (v_kind = 'upload' and v_on_conflict <> 'keep_both')
     or (v_kind <> 'upload' and v_on_conflict <> 'fail') then
    raise exception 'drive_write_invalid_on_conflict' using errcode = '22023';
  end if;

  if jsonb_typeof(p_input->'declaredLength') <> 'number' then
    raise exception 'drive_write_invalid_length' using errcode = '22023';
  end if;
  v_decl_len := (p_input->>'declaredLength')::bigint;
  if (v_kind = 'folder' and v_decl_len <> 0)
     or (v_kind <> 'folder' and (v_decl_len < 1 or v_decl_len > 1073741824)) then
    raise exception 'drive_write_invalid_length' using errcode = '22023';
  end if;
  if (v_kind = 'folder' and v_checksum is not null)
     or (v_kind <> 'folder' and (v_checksum is null or v_checksum !~ '^sha1 [0-9a-f]{40}$')) then
    raise exception 'drive_write_invalid_checksum' using errcode = '22023';
  end if;
  if (v_kind in ('upload', 'folder') and v_tpl_version is not null)
     or (v_kind = 'document' and v_tpl_version is distinct from 'md-empty/1')
     or (v_kind = 'spreadsheet' and v_tpl_version is distinct from 'csv-empty/1') then
    raise exception 'drive_write_invalid_template' using errcode = '22023';
  end if;

  -- Global lock hierarchy: drive_mappings FOR SHARE -> owner lock -> op lock -> row.
  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:owner:' || v_principal::text, 644));
  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:op:' || v_principal::text || ':' || v_op_key::text, 644));

  select *
    into v_existing
    from atum_private.drive_write_operations
   where principal = v_principal
     and operation_key = v_op_key;

  if found then
    if v_existing.fingerprint <> v_fp then
      return jsonb_build_object('status', 'key_reused');
    end if;
    return jsonb_build_object(
      'status', 'ok',
      'created', false,
      'row', atum_private.drive_write_row_json(v_existing)
    );
  end if;

  -- Unclaimed intents (`opened`) capped at 128 per owner (§4.9).
  select count(*)::integer
    into v_intent_count
    from atum_private.drive_write_operations
   where principal = v_principal
     and state = 'pending'
     and phase = 'opened';

  if v_intent_count >= 128 then
    return jsonb_build_object('status', 'too_many_intents');
  end if;

  insert into atum_private.drive_write_operations (
    principal, operation_key, fingerprint, kind, space_id, parent_id,
    on_conflict, declared_length, checksum, template_version
  ) values (
    v_principal, v_op_key, v_fp, v_kind, v_space_id, v_parent_id,
    v_on_conflict, v_decl_len, v_checksum, v_tpl_version
  )
  returning * into v_inserted;

  return jsonb_build_object(
    'status', 'ok',
    'created', true,
    'row', atum_private.drive_write_row_json(v_inserted)
  );
end $$;

-- 4.2 atum.drive_write_claim(text,text,jsonb)
create function atum.drive_write_claim(p_issuer text, p_subject text, p_input jsonb)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal         uuid;
  v_space_id          text;
  v_op_key            uuid;
  v_expected_version  bigint;
  v_suffix_n          integer;
  v_leaf_hex          text;
  v_leaf_key          bytea;
  v_folder_node_id    text;
  v_budget_bytes      bigint;
  v_remaining_bytes   bigint;
  v_row               atum_private.drive_write_operations;
  v_live_count        integer;
  v_live_bytes        bigint;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'drive_write_invalid' using errcode = '22023';
  end if;

  select f.principal, f.space_id
    into v_principal, v_space_id
    from atum_private.drive_write_fence_principal(p_issuer, p_subject) f;

  if v_principal is null then
    return jsonb_build_object('status', 'suspended');
  end if;

  if coalesce(p_input->>'operationKey', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'drive_write_invalid_operation_key' using errcode = '22023';
  end if;
  v_op_key := (p_input->>'operationKey')::uuid;

  if jsonb_typeof(p_input->'expectedVersion') is distinct from 'number' then
    raise exception 'drive_write_invalid_version' using errcode = '22023';
  end if;
  v_expected_version := (p_input->>'expectedVersion')::bigint;
  if v_expected_version < 1 then
    raise exception 'drive_write_invalid_version' using errcode = '22023';
  end if;

  if p_input->'suffixN' is not null and jsonb_typeof(p_input->'suffixN') <> 'null' then
    if jsonb_typeof(p_input->'suffixN') <> 'number' then
      raise exception 'drive_write_invalid_suffix' using errcode = '22023';
    end if;
    v_suffix_n := (p_input->>'suffixN')::integer;
    if v_suffix_n < 2 or v_suffix_n > 50 then
      raise exception 'drive_write_invalid_suffix' using errcode = '22023';
    end if;
  end if;

  v_leaf_hex := p_input->>'leafKeyHex';
  if v_leaf_hex is null or v_leaf_hex !~ '^[0-9a-f]{64}$' then
    raise exception 'drive_write_invalid_leaf_key' using errcode = '22023';
  end if;
  v_leaf_key := decode(v_leaf_hex, 'hex');

  v_folder_node_id := p_input->>'folderNodeId';
  if v_folder_node_id is not null and not atum_private.drive_write_is_personal_node(v_space_id, v_folder_node_id) then
    raise exception 'drive_write_invalid_node_id' using errcode = '22023';
  end if;

  if jsonb_typeof(p_input->'budgetBytes') is distinct from 'number' then
    raise exception 'drive_write_invalid_budget' using errcode = '22023';
  end if;
  v_budget_bytes := (p_input->>'budgetBytes')::bigint;
  if v_budget_bytes < 1 or v_budget_bytes > 1099511627776 then
    raise exception 'drive_write_invalid_budget' using errcode = '22023';
  end if;

  if p_input->'providerRemainingBytes' is not null and jsonb_typeof(p_input->'providerRemainingBytes') <> 'null' then
    if jsonb_typeof(p_input->'providerRemainingBytes') <> 'number' then
      raise exception 'drive_write_invalid_remaining' using errcode = '22023';
    end if;
    v_remaining_bytes := (p_input->>'providerRemainingBytes')::bigint;
    if v_remaining_bytes < 0 then
      raise exception 'drive_write_invalid_remaining' using errcode = '22023';
    end if;
  end if;

  -- Global lock hierarchy: drive_mappings FOR SHARE -> owner lock -> op lock -> row FOR UPDATE.
  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:owner:' || v_principal::text, 644));
  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:op:' || v_principal::text || ':' || v_op_key::text, 644));

  select *
    into v_row
    from atum_private.drive_write_operations
   where principal = v_principal
     and operation_key = v_op_key
     for update;

  if not found then
    return jsonb_build_object('status', 'suspended');
  end if;

  if v_row.version <> v_expected_version or v_row.phase <> 'opened' or v_row.state <> 'pending' then
    return jsonb_build_object(
      'status', 'version_conflict',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  if (v_row.kind = 'folder' and v_folder_node_id is null)
     or (v_row.kind <> 'folder' and v_folder_node_id is not null) then
    raise exception 'drive_write_invalid_folder_node' using errcode = '22023';
  end if;
  if v_row.kind <> 'upload' and v_suffix_n is not null then
    raise exception 'drive_write_invalid_suffix' using errcode = '22023';
  end if;

  -- Single admission point (§4.9): count live reservations only (exclude `opened` intents).
  if exists (
    select 1
      from atum_private.drive_write_operations o
     where o.state = 'pending'
       and not o.sealed
       and o.phase <> 'opened'
       and o.leaf_key = v_leaf_key
  ) then
    return jsonb_build_object('status', 'name_taken');
  end if;

  select count(*)::integer, coalesce(sum(o.declared_length), 0)::bigint
    into v_live_count, v_live_bytes
    from atum_private.drive_write_operations o
   where o.principal = v_principal
     and o.state = 'pending'
     and not o.sealed
     and o.phase <> 'opened';

  if v_live_count >= 64 then
    return jsonb_build_object('status', 'too_many_operations');
  end if;
  if v_live_bytes + v_row.declared_length > v_budget_bytes then
    return jsonb_build_object('status', 'too_many_operations');
  end if;
  if v_remaining_bytes is not null and v_live_bytes + v_row.declared_length > v_remaining_bytes then
    return jsonb_build_object('status', 'quota_exceeded');
  end if;

  begin
    update atum_private.drive_write_operations
       set suffix_n   = v_suffix_n,
           leaf_key   = v_leaf_key,
           node_id    = coalesce(v_folder_node_id, node_id),
           phase      = 'reserved',
           version    = version + 1,
           updated_at = clock_timestamp()
     where principal = v_principal
       and operation_key = v_op_key
       and version = v_expected_version
    returning * into v_row;
  exception when unique_violation then
    return jsonb_build_object('status', 'name_taken');
  end;

  return jsonb_build_object(
    'status', 'claimed',
    'row', atum_private.drive_write_row_json(v_row)
  );
end $$;

-- 4.3 atum.drive_write_advance(text,text,jsonb)
create function atum.drive_write_advance(p_issuer text, p_subject text, p_input jsonb)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal        uuid;
  v_space_id         text;
  v_op_key           uuid;
  v_expected_version bigint;
  v_step             text;
  v_row              atum_private.drive_write_operations;
  v_transfer_url     text;
  v_node_id          text;
  v_session_id       text;
  v_deadline_ms      bigint;
  v_deadline_ts      timestamptz;
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'drive_write_invalid' using errcode = '22023';
  end if;

  select f.principal, f.space_id
    into v_principal, v_space_id
    from atum_private.drive_write_fence_principal(p_issuer, p_subject) f;

  if v_principal is null then
    return jsonb_build_object('status', 'suspended');
  end if;

  if coalesce(p_input->>'operationKey', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'drive_write_invalid_operation_key' using errcode = '22023';
  end if;
  v_op_key := (p_input->>'operationKey')::uuid;

  if jsonb_typeof(p_input->'expectedVersion') is distinct from 'number' then
    raise exception 'drive_write_invalid_version' using errcode = '22023';
  end if;
  v_expected_version := (p_input->>'expectedVersion')::bigint;
  if v_expected_version < 1 then
    raise exception 'drive_write_invalid_version' using errcode = '22023';
  end if;

  v_step := p_input->>'step';
  if v_step is null or v_step not in ('session', 'bind', 'dispatch', 'finalize', 'cancel') then
    raise exception 'drive_write_invalid_step' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:op:' || v_principal::text || ':' || v_op_key::text, 644));

  select *
    into v_row
    from atum_private.drive_write_operations
   where principal = v_principal
     and operation_key = v_op_key
     for update;

  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;

  if v_row.version <> v_expected_version then
    return jsonb_build_object(
      'status', 'version_conflict',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  if v_row.state <> 'pending' then
    return jsonb_build_object(
      'status', 'invalid_phase',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  if v_step = 'session' then
    -- One finishable provider session per operation, ever (§5.3).
    if v_row.phase <> 'reserved' or v_row.kind = 'folder' or v_row.transfer_url is not null then
      return jsonb_build_object('status', 'invalid_phase', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    v_transfer_url := p_input->>'transferUrl';
    if v_transfer_url is null or length(v_transfer_url) not between 1 and 4096
       or (not starts_with(v_transfer_url, '/data/') and v_transfer_url !~ '^https?://') then
      raise exception 'drive_write_invalid_transfer_url' using errcode = '22023';
    end if;
    update atum_private.drive_write_operations
       set transfer_url = v_transfer_url,
           version      = version + 1,
           updated_at   = clock_timestamp()
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;

  elsif v_step = 'bind' then
    if v_row.phase <> 'reserved' or v_row.kind = 'folder' or v_row.transfer_url is null then
      return jsonb_build_object('status', 'invalid_phase', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    v_node_id    := p_input->>'nodeId';
    v_session_id := p_input->>'providerSessionId';
    if not atum_private.drive_write_is_personal_node(v_row.space_id, v_node_id) then
      raise exception 'drive_write_invalid_node_id' using errcode = '22023';
    end if;
    if v_session_id is null or length(v_session_id) not between 1 and 512 or v_session_id !~ '^[A-Za-z0-9._:-]+$' then
      raise exception 'drive_write_invalid_session_id' using errcode = '22023';
    end if;
    if jsonb_typeof(p_input->'sessionDeadlineMs') is distinct from 'number' then
      raise exception 'drive_write_invalid_deadline' using errcode = '22023';
    end if;
    v_deadline_ms := (p_input->>'sessionDeadlineMs')::bigint;
    if v_deadline_ms <= 0 then
      raise exception 'drive_write_invalid_deadline' using errcode = '22023';
    end if;
    v_deadline_ts := to_timestamp(v_deadline_ms::double precision / 1000.0);

    update atum_private.drive_write_operations
       set node_id             = v_node_id,
           provider_session_id = v_session_id,
           session_deadline    = v_deadline_ts,
           phase               = 'uploading',
           version             = version + 1,
           updated_at          = clock_timestamp()
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;

  elsif v_step = 'dispatch' then
    if v_row.phase <> 'reserved' or v_row.kind <> 'folder' or v_row.node_id is null then
      return jsonb_build_object('status', 'invalid_phase', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    if jsonb_typeof(p_input->'dispatchDeadlineMs') is distinct from 'number' then
      raise exception 'drive_write_invalid_deadline' using errcode = '22023';
    end if;
    v_deadline_ms := (p_input->>'dispatchDeadlineMs')::bigint;
    if v_deadline_ms <= 0 then
      raise exception 'drive_write_invalid_deadline' using errcode = '22023';
    end if;
    v_deadline_ts := to_timestamp(v_deadline_ms::double precision / 1000.0);

    update atum_private.drive_write_operations
       set dispatch_deadline = v_deadline_ts,
           phase             = 'dispatched',
           ever_finishable   = true,
           version           = version + 1,
           updated_at        = clock_timestamp()
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;

  elsif v_step = 'finalize' then
    if v_row.phase <> 'uploading' or v_row.kind = 'folder' then
      return jsonb_build_object('status', 'invalid_phase', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    if jsonb_typeof(p_input->'finalizeDeadlineMs') is distinct from 'number' then
      raise exception 'drive_write_invalid_deadline' using errcode = '22023';
    end if;
    v_deadline_ms := (p_input->>'finalizeDeadlineMs')::bigint;
    if v_deadline_ms <= 0 then
      raise exception 'drive_write_invalid_deadline' using errcode = '22023';
    end if;
    v_deadline_ts := to_timestamp(v_deadline_ms::double precision / 1000.0);

    update atum_private.drive_write_operations
       set finalize_deadline = v_deadline_ts,
           phase             = 'finalizing',
           ever_finishable   = true,
           version           = version + 1,
           updated_at        = clock_timestamp()
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;

  elsif v_step = 'cancel' then
    if v_row.phase <> 'uploading' or v_row.kind = 'folder' then
      return jsonb_build_object('status', 'invalid_phase', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    update atum_private.drive_write_operations
       set phase      = 'cancelling',
           version    = version + 1,
           updated_at = clock_timestamp()
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;
  end if;

  return jsonb_build_object(
    'status', 'advanced',
    'row', atum_private.drive_write_row_json(v_row)
  );
end $$;

-- 4.4 atum.drive_write_settle(text,text,jsonb)
create function atum.drive_write_settle(p_issuer text, p_subject text, p_input jsonb)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal        uuid;
  v_space_id         text;
  v_op_key           uuid;
  v_expected_version bigint;
  v_outcome          text;
  v_required_phase   text;
  v_ground           text;
  v_reason           text;
  v_node_id          text;
  v_parent_created   text;
  v_pub_size         bigint;
  v_pub_checksum     text;
  v_pub_at           timestamptz;
  v_row              atum_private.drive_write_operations;
  v_now              timestamptz := clock_timestamp();
begin
  if p_input is null or jsonb_typeof(p_input) <> 'object' then
    raise exception 'drive_write_invalid' using errcode = '22023';
  end if;

  select f.principal, f.space_id
    into v_principal, v_space_id
    from atum_private.drive_write_fence_principal(p_issuer, p_subject) f;

  if v_principal is null then
    return jsonb_build_object('status', 'suspended');
  end if;

  if coalesce(p_input->>'operationKey', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'drive_write_invalid_operation_key' using errcode = '22023';
  end if;
  v_op_key := (p_input->>'operationKey')::uuid;

  if jsonb_typeof(p_input->'expectedVersion') is distinct from 'number' then
    raise exception 'drive_write_invalid_version' using errcode = '22023';
  end if;
  v_expected_version := (p_input->>'expectedVersion')::bigint;
  if v_expected_version < 1 then
    raise exception 'drive_write_invalid_version' using errcode = '22023';
  end if;

  v_outcome        := p_input->>'outcome';
  v_required_phase := p_input->>'requiredPhase';
  if v_outcome is null or v_outcome not in ('committed', 'conflict', 'failed', 'unknown_sealed') then
    raise exception 'drive_write_invalid_outcome' using errcode = '22023';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:op:' || v_principal::text || ':' || v_op_key::text, 644));

  select *
    into v_row
    from atum_private.drive_write_operations
   where principal = v_principal
     and operation_key = v_op_key
     for update;

  if not found then
    return jsonb_build_object('status', 'not_found');
  end if;

  if v_row.version <> v_expected_version then
    return jsonb_build_object(
      'status', 'version_conflict',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  -- Binding Amendment D: optional phase guard (e.g., requiredPhase = 'opened' for atomic
  -- unclaimed-intent invalidation on ambiguous claim timeout).
  if v_required_phase is not null
     and (v_row.state <> 'pending' or v_row.phase <> v_required_phase) then
    return jsonb_build_object(
      'status', 'version_conflict',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  -- Immutable states reject any transition (§4.7, §5.2).
  if v_row.state in ('committed', 'conflict', 'failed') then
    return jsonb_build_object(
      'status', 'rejected',
      'reason', 'already_immutable',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  -- Sealed `unknown` may ONLY upgrade to `committed`, NEVER to `failed`/`conflict` (§4.7, §5.3).
  if v_row.sealed and v_outcome <> 'committed' then
    return jsonb_build_object(
      'status', 'rejected',
      'reason', 'sealed_unknown_cannot_fail',
      'row', atum_private.drive_write_row_json(v_row)
    );
  end if;

  if v_outcome = 'committed' then
    v_node_id        := p_input->>'nodeId';
    v_parent_created := p_input->>'parentIdAtCreation';
    v_pub_checksum   := p_input->>'publishedChecksum';

    if v_row.node_id is null or v_node_id is distinct from v_row.node_id then
      return jsonb_build_object('status', 'rejected', 'reason', 'node_id_mismatch', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    if v_parent_created is distinct from v_row.parent_id then
      return jsonb_build_object('status', 'rejected', 'reason', 'parent_mismatch', 'row', atum_private.drive_write_row_json(v_row));
    end if;
    if coalesce(p_input->>'publishedAt', '') = '' then
      raise exception 'drive_write_invalid_published_at' using errcode = '22023';
    end if;
    v_pub_at := (p_input->>'publishedAt')::timestamptz;

    if v_row.kind = 'folder' then
      if (p_input->'publishedSize' is not null and jsonb_typeof(p_input->'publishedSize') <> 'null')
         or v_pub_checksum is not null then
        raise exception 'drive_write_invalid_folder_receipt' using errcode = '22023';
      end if;
      v_pub_size := null;
    else
      if jsonb_typeof(p_input->'publishedSize') is distinct from 'number' then
        raise exception 'drive_write_invalid_published_size' using errcode = '22023';
      end if;
      v_pub_size := (p_input->>'publishedSize')::bigint;
      if v_pub_size <> v_row.declared_length or v_pub_checksum is distinct from v_row.checksum then
        return jsonb_build_object('status', 'rejected', 'reason', 'proof_mismatch', 'row', atum_private.drive_write_row_json(v_row));
      end if;
    end if;

    update atum_private.drive_write_operations
       set state                 = 'committed',
           phase                 = 'committed',
           sealed                = false,
           reason                = null,
           parent_id_at_creation = v_parent_created,
           published_size        = v_pub_size,
           published_checksum    = v_pub_checksum,
           published_at          = v_pub_at,
           transfer_url          = null,
           final_at              = coalesce(final_at, v_now),
           purge_after           = coalesce(purge_after, v_now + interval '30 days'),
           version               = version + 1,
           updated_at            = v_now
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;

  elsif v_outcome in ('conflict', 'failed') then
    v_ground := p_input->>'ground';
    v_reason := p_input->>'reason';
    if v_ground is null or v_ground not in ('no_finish_possible', 'authoritative_refusal') then
      raise exception 'drive_write_invalid_ground' using errcode = '22023';
    end if;
    if v_outcome = 'conflict' then
      v_reason := coalesce(nullif(v_reason, ''), 'name_taken');
    elsif v_reason is null or length(v_reason) not between 1 and 64 then
      raise exception 'drive_write_invalid_reason' using errcode = '22023';
    end if;

    -- Enforce the two exclusive grounds in §4.7 & §5.3 against the row's own phase history.
    if v_ground = 'no_finish_possible'
       and (v_row.ever_finishable or v_row.phase in ('finalizing', 'dispatched')) then
      return jsonb_build_object(
        'status', 'rejected',
        'reason', 'finish_was_possible',
        'row', atum_private.drive_write_row_json(v_row)
      );
    end if;
    if v_ground = 'authoritative_refusal'
       and v_row.phase not in ('finalizing', 'dispatched') then
      return jsonb_build_object(
        'status', 'rejected',
        'reason', 'invalid_ground',
        'row', atum_private.drive_write_row_json(v_row)
      );
    end if;

    update atum_private.drive_write_operations
       set state        = v_outcome,
           phase        = v_outcome,
           sealed       = false,
           reason       = v_reason,
           transfer_url = null,
           final_at     = v_now,
           purge_after  = v_now + interval '30 days',
           version      = version + 1,
           updated_at   = v_now
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;

  elsif v_outcome = 'unknown_sealed' then
    v_reason := p_input->>'reason';
    if v_reason is null or length(v_reason) not between 1 and 64 then
      raise exception 'drive_write_invalid_reason' using errcode = '22023';
    end if;
    update atum_private.drive_write_operations
       set state        = 'unknown',
           phase        = 'unknown',
           sealed       = true,
           reason       = v_reason,
           transfer_url = null,
           final_at     = v_now,
           purge_after  = v_now + interval '30 days',
           version      = version + 1,
           updated_at   = v_now
     where principal = v_principal and operation_key = v_op_key
    returning * into v_row;
  end if;

  return jsonb_build_object(
    'status', 'settled',
    'row', atum_private.drive_write_row_json(v_row)
  );
end $$;

-- 4.5 atum.drive_write_read(text,text,uuid)
create function atum.drive_write_read(p_issuer text, p_subject text, p_operation_key uuid)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_principal uuid;
  v_space_id  text;
  v_row       atum_private.drive_write_operations;
begin
  if p_operation_key is null then
    raise exception 'drive_write_invalid_operation_key' using errcode = '22023';
  end if;

  select f.principal, f.space_id
    into v_principal, v_space_id
    from atum_private.drive_write_fence_principal(p_issuer, p_subject) f;

  if v_principal is null then
    return null;
  end if;

  select *
    into v_row
    from atum_private.drive_write_operations
   where principal = v_principal
     and operation_key = p_operation_key;

  if not found then
    return null;
  end if;

  return atum_private.drive_write_row_json(v_row);
end $$;

-- 4.6 atum.drive_write_reap(integer)
create function atum.drive_write_reap(p_limit integer default 256)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_now          timestamptz := clock_timestamp();
  v_margin       interval    := interval '10 seconds';
  v_released     jsonb       := '[]'::jsonb;
  v_purged_count integer     := 0;
begin
  if p_limit is null or p_limit < 1 or p_limit > 1000 then
    raise exception 'drive_write_invalid_limit' using errcode = '22023';
  end if;

  -- Reap expired pending operations (§4.9) without requiring bearer or provider access.
  with candidates as (
    select o.principal,
           o.operation_key,
           case
             when o.phase in ('opened', 'reserved')
                  and o.updated_at <= v_now - interval '15 minutes'
               then 'abandoned'
             when o.phase in ('uploading', 'cancelling')
                  and o.session_deadline is not null
                  and o.session_deadline + v_margin <= v_now
               then 'expired'
             when o.phase = 'dispatched'
                  and o.dispatch_deadline is not null
                  and o.dispatch_deadline + v_margin <= v_now
               then 'seal'
             when o.phase = 'finalizing'
                  and o.finalize_deadline is not null
                  and o.finalize_deadline + v_margin <= v_now
               then 'seal'
           end as action
      from atum_private.drive_write_operations o
     where o.state = 'pending'
       and (
         (o.phase in ('opened', 'reserved') and o.updated_at <= v_now - interval '15 minutes')
         or (o.phase in ('uploading', 'cancelling') and o.session_deadline is not null and o.session_deadline + v_margin <= v_now)
         or (o.phase = 'dispatched' and o.dispatch_deadline is not null and o.dispatch_deadline + v_margin <= v_now)
         or (o.phase = 'finalizing' and o.finalize_deadline is not null and o.finalize_deadline + v_margin <= v_now)
       )
     order by o.created_at asc, o.principal asc, o.operation_key asc
     limit p_limit
     for update skip locked
  ),
  updated as (
    update atum_private.drive_write_operations o
       set state        = case when c.action = 'seal' then 'unknown' else 'failed' end,
           phase        = case when c.action = 'seal' then 'unknown' else 'failed' end,
           sealed       = (c.action = 'seal'),
           reason       = case when c.action = 'seal' then 'deadline_elapsed' else c.action end,
           transfer_url = null,
           final_at     = v_now,
           purge_after  = v_now + interval '30 days',
           version      = o.version + 1,
           updated_at   = v_now
      from candidates c
     where o.principal = c.principal
       and o.operation_key = c.operation_key
    returning o.principal, o.operation_key
  )
  select coalesce(
    jsonb_agg(
      jsonb_build_object('subject', m.subject, 'operationKey', u.operation_key)
      order by m.subject collate "C", u.operation_key
    ),
    '[]'::jsonb
  )
    into v_released
    from updated u
    -- An opened intent may still carry an ambiguous in-memory hold. This
    -- atomic failure invalidates its version, so it is safe to release now.
    join atum_private.drive_mappings m on m.principal = u.principal;

  -- Physically purge rows past purge_after (§5.4), EXCEPT rows still needed as S10
  -- erasure evidence (unverified provider session while a deletion is pending).
  with purgeable as (
    select o.principal, o.operation_key
      from atum_private.drive_write_operations o
     where o.purge_after is not null
       and o.purge_after <= v_now
       and not (
         o.provider_session_id is not null
         and (
           exists (
             select 1
               from atum_private.account_deletion_requests r
              where r.principal = o.principal
                and (r.state <> 'completed' or r.external_replay_pending)
                and (
                  o.staging_purged_at is null
                  or o.staging_purged_generation is distinct from coalesce(r.external_replay_generation::text, 'initial')
                )
           )
           or exists (
             select 1
               from atum_private.drive_mappings m
              where m.principal = o.principal
                and m.state = 'deleting'
                and o.staging_purged_at is null
           )
           or exists (
             select 1
               from atum.principals p
              where p.id = o.principal
                and p.state = 'deleting'
                and o.staging_purged_at is null
           )
         )
       )
     order by o.purge_after asc, o.principal asc, o.operation_key asc
     limit p_limit
     for update skip locked
  ),
  deleted as (
    delete from atum_private.drive_write_operations o
     using purgeable p
     where o.principal = p.principal
       and o.operation_key = p.operation_key
    returning 1
  )
  select count(*)::integer into v_purged_count from deleted;

  return jsonb_build_object(
    'released', v_released,
    'purgedCount', v_purged_count
  );
end $$;

-- 4.7 atum.drive_write_live_reservations()
create function atum.drive_write_live_reservations()
returns jsonb
language sql stable security definer set search_path = pg_catalog, pg_temp as $$
  -- Startup snapshot for UploadLedger: returns subject + operationKey + byteLength + createdAtMs
  -- in creation order. Never emits principal ID.
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'subject',      m.subject,
        'operationKey', o.operation_key,
        'byteLength',   o.declared_length,
        'createdAtMs',  floor(extract(epoch from o.created_at) * 1000)::bigint
      )
      order by o.created_at asc, o.operation_key asc
    ),
    '[]'::jsonb
  )
    from atum_private.drive_write_operations o
    join atum_private.drive_mappings m on m.principal = o.principal
   where o.state = 'pending'
     and not o.sealed
     and o.phase <> 'opened'
$$;

-- ── 5. S10 Account Deletion Scope, Attestation & Erasure Hook (§6, Amendment E) ─

-- Operator-only scope read: callable strictly AFTER the Drive fence (`deleting` / `deleted` or
-- `never_provisioned`), so the unverified provider session set is closed.
create function atum_private.account_deletion_operator_drive_write_scope(p_request uuid)
returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r                 atum_private.account_deletion_requests;
  v_mapping         atum_private.drive_mappings;
  v_gen             text;
  v_sessions        text[];
  v_latest_finalize timestamptz;
  v_unverified_rows integer;
  v_now             timestamptz := clock_timestamp();
begin
  r := atum_private.account_deletion_external_request(p_request, 'drive');

  select *
    into v_mapping
    from atum_private.drive_mappings m
   where m.principal = r.principal
     for share;

  if found and v_mapping.state not in ('deleting', 'deleted') then
    raise exception 'account_deletion_drive_fence_required' using errcode = 'PT409';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:owner:' || r.principal::text, 644));

  v_gen := coalesce(r.external_replay_generation::text, 'initial');

  select coalesce(
           array_agg(distinct (o.provider_session_id collate "C") order by o.provider_session_id collate "C"),
           '{}'::text[]
         ),
         max(o.finalize_deadline),
         count(*)::integer
    into v_sessions, v_latest_finalize, v_unverified_rows
    from atum_private.drive_write_operations o
   where o.principal = r.principal
     and o.provider_session_id is not null
     and (
       o.staging_purged_at is null
       or o.staging_purged_generation is distinct from v_gen
     );

  return jsonb_build_object(
    'requestId',               r.id,
    'replayGeneration',        v_gen,
    'spaceId',                 v_mapping.personal_space_id,
    'sessionIds',              to_jsonb(v_sessions),
    'unverifiedRowCount',      v_unverified_rows,
    'latestFinalizeDeadlineMs', case
      when v_latest_finalize is not null
        then floor(extract(epoch from v_latest_finalize) * 1000)::bigint
      else null
    end,
    'readyForPurge',           (v_latest_finalize is null or v_latest_finalize + interval '10 seconds' <= v_now)
  );
end $$;

-- Operator-only purge attestation: enforces Binding Amendment E's scoped canonical SHA-256
-- digest comparison over (deletion_request_id, current_replay_generation, space_id,
-- sorted_distinct_session_ids) before stamping staging_purged_at.
create function atum_private.account_deletion_operator_drive_write_attest(
  p_request uuid,
  p_receipt jsonb
) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  r                 atum_private.account_deletion_requests;
  v_mapping         atum_private.drive_mappings;
  v_gen             text;
  v_sessions        text[];
  v_latest_finalize timestamptz;
  v_expected_digest text;
  v_supplied_digest text;
  v_purged_count    integer;
  v_rem_scope       integer;
  v_rem_space       integer;
  v_remaining       integer;
  v_now             timestamptz := clock_timestamp();
begin
  if p_receipt is null or jsonb_typeof(p_receipt) <> 'object' then
    raise exception 'account_deletion_drive_write_receipt_invalid' using errcode = '22023';
  end if;

  -- Reject any receipt carrying extra keys (e.g., raw file names or session IDs).
  if exists (
    select 1
      from jsonb_object_keys(p_receipt) k
     where k not in ('schemaVersion', 'purgedCount', 'remainingForScope', 'remainingForSpace', 'scopeDigest')
  ) then
    raise exception 'account_deletion_drive_write_receipt_invalid' using errcode = '22023';
  end if;

  r := atum_private.account_deletion_external_request(p_request, 'drive');

  select *
    into v_mapping
    from atum_private.drive_mappings m
   where m.principal = r.principal
     for share;

  if found and v_mapping.state not in ('deleting', 'deleted') then
    raise exception 'account_deletion_drive_fence_required' using errcode = 'PT409';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:owner:' || r.principal::text, 644));

  v_gen := coalesce(r.external_replay_generation::text, 'initial');

  select coalesce(
           array_agg(distinct (o.provider_session_id collate "C") order by o.provider_session_id collate "C"),
           '{}'::text[]
         ),
         max(o.finalize_deadline)
    into v_sessions, v_latest_finalize
    from atum_private.drive_write_operations o
   where o.principal = r.principal
     and o.provider_session_id is not null
     and (
       o.staging_purged_at is null
       or o.staging_purged_generation is distinct from v_gen
     );

  if v_latest_finalize is not null and v_latest_finalize + interval '10 seconds' > v_now then
    raise exception 'account_deletion_drive_write_finalizer_active' using errcode = 'PT409';
  end if;

  if jsonb_typeof(p_receipt->'schemaVersion') is distinct from 'number'
     or (p_receipt->>'schemaVersion')::integer <> 1
     or jsonb_typeof(p_receipt->'purgedCount') is distinct from 'number'
     or jsonb_typeof(p_receipt->'remainingForScope') is distinct from 'number'
     or jsonb_typeof(p_receipt->'remainingForSpace') is distinct from 'number' then
    raise exception 'account_deletion_drive_write_receipt_invalid' using errcode = '22023';
  end if;

  v_purged_count    := (p_receipt->>'purgedCount')::integer;
  v_rem_scope       := (p_receipt->>'remainingForScope')::integer;
  v_rem_space       := (p_receipt->>'remainingForSpace')::integer;
  v_supplied_digest := p_receipt->>'scopeDigest';

  if v_rem_scope <> 0 or v_rem_space <> 0 then
    raise exception 'account_deletion_drive_write_sessions_remaining' using errcode = 'PT409';
  end if;
  if v_purged_count <> cardinality(v_sessions) then
    raise exception 'account_deletion_drive_write_count_mismatch' using errcode = 'PT409';
  end if;
  if v_supplied_digest is null or v_supplied_digest !~ '^[0-9a-f]{64}$' then
    raise exception 'account_deletion_drive_write_receipt_invalid' using errcode = '22023';
  end if;

  -- Server-side canonical digest verification (Binding Amendment E).
  v_expected_digest := atum_private.drive_write_purge_scope_digest(
    r.id,
    v_gen,
    coalesce(v_mapping.personal_space_id, ''),
    v_sessions
  );

  if v_supplied_digest is distinct from v_expected_digest then
    raise exception 'account_deletion_drive_write_digest_mismatch' using errcode = 'PT409';
  end if;

  if cardinality(v_sessions) > 0 then
    update atum_private.drive_write_operations
       set staging_purged_at         = v_now,
           staging_purged_generation = v_gen,
           staging_purged_request    = r.id,
           transfer_url              = null,
           updated_at                = v_now
     where principal = r.principal
       and provider_session_id is not null
       and provider_session_id = any(v_sessions);
  end if;

  select count(*)::integer
    into v_remaining
    from atum_private.drive_write_operations o
   where o.principal = r.principal
     and o.provider_session_id is not null
     and (
       o.staging_purged_at is null
       or o.staging_purged_generation is distinct from v_gen
     );

  if v_remaining <> 0 then
    raise exception 'account_deletion_drive_write_staging_unpurged' using errcode = 'PT409';
  end if;

  return jsonb_build_object(
    'verified',            true,
    'purgedCount',         v_purged_count,
    'remainingUnverified', 0,
    'replayGeneration',    v_gen,
    'scopeDigest',         v_expected_digest
  );
end $$;

-- Principal-step eraser (§6):
-- Raises if any row that ever had a provider session lacks staging_purged_at (or lacks
-- attestation for the current replay generation), deletes all rows of the principal in
-- every state, and asserts zero remaining rows.
create function atum_private.drive_write_erase_principal(p_principal uuid)
returns void
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare
  v_gen text;
begin
  if p_principal is null then
    return;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('atum.drive-write:owner:' || p_principal::text, 644));

  select coalesce(r.external_replay_generation::text, 'initial')
    into v_gen
    from atum_private.account_deletion_requests r
   where r.principal = p_principal
   limit 1;

  if exists (
    select 1
      from atum_private.drive_write_operations o
     where o.principal = p_principal
       and o.provider_session_id is not null
       and (
         o.staging_purged_at is null
         or (v_gen is not null and o.staging_purged_generation is distinct from v_gen)
       )
  ) then
    raise exception 'account_deletion_drive_write_staging_unpurged' using errcode = 'PT409';
  end if;

  delete from atum_private.drive_write_operations
   where principal = p_principal;

  if exists (
    select 1
      from atum_private.drive_write_operations
     where principal = p_principal
  ) then
    raise exception 'account_deletion_drive_write_rows_remaining' using errcode = 'PT409';
  end if;
end $$;

-- Splice into deployed account_deletion_erase_principal right AFTER 0642's
-- chat_memory_erase_principal(p), preserving ALL existing contiguous markers
-- (0617/0635/0636/0641/0642 and 0643's earlier prelock) byte-for-byte intact.
do $s10_splice$
declare
  body      text;
  marker    text := 'perform atum_private.chat_memory_erase_principal(p);';
  injection text := 'perform atum_private.drive_write_erase_principal(p);';
begin
  body := pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure);
  if position(injection in body) > 0 then
    raise exception '0644 account deletion erasure already registered';
  end if;
  if length(body) - length(replace(body, marker, '')) <> length(marker) then
    raise exception '0644 account deletion erasure predecessor drift';
  end if;
  execute replace(body, marker, marker || E'\n ' || injection);
end $s10_splice$;

-- ── 6. Least-Privilege Function ACLs ─────────────────────────────────────────

-- Internal private helpers: zero grants to any runtime role.
revoke all on function
  atum_private.drive_write_row_json(atum_private.drive_write_operations),
  atum_private.drive_write_fence_principal(text, text),
  atum_private.drive_write_is_personal_node(text, text),
  atum_private.drive_write_purge_scope_digest(uuid, text, text, text[]),
  atum_private.drive_write_erase_principal(uuid)
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress,
     atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

-- S10 operator/runner functions: no grant to ingress, service_role, or clients.
revoke all on function
  atum_private.account_deletion_operator_drive_write_scope(uuid),
  atum_private.account_deletion_operator_drive_write_attest(uuid, jsonb)
from public, anon, authenticated, service_role, ledger_service, atum_drive_ingress,
     atum_ratelimit_preparer;

grant execute on function
  atum_private.account_deletion_operator_drive_write_scope(uuid),
  atum_private.account_deletion_operator_drive_write_attest(uuid, jsonb)
to account_deletion_operator, account_deletion_runner;

-- Exact 7 RD-9 functions: granted ONLY to atum_drive_ingress (§5.2).
revoke all on function
  atum.drive_write_advance(text, text, jsonb),
  atum.drive_write_claim(text, text, jsonb),
  atum.drive_write_live_reservations(),
  atum.drive_write_open(text, text, jsonb),
  atum.drive_write_read(text, text, uuid),
  atum.drive_write_reap(integer),
  atum.drive_write_settle(text, text, jsonb)
from public, anon, authenticated, service_role, ledger_service,
     atum_ratelimit_preparer, account_deletion_operator, account_deletion_runner;

grant execute on function
  atum.drive_write_advance(text, text, jsonb),
  atum.drive_write_claim(text, text, jsonb),
  atum.drive_write_live_reservations(),
  atum.drive_write_open(text, text, jsonb),
  atum.drive_write_read(text, text, uuid),
  atum.drive_write_reap(integer),
  atum.drive_write_settle(text, text, jsonb)
to atum_drive_ingress;

notify pgrst, 'reload schema';
commit;
