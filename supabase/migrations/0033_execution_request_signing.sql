-- Execution-request authenticity. The Ed25519 private key is intentionally not
-- stored in Postgres or the claim-serving shell. A separately deployed
-- execution authority receives only an execution id, reads this immutable
-- request, signs it, and persists the detached signature through the two
-- authority-only functions below.

do $$ begin
  if not exists(select 1 from pg_roles where rolname='atum_execution_request_authority') then
    create role atum_execution_request_authority nologin noinherit;
  end if;
end $$;

create table atum.execution_request_signing_keys (
  key_id text primary key check (octet_length(key_id) between 1 and 128 and key_id ~ '^[!-~]+$'),
  public_key bytea not null check (octet_length(public_key)=32),
  state text not null check (state in ('active','retired')),
  created_at timestamptz not null default now(),
  retired_at timestamptz,
  check ((state='active')=(retired_at is null))
);
create unique index execution_request_signing_keys_one_active_idx
  on atum.execution_request_signing_keys((state)) where state='active';
alter table atum.execution_request_signing_keys enable row level security;
revoke all on atum.execution_request_signing_keys from public,anon,authenticated,service_role,atum_execution_request_authority;

alter table atum.device_installations
  add column execution_request_signing_key_id text references atum.execution_request_signing_keys(key_id) on delete restrict;

alter table atum.action_executions
  add column execution_request jsonb,
  add column execution_request_canonical text,
  add column execution_request_key_id text references atum.execution_request_signing_keys(key_id) on delete restrict,
  add column execution_request_signature text,
  add constraint action_execution_request_object check (
    execution_request is null or (jsonb_typeof(execution_request)='object' and pg_column_size(execution_request)<=131072)
  ),
  add constraint action_execution_request_signature_shape check (
    (execution_request_key_id is null and execution_request_signature is null and execution_request_canonical is null)
    or (execution_request_key_id is not null and execution_request_signature ~ '^[A-Za-z0-9_-]{86}$'
      and execution_request_canonical is not null and octet_length(execution_request_canonical) between 1 and 131072)
  );

create function atum.build_execution_request(target_execution_id uuid)
returns jsonb language sql stable security definer set search_path='' as $$
  select jsonb_build_object(
    'protocol',0,'proposal_id',proposal.id,'execution_id',execution.id,'action_id',proposal.action_id,
    'app_id',proposal.app_id,'app_version_id',proposal.app_version_id,
    'subject',jsonb_build_object('subject_id',subject.subject_token,'installation_id',proposal.identity_installation_id),
    'params',proposal.params,'approved_at',proposal.approved_at,'scope',proposal.approved_scope,
    'request_fingerprint',proposal.request_fingerprint
  )
  from atum.action_executions execution
  join atum.action_proposals proposal on proposal.id=execution.proposal_id
  join atum.app_subjects subject on subject.id=proposal.identity_subject_id and subject.status='active' and subject.is_primary
  where execution.id=target_execution_id and proposal.state='approved' and execution.approved_at=proposal.approved_at
$$;

create function atum.capture_execution_request()
returns trigger language plpgsql security definer set search_path='' as $$
declare request jsonb;
begin
  if new.executor_kind<>'device' then return new; end if;
  request:=atum.build_execution_request(new.id);
  if request is null then
    -- BEFORE INSERT cannot query NEW yet, so reconstruct directly from the
    -- approved proposal while retaining the server-generated execution id.
    select jsonb_build_object(
      'protocol',0,'proposal_id',proposal.id,'execution_id',new.id,'action_id',proposal.action_id,
      'app_id',proposal.app_id,'app_version_id',proposal.app_version_id,
      'subject',jsonb_build_object('subject_id',subject.subject_token,'installation_id',proposal.identity_installation_id),
      'params',proposal.params,'approved_at',proposal.approved_at,'scope',proposal.approved_scope,
      'request_fingerprint',proposal.request_fingerprint
    ) into request
    from atum.action_proposals proposal
    join atum.app_subjects subject on subject.id=proposal.identity_subject_id and subject.status='active' and subject.is_primary
    where proposal.id=new.proposal_id and proposal.state='approved' and proposal.approved_at=new.approved_at;
  end if;
  if request is null then raise exception 'execution_request_unavailable' using errcode='55000'; end if;
  new.execution_request:=request;
  return new;
end;
$$;
create trigger action_execution_request_capture before insert on atum.action_executions
  for each row execute function atum.capture_execution_request();

-- Existing approved device rows are made signable, but remain unclaimable
-- until the separate authority supplies a valid signature.
update atum.action_executions execution set execution_request=atum.build_execution_request(execution.id)
where execution.executor_kind='device' and execution.execution_request is null;

