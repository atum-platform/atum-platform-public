-- Browser import slice 1 platform authority (atum.cloud-execution/2.1).
--
-- The database is a ciphertext relay. Admissions retain binding, digests and counts;
-- site names and cookie plaintext never enter a platform row. The controller command
-- queue temporarily retains only the contract admission plus HPKE ciphertext needed by
-- the target computer, and purges that payload on terminal completion or revocation.
-- Rollback: supabase/rollbacks/0283_browser_import_platform.down.sql.
begin;
set local lock_timeout = '10s';

do $guard$
begin
  if to_regclass('atum_private.browser_import_admissions') is not null then
    raise exception '0283 apply refused: browser import authority already exists';
  end if;
  if to_regclass('atum_private.device_services') is null
    or to_regclass('atum_private.cloud_enrollments') is null
    or to_regclass('atum_private.cloud_controller_signing_keys') is null
    or to_regclass('atum_private.human_matrix_users') is null then
    raise exception '0283 refused: apply 0159, 0180 and 0280 first';
  end if;
end $guard$;

create table atum_private.browser_import_recipient_keys (
  computer_id uuid primary key references atum.matrix_executors(id) on delete restrict,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  controller uuid not null references atum_private.cloud_controllers(id) on delete restrict,
  attachment_epoch bigint not null check (attachment_epoch between 1 and 9007199254740991),
  controller_sequence bigint not null check (controller_sequence between 1 and 9007199254740991),
  controller_key_id text not null references atum_private.cloud_controller_signing_keys(key_id) on delete restrict,
  hpke_key_id text not null check (hpke_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  hpke_public_key bytea not null check (octet_length(hpke_public_key)=32),
  record jsonb not null check (jsonb_typeof(record)='object'),
  published_at timestamptz not null,
  updated_at timestamptz not null default clock_timestamp(),
  unique(owner_principal,agent_principal,computer_id,attachment_epoch)
);

create table atum_private.browser_import_admissions (
  import_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  owner_user_id text not null check (owner_user_id ~ '^@[!-9;-~]+:[!-~]+$' and length(owner_user_id)<=1024),
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  computer_id uuid not null references atum.matrix_executors(id) on delete restrict,
  attachment_epoch bigint not null check (attachment_epoch between 1 and 9007199254740991),
  signer_device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  signer_approval_key_id text not null check (signer_approval_key_id ~ '^[A-Za-z0-9_-]{43}$'),
  admission_digest text not null check (admission_digest ~ '^[a-f0-9]{64}$'),
  ciphertext_digest text not null check (ciphertext_digest ~ '^[a-f0-9]{64}$'),
  sites_digest text not null check (sites_digest ~ '^[A-Za-z0-9_-]{43}$'),
  site_count integer not null check (site_count between 1 and 1000),
  skipped_site_count integer not null check (skipped_site_count between 0 and site_count),
  sealed_at timestamptz not null,
  expires_at timestamptz not null,
  admitted_at timestamptz not null,
  state text not null check (state in ('sealed','loading','delivered','revoked','refused')),
  counts jsonb,
  completed_at timestamptz,
  check ((state in ('delivered','refused'))=(completed_at is not null))
);
create index browser_import_admissions_binding on atum_private.browser_import_admissions(owner_principal,agent_principal,admitted_at desc);

create table atum_private.browser_session_removals (
  removal_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  owner_user_id text not null,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  computer_id uuid not null references atum.matrix_executors(id) on delete restrict,
  attachment_epoch bigint not null check (attachment_epoch between 1 and 9007199254740991),
  scope_kind text not null check (scope_kind in ('sites','all')),
  sites_digest text check (sites_digest ~ '^[A-Za-z0-9_-]{43}$'),
  site_count integer check (site_count between 1 and 1000),
  encrypted_sites jsonb,
  removed_at timestamptz not null,
  state text not null check (state in ('queued','pending_offline','complete','refused')),
  counts jsonb,
  computer_completed_at timestamptz,
  receipt jsonb,
  completed_at timestamptz,
  check ((scope_kind='sites')=(sites_digest is not null and site_count is not null)),
  check (scope_kind='sites' or encrypted_sites is null),
  check (encrypted_sites is null or jsonb_typeof(encrypted_sites)='object')
);
create index browser_session_removals_binding on atum_private.browser_session_removals(owner_principal,agent_principal,removed_at desc);

create table atum_private.browser_erase_tombstones (
  erasure_id uuid primary key,
  storage_erase_request_id uuid not null,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  owner_user_id text not null,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  computer_id uuid not null references atum.matrix_executors(id) on delete restrict,
  attachment_epoch bigint not null check (attachment_epoch between 1 and 9007199254740991),
  erase_epoch bigint not null check (erase_epoch between 1 and 9007199254740991),
  scope text not null check (scope in ('agent_deletion','account_deletion')),
  state text not null check (state in ('pending_offline','complete')),
  steps jsonb not null check (jsonb_typeof(steps)='array' and jsonb_array_length(steps)=6),
  computer_completed_at timestamptz,
  receipt jsonb,
  committed_at timestamptz not null,
  completed_at timestamptz,
  unique(owner_principal,agent_principal,erase_epoch)
);

create table atum_private.browser_import_commands (
  command_id uuid primary key,
  owner_principal uuid not null references atum.principals(id) on delete restrict,
  agent_principal uuid not null references atum.principals(id) on delete restrict,
  computer_id uuid not null references atum.matrix_executors(id) on delete restrict,
  controller uuid not null references atum_private.cloud_controllers(id) on delete restrict,
  attachment_epoch bigint not null check (attachment_epoch between 1 and 9007199254740991),
  kind text not null check (kind in ('load','removal','erase')),
  subject_id uuid not null,
  payload jsonb,
  state text not null check (state in ('queued','taken','complete','refused','failed')),
  attempt_count integer not null default 0 check (attempt_count between 0 and 5),
  next_attempt_at timestamptz not null default clock_timestamp(),
  taken_at timestamptz,
  lease_token uuid,
  lease_expires_at timestamptz,
  expires_at timestamptz not null,
  completed_at timestamptz,
  receipt jsonb,
  created_at timestamptz not null default clock_timestamp(),
  updated_at timestamptz not null default clock_timestamp(),
  unique(kind,subject_id),
  check ((state in ('queued','taken'))=(payload is not null)),
  check ((state='taken')=(lease_token is not null and lease_expires_at is not null)),
  check ((state in ('complete','refused','failed'))=(completed_at is not null))
);
create index browser_import_commands_pending on atum_private.browser_import_commands(controller,computer_id,created_at,command_id)
  where state in ('queued','taken');

create table atum_private.browser_import_pending_acks (
  kind text not null check (kind in ('removal','erase')),
  subject_id uuid not null,
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  pending_scopes text[] not null default '{}' check (cardinality(pending_scopes)<=6),
  created_at timestamptz not null default clock_timestamp(),
  primary key(kind,subject_id,device_service_id)
);

create table atum_private.browser_import_ack_sequence_floors (
  device_service_id uuid primary key references atum_private.device_services(device_service_id) on delete restrict,
  next_sequence bigint not null default 1 check (next_sequence between 1 and 9007199254740991),
  updated_at timestamptz not null default clock_timestamp()
);

create table atum_private.browser_import_owner_replays (
  device_service_id uuid not null references atum_private.device_services(device_service_id) on delete restrict,
  command_id uuid not null,
  sequence bigint not null check (sequence between 1 and 9007199254740991),
  nonce text not null check (nonce ~ '^[A-Za-z0-9_-]{43}$'),
  expires_at timestamptz not null,
  recorded_at timestamptz not null default clock_timestamp(),
  primary key(device_service_id,nonce),
  unique(device_service_id,command_id),
  unique(device_service_id,sequence)
);
create index browser_import_owner_replay_expiry on atum_private.browser_import_owner_replays(expires_at);

alter table atum_private.browser_import_recipient_keys enable row level security;
alter table atum_private.browser_import_admissions enable row level security;
alter table atum_private.browser_session_removals enable row level security;
alter table atum_private.browser_erase_tombstones enable row level security;
alter table atum_private.browser_import_commands enable row level security;
alter table atum_private.browser_import_pending_acks enable row level security;
alter table atum_private.browser_import_ack_sequence_floors enable row level security;
alter table atum_private.browser_import_owner_replays enable row level security;
revoke all on atum_private.browser_import_recipient_keys,atum_private.browser_import_admissions,
  atum_private.browser_session_removals,atum_private.browser_erase_tombstones,
  atum_private.browser_import_commands,atum_private.browser_import_pending_acks,
  atum_private.browser_import_ack_sequence_floors,atum_private.browser_import_owner_replays
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;

create function atum_private.browser_import_counts_valid(p_counts jsonb) returns boolean
language sql immutable set search_path=pg_catalog,pg_temp as $fn$
  select atum_private.json_keys_exact(p_counts,array['siteCount','cookieCount','originCount'])
    and atum_private.json_int(p_counts->'siteCount',0,1000) is not null
    and atum_private.json_int(p_counts->'cookieCount',0,20000) is not null
    and atum_private.json_int(p_counts->'originCount',0,0)=0
$fn$;

create function atum_private.browser_import_refresh_removal(p_removal uuid,p_now timestamptz) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare r atum_private.browser_session_removals; v_pending uuid[]; v_receipt jsonb; v_done boolean;
begin
  select * into r from atum_private.browser_session_removals where removal_id=p_removal for update;
  if not found then return; end if;
  select coalesce(array_agg(device_service_id order by device_service_id),'{}'::uuid[]) into v_pending
    from atum_private.browser_import_pending_acks where kind='removal' and subject_id=p_removal;
  if r.computer_completed_at is null then
    update atum_private.browser_session_removals set state='queued',completed_at=null,receipt=null where removal_id=p_removal;
    return;
  end if;
  v_done:=cardinality(v_pending)=0;
  v_receipt:=jsonb_build_object('removalId',r.removal_id,'ownerUserId',r.owner_user_id,
    'outcome',case when v_done then 'removed' else 'pending_offline' end,'counts',r.counts,
    'removedAt',floor(extract(epoch from r.removed_at)*1000)::bigint,'pendingAcknowledgements',to_jsonb(v_pending),
    'removalTombstoneCommitted',true,'valuesRecorded',false);
  update atum_private.browser_session_removals set state=case when v_done then 'complete' else 'pending_offline' end,
    encrypted_sites=null,receipt=v_receipt,completed_at=case when v_done then p_now else null end where removal_id=p_removal;
end $fn$;

create function atum_private.browser_import_refresh_erase(p_erasure uuid,p_now timestamptz) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare t atum_private.browser_erase_tombstones; v_pending uuid[]; v_steps jsonb; v_receipt jsonb; v_done boolean;
begin
  select * into t from atum_private.browser_erase_tombstones where erasure_id=p_erasure for update;
  if not found then return; end if;
  select coalesce(array_agg(device_service_id order by device_service_id),'{}'::uuid[]) into v_pending
    from atum_private.browser_import_pending_acks where kind='erase' and subject_id=p_erasure;
  v_steps:=t.steps;
  if cardinality(v_pending)=0 then
    select jsonb_agg(case when item->>'scope'='mac_scratch' then
      jsonb_build_object('scope','mac_scratch','outcome','erased','completedAt',floor(extract(epoch from p_now)*1000)::bigint)
      else item end order by ord) into v_steps
      from jsonb_array_elements(v_steps) with ordinality as x(item,ord);
  end if;
  if t.computer_completed_at is null then
    update atum_private.browser_erase_tombstones set steps=v_steps,state='pending_offline',completed_at=null,receipt=null
      where erasure_id=p_erasure;
    return;
  end if;
  v_done:=cardinality(v_pending)=0
    and not exists(select 1 from jsonb_array_elements(v_steps) x where x->>'outcome'='pending_offline');
  v_receipt:=jsonb_build_object('erasureId',t.erasure_id,'storageEraseRequestId',t.storage_erase_request_id,
    'ownerUserId',t.owner_user_id,'eraseEpoch',t.erase_epoch,'scope',t.scope,
    'outcome',case when v_done then 'complete' else 'pending_offline' end,'steps',v_steps,
    'pendingAcknowledgements',to_jsonb(v_pending),'tombstoneCommitted',true);
  update atum_private.browser_erase_tombstones set steps=v_steps,state=case when v_done then 'complete' else 'pending_offline' end,
    receipt=v_receipt,completed_at=case when v_done then p_now else null end where erasure_id=p_erasure;
end $fn$;

create function atum_private.browser_import_sweep(p_now timestamptz default clock_timestamp()) returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_count integer:=0; v_rows integer;
begin
  update atum_private.browser_import_admissions a set state='refused',completed_at=p_now
    where a.state in ('sealed','loading') and a.expires_at<=p_now
      and exists(select 1 from atum_private.browser_import_commands c
        where c.kind='load' and c.subject_id=a.import_id and c.state in ('queued','taken'));
  update atum_private.browser_import_commands set state=case when kind='load' then 'refused' else 'failed' end,
    payload=null,lease_token=null,lease_expires_at=null,completed_at=p_now,updated_at=p_now,
    receipt=jsonb_build_object('outcome','refused','reason','expired')
    where state in ('queued','taken') and expires_at<=p_now;
  get diagnostics v_rows=row_count; v_count:=v_count+v_rows;
  delete from atum_private.browser_import_owner_replays where expires_at<=p_now;
  return v_count;
end $fn$;

create function atum_private.browser_import_release_revoked_device() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare x record; v_now timestamptz:=clock_timestamp();
begin
  if old.state='active' and new.state='revoked' then
    for x in select kind,subject_id from atum_private.browser_import_pending_acks
      where device_service_id=new.device_service_id for update
    loop
      delete from atum_private.browser_import_pending_acks where kind=x.kind and subject_id=x.subject_id
        and device_service_id=new.device_service_id;
      if x.kind='removal' then perform atum_private.browser_import_refresh_removal(x.subject_id,v_now);
      else perform atum_private.browser_import_refresh_erase(x.subject_id,v_now); end if;
    end loop;
  end if;
  return new;
end $fn$;
create trigger browser_import_release_revoked_device after update of state on atum_private.device_services
  for each row execute function atum_private.browser_import_release_revoked_device();

create function atum_private.browser_import_binding(p_owner uuid,p_agent uuid) returns table(
  owner_user_id text,agent_principal uuid,computer_id uuid,controller uuid,attachment_epoch bigint,
  hpke_key_id text,recipient_record jsonb)
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select h.matrix_user,s.principal,e.executor,e.controller,k.attachment_epoch,k.hpke_key_id,k.record
  from atum.assistants s
  join atum_private.human_matrix_users h on h.principal=s.owner_principal
  join atum_private.cloud_enrollments e on e.owner=s.owner_principal and e.agent=s.principal
    and e.kind='cloud' and e.state='active' and e.trust='trusted'
  join atum_private.browser_import_recipient_keys k on k.computer_id=e.executor
    and k.owner_principal=e.owner and k.agent_principal=e.agent and k.controller=e.controller
  where s.owner_principal=p_owner and s.principal=p_agent and s.is_default and s.status='active'
  order by e.updated_at desc limit 1
$fn$;

create function atum.browser_import_primary_computer(p_owner uuid,p_agent uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $fn$
  select jsonb_build_object('computerId',computer_id,'attachmentEpoch',attachment_epoch)
  from atum_private.browser_import_binding(p_owner,p_agent)
$fn$;

create function atum.browser_import_recipient_publish_context(p_controller uuid,p_credential_digest text,p_executor uuid,p_signer_key_id text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare e atum_private.cloud_enrollments; k atum_private.cloud_controller_signing_keys; h text;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) then raise exception 'matrix_denied'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied'; end if;
  select * into k from atum_private.cloud_controller_signing_keys
    where key_id=p_signer_key_id and controller=p_controller and state='active' for share;
  if not found then raise exception 'browser_import_denied' using detail='unknown_signer'; end if;
  select matrix_user into h from atum_private.human_matrix_users where principal=e.owner;
  if h is null then raise exception 'browser_import_denied' using detail='wrong_owner'; end if;
  return jsonb_build_object('ownerUserId',h,'agentPrincipal',e.agent,'computerId',e.executor,
    'controllerKeyId',k.key_id,'controllerPublicKey',atum_private.b64u(k.public_key));
end $fn$;

create function atum.browser_import_recipient_publish(p_controller uuid,p_credential_digest text,p_executor uuid,
  p_record jsonb,p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare e atum_private.cloud_enrollments; h text; existing atum_private.browser_import_recipient_keys;
  v_epoch bigint; v_sequence bigint; v_public bytea; v_key text; v_published timestamptz;
begin
  perform pg_advisory_xact_lock(hashtextextended('browser-import-computer:'||p_executor::text,283));
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest) or p_signature_valid is not true then
    raise exception 'browser_import_denied' using detail='forged_controller_signature'; end if;
  select * into e from atum_private.cloud_enrollments where executor=p_executor and controller=p_controller for share;
  if not found or e.kind<>'cloud' or e.state<>'active' or e.trust<>'trusted' then raise exception 'matrix_denied'; end if;
  select matrix_user into h from atum_private.human_matrix_users where principal=e.owner;
  if p_record is null or not atum_private.json_keys_exact(p_record,
      array['meta','binding','attachmentEpoch','hpkeKeyId','hpkePublicKey','kem','publishedAt','pinning'])
    or p_record->'binding'->>'ownerUserId' is distinct from h
    or p_record->'binding'->>'agentPrincipal' is distinct from e.agent::text
    or p_record->'binding'->>'computerId' is distinct from p_executor::text
    or p_record->>'kem' is distinct from 'DHKEM_X25519_HKDF_SHA256'
    or p_record->>'pinning' is distinct from 'computer_attachment_epoch'
    or p_record->'meta'->>'signer' is distinct from 'platform_controller'
    or not exists(select 1 from atum_private.cloud_controller_signing_keys k where k.controller=p_controller
      and k.key_id=p_record->'meta'->>'signerKeyId' and k.state='active') then
    raise exception 'browser_import_invalid' using detail='binding_invalid'; end if;
  v_epoch:=atum_private.json_int(p_record->'attachmentEpoch',1,9007199254740991);
  v_sequence:=atum_private.json_int(p_record->'meta'->'sequence',1,9007199254740991);
  v_public:=decode(translate(p_record->>'hpkePublicKey','-_','+/')||'=', 'base64');
  v_key:=p_record->>'hpkeKeyId';
  if octet_length(v_public)<>32 or v_key<>atum_private.b64u(extensions.digest(v_public,'sha256')) then
    raise exception 'browser_import_invalid' using detail='hpke_key_id_mismatch'; end if;
  v_published:=to_timestamp(atum_private.json_int(p_record->'publishedAt',0,9007199254740991)/1000.0);
  select * into existing from atum_private.browser_import_recipient_keys where computer_id=p_executor for update;
  if found and (v_epoch<existing.attachment_epoch or v_epoch=existing.attachment_epoch and v_sequence<=existing.controller_sequence) then
    if existing.record=p_record then return existing.record; end if;
    raise exception 'browser_import_conflict' using errcode='PT409',detail='stale_attachment_epoch';
  end if;
  -- A computer's recipient key never changes within an attachment epoch: key loss or rotation needs a new
  -- epoch, so a Mac fencing on the fresh epoch can never be handed a superseded key for the current one.
  if found and v_epoch=existing.attachment_epoch and v_key<>existing.hpke_key_id then
    raise exception 'browser_import_conflict' using errcode='PT409',detail='key_rotation_requires_new_epoch';
  end if;
  insert into atum_private.browser_import_recipient_keys(computer_id,owner_principal,agent_principal,controller,
      attachment_epoch,controller_sequence,controller_key_id,hpke_key_id,hpke_public_key,record,published_at)
    values(p_executor,e.owner,e.agent,p_controller,v_epoch,v_sequence,p_record->'meta'->>'signerKeyId',v_key,v_public,p_record,v_published)
    on conflict(computer_id) do update set attachment_epoch=excluded.attachment_epoch,
      controller_sequence=excluded.controller_sequence,controller_key_id=excluded.controller_key_id,
      hpke_key_id=excluded.hpke_key_id,hpke_public_key=excluded.hpke_public_key,record=excluded.record,
      published_at=excluded.published_at,updated_at=clock_timestamp();
  if existing.computer_id is not null and v_epoch>existing.attachment_epoch then
    update atum_private.browser_import_admissions a set state='refused',completed_at=clock_timestamp()
      where a.owner_principal=e.owner and a.agent_principal=e.agent and a.attachment_epoch<v_epoch
        and a.state in ('sealed','loading');
    update atum_private.browser_import_commands set state='refused',payload=null,lease_token=null,lease_expires_at=null,
      receipt=jsonb_build_object('outcome','refused','reason','stale_attachment_epoch'),completed_at=clock_timestamp(),updated_at=clock_timestamp()
      where owner_principal=e.owner and agent_principal=e.agent and kind='load'
        and attachment_epoch<v_epoch and state in ('queued','taken');
    update atum_private.browser_import_commands set attachment_epoch=v_epoch,state='queued',attempt_count=0,
      next_attempt_at=clock_timestamp(),taken_at=null,lease_token=null,lease_expires_at=null,updated_at=clock_timestamp(),
      payload=case when kind='removal' then jsonb_set(jsonb_set(payload,'{request,expectedAttachmentEpoch}',to_jsonb(v_epoch),false),
        '{trusted,currentAttachmentEpoch}',to_jsonb(v_epoch),false) else payload end
      where owner_principal=e.owner and agent_principal=e.agent and kind in ('removal','erase')
        and attachment_epoch<v_epoch and state in ('queued','taken');
  end if;
  return p_record;
end $fn$;

create function atum.browser_import_recipient_read_context(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare b record; d atum_private.device_services;
begin
  select * into b from atum_private.browser_import_binding(p_owner,p_agent);
  if not found then return null; end if;
  if p_input->>'ownerUserId' is distinct from b.owner_user_id
    or p_input->>'computerId' is distinct from b.computer_id::text
    or atum_private.json_int(p_input->'attachmentEpoch',1,9007199254740991)<>b.attachment_epoch then
    raise exception 'browser_import_denied' using detail='stale_attachment_epoch'; end if;
  select * into d from atum_private.device_services where owner_principal=p_owner
    and identity_key_id=p_input->'meta'->>'signerKeyId';
  if not found or d.state<>'active' then raise exception 'browser_import_denied' using detail='unknown_signer'; end if;
  return jsonb_build_object('ownerUserId',b.owner_user_id,'computerId',b.computer_id,
    'attachmentEpoch',b.attachment_epoch,'deviceServiceId',d.device_service_id,'signerKeyId',d.identity_key_id,
    'signerPublicKey',atum_private.b64u(d.identity_key_spki),'record',b.recipient_record);
end $fn$;

create function atum.browser_import_recipient_read(p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare c jsonb; v_device uuid; v_now timestamptz:=clock_timestamp(); v_issued bigint; v_expires bigint;
begin
  c:=atum.browser_import_recipient_read_context(p_owner,p_agent,p_input);
  if c is null then return null; end if;
  if p_signature_valid is not true then raise exception 'browser_import_denied' using detail='forged_sender'; end if;
  v_device:=(c->>'deviceServiceId')::uuid;
  v_issued:=atum_private.json_int(p_input->'meta'->'issuedAt',0,9007199254740991);
  v_expires:=atum_private.json_int(p_input->'meta'->'expiresAt',0,9007199254740991);
  if v_issued>floor(extract(epoch from v_now)*1000)::bigint+30000
    or v_expires<=floor(extract(epoch from v_now)*1000)::bigint
    or v_expires<=v_issued or v_expires>v_issued+7200000 then
    raise exception 'browser_import_denied' using detail='signature_expired'; end if;
  perform pg_advisory_xact_lock(hashtextextended('browser-import-owner-read:'||v_device::text,283));
  delete from atum_private.browser_import_owner_replays where expires_at<=v_now;
  begin
    insert into atum_private.browser_import_owner_replays(device_service_id,command_id,sequence,nonce,expires_at)
      values(v_device,(p_input->'meta'->>'commandId')::uuid,
        atum_private.json_int(p_input->'meta'->'sequence',1,9007199254740991),p_input->'meta'->>'nonce',
        to_timestamp(v_expires/1000.0));
  exception when unique_violation then
    raise exception 'browser_import_conflict' using errcode='PT409',detail='replayed_import_id';
  end;
  return c->'record';
end $fn$;

create function atum.browser_import_transfer_context(p_owner uuid,p_agent uuid,p_device uuid,p_approval_key_id text,p_import uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare b record; d atum_private.device_services; v_erasure text:='none'; v_removed bigint; v_now timestamptz:=clock_timestamp();
begin
  select * into b from atum_private.browser_import_binding(p_owner,p_agent);
  if not found then return null; end if;
  select * into d from atum_private.device_services where device_service_id=p_device;
  if exists(select 1 from atum_private.browser_erase_tombstones t where t.owner_principal=p_owner and t.agent_principal=p_agent) then
    select state into v_erasure from atum_private.browser_erase_tombstones
      where owner_principal=p_owner and agent_principal=p_agent order by erase_epoch desc limit 1;
  end if;
  select max(floor(extract(epoch from removed_at)*1000)::bigint) into v_removed
    from atum_private.browser_session_removals where owner_principal=p_owner and agent_principal=p_agent and state<>'refused';
  return jsonb_build_object('ownerUserId',b.owner_user_id,'allowedAgents',jsonb_build_array(b.agent_principal),
    'primaryAgentPrincipal',b.agent_principal,'computerId',b.computer_id,
    'authenticatedAttachmentEpoch',b.attachment_epoch,'currentAttachmentEpoch',b.attachment_epoch,
    'now',floor(extract(epoch from v_now)*1000)::bigint,'admittedAt',floor(extract(epoch from v_now)*1000)::bigint,
    'importIdSeen',exists(select 1 from atum_private.browser_import_admissions where import_id=p_import),
    'eraseState',v_erasure,'removedAfter',v_removed,'consentRevoked',false,
    'verifiedSignature',jsonb_build_object('valid',false,
      'signerState',case when d.device_service_id is null then 'unknown' else d.state end,
      'ownerUserId',coalesce(d.matrix_user_id,''),'deviceServiceId',coalesce(d.device_service_id,p_device),
      'approvalKeyId',coalesce(d.approval_key_id,p_approval_key_id)),
    'approvalPublicKey',case when d.device_service_id is null then null else atum_private.b64u(d.approval_key_spki) end,
    'signerOwnerPrincipal',d.owner_principal,'registeredApprovalKeyId',d.approval_key_id);
end $fn$;

create function atum.browser_import_erase_context(p_owner uuid,p_agent uuid,p_device uuid,p_approval_key_id text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare b record; d atum_private.device_services;
begin
  select * into b from atum_private.browser_import_binding(p_owner,p_agent);
  if not found then return null; end if;
  select * into d from atum_private.device_services where device_service_id=p_device;
  return jsonb_build_object('ownerUserId',b.owner_user_id,'computerId',b.computer_id,
    'attachmentEpoch',b.attachment_epoch,'deviceServiceId',coalesce(d.device_service_id,p_device),
    'signerState',case when d.device_service_id is null then 'unknown' else d.state end,
    'approvalKeyId',coalesce(d.approval_key_id,p_approval_key_id),
    'approvalPublicKey',case when d.device_service_id is null then null else atum_private.b64u(d.approval_key_spki) end,
    'signerOwnerPrincipal',d.owner_principal,'signerOwnerUserId',coalesce(d.matrix_user_id,''));
end $fn$;

create function atum.browser_import_transfer_admit(p_owner uuid,p_agent uuid,p_envelope jsonb,p_admission jsonb,
  p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare b record; d atum_private.device_services; v_import uuid; v_now timestamptz; v_command uuid:=gen_random_uuid();
  v_erasure text; v_removed bigint; v_site_count bigint; v_skipped bigint; v_aad jsonb; v_signer jsonb;
  v_created bigint; v_expires bigint; v_now_ms bigint; v_pending_computer integer; v_pending_owner integer;
begin
  perform pg_advisory_xact_lock(hashtextextended('browser-import-owner:'||p_owner::text,283));
  perform atum_private.browser_import_sweep(clock_timestamp());
  select * into b from atum_private.browser_import_binding(p_owner,p_agent);
  if not found then return jsonb_build_object('outcome','refused','reason','wrong_recipient'); end if;
  v_aad:=p_envelope->'authenticatedData'; v_signer:=p_envelope->'signer';
  if not atum_private.json_uuid(v_aad->'importId') then raise exception 'browser_import_invalid' using detail='invalid'; end if;
  v_import:=(v_aad->>'importId')::uuid; v_now:=clock_timestamp();
  v_now_ms:=floor(extract(epoch from v_now)*1000)::bigint;
  v_created:=atum_private.json_int(v_aad->'createdAt',0,9007199254740991);
  v_expires:=atum_private.json_int(v_aad->'expiresAt',0,9007199254740991);
  if v_created is null or v_expires is null or v_expires<=v_now_ms or v_expires<=v_created
    or v_expires>v_created+900000 then return jsonb_build_object('outcome','refused','reason','expired'); end if;
  if v_created>v_now_ms+30000 then return jsonb_build_object('outcome','refused','reason','created_in_future'); end if;
  if exists(select 1 from atum_private.browser_import_admissions where import_id=v_import) then
    return jsonb_build_object('outcome','refused','reason','replayed_import_id'); end if;
  select state into v_erasure from atum_private.browser_erase_tombstones
    where owner_principal=p_owner and agent_principal=p_agent order by erase_epoch desc limit 1;
  if v_erasure='complete' then return jsonb_build_object('outcome','refused','reason','tombstoned'); end if;
  if v_erasure='pending_offline' then return jsonb_build_object('outcome','refused','reason','erase_pending_offline'); end if;
  select * into d from atum_private.device_services where device_service_id=(v_signer->>'deviceServiceId')::uuid for share;
  if not found then return jsonb_build_object('outcome','refused','reason','unknown_signer'); end if;
  if d.state='revoked' then return jsonb_build_object('outcome','refused','reason','revoked_signer'); end if;
  if p_signature_valid is not true or d.owner_principal<>p_owner or d.matrix_user_id<>b.owner_user_id
    or d.approval_key_id is distinct from v_signer->>'approvalKeyId' then
    return jsonb_build_object('outcome','refused','reason','forged_sender'); end if;
  if v_aad->>'ownerUserId' is distinct from b.owner_user_id then
    return jsonb_build_object('outcome','refused','reason','wrong_owner'); end if;
  if v_aad->'selectedAgents' is null or jsonb_typeof(v_aad->'selectedAgents')<>'array'
    or jsonb_array_length(v_aad->'selectedAgents')<>1
    or v_aad->'selectedAgents'->0->>'agentPrincipal' is distinct from p_agent::text then
    return jsonb_build_object('outcome','refused','reason','wrong_agent'); end if;
  if v_aad->>'computerId' is distinct from b.computer_id::text
    or p_envelope->'recipient'->>'computerId' is distinct from b.computer_id::text
    or v_aad->>'hpkeKeyId' is distinct from b.hpke_key_id
    then return jsonb_build_object('outcome','refused','reason','wrong_recipient'); end if;
  if atum_private.json_int(p_envelope->'recipient'->'attachmentEpoch',1,9007199254740991)<>b.attachment_epoch then
    return jsonb_build_object('outcome','refused','reason','wrong_recipient_epoch'); end if;
  if atum_private.json_int(v_aad->'attachmentEpoch',1,9007199254740991)<>b.attachment_epoch then
    return jsonb_build_object('outcome','refused','reason','stale_attachment_epoch'); end if;
  if v_aad->>'recipientBasis' is distinct from 'primary_default'
    or p_admission->>'ownerUserId' is distinct from b.owner_user_id
    or p_admission->>'approvedBy' is distinct from b.owner_user_id
    or p_admission->>'recipientBasis' is distinct from 'primary_default'
    or p_admission->'recipient'->>'computerId' is distinct from b.computer_id::text
    or p_admission->>'importId' is distinct from v_import::text
    or atum_private.json_int(p_admission->'expiresAt',0,9007199254740991)<>v_expires
    or p_envelope->>'admissionDigest' !~ '^[a-f0-9]{64}$'
    or p_envelope->>'ciphertextDigest' !~ '^[a-f0-9]{64}$'
    or v_aad->>'sitesDigest' !~ '^[A-Za-z0-9_-]{43}$' then
    return jsonb_build_object('outcome','refused','reason','admission_mismatch'); end if;
  v_site_count:=atum_private.json_int(v_aad->'siteCount',1,1000);
  v_skipped:=atum_private.json_int(p_admission->'skippedSiteCount',0,1000);
  if v_site_count<>atum_private.json_int(p_admission->'siteCount',1,1000) or v_skipped>v_site_count then
    return jsonb_build_object('outcome','refused','reason','admission_mismatch'); end if;
  select max(floor(extract(epoch from removed_at)*1000)::bigint) into v_removed from atum_private.browser_session_removals
    where owner_principal=p_owner and agent_principal=p_agent and state<>'refused';
  if v_removed is not null and v_removed>=least(v_created,v_now_ms) then
    return jsonb_build_object('outcome','refused','reason','removed_after_seal'); end if;
  select count(*) into v_pending_computer from atum_private.browser_import_commands
    where computer_id=b.computer_id and kind='load' and state in ('queued','taken');
  select count(*) into v_pending_owner from atum_private.browser_import_commands
    where owner_principal=p_owner and kind='load' and state in ('queued','taken');
  if v_pending_computer>=3 or v_pending_owner>=12 then
    return jsonb_build_object('outcome','refused','reason','capacity_exceeded'); end if;
  insert into atum_private.browser_import_admissions(import_id,owner_principal,owner_user_id,agent_principal,
      computer_id,attachment_epoch,signer_device_service_id,signer_approval_key_id,admission_digest,
      ciphertext_digest,sites_digest,site_count,skipped_site_count,sealed_at,expires_at,admitted_at,state)
    values(v_import,p_owner,b.owner_user_id,p_agent,b.computer_id,b.attachment_epoch,d.device_service_id,d.approval_key_id,
      p_envelope->>'admissionDigest',p_envelope->>'ciphertextDigest',v_aad->>'sitesDigest',v_site_count,v_skipped,
      to_timestamp(v_created/1000.0),to_timestamp(v_expires/1000.0),v_now,'sealed');
  insert into atum_private.browser_import_commands(command_id,owner_principal,agent_principal,computer_id,controller,
      attachment_epoch,kind,subject_id,payload,state,expires_at)
    values(v_command,p_owner,p_agent,b.computer_id,b.controller,b.attachment_epoch,'load',v_import,
      jsonb_build_object('operation','load','envelope',p_envelope,'admission',p_admission,
        'trusted',jsonb_build_object('ownerUserId',b.owner_user_id,'allowedAgents',jsonb_build_array(p_agent),
          'primaryAgentPrincipal',p_agent,'computerId',b.computer_id,'authenticatedAttachmentEpoch',b.attachment_epoch,
          'currentAttachmentEpoch',b.attachment_epoch,'now',floor(extract(epoch from v_now)*1000)::bigint,
          'admittedAt',floor(extract(epoch from v_now)*1000)::bigint,'importIdSeen',false,'eraseState','none',
          'removedAfter',v_removed,'consentRevoked',false,'currentRemovedSites','[]'::jsonb,
          'verifiedSignature',jsonb_build_object('valid',true,'signerState','active','ownerUserId',b.owner_user_id,
            'deviceServiceId',d.device_service_id,'approvalKeyId',d.approval_key_id))), 'queued',to_timestamp(v_expires/1000.0));
  return jsonb_build_object('outcome','accepted','reason','current_recipient','importId',v_import,'commandId',v_command,
    'admittedAt',floor(extract(epoch from v_now)*1000)::bigint);
end $fn$;

create function atum.browser_session_removal_request(p_owner uuid,p_agent uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare b record; r atum_private.browser_session_removals; v_id uuid; v_now timestamptz; v_command uuid:=gen_random_uuid();
  v_scope jsonb; v_kind text; v_pending uuid[];
begin
  perform pg_advisory_xact_lock(hashtextextended('browser-import-owner:'||p_owner::text,283));
  select * into b from atum_private.browser_import_binding(p_owner,p_agent);
  if not found then raise exception 'browser_import_denied' using detail='wrong_recipient'; end if;
  if p_input is null or not atum_private.json_keys_exact(p_input,array['removalId','expectedAttachmentEpoch','scope'])
    or not atum_private.json_uuid(p_input->'removalId') or jsonb_typeof(p_input->'scope')<>'object' then
    raise exception 'browser_import_invalid' using detail='invalid'; end if;
  v_id:=(p_input->>'removalId')::uuid; v_scope:=p_input->'scope'; v_kind:=v_scope->>'kind';
  if atum_private.json_int(p_input->'expectedAttachmentEpoch',1,9007199254740991)<>b.attachment_epoch
    or v_kind not in ('sites','all')
    or v_kind='all' and not atum_private.json_keys_exact(v_scope,array['kind'])
    or v_kind='sites' and (not atum_private.json_keys_exact(v_scope,array['kind','sitesDigest','siteCount','encryptedSites'])
      or v_scope->>'sitesDigest' !~ '^[A-Za-z0-9_-]{43}$'
      or atum_private.json_int(v_scope->'siteCount',1,1000) is null
      or jsonb_typeof(v_scope->'encryptedSites')<>'object'
      or not atum_private.json_keys_exact(v_scope->'encryptedSites',array['hpkeKeyId','plaintextEncoding','ciphertext','ciphertextDigest'])
      or v_scope->'encryptedSites'->>'hpkeKeyId' is distinct from b.hpke_key_id
      or v_scope->'encryptedSites'->>'plaintextEncoding' is distinct from 'RFC8785_JCS_UTF8'
      or v_scope->'encryptedSites'->>'ciphertext' !~ '^[A-Za-z0-9_-]+$'
      or floor(length(v_scope->'encryptedSites'->>'ciphertext')*3/4.0)>1048576
      or v_scope->'encryptedSites'->>'ciphertextDigest' !~ '^[a-f0-9]{64}$') then
    raise exception 'browser_import_invalid' using detail='invalid'; end if;
  select * into r from atum_private.browser_session_removals where removal_id=v_id;
  if found then
    if r.owner_principal<>p_owner or r.agent_principal<>p_agent or r.scope_kind<>v_kind then
      raise exception 'browser_import_conflict' using errcode='PT409',detail='request_conflict'; end if;
    return coalesce(r.receipt,jsonb_build_object('removalId',r.removal_id,'outcome',r.state,'removedAt',floor(extract(epoch from r.removed_at)*1000)::bigint));
  end if;
  if exists(select 1 from atum_private.browser_erase_tombstones where owner_principal=p_owner and agent_principal=p_agent) then
    raise exception 'browser_import_denied' using detail='erase_pending_offline'; end if;
  v_now:=clock_timestamp();
  select coalesce(array_agg(device_service_id order by device_service_id),'{}'::uuid[]) into v_pending
    from atum_private.device_services where owner_principal=p_owner and state='active';
  insert into atum_private.browser_session_removals(removal_id,owner_principal,owner_user_id,agent_principal,
      computer_id,attachment_epoch,scope_kind,sites_digest,site_count,encrypted_sites,removed_at,state)
    values(v_id,p_owner,b.owner_user_id,p_agent,b.computer_id,b.attachment_epoch,v_kind,
      case when v_kind='sites' then v_scope->>'sitesDigest' end,
      case when v_kind='sites' then (v_scope->>'siteCount')::integer end,
      case when v_kind='sites' then v_scope->'encryptedSites' end,v_now,'queued');
  insert into atum_private.browser_import_pending_acks(kind,subject_id,device_service_id)
    select 'removal',v_id,unnest(v_pending);
  update atum_private.browser_import_admissions set state='revoked'
    where owner_principal=p_owner and agent_principal=p_agent and state in ('sealed','loading') and admitted_at<=v_now;
  update atum_private.browser_import_commands set state='refused',payload=null,lease_token=null,lease_expires_at=null,
    receipt=jsonb_build_object('outcome','refused','reason','removed_after_seal'),completed_at=v_now,updated_at=v_now
    where owner_principal=p_owner and agent_principal=p_agent and kind='load' and state in ('queued','taken') and created_at<=v_now;
  insert into atum_private.browser_import_commands(command_id,owner_principal,agent_principal,computer_id,controller,
      attachment_epoch,kind,subject_id,payload,state,expires_at)
    values(v_command,p_owner,p_agent,b.computer_id,b.controller,b.attachment_epoch,'removal',v_id,
      jsonb_build_object('operation',case when v_kind='all' then 'remove-all' else 'remove' end,
        'request',jsonb_build_object('removalId',v_id,'ownerUserId',b.owner_user_id,'selectedAgents',jsonb_build_array(p_agent),
          'expectedAttachmentEpoch',b.attachment_epoch,'scope',v_scope),
        'trusted',jsonb_build_object('ownerUserId',b.owner_user_id,'agentPrincipal',p_agent,
          'currentAttachmentEpoch',b.attachment_epoch,'verifiedRequest',true),
        'removedAt',floor(extract(epoch from v_now)*1000)::bigint),'queued',v_now+interval '30 days');
  return jsonb_build_object('removalId',v_id,'outcome','queued','removedAt',floor(extract(epoch from v_now)*1000)::bigint,
    'commandId',v_command,'pendingAcknowledgements',to_jsonb(v_pending),'removalTombstoneCommitted',true,'valuesRecorded',false);
end $fn$;

create function atum.browser_erase_request(p_owner uuid,p_agent uuid,p_input jsonb,p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare b record; t atum_private.browser_erase_tombstones; v_id uuid; v_now timestamptz; v_command uuid:=gen_random_uuid();
  v_epoch bigint; v_pending uuid[]; v_steps jsonb; d atum_private.device_services; v_signer jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended('browser-import-owner:'||p_owner::text,283));
  select * into b from atum_private.browser_import_binding(p_owner,p_agent);
  if not found then raise exception 'browser_import_denied' using detail='wrong_recipient'; end if;
  if p_input is null or not atum_private.json_keys_exact(p_input,
      array['erasureId','storageEraseRequestId','expectedAttachmentEpoch','eraseEpoch','scope','signer','signatureAlgorithm','signature'])
    or not atum_private.json_uuid(p_input->'erasureId') or not atum_private.json_uuid(p_input->'storageEraseRequestId')
    or p_input->>'scope' not in ('agent_deletion','account_deletion')
    or not atum_private.json_keys_exact(p_input->'signer',array['deviceServiceId','approvalKeyId'])
    or not atum_private.json_uuid(p_input->'signer'->'deviceServiceId')
    or p_input->'signer'->>'approvalKeyId' !~ '^[A-Za-z0-9_-]{43}$'
    or p_input->>'signatureAlgorithm' is distinct from 'ECDSA_P256_SHA256_P1363'
    or p_input->>'signature' !~ '^[A-Za-z0-9_-]{86}$' then
    raise exception 'browser_import_invalid' using detail='invalid'; end if;
  v_signer:=p_input->'signer';
  select * into d from atum_private.device_services where device_service_id=(v_signer->>'deviceServiceId')::uuid for share;
  if not found then raise exception 'browser_import_denied' using detail='unknown_signer'; end if;
  if d.state='revoked' then raise exception 'browser_import_denied' using detail='revoked_signer'; end if;
  if p_signature_valid is not true or d.owner_principal<>p_owner or d.matrix_user_id<>b.owner_user_id
    or d.approval_key_id is distinct from v_signer->>'approvalKeyId' then
    raise exception 'browser_import_denied' using detail='forged_sender'; end if;
  v_id:=(p_input->>'erasureId')::uuid; v_epoch:=atum_private.json_int(p_input->'eraseEpoch',1,9007199254740991);
  if atum_private.json_int(p_input->'expectedAttachmentEpoch',1,9007199254740991)<>b.attachment_epoch then
    raise exception 'browser_import_denied' using detail='stale_attachment_epoch'; end if;
  select * into t from atum_private.browser_erase_tombstones where erasure_id=v_id;
  if found then return coalesce(t.receipt,jsonb_build_object('erasureId',t.erasure_id,'outcome',t.state,'eraseEpoch',t.erase_epoch)); end if;
  if exists(select 1 from atum_private.browser_erase_tombstones where owner_principal=p_owner and agent_principal=p_agent) then
    raise exception 'browser_import_conflict' using errcode='PT409',detail='erase_pending_offline'; end if;
  v_now:=clock_timestamp();
  select coalesce(array_agg(device_service_id order by device_service_id),'{}'::uuid[]) into v_pending
    from atum_private.device_services where owner_principal=p_owner and state='active';
  v_steps:=jsonb_build_array(
    jsonb_build_object('scope','browser_profiles','outcome','pending_offline','completedAt',null),
    jsonb_build_object('scope','retained_bundles','outcome','pending_offline','completedAt',null),
    jsonb_build_object('scope','snapshots','outcome','pending_offline','completedAt',null),
    jsonb_build_object('scope','backups','outcome','pending_offline','completedAt',null),
    jsonb_build_object('scope','pending_transfers','outcome','erased','completedAt',floor(extract(epoch from v_now)*1000)::bigint),
    jsonb_build_object('scope','mac_scratch','outcome',case when cardinality(v_pending)=0 then 'erased' else 'pending_offline' end,
      'completedAt',case when cardinality(v_pending)=0 then floor(extract(epoch from v_now)*1000)::bigint else null end));
  insert into atum_private.browser_erase_tombstones(erasure_id,storage_erase_request_id,owner_principal,owner_user_id,
      agent_principal,computer_id,attachment_epoch,erase_epoch,scope,state,steps,committed_at)
    values(v_id,(p_input->>'storageEraseRequestId')::uuid,p_owner,b.owner_user_id,p_agent,b.computer_id,b.attachment_epoch,
      v_epoch,p_input->>'scope','pending_offline',v_steps,v_now);
  insert into atum_private.browser_import_pending_acks(kind,subject_id,device_service_id,pending_scopes)
    select 'erase',v_id,unnest(v_pending),array['mac_scratch'];
  update atum_private.browser_import_admissions set state='revoked'
    where owner_principal=p_owner and agent_principal=p_agent and state in ('sealed','loading');
  update atum_private.browser_import_commands set state='refused',payload=null,lease_token=null,lease_expires_at=null,
    receipt=jsonb_build_object('outcome','refused','reason','consent_revoked'),completed_at=v_now,updated_at=v_now
    where owner_principal=p_owner and agent_principal=p_agent and kind='load' and state in ('queued','taken');
  insert into atum_private.browser_import_commands(command_id,owner_principal,agent_principal,computer_id,controller,
      attachment_epoch,kind,subject_id,payload,state,expires_at)
    values(v_command,p_owner,p_agent,b.computer_id,b.controller,b.attachment_epoch,'erase',v_id,
      jsonb_build_object('operation','erase','request',jsonb_build_object('erasureId',v_id,
        'storageEraseRequestId',(p_input->>'storageEraseRequestId')::uuid,'ownerUserId',b.owner_user_id,
        'eraseEpoch',v_epoch,'scope',p_input->>'scope','selectedAgents',jsonb_build_array(p_agent)),
        'eraseEpoch',v_epoch,'committedAt',floor(extract(epoch from v_now)*1000)::bigint),'queued',v_now+interval '30 days');
  return jsonb_build_object('erasureId',v_id,'outcome','pending_offline','eraseEpoch',v_epoch,'commandId',v_command,
    'pendingAcknowledgements',to_jsonb(v_pending),'tombstoneCommitted',true);
end $fn$;

create function atum.browser_import_ack_context(p_owner uuid,p_agent uuid,p_kind text,p_subject uuid,p_device uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare d atum_private.device_services; v_floor bigint; v_pending text[]; v_scope jsonb; v_epoch bigint;
begin
  select * into d from atum_private.device_services where device_service_id=p_device;
  select pending_scopes into v_pending from atum_private.browser_import_pending_acks
    where kind=p_kind and subject_id=p_subject and device_service_id=p_device;
  select coalesce(next_sequence,1) into v_floor from atum_private.browser_import_ack_sequence_floors where device_service_id=p_device;
  v_floor:=coalesce(v_floor,1);
  if p_kind='removal' then
    select case when scope_kind='all' then jsonb_build_object('kind','all') else
      jsonb_build_object('kind','sites','sitesDigest',sites_digest,'siteCount',site_count) end into v_scope
      from atum_private.browser_session_removals where removal_id=p_subject and owner_principal=p_owner and agent_principal=p_agent;
  elsif p_kind='erase' then
    select erase_epoch into v_epoch from atum_private.browser_erase_tombstones
      where erasure_id=p_subject and owner_principal=p_owner and agent_principal=p_agent;
  else raise exception 'browser_import_invalid' using detail='invalid'; end if;
  return jsonb_build_object('deviceId',p_device,'signerState',case when d.device_service_id is null then 'unknown' else d.state end,
    'signerKeyId',coalesce(d.identity_key_id,''),'signerPublicKey',case when d.device_service_id is null then null else atum_private.b64u(d.identity_key_spki) end,
    'ownerMatches',d.owner_principal=p_owner,'pending',v_pending is not null,'pendingScopes',to_jsonb(coalesce(v_pending,'{}'::text[])),
    'nextSequenceFloor',v_floor,'scope',v_scope,'eraseEpoch',v_epoch);
end $fn$;

create function atum.browser_import_ack_commit(p_owner uuid,p_agent uuid,p_kind text,p_ack jsonb,p_signature_valid boolean) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare v_subject uuid; v_device uuid; d atum_private.device_services; p atum_private.browser_import_pending_acks;
  v_floor bigint; v_sequence bigint; v_now timestamptz:=clock_timestamp(); v_remaining uuid[]; r atum_private.browser_session_removals;
  t atum_private.browser_erase_tombstones; v_receipt jsonb; v_ack_scopes text[]; v_remaining_scopes text[];
begin
  if p_kind not in ('removal','erase') or p_ack is null
    or not atum_private.json_uuid(p_ack->'deviceId')
    or (p_kind='removal' and (not atum_private.json_uuid(p_ack->'removalId')
      or not atum_private.json_keys_exact(p_ack,array['meta','removalId','deviceId','acknowledgedAt','scope','valuesRecorded'])))
    or (p_kind='erase' and (not atum_private.json_uuid(p_ack->'erasureId')
      or not atum_private.json_keys_exact(p_ack,array['meta','erasureId','deviceId','eraseEpoch','acknowledgedAt','erasedScopes','valuesRecorded'])))
    or p_ack->'valuesRecorded'<>'false'::jsonb then
    raise exception 'browser_import_invalid' using detail='invalid'; end if;
  v_subject:=case when p_kind='removal' then (p_ack->>'removalId')::uuid else (p_ack->>'erasureId')::uuid end;
  v_device:=(p_ack->>'deviceId')::uuid;
  v_sequence:=atum_private.json_int(p_ack->'meta'->'sequence',1,9007199254740990);
  if v_sequence is null then raise exception 'browser_import_invalid' using detail='invalid'; end if;
  perform pg_advisory_xact_lock(hashtextextended('browser-import-ack:'||v_device::text,283));
  select * into d from atum_private.device_services where device_service_id=v_device for share;
  select * into p from atum_private.browser_import_pending_acks
    where kind=p_kind and subject_id=v_subject and device_service_id=v_device for update;
  select coalesce(next_sequence,1) into v_floor from atum_private.browser_import_ack_sequence_floors where device_service_id=v_device for update;
  v_floor:=coalesce(v_floor,1);
  if d.device_service_id is null or d.owner_principal<>p_owner or d.state<>'active'
    or d.identity_key_id is distinct from p_ack->'meta'->>'signerKeyId' or p_signature_valid is not true then
    return jsonb_build_object('outcome','refused','reason','forged_acknowledgement'); end if;
  if p.subject_id is null then return jsonb_build_object('outcome','refused','reason','device_not_pending'); end if;
  if v_sequence<v_floor then return jsonb_build_object('outcome','refused','reason','ack_sequence_replay'); end if;
  if p_kind='removal' then
    select * into r from atum_private.browser_session_removals where removal_id=v_subject
      and owner_principal=p_owner and agent_principal=p_agent for update;
    if not found then return jsonb_build_object('outcome','refused','reason','wrong_removal'); end if;
    if jsonb_typeof(p_ack->'scope')<>'object'
      or (r.scope_kind='all' and not atum_private.json_keys_exact(p_ack->'scope',array['kind']))
      or (r.scope_kind='sites' and (not atum_private.json_keys_exact(p_ack->'scope',array['kind','sitesDigest','siteCount'])
        or p_ack->'scope'->>'sitesDigest' is distinct from r.sites_digest
        or atum_private.json_int(p_ack->'scope'->'siteCount',1,1000)<>r.site_count))
      or p_ack->'scope'->>'kind' is distinct from r.scope_kind then
      return jsonb_build_object('outcome','refused','reason','scope_mismatch'); end if;
  else
    select * into t from atum_private.browser_erase_tombstones where erasure_id=v_subject
      and owner_principal=p_owner and agent_principal=p_agent for update;
    if not found then return jsonb_build_object('outcome','refused','reason','wrong_erasure'); end if;
    if atum_private.json_int(p_ack->'eraseEpoch',1,9007199254740991)<>t.erase_epoch then
      return jsonb_build_object('outcome','refused','reason','wrong_erase_epoch'); end if;
    if jsonb_typeof(p_ack->'erasedScopes')<>'array' or jsonb_array_length(p_ack->'erasedScopes')=0 then
      return jsonb_build_object('outcome','refused','reason','scope_not_pending'); end if;
    select array_agg(value order by value) into v_ack_scopes from jsonb_array_elements_text(p_ack->'erasedScopes');
    if cardinality(v_ack_scopes)<>cardinality(array(select distinct unnest(v_ack_scopes)))
      or not v_ack_scopes<@p.pending_scopes then
      return jsonb_build_object('outcome','refused','reason','scope_not_pending'); end if;
  end if;
  insert into atum_private.browser_import_ack_sequence_floors(device_service_id,next_sequence,updated_at)
    values(v_device,v_sequence+1,v_now) on conflict(device_service_id) do update
    set next_sequence=excluded.next_sequence,updated_at=excluded.updated_at;
  if p_kind='removal' then
    delete from atum_private.browser_import_pending_acks where kind=p_kind and subject_id=v_subject and device_service_id=v_device;
  else
    select coalesce(array_agg(scope order by scope),'{}'::text[]) into v_remaining_scopes
      from unnest(p.pending_scopes) scope where not scope=any(v_ack_scopes);
    if cardinality(v_remaining_scopes)=0 then
      delete from atum_private.browser_import_pending_acks where kind=p_kind and subject_id=v_subject and device_service_id=v_device;
    else
      update atum_private.browser_import_pending_acks set pending_scopes=v_remaining_scopes
        where kind=p_kind and subject_id=v_subject and device_service_id=v_device;
    end if;
  end if;
  select coalesce(array_agg(device_service_id order by device_service_id),'{}'::uuid[]) into v_remaining
    from atum_private.browser_import_pending_acks where kind=p_kind and subject_id=v_subject;
  if p_kind='removal' then
    perform atum_private.browser_import_refresh_removal(v_subject,v_now);
    select * into r from atum_private.browser_session_removals where removal_id=v_subject;
    v_receipt:=r.receipt;
    return jsonb_build_object('outcome','accepted','state',r.state,
      'remainingAcknowledgements',to_jsonb(v_remaining),'nextAckSequenceFloor',v_sequence+1,'receipt',v_receipt);
  end if;
  perform atum_private.browser_import_refresh_erase(v_subject,v_now);
  select * into t from atum_private.browser_erase_tombstones where erasure_id=v_subject;
  return jsonb_build_object('outcome','accepted','remainingScopes',to_jsonb(v_remaining_scopes),
    'deviceStillPending',cardinality(v_remaining_scopes)>0,'nextAckSequenceFloor',v_sequence+1,'receipt',t.receipt);
end $fn$;

create function atum.browser_import_command_take(p_controller uuid,p_credential_digest text,p_executor uuid,p_limit integer default 16) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare result jsonb; failures jsonb:='[]'::jsonb; cap_failures jsonb:='[]'::jsonb;
  v_now timestamptz:=clock_timestamp(); v_epoch bigint; x record;
  v_removed bigint; v_erasure text; v_reason text; v_trusted jsonb;
begin
  if p_limit not between 1 and 32 or not atum_private.cloud_controller_current(p_controller,p_credential_digest) then
    raise exception 'matrix_denied'; end if;
  select k.attachment_epoch into v_epoch from atum_private.cloud_enrollments e
    join atum_private.browser_import_recipient_keys k on k.computer_id=e.executor and k.owner_principal=e.owner
      and k.agent_principal=e.agent and k.controller=e.controller
    where e.controller=p_controller and e.executor=p_executor and e.kind='cloud' and e.state='active' and e.trust='trusted';
  if v_epoch is null then raise exception 'matrix_denied'; end if;
  perform atum_private.browser_import_sweep(v_now);
  select coalesce(jsonb_agg(jsonb_build_object('commandId',command_id,'kind',kind,'subjectId',subject_id,'receipt',receipt)
      order by command_id),'[]'::jsonb) into failures from atum_private.browser_import_commands
    where controller=p_controller and computer_id=p_executor and attachment_epoch=v_epoch and state='failed'
      and updated_at=v_now and receipt->>'reason'='expired';
  for x in select c.command_id,c.payload,c.subject_id,c.attachment_epoch,a.owner_user_id,a.agent_principal,a.computer_id,
      a.admitted_at,a.sealed_at,a.expires_at,a.state admission_state,d.device_service_id,d.state signer_state,d.approval_key_id
    from atum_private.browser_import_commands c
    join atum_private.browser_import_admissions a on a.import_id=c.subject_id
    left join atum_private.device_services d on d.device_service_id=a.signer_device_service_id
    where c.controller=p_controller and c.computer_id=p_executor and c.kind='load' and c.state in ('queued','taken')
    for update of c,a
  loop
    v_reason:=null;
    select max(floor(extract(epoch from removed_at)*1000)::bigint) into v_removed
      from atum_private.browser_session_removals where owner_principal=(select owner_principal from atum_private.browser_import_commands where command_id=x.command_id)
        and agent_principal=x.agent_principal and state<>'refused';
    select state into v_erasure from atum_private.browser_erase_tombstones
      where owner_principal=(select owner_principal from atum_private.browser_import_commands where command_id=x.command_id)
        and agent_principal=x.agent_principal order by erase_epoch desc limit 1;
    if x.expires_at<=v_now then v_reason:='expired';
    elsif x.attachment_epoch<>v_epoch then v_reason:='stale_attachment_epoch';
    elsif x.admission_state='revoked' then v_reason:='consent_revoked';
    elsif x.signer_state is distinct from 'active' then v_reason:='revoked_signer';
    elsif v_erasure in ('pending_offline','complete') then v_reason:='erase_pending_offline';
    elsif v_removed is not null and v_removed>=floor(extract(epoch from least(x.sealed_at,v_now))*1000)::bigint then
      v_reason:='removed_after_seal'; end if;
    if v_reason is not null then
      update atum_private.browser_import_commands set state='refused',payload=null,lease_token=null,lease_expires_at=null,
        receipt=jsonb_build_object('outcome','refused','reason',v_reason),completed_at=v_now,updated_at=v_now
        where command_id=x.command_id;
      update atum_private.browser_import_admissions set state='refused',completed_at=v_now where import_id=x.subject_id;
    else
      v_trusted:=coalesce(x.payload->'trusted','{}'::jsonb)||jsonb_build_object(
        'now',floor(extract(epoch from v_now)*1000)::bigint,
        'admittedAt',floor(extract(epoch from least(x.sealed_at,v_now))*1000)::bigint,
        'currentAttachmentEpoch',v_epoch,'removedAfter',v_removed,'eraseState',coalesce(v_erasure,'none'),
        'consentRevoked',false,'currentRemovedSites','[]'::jsonb,
        'verifiedSignature',jsonb_build_object('valid',true,'signerState',x.signer_state,
          'ownerUserId',x.owner_user_id,'deviceServiceId',x.device_service_id,'approvalKeyId',x.approval_key_id));
      update atum_private.browser_import_commands set payload=jsonb_set(x.payload,'{trusted}',v_trusted,false),updated_at=v_now
        where command_id=x.command_id;
    end if;
  end loop;
  with capped as (
    update atum_private.browser_import_commands set state=case when kind='load' then 'refused' else 'failed' end,
      payload=null,lease_token=null,lease_expires_at=null,completed_at=v_now,updated_at=v_now,
      receipt=jsonb_build_object('outcome','refused','reason','attempt_limit')
      where controller=p_controller and computer_id=p_executor and attachment_epoch=v_epoch and attempt_count>=5
        and ((state='taken' and lease_expires_at<=v_now) or (state='queued' and next_attempt_at<=v_now))
      returning command_id,kind,subject_id,receipt
  ) select coalesce(jsonb_agg(jsonb_build_object('commandId',command_id,'kind',kind,'subjectId',subject_id,'receipt',receipt)
      order by command_id),'[]'::jsonb) into cap_failures from capped;
  failures:=failures||cap_failures;
  update atum_private.browser_import_admissions a set state='refused',completed_at=v_now
    where a.state in ('sealed','loading') and exists(select 1 from atum_private.browser_import_commands c
      where c.kind='load' and c.subject_id=a.import_id and c.state='refused' and c.receipt->>'reason'='attempt_limit');
  with picked as (
    select command_id from atum_private.browser_import_commands where controller=p_controller and computer_id=p_executor
      and attachment_epoch=v_epoch and attempt_count<5
      and (state='queued' and next_attempt_at<=v_now or state='taken' and lease_expires_at<=v_now)
    order by created_at,command_id for update skip locked limit p_limit
  ), updated as (
    update atum_private.browser_import_commands c set state='taken',attempt_count=c.attempt_count+1,
      taken_at=v_now,lease_token=gen_random_uuid(),lease_expires_at=least(v_now+interval '10 minutes',c.expires_at),updated_at=v_now
    from picked where c.command_id=picked.command_id
    returning c.command_id,c.kind,c.subject_id,c.attachment_epoch,c.payload,c.created_at,c.expires_at,
      c.attempt_count,c.lease_token,c.lease_expires_at
  ), loading as (
    update atum_private.browser_import_admissions a set state='loading'
      from updated u where u.kind='load' and a.import_id=u.subject_id and a.state='sealed'
    returning a.import_id
  ) select coalesce(jsonb_agg(jsonb_build_object('commandId',command_id,'kind',kind,'subjectId',subject_id,
      'attachmentEpoch',attachment_epoch,'payload',payload,'createdAt',floor(extract(epoch from created_at)*1000)::bigint,
      'expiresAt',floor(extract(epoch from expires_at)*1000)::bigint,'attemptCount',attempt_count,
      'leaseToken',lease_token,'leaseExpiresAt',floor(extract(epoch from lease_expires_at)*1000)::bigint)
      order by created_at,command_id),'[]'::jsonb) into result from updated;
  return jsonb_build_object('commands',result,'failures',failures);
end $fn$;

create function atum.browser_import_command_complete(p_controller uuid,p_credential_digest text,p_executor uuid,p_input jsonb) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $fn$
declare c atum_private.browser_import_commands; v_now timestamptz:=clock_timestamp(); v_result jsonb:=p_input->'result';
  v_counts jsonb; v_pending uuid[]; r atum_private.browser_session_removals; t atum_private.browser_erase_tombstones;
  v_steps jsonb; v_receipt jsonb; v_completed bigint; v_epoch bigint; v_scopes text[]; v_retry timestamptz;
begin
  if not atum_private.cloud_controller_current(p_controller,p_credential_digest)
    or p_input is null or not atum_private.json_keys_exact(p_input,array['operation','commandId','leaseToken','result'])
    or p_input->>'operation'<>'complete' or not atum_private.json_uuid(p_input->'commandId')
    or not atum_private.json_uuid(p_input->'leaseToken') or jsonb_typeof(v_result)<>'object' then
    raise exception 'browser_import_invalid' using detail='invalid'; end if;
  select k.attachment_epoch into v_epoch from atum_private.cloud_enrollments e
    join atum_private.browser_import_recipient_keys k on k.computer_id=e.executor and k.owner_principal=e.owner
      and k.agent_principal=e.agent and k.controller=e.controller
    where e.controller=p_controller and e.executor=p_executor and e.kind='cloud' and e.state='active' and e.trust='trusted';
  if v_epoch is null then raise exception 'matrix_denied'; end if;
  select * into c from atum_private.browser_import_commands where command_id=(p_input->>'commandId')::uuid
    and controller=p_controller and computer_id=p_executor and attachment_epoch=v_epoch for update;
  if not found then raise exception 'matrix_denied'; end if;
  if c.state in ('complete','refused') then return jsonb_build_object('commandId',c.command_id,'state',c.state,'receipt',c.receipt); end if;
  if c.state='failed' then return jsonb_build_object('commandId',c.command_id,'state',c.state,'receipt',c.receipt); end if;
  if c.state<>'taken' or c.lease_token<>(p_input->>'leaseToken')::uuid or c.lease_expires_at<=v_now then
    raise exception 'browser_import_conflict' using errcode='PT409',detail='stale_lease'; end if;
  if v_result->>'outcome' not in ('loaded','removed','complete','refused','revoked') then
    raise exception 'browser_import_invalid' using detail='wrong_state'; end if;
  if v_result->>'outcome' in ('refused','revoked') then
    if v_result->>'outcome'='refused' then
      if not atum_private.json_keys_exact(v_result,array['outcome','reason'])
        or not atum_private.json_text(v_result->'reason','^[a-z0-9_]+$',64) then
        raise exception 'browser_import_invalid' using detail='invalid'; end if;
    elsif not atum_private.json_keys_exact(v_result,array['outcome','reason','removedSites'])
      or not atum_private.json_text(v_result->'reason','^[a-z0-9_]+$',64)
      or jsonb_typeof(v_result->'removedSites')<>'array' or jsonb_array_length(v_result->'removedSites')>1000 then
      raise exception 'browser_import_invalid' using detail='invalid'; end if;
    v_receipt:=jsonb_build_object('outcome',v_result->>'outcome','reason',v_result->>'reason');
    if c.kind='load' then
      update atum_private.browser_import_commands set state='refused',payload=null,lease_token=null,lease_expires_at=null,
        receipt=v_receipt,completed_at=v_now,updated_at=v_now where command_id=c.command_id;
      update atum_private.browser_import_admissions set state='refused',completed_at=v_now
        where import_id=c.subject_id and state<>'delivered';
      return jsonb_build_object('commandId',c.command_id,'state','refused','receipt',v_receipt);
    end if;
    if c.attempt_count>=5 then
      update atum_private.browser_import_commands set state='failed',payload=null,lease_token=null,lease_expires_at=null,
        receipt=v_receipt,completed_at=v_now,updated_at=v_now where command_id=c.command_id;
      return jsonb_build_object('commandId',c.command_id,'state','failed','attemptCount',c.attempt_count,'receipt',v_receipt);
    end if;
    v_retry:=v_now+make_interval(secs => 30*(2^(c.attempt_count-1))::integer);
    update atum_private.browser_import_commands set state='queued',taken_at=null,lease_token=null,lease_expires_at=null,
      next_attempt_at=v_retry,receipt=v_receipt,updated_at=v_now where command_id=c.command_id;
    return jsonb_build_object('commandId',c.command_id,'state','queued','attemptCount',c.attempt_count,
      'retryAt',floor(extract(epoch from v_retry)*1000)::bigint,'receipt',v_receipt);
  end if;
  v_counts:=v_result->'counts';
  if c.kind='load' then
    if v_result->>'outcome'<>'loaded' or not atum_private.json_keys_exact(v_result,
        array['importId','binding','attachmentEpoch','outcome','counts','loadedAt','valuesRecorded'])
      or v_result->>'importId' is distinct from c.subject_id::text
      or not atum_private.json_keys_exact(v_result->'binding',array['ownerUserId','agentPrincipal','computerId'])
      or v_result->'binding'->>'ownerUserId' is distinct from (select owner_user_id from atum_private.browser_import_admissions where import_id=c.subject_id)
      or v_result->'binding'->>'agentPrincipal' is distinct from c.agent_principal::text
      or v_result->'binding'->>'computerId' is distinct from c.computer_id::text
      or atum_private.json_int(v_result->'attachmentEpoch',1,9007199254740991)<>c.attachment_epoch
      or atum_private.json_int(v_result->'loadedAt',0,9007199254740991) is null
      or v_result->'valuesRecorded'<>'false'::jsonb or not atum_private.browser_import_counts_valid(v_counts) then
      raise exception 'browser_import_invalid' using detail='invalid'; end if;
    update atum_private.browser_import_admissions set state='delivered',counts=v_counts,completed_at=v_now where import_id=c.subject_id;
    v_receipt:=v_result;
  elsif c.kind='removal' then
    if v_result->>'outcome'<>'removed' or not atum_private.json_keys_exact(v_result,
        array['removalId','outcome','counts','removedAt','removalTombstoneCommitted','valuesRecorded'])
      or v_result->>'removalId' is distinct from c.subject_id::text
      or atum_private.json_int(v_result->'removedAt',0,9007199254740991) is null
      or v_result->'removalTombstoneCommitted'<>'true'::jsonb or v_result->'valuesRecorded'<>'false'::jsonb
      or not atum_private.browser_import_counts_valid(v_counts) then
      raise exception 'browser_import_invalid' using detail='invalid'; end if;
    select * into r from atum_private.browser_session_removals where removal_id=c.subject_id for update;
    update atum_private.browser_session_removals set counts=v_counts,computer_completed_at=v_now,encrypted_sites=null
      where removal_id=c.subject_id;
    perform atum_private.browser_import_refresh_removal(c.subject_id,v_now);
    select receipt into v_receipt from atum_private.browser_session_removals where removal_id=c.subject_id;
  else
    if v_result->>'outcome'<>'complete' or not atum_private.json_keys_exact(v_result,
        array['erasureId','outcome','eraseEpoch','completedAt','erasedScopes','tombstoneCommitted','valuesRecorded'])
      or v_result->>'erasureId' is distinct from c.subject_id::text
      or atum_private.json_int(v_result->'eraseEpoch',1,9007199254740991) is null
      or atum_private.json_int(v_result->'completedAt',0,9007199254740991) is null
      or v_result->'tombstoneCommitted'<>'true'::jsonb or v_result->'valuesRecorded'<>'false'::jsonb
      or jsonb_typeof(v_result->'erasedScopes')<>'array' then
      raise exception 'browser_import_invalid' using detail='invalid'; end if;
    select * into t from atum_private.browser_erase_tombstones where erasure_id=c.subject_id for update;
    if atum_private.json_int(v_result->'eraseEpoch',1,9007199254740991)<>t.erase_epoch then
      raise exception 'browser_import_invalid' using detail='invalid'; end if;
    select array_agg(value order by value) into v_scopes from jsonb_array_elements_text(v_result->'erasedScopes');
    if v_scopes is distinct from array['backups','browser_profiles','pending_transfers','retained_bundles','snapshots']::text[] then
      raise exception 'browser_import_invalid' using detail='invalid'; end if;
    v_completed:=atum_private.json_int(v_result->'completedAt',0,9007199254740991);
    select jsonb_agg(case when item->>'scope' in ('browser_profiles','retained_bundles','snapshots','backups','pending_transfers') then
      jsonb_build_object('scope',item->>'scope','outcome','erased','completedAt',v_completed) else item end order by ord)
      into v_steps from jsonb_array_elements(t.steps) with ordinality x(item,ord);
    update atum_private.browser_erase_tombstones set steps=v_steps,computer_completed_at=v_now where erasure_id=c.subject_id;
    perform atum_private.browser_import_refresh_erase(c.subject_id,v_now);
    select receipt into v_receipt from atum_private.browser_erase_tombstones where erasure_id=c.subject_id;
  end if;
  update atum_private.browser_import_commands set state='complete',payload=null,lease_token=null,lease_expires_at=null,receipt=v_receipt,
    completed_at=v_now,updated_at=v_now where command_id=c.command_id;
  return jsonb_build_object('commandId',c.command_id,'state','complete','receipt',v_receipt);
end $fn$;

revoke all on function
  atum_private.browser_import_binding(uuid,uuid),
  atum.browser_import_primary_computer(uuid,uuid),
  atum.browser_import_recipient_publish_context(uuid,text,uuid,text),
  atum.browser_import_recipient_publish(uuid,text,uuid,jsonb,boolean),
  atum.browser_import_recipient_read_context(uuid,uuid,jsonb),
  atum.browser_import_recipient_read(uuid,uuid,jsonb,boolean),
  atum.browser_import_transfer_context(uuid,uuid,uuid,text,uuid),
  atum.browser_import_erase_context(uuid,uuid,uuid,text),
  atum.browser_import_transfer_admit(uuid,uuid,jsonb,jsonb,boolean),
  atum.browser_session_removal_request(uuid,uuid,jsonb),
  atum.browser_erase_request(uuid,uuid,jsonb,boolean),
  atum.browser_import_ack_context(uuid,uuid,text,uuid,uuid),
  atum.browser_import_ack_commit(uuid,uuid,text,jsonb,boolean),
  atum.browser_import_command_take(uuid,text,uuid,integer),
  atum.browser_import_command_complete(uuid,text,uuid,jsonb)
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
revoke all on function
  atum_private.browser_import_counts_valid(jsonb),
  atum_private.browser_import_refresh_removal(uuid,timestamptz),
  atum_private.browser_import_refresh_erase(uuid,timestamptz),
  atum_private.browser_import_sweep(timestamptz),
  atum_private.browser_import_release_revoked_device()
  from public,anon,authenticated,service_role,ledger_service,atum_drive_ingress;
grant execute on function
  atum.browser_import_primary_computer(uuid,uuid),
  atum.browser_import_recipient_publish_context(uuid,text,uuid,text),
  atum.browser_import_recipient_publish(uuid,text,uuid,jsonb,boolean),
  atum.browser_import_recipient_read_context(uuid,uuid,jsonb),
  atum.browser_import_recipient_read(uuid,uuid,jsonb,boolean),
  atum.browser_import_transfer_context(uuid,uuid,uuid,text,uuid),
  atum.browser_import_erase_context(uuid,uuid,uuid,text),
  atum.browser_import_transfer_admit(uuid,uuid,jsonb,jsonb,boolean),
  atum.browser_session_removal_request(uuid,uuid,jsonb),
  atum.browser_erase_request(uuid,uuid,jsonb,boolean),
  atum.browser_import_ack_context(uuid,uuid,text,uuid,uuid),
  atum.browser_import_ack_commit(uuid,uuid,text,jsonb,boolean),
  atum.browser_import_command_take(uuid,text,uuid,integer),
  atum.browser_import_command_complete(uuid,text,uuid,jsonb)
  to service_role;

commit;