create function atum.guard_execution_request_immutable()
returns trigger language plpgsql set search_path='' as $$
begin
  if old.execution_request is not null and new.execution_request is distinct from old.execution_request then
    raise exception 'execution_request_is_immutable' using errcode='22023';
  end if;
  if old.execution_request_signature is not null and row(new.execution_request_key_id,new.execution_request_canonical,new.execution_request_signature)
      is distinct from row(old.execution_request_key_id,old.execution_request_canonical,old.execution_request_signature) then
    raise exception 'execution_request_signature_is_immutable' using errcode='22023';
  end if;
  if new.executor_kind='device' and new.state='claimed' and (
    new.execution_request is null or new.execution_request_canonical is null
      or new.execution_request_key_id is null or new.execution_request_signature is null
  ) then raise exception 'unsigned_execution_request' using errcode='22023'; end if;
  return new;
end;
$$;
create trigger action_execution_request_immutable before update on atum.action_executions
  for each row execute function atum.guard_execution_request_immutable();

create function atum.guard_execution_request_claim_key()
returns trigger language plpgsql set search_path='' as $$
begin
  if new.device_installation_id is not null and not exists(
    select 1 from atum.action_executions execution
    join atum.device_installations installation on installation.id=new.device_installation_id
    where execution.id=new.execution_id
      and execution.execution_request_key_id=installation.execution_request_signing_key_id
      and execution.execution_request_signature is not null
  ) then raise exception 'execution_request_key_mismatch' using errcode='22023'; end if;
  return new;
end;
$$;
create trigger action_execution_attempt_signing_key before insert on atum.action_execution_attempts
  for each row execute function atum.guard_execution_request_claim_key();

create function atum.register_execution_request_signing_key(target_key_id text,target_public_key text)
returns boolean language plpgsql security definer set search_path='' as $$
declare decoded bytea;
begin
  if target_key_id is null or octet_length(target_key_id) not between 1 and 128 or target_key_id !~ '^[!-~]+$'
    or target_public_key is null or target_public_key !~ '^[A-Za-z0-9_-]{43}$'
  then raise exception 'invalid_execution_request_signing_key' using errcode='22023'; end if;
  begin decoded:=decode(translate(target_public_key,'-_','+/')||'=','base64');
  exception when others then raise exception 'invalid_execution_request_signing_key' using errcode='22023'; end;
  if octet_length(decoded)<>32 or rtrim(translate(encode(decoded,'base64'),'+/','-_'),'=')<>target_public_key then
    raise exception 'invalid_execution_request_signing_key' using errcode='22023';
  end if;
  if exists(select 1 from atum.execution_request_signing_keys where key_id=target_key_id and public_key<>decoded) then
    raise exception 'execution_request_key_id_conflict' using errcode='23505';
  end if;
  update atum.execution_request_signing_keys set state='retired',retired_at=now() where state='active' and key_id<>target_key_id;
  insert into atum.execution_request_signing_keys(key_id,public_key,state)
    values(target_key_id,decoded,'active') on conflict(key_id) do update set state='active',retired_at=null;
  return true;
end;
$$;

create function atum.get_execution_request_for_signing(target_execution_id uuid,target_key_id text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare execution atum.action_executions%rowtype;
begin
  select * into execution from atum.action_executions where id=target_execution_id for update;
  if execution.id is null or execution.executor_kind<>'device' or execution.execution_request is null
    or execution.state not in ('queued','waiting') then raise exception 'execution_request_not_signable' using errcode='22023'; end if;
  if not exists(select 1 from atum.execution_request_signing_keys where key_id=target_key_id and state='active') then
    raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  return jsonb_build_object('execution_id',execution.id,'key_id',target_key_id,'execution_request',execution.execution_request);
end;
$$;

create function atum.get_next_execution_request_for_signing(target_key_id text)
returns uuid language plpgsql security definer set search_path='' as $$
declare execution_id uuid;
begin
  if not exists(select 1 from atum.execution_request_signing_keys where key_id=target_key_id and state='active') then
    raise exception 'unknown_execution_request_key' using errcode='22023';
  end if;
  select execution.id into execution_id from atum.action_executions execution
  where execution.executor_kind='device' and execution.state in ('queued','waiting')
    and execution.execution_request is not null and execution.execution_request_signature is null
  order by execution.queued_at,execution.id for update skip locked limit 1;
  return execution_id;
end;
$$;

create function atum.store_execution_request_signature(
  target_execution_id uuid,target_key_id text,target_canonical_execution_request text,target_signature text
)
returns boolean language plpgsql security definer set search_path='' as $$
declare execution atum.action_executions%rowtype; decoded bytea; submitted_request jsonb;
begin
  select * into execution from atum.action_executions where id=target_execution_id for update;
  if execution.id is null or execution.executor_kind<>'device' or execution.execution_request is null
    or execution.state not in ('queued','waiting') then raise exception 'execution_request_not_signable' using errcode='22023'; end if;
  if not exists(select 1 from atum.execution_request_signing_keys where key_id=target_key_id and state='active') then
    raise exception 'unknown_execution_request_key' using errcode='22023'; end if;
  begin submitted_request:=target_canonical_execution_request::jsonb;
  exception when others then raise exception 'execution_request_mismatch' using errcode='22023'; end;
  if target_canonical_execution_request is null or submitted_request is distinct from execution.execution_request then
    raise exception 'execution_request_mismatch' using errcode='22023'; end if;
  if target_signature is null or target_signature !~ '^[A-Za-z0-9_-]{86}$' then
    raise exception 'invalid_execution_request_signature' using errcode='22023'; end if;
  begin decoded:=decode(translate(target_signature,'-_','+/')||'==','base64');
  exception when others then raise exception 'invalid_execution_request_signature' using errcode='22023'; end;
  if octet_length(decoded)<>64 or rtrim(translate(replace(encode(decoded,'base64'),E'\n',''),'+/','-_'),'=')<>target_signature then
    raise exception 'invalid_execution_request_signature' using errcode='22023'; end if;
  if execution.execution_request_signature is not null then
    if execution.execution_request_key_id=target_key_id and execution.execution_request_signature=target_signature then return true; end if;
    raise exception 'execution_request_signature_conflict' using errcode='23505';
  end if;
  update atum.action_executions set execution_request_key_id=target_key_id,
    execution_request_canonical=target_canonical_execution_request,execution_request_signature=target_signature
    where id=execution.id;
  return true;
end;
$$;

alter function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,bytea,uuid[])
  rename to exchange_device_pairing_transport_internal;
create function atum.exchange_device_pairing(
  target_code_digest bytea,target_nonce_digest bytea,target_credential_digest bytea,
  target_device_name text,target_client_version text,target_device_model text,target_os_version text,
  target_source_digest bytea,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; signing_key atum.execution_request_signing_keys%rowtype;
begin
  result:=atum.exchange_device_pairing_transport_internal(target_code_digest,target_nonce_digest,target_credential_digest,
    target_device_name,target_client_version,target_device_model,target_os_version,target_source_digest,target_owner_user_ids);
  if result->>'error' is not null then return result; end if;
  select * into signing_key from atum.execution_request_signing_keys where state='active';
  if signing_key.key_id is null then raise exception 'execution_request_signing_unavailable' using errcode='55000'; end if;
  update atum.device_installations set execution_request_signing_key_id=signing_key.key_id
    where id=(result->>'installation_id')::uuid;
  return result||jsonb_build_object(
    'execution_request_signing_public_key',rtrim(translate(encode(signing_key.public_key,'base64'),'+/','-_'),'='),
    'execution_request_signing_key_id',signing_key.key_id
  );
end;
$$;

alter function atum.claim_device_execution(bytea,text,text[],text,uuid[])
  rename to claim_device_execution_transport_internal;
create function atum.claim_device_execution(
  target_credential_digest bytea,target_boot_id text,target_capabilities text[],target_client_version text,target_owner_user_ids uuid[]
)
returns jsonb language plpgsql security definer set search_path='' as $$
declare result jsonb; execution atum.action_executions%rowtype;
begin
  result:=atum.claim_device_execution_transport_internal(target_credential_digest,target_boot_id,target_capabilities,target_client_version,target_owner_user_ids);
  if result->>'result'<>'claimed' then return result; end if;
  select * into execution from atum.action_executions where id=(result#>>'{execution,execution_id}')::uuid;
  if execution.execution_request is null or execution.execution_request_canonical is null
    or execution.execution_request_key_id is null or execution.execution_request_signature is null
    or result#>'{execution,execution_request}' is distinct from execution.execution_request then
    raise exception 'unsigned_execution_request' using errcode='22023';
  end if;
  return jsonb_set(result,'{execution}',(result->'execution')||jsonb_build_object(
    'execution_request',execution.execution_request,
    'execution_request_canonical',execution.execution_request_canonical,
    'execution_request_key_id',execution.execution_request_key_id,
    'execution_request_signature',execution.execution_request_signature
  ));
end;
$$;

revoke all on function atum.build_execution_request(uuid) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.capture_execution_request() from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.guard_execution_request_immutable() from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.guard_execution_request_claim_key() from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.register_execution_request_signing_key(text,text) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_execution_request_for_signing(uuid,text) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.get_next_execution_request_for_signing(text) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.store_execution_request_signature(uuid,text,text,text) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.exchange_device_pairing_transport_internal(bytea,bytea,bytea,text,text,text,text,bytea,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.claim_device_execution_transport_internal(bytea,text,text[],text,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,bytea,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;
revoke all on function atum.claim_device_execution(bytea,text,text[],text,uuid[]) from public,anon,authenticated,service_role,atum_execution_request_authority;

grant execute on function atum.register_execution_request_signing_key(text,text) to atum_execution_request_authority;
grant execute on function atum.get_execution_request_for_signing(uuid,text) to atum_execution_request_authority;
grant execute on function atum.get_next_execution_request_for_signing(text) to atum_execution_request_authority;
grant execute on function atum.store_execution_request_signature(uuid,text,text,text) to atum_execution_request_authority;
grant execute on function atum.exchange_device_pairing(bytea,bytea,bytea,text,text,text,text,bytea,uuid[]) to service_role;
grant execute on function atum.claim_device_execution(bytea,text,text[],text,uuid[]) to service_role;
