-- 0682 • atum.id/1. No exposed schema, credentials, live clients or provisioning.
begin;
set local lock_timeout='5s';

do $guard$
declare r record; replay boolean := to_regclass('atum_id.clients') is not null;
begin
  if to_regprocedure('atum_private.scoped_work_dm_ready(uuid,uuid)') is null
    or to_regprocedure('atum.matrix_resolve_principal_named(text,text,text)') is null
    or to_regclass('atum_private.account_deletion_requests') is null
    or not exists(select from pg_trigger where tgrelid='atum.app_claims'::regclass
      and tgname='matrix_claim_return_required' and tgenabled='O'
      and tgfoid='atum_private.require_matrix_claim_return()'::regprocedure)
    or (to_regnamespace('atum_id') is not null and not replay)
    then raise exception '0682 missing or unexpected predecessor'; end if;
  for r in select * from (values
    ('atum_private.redeem_app_claim_owned(uuid,uuid,uuid,text,text,uuid)','9a4100420f55355da1e9d37e3b70816f'),
    ('atum_private.redeem_app_claim_owned(uuid,uuid,uuid,text,text)','a075229ce68c8062697d43bf055f57d2'),
    ('atum_private.valid_matrix_link_return(text,text)','446320d98e924fb4711d4b3ed777ce1f'),
    ('atum.check_rate_limit(text,integer,integer)','0e8b088c60e57c1c9cb8fa7bba58293c'),
    ('atum_private.require_matrix_claim_return()', '195a992344be00cfe95767fbe092407e'),
    ('atum.matrix_confirm_app_link_guarded(uuid,uuid,uuid,text,text,integer,text)','d9b13969686b2c0616f2327b58948dbb'),
    ('atum_private.issue_app_link_initiation_owned(uuid,uuid,uuid,text,text,integer,integer)','45c552297714f03ea5dd1b7f7918f6f1'),
    ('atum_private.issue_app_link_initiation_v2_owned(uuid,uuid,uuid,text,text,text,integer,integer)','6501435c0aa3b400ae9610d7aaa1b61b'),
    ('atum_private.bind_app_link_initiation_owned(text,text)','bffcf42062c890febf8355858f9a0ff1'),
    ('atum_private.app_owner_lock_key(text,uuid,uuid,uuid)','46ce0c21b0e6e4b36d93a78a59686dac'),
    ('atum_private.require_app_owner(uuid,uuid)','ed8394d3d66ce5ada5aa1bcb9ad6a4c9'),
    ('atum_private.require_matrix_app_link_eligible(uuid)','cf2829d26b78d82ee66cffcfb68731de'),
    ('atum.matrix_app_installation(uuid,uuid)','b38bab2e348b27fc019446047298a603')
  ) as pins(fn,digest) loop
    if (select md5(prosrc) from pg_proc where oid=to_regprocedure(r.fn)) is distinct from r.digest
      then raise exception '0682 predecessor drift %',r.fn; end if;
  end loop;
  if replay and ((select md5(prosrc) from pg_proc where oid=to_regprocedure('atum_id.consume_return(uuid,uuid,uuid,text,boolean)'))
       is distinct from '0e11a0b45b7ca5cd381d80047782f500'
    or (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum.matrix_confirm_app_link(uuid,uuid,uuid,text)'))
       is distinct from '2c63028ce44c06a70857ed8ca26df466'
    or (select md5(prosrc) from pg_proc where oid=to_regprocedure('atum_private.enqueue_app_onboarding_first_value()'))
       is distinct from '0afd2e9d4404e806df32a316ea651c37')
    then raise exception '0682 successor drift'; end if;
  if not replay and (select count(*) from pg_constraint where conrelid='atum.app_link_initiations'::regclass
    and (conname,md5(pg_get_constraintdef(oid))) in (
    ('app_link_initiations_origin_check','07cce440f54d73cfe85131e033413e99'),
    ('matrix_return_code_shape','c5989447450be12d9c1958c3239c1dec'),
    ('matrix_return_owner','b54ea2414e747c719f7427644cbd2e1f'),
    ('matrix_return_uri_valid','6038ae74004fac0d442c23b7442c7fab'))) <> 4
    then raise exception '0682 native return constraints drifted'; end if;
end $guard$;

-- PG17 creator ADMIN-only memberships are harmless. Reject any preexisting
-- role escape. Credentials and pg_hba admission are host operations.
do $roles$
declare n text;
begin
  foreach n in array array['atum_id_owner','atum_id_provider','atum_id_login'] loop
    if not exists(select from pg_roles where rolname=n) then
      execute format('create role %I noinherit %s',n,case when n='atum_id_login' then 'login' else 'nologin' end);
    end if;
    if exists(select from pg_roles where rolname=n and (rolcanlogin<>(n='atum_id_login')
        or rolinherit or rolsuper or rolcreaterole or rolcreatedb or rolreplication or rolbypassrls))
      or exists(select from pg_auth_members m join pg_roles p on p.oid=m.roleid join pg_roles u on u.oid=m.member
        where (u.rolname=n or p.rolname=n)
        and not (p.rolname='atum_id_provider' and u.rolname='atum_id_login'
          and m.set_option and not m.inherit_option and not m.admin_option)
        and not (p.rolname=n and m.admin_option and not m.inherit_option and not m.set_option
          and (u.rolsuper or u.rolname=current_user or (u.rolname='postgres' and u.rolcreaterole))))
      then raise exception '0682 unsafe role %',n; end if;
  end loop;
  -- PG16+ gives a non-superuser creator ADMIN only. Temporarily allow
  -- assignment of the seven functions, restoring ADMIN-only before commit.
  if not (select rolsuper from pg_roles where rolname=current_user) then
    execute format('grant atum_id_owner to %I with inherit true, set true',current_user);
  end if;
  execute format('grant connect on database %I to atum_id_login',current_database());
end $roles$;
grant atum_id_provider to atum_id_login with inherit false, set true;
create schema if not exists atum_id;
revoke all on schema atum_id from public,anon,authenticated,service_role,atum_id_login,atum_id_provider;
grant usage on schema atum_id to atum_id_provider,atum_id_owner;
grant create on schema atum_id to atum_id_owner;

-- Ciphertext is authenticated against lookup and expiry by the host key.
create table if not exists atum_id.vault (
  lookup text primary key check(lookup ~ '^[a-f0-9]{64}$'),
  uid text unique check(uid ~ '^[a-f0-9]{64}$'),
  grant_digest text check(grant_digest ~ '^[a-f0-9]{64}$'),
  cipher bytea not null, iv bytea not null check(length(iv)=12), tag bytea not null check(length(tag)=16),
  exp bigint not null
);
create index if not exists vault_grant on atum_id.vault(grant_digest);
create index if not exists vault_expiry on atum_id.vault(exp);
-- Separate, independently committed ingress budget and authority-side counters.
create table if not exists atum_id.ingress (
  bucket text primary key check(bucket ~ '^[a-f0-9]{64}$'), window_start timestamptz not null, hits integer not null
);
create table if not exists atum_id.limits (
  bucket text primary key, window_start timestamptz not null, hits integer not null
);
create table if not exists atum_id.assertions (
  digest text primary key, expires_at timestamptz not null default clock_timestamp()+interval '130 seconds'
);
create index if not exists assertions_expiry on atum_id.assertions(expires_at);

create table if not exists atum_id.clients (
  client_id text primary key check(client_id ~ '^[a-z][a-z0-9-]{2,62}$'),
  app_id uuid not null unique references atum.apps(id),
  app_version_id uuid references atum.app_versions(id),
  status text not null default 'dark' check(status in ('disabled','dark','cohort','live')),
  metadata_sha256 text not null check(metadata_sha256 ~ '^[a-f0-9]{64}$'),
  terms integer not null default 1 check(terms between 1 and 999999),
  connection integer not null default 1 check(connection between 1 and 999999),
  copy_vi text not null default 'a37361d848a8a4f073bc8c80dd8eeaaf2230f8f523ad669acc3ab12006564212',
  copy_en text not null default '15cc810e70556ce5c81e14b8a5b66993c8be2f371b37e52fefdee3bd34369854',
  check(status in ('disabled','dark') or (app_version_id is not null and metadata_sha256<>repeat('0',64)))
);
-- Reserved digest is deliberately impossible to activate. No RP keys shipped.
insert into atum_id.clients(client_id,app_id,metadata_sha256)
  select 'moon-web',id,repeat('0',64) from atum.apps where slug='moon' on conflict(client_id) do nothing;
create table if not exists atum_id.cohort (
  client_id text references atum_id.clients, principal uuid references atum.principals,
  primary key(client_id,principal)
);
create table if not exists atum_id.interactions (
  digest text primary key, client_id text not null references atum_id.clients,
  principal uuid not null, app_id uuid not null, version_id uuid not null, metadata text not null,
  state text not null, epoch integer not null, terms integer not null, connection integer not null,
  expires_at timestamptz not null default clock_timestamp()+interval '600 seconds'
);
create table if not exists atum_id.consents (
  interaction text primary key references atum_id.interactions,
  principal uuid not null, client_id text not null, app_id uuid not null, version_id uuid not null,
  decision text not null check(decision in ('approve','deny')),
  terms integer not null, connection integer not null, acknowledged boolean not null,
  locale text not null check(locale in ('vi','en')), copy_digest text not null,
  recorded_at timestamptz not null default clock_timestamp()
);
create index if not exists consents_terms on atum_id.consents(principal,terms) where acknowledged;
create table if not exists atum_id.withdrawals (
  interaction text primary key references atum_id.consents,
  recorded_at timestamptz not null default clock_timestamp()
);
create table if not exists atum_id.grants (
  ref uuid primary key default gen_random_uuid(), interaction text not null unique references atum_id.consents,
  principal uuid not null, client_id text not null, app_id uuid not null, version_id uuid not null,
  installation uuid not null, subject text not null check(subject ~ '^ps_[A-Za-z0-9_-]{43}$'),
  state text not null, epoch integer not null, attempt text unique,
  expires_at timestamptz not null default clock_timestamp()+interval '600 seconds',
  token text unique, issued_at timestamptz, token_expires_at timestamptz, revoked_at timestamptz,
  check((state='never_linked' and epoch=0 and attempt is not null)
    or (state in ('linked','unlinked') and epoch>0 and attempt is null)),
  unique(ref,principal,app_id,attempt),
  unique(ref,token,issued_at),
  check(num_nonnulls(token,issued_at,token_expires_at) in (0,3))
);
create table if not exists atum_id.receipts (
  grant_ref uuid primary key references atum_id.grants, token text not null unique, claim_id uuid not null unique,
  claim_digest text not null, request_digest text not null, installation_id uuid not null, link_epoch integer not null,
  recorded_at timestamptz not null default clock_timestamp()
);
create or replace function atum_id.immutable() returns trigger language plpgsql set search_path='' as $$
begin raise exception 'atum_id_immutable' using errcode='55000'; end $$;
do $tables$
declare n text;
begin
  foreach n in array array['vault','ingress','limits','assertions','clients','cohort','interactions','consents','withdrawals','grants','receipts'] loop
    execute format('alter table atum_id.%I enable row level security',n);
    execute format('revoke all on atum_id.%I from public,anon,authenticated,service_role,atum_id_provider,atum_id_login',n);
    execute format('drop policy if exists access on atum_id.%I',n);
    execute format('create policy access on atum_id.%I to %I using (true) with check (true)',n,
      case when n in ('vault','ingress') then 'atum_id_provider' else 'atum_id_owner' end);
    if n in ('consents','withdrawals','receipts') then
      execute format('create or replace trigger immutable before update or delete or truncate on atum_id.%I
        for each statement execute function atum_id.immutable()',n);
    end if;
  end loop;
end $tables$;
grant select,insert,update,delete on atum_id.vault,atum_id.ingress to atum_id_provider;
grant select,insert,update on atum_id.limits,atum_id.grants to atum_id_owner;
grant select,insert,delete on atum_id.assertions to atum_id_owner;
grant select,insert on atum_id.interactions,atum_id.consents,atum_id.receipts to atum_id_owner;
grant select on atum_id.clients,atum_id.cohort,atum_id.withdrawals to atum_id_owner;
-- FOR SHARE requires an UPDATE privilege. No client role inherits this owner.
grant update(client_id) on atum_id.clients,atum_id.cohort to atum_id_owner;
grant update(digest) on atum_id.interactions to atum_id_owner;

create or replace function atum_id.digest(value text) returns text language sql immutable strict set search_path='' as $$
  select encode(sha256(convert_to(value,'UTF8')),'hex')
$$;
create or replace function atum_id.refuse(reason text) returns jsonb language sql immutable set search_path='' as $$
  select jsonb_build_object('outcome','refused','reason',reason)
$$;
create or replace function atum_id.charge(k text, ceiling integer) returns boolean language sql set search_path='' as $$
  insert into atum_id.limits as b values(k,date_trunc('minute',clock_timestamp()),1)
  on conflict(bucket) do update set window_start=excluded.window_start,
    hits=case when b.window_start=excluded.window_start then b.hits+1 else 1 end
  returning hits<=ceiling
$$;

-- Keep the 0258 owner and redirect constraints in place. The new arm
-- requires a real grant, and cannot store a redirect, native owner or v1 proof.
alter table atum.app_link_initiations
  add column if not exists id_grant_ref uuid unique,
  drop constraint if exists id_grant_owner,
  drop constraint if exists id_grant_proof,
  add constraint id_grant_owner foreign key(id_grant_ref,principal,app_id,provider_attempt_hash)
    references atum_id.grants(ref,principal,app_id,attempt),
  add constraint id_grant_proof foreign key(id_grant_ref,return_code_hash,return_issued_at)
    references atum_id.grants(ref,token,issued_at),
  drop constraint app_link_initiations_origin_check, drop constraint matrix_return_code_shape,
  add constraint app_link_initiations_origin_check check (
    (origin in ('desktop','browser','ios') and id_grant_ref is null)
    or (origin='atum_id' and principal is not null and id_grant_ref is not null
      and provider_attempt_hash is not null and return_redirect_uri is null)),
  add constraint matrix_return_code_shape check(
    (return_code_hash is null and return_issued_at is null and return_consumed_at is null)
    or (return_code_hash is not null and return_issued_at is not null and return_redirect_uri is not null)
    or (origin='atum_id' and return_code_hash is not null and return_issued_at is not null
        and attached_claim_id is not null));

-- Reuse the complete 0137 body, including proof equality, expiry, replay and
-- the six-argument redemption. Only the privileged ID path can select true.
do $native$
declare src text; marker text:='if not found or initiation.attached_claim_id is null';
begin
  if to_regprocedure('atum_id.consume_return(uuid,uuid,uuid,text,boolean)') is null then
    if (select md5(prosrc) from pg_proc where oid='atum.matrix_confirm_app_link(uuid,uuid,uuid,text)'::regprocedure)
        <> '7304873bc9eb8a85d815fbc9a87af74e'
      or (select md5(prosrc) from pg_proc where oid='atum_private.enqueue_app_onboarding_first_value()'::regprocedure)
        <> '28bb544245c78931812467d445bfada0' then raise exception '0682 confirm/onboarding drift'; end if;
    src:=pg_get_functiondef('atum.matrix_confirm_app_link(uuid,uuid,uuid,text)'::regprocedure);
    src:=replace(src,'atum.matrix_confirm_app_link(','atum_id.consume_return(');
    src:=replace(src,'candidate_return_code_hash text)','candidate_return_code_hash text, id_path boolean)');
    execute replace(src,marker,'if not found or (initiation.origin=''atum_id'') is distinct from id_path or initiation.attached_claim_id is null');
    -- Login does not opt in to Matrix onboarding or enqueue assistant work.
    src:=pg_get_functiondef('atum_private.enqueue_app_onboarding_first_value()'::regprocedure);
    marker:='    insert into atum_private.app_onboarding_first_value_deliveries(';
    execute replace(src,marker,E'    if initiation.origin=''atum_id'' then return new; end if;\n'||marker);
  end if;
end $native$;
create or replace function atum.matrix_confirm_app_link(target_principal uuid,target_app_id uuid,
  target_initiation_id uuid,candidate_return_code_hash text)
returns jsonb language sql security definer set search_path='' as $$
  select atum_id.consume_return($1,$2,$3,$4,false)
$$;

-- These small platform-owner bridges keep all underlying platform ACLs and
-- RLS policies unchanged. No provider or login has EXECUTE on any bridge.
create or replace function atum_id.resolve_identity(iss text,sub text,c atum_id.clients)
returns jsonb language plpgsql security definer set search_path='' as $$
declare p uuid; identity jsonb;
begin
  perform pg_advisory_xact_lock(hashtextextended(jsonb_build_array(iss,sub)::text,132));
  select principal into p from atum.principal_identities where issuer=iss and subject=sub;
  if c.status='cohort' and not exists(select from atum_id.cohort a
      where a.client_id=c.client_id and a.principal=p for share) then return atum_id.refuse('cohort_denied'); end if;
  identity:=atum.matrix_resolve_principal_named(iss,sub,null);
  return jsonb_build_object('principal',identity->>'principal','label',identity#>>'{handle,handle}');
exception when sqlstate 'P0001' or insufficient_privilege then
  if sqlerrm='matrix_denied' then return atum_id.refuse('identity_denied'); end if;
  raise;
end $$;
create or replace function atum_id.lock_identity(app uuid,p uuid) returns void
language sql security definer set search_path='' as $$
  select pg_advisory_xact_lock(atum_private.app_owner_lock_key('identity',app,null,p))
$$;
create or replace function atum_id.snapshot(c atum_id.clients,p uuid,create_pair boolean default false,reserve boolean default false)
returns jsonb language plpgsql security definer set search_path='' as $$
declare link jsonb; app_label text; pair record;
begin
  if c.status is null or c.status not in ('cohort','live') then return atum_id.refuse('client_denied'); end if;
  if c.status='cohort' and not exists(select from atum_id.cohort a
    where a.client_id=c.client_id and a.principal=p for share) then return atum_id.refuse('cohort_denied'); end if;
  begin
    perform atum_private.require_app_owner(null,p);
    if exists(select from atum_private.account_deletion_requests where principal=p)
      or not exists(select from atum.principal_identities where principal=p and issuer='https://auth.atumplatform.com/')
      then return atum_id.refuse('identity_denied'); end if;
  exception when insufficient_privilege then
    if sqlerrm='matrix_denied' then return atum_id.refuse('identity_denied'); end if;
    raise;
  end;
  if reserve then perform atum_id.reserve_start(p); end if;
  perform atum_id.lock_identity(c.app_id,p);
  begin
    perform atum_private.require_matrix_app_link_eligible(c.app_id);
  exception when insufficient_privilege then
    if sqlerrm='matrix_app_unavailable' then return atum_id.refuse('app_unavailable'); end if;
    raise;
  end;
  select display_name into app_label from atum.apps where id=c.app_id and active_version_id=c.app_version_id;
  if not found then return atum_id.refuse('app_unavailable'); end if;
  link:=atum_private.app_connection_state_owned(null,p,c.app_id);
  if link->>'available' is distinct from 'true' or link->>'state' not in ('never_linked','linked','unlinked')
    or link->>'readiness'='unavailable' or link->>'cleanup'='unconfirmed'
    then return atum_id.refuse('link_unavailable'); end if;
  if create_pair then perform atum.matrix_app_installation(p,c.app_id); end if;
  select i.id,i.link_epoch,i.status,s.subject_token into pair from atum.app_installations i
    join atum.app_subjects s on s.id=i.subject_id and s.app_id=i.app_id and s.principal=p
    where i.principal=p and i.app_id=c.app_id and s.is_primary and s.status='active';
  if (pair.id is null and (create_pair or link->>'state'<>'never_linked'))
    or pair.status<>'active' or pair.link_epoch<>coalesce((link->>'link_epoch')::integer,0)
    or (link->>'state'='linked' and (pair.id::text is distinct from link->>'installation_id'
      or pair.subject_token is distinct from link->>'pairwise_subject'))
    then return atum_id.refuse('link_unavailable'); end if;
  return jsonb_build_object('state',link->>'state','epoch',coalesce(pair.link_epoch,0),
    'installation',pair.id,'subject',pair.subject_token,'display_name',app_label);
end $$;

-- A withdrawal serializes with authorization and token use. Keep the original
-- event (including locale, copy and both versions) permanently addressable.
create or replace function atum_id.withdraw() returns trigger language plpgsql security definer set search_path='' as $$
declare s atum_id.consents;
begin
  select * into strict s from atum_id.consents where interaction=new.interaction and decision='approve';
  perform atum_id.lock_identity(s.app_id,s.principal);
  new.recorded_at:=clock_timestamp();
  update atum_id.grants set revoked_at=new.recorded_at where principal=s.principal
    and client_id=s.client_id and revoked_at is null;
  return new;
end $$;
create or replace trigger withdraw before insert on atum_id.withdrawals for each row execute function atum_id.withdraw();

-- Disabling and re-enabling a registration must never revive unspent codes.
create or replace function atum_id.fence_client() returns trigger language plpgsql security definer set search_path='' as $$
begin
  update atum_id.grants set revoked_at=clock_timestamp() where client_id=old.client_id and revoked_at is null;
  update atum_id.interactions set expires_at=clock_timestamp() where client_id=old.client_id
    and expires_at>clock_timestamp() and not exists(select from atum_id.consents where interaction=digest);
  return new;
end $$;
create or replace trigger fence_client after update on atum_id.clients for each row
  when (old is distinct from new) execute function atum_id.fence_client();

create or replace function atum_id.needs_terms(p uuid,c atum_id.clients) returns boolean
language sql stable set search_path='' as $$
  select not exists(select from atum_id.consents s where s.principal=p and s.decision='approve'
    and s.acknowledged and s.terms=c.terms and not exists(select from atum_id.withdrawals w where w.interaction=s.interaction))
$$;
create or replace function atum_id.atum_id_client_states() returns jsonb
language sql stable security definer set search_path='' set lock_timeout='2s' as $$
  select jsonb_build_object('outcome','ok','clients',coalesce(jsonb_agg(jsonb_build_object(
    'client_id',client_id,'app_id',app_id,'status',status,'metadata_sha256',metadata_sha256)
    order by client_id),'[]'::jsonb)) from atum_id.clients
$$;

create or replace function atum_id.atum_id_begin(target_client_id text,target_interaction_id text,
  verified_issuer text,verified_sub text,ip_bucket text) returns jsonb
language plpgsql security definer set search_path='' set lock_timeout='2s' as $$
declare c atum_id.clients; identity jsonb; p uuid; a jsonb; key text:=atum_id.digest(target_interaction_id);
begin
  if num_nulls($1,$2,$3,$4,$5)>0 or $1 !~ '^[a-z][a-z0-9-]{2,62}$' or $2 !~ '^[A-Za-z0-9_-]{43}$'
    or $3 !~ '^https://[a-z0-9.-]{1,253}/$' or length($4) not between 1 and 255 or $5 !~ '^[a-f0-9]{64}$'
    then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  if not atum_id.charge('ip:'||ip_bucket,60) then return atum_id.refuse('rate_limited'); end if;
  select * into c from atum_id.clients where client_id=$1 and status in ('live','cohort') for share;
  if not found then return atum_id.refuse('client_denied'); end if;
  if verified_issuer<>'https://auth.atumplatform.com/' then return atum_id.refuse('identity_denied'); end if;
  if not atum_id.charge('client:'||$1,300) or not atum_id.charge('subject:'||atum_id.digest($4),30)
    then return atum_id.refuse('rate_limited'); end if;
  -- Roll back resolver side effects on policy failure, preserving the charges.
  begin
    if exists(select from atum_id.interactions where digest=key) then return atum_id.refuse('interaction_denied'); end if;
    identity:=atum_id.resolve_identity($3,$4,c);
    if identity ? 'reason' then return identity; end if;
    p:=(identity->>'principal')::uuid;
    a:=atum_id.snapshot(c,p);
    if a ? 'reason' then raise exception using errcode='AI001'; end if;
    if coalesce(length(identity->>'label'),0) not between 1 and 64 then
      a:=atum_id.refuse('identity_denied'); raise exception using errcode='AI001'; end if;
    insert into atum_id.interactions(digest,client_id,principal,app_id,version_id,metadata,state,epoch,terms,connection)
      values(key,$1,p,c.app_id,c.app_version_id,c.metadata_sha256,a->>'state',(a->>'epoch')::integer,c.terms,c.connection)
      on conflict do nothing;
    if not found then a:=atum_id.refuse('interaction_denied'); raise exception using errcode='AI001'; end if;
    return jsonb_build_object('outcome','consent_required','account_label',identity->>'label',
      'app',jsonb_build_object('app_id',c.app_id,'app_version_id',c.app_version_id,'display_name',a->>'display_name'),
      'link_state',a->>'state','versions',jsonb_build_object('account_terms',c.terms,'app_connection',c.connection),
      'decisions_required',case when atum_id.needs_terms(p,c) then '["account_terms","app_connection"]'::jsonb
        else '["app_connection"]'::jsonb end);
  exception when sqlstate 'AI001' then return a; end;
exception when lock_not_available or deadlock_detected then raise exception 'atum_id_busy' using errcode='40001';
end $$;

create or replace function atum_id.fresh_attempt() returns text language sql security definer set search_path='' as $$
  select translate(encode(extensions.gen_random_bytes(32),'base64'),'+/=','-_')
$$;
create or replace function atum_id.atum_id_authorize(target_interaction_id text,decision text,versions jsonb,
  locale text,copy_digest text) returns jsonb language plpgsql security definer set search_path='' set lock_timeout='2s' as $$
declare i atum_id.interactions; c atum_id.clients; a jsonb; attempt text; grant_id uuid;
begin
  if jsonb_typeof($3) is distinct from 'object' then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  if num_nulls($1,$2,$3,$4,$5)>0 or $1 !~ '^[A-Za-z0-9_-]{43}$' or $2 not in ('approve','deny')
    or $4 not in ('vi','en') or $5 !~ '^[a-f0-9]{64}$'
    or jsonb_typeof($3->'app_connection') is distinct from 'number'
    or ($3->>'app_connection') !~ '^[1-9][0-9]{0,5}$'
    or ($3 ? 'account_terms' and (jsonb_typeof($3->'account_terms')<>'number' or ($3->>'account_terms') !~ '^[1-9][0-9]{0,5}$'))
    or ($3-'app_connection'-'account_terms')<>'{}'
    then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  select * into c from atum_id.clients where client_id=(select client_id from atum_id.interactions
    where digest=atum_id.digest($1)) for share;
  if not found then return atum_id.refuse('interaction_denied'); end if;
  if c.status not in ('live','cohort') then return atum_id.refuse('client_denied'); end if;
  select * into i from atum_id.interactions where digest=atum_id.digest($1) for update;
  if not found or i.expires_at<=clock_timestamp() or exists(select from atum_id.consents where interaction=i.digest)
    then return atum_id.refuse('interaction_denied'); end if;
  if c.metadata_sha256<>i.metadata or c.app_id<>i.app_id then return atum_id.refuse('client_denied'); end if;
  if c.app_version_id<>i.version_id then return atum_id.refuse('app_unavailable'); end if;
  a:=atum_id.snapshot(c,i.principal);
  if a ? 'reason' then return a; end if;
  if a->>'state'<>i.state or (a->>'epoch')::integer<>i.epoch then return atum_id.refuse('link_unavailable'); end if;
  if c.terms<>i.terms or c.connection<>i.connection or ($3->>'app_connection')::integer<>c.connection
    or ($3->>'account_terms')::integer<>c.terms
    or ($2='approve' and atum_id.needs_terms(i.principal,c) and not ($3 ? 'account_terms'))
    or $5<>(case when $4='vi' then c.copy_vi else c.copy_en end)
    then return atum_id.refuse('consent_stale'); end if;
  if i.expires_at<=clock_timestamp() then return atum_id.refuse('interaction_denied'); end if;
  insert into atum_id.consents(interaction,principal,client_id,app_id,version_id,decision,terms,connection,acknowledged,locale,copy_digest)
    values(i.digest,i.principal,i.client_id,i.app_id,i.version_id,$2,c.terms,c.connection,$2='approve' and $3 ? 'account_terms',$4,$5);
  if $2='deny' then return '{"outcome":"denied"}'; end if;
  a:=atum_id.snapshot(c,i.principal,true);
  if a ? 'reason' then raise exception 'atum_id_pair_inconsistent'; end if;
  if i.state='never_linked' then
    attempt:=atum_id.fresh_attempt();
  end if;
  insert into atum_id.grants(interaction,principal,client_id,app_id,version_id,installation,subject,state,epoch,attempt)
    values(i.digest,i.principal,i.client_id,i.app_id,i.version_id,(a->>'installation')::uuid,a->>'subject',i.state,i.epoch,atum_id.digest(attempt))
    returning ref into grant_id;
  return jsonb_strip_nulls(jsonb_build_object('outcome','approved','grant_ref',grant_id,'sub',a->>'subject',
    'installation_id',a->>'installation','link_state',i.state,'link_epoch',i.epoch,'link_attempt',attempt));
exception when lock_not_available or deadlock_detected then raise exception 'atum_id_busy' using errcode='40001';
end $$;

-- 0135 takes app-link-start BEFORE identity, even though the issuer is
-- reentrant under identity. Lock the same unique key before entering the
-- critical section. A fresh placeholder is removed in this transaction:
-- the native issuer still charges exactly once. Cover a window rollover too.
create or replace function atum_id.reserve_start(p uuid) returns void
language plpgsql security definer set search_path='' as $$
declare k text:='app-link-start:p:'||p::text; w timestamptz;
begin
  for w in select to_timestamp(floor(extract(epoch from clock_timestamp())/600)*600+offset_s)
    from unnest(array[0,600]) offset_s loop
    insert into atum.rate_limits(bucket,window_start,count) values(k,w,1) on conflict do nothing;
    if found then delete from atum.rate_limits where bucket=k and window_start=w;
    else perform 1 from atum.rate_limits where bucket=k and window_start=w for update; end if;
  end loop;
end $$;

create or replace function atum_id.current_grant(c atum_id.clients,g atum_id.grants,a jsonb,
  r atum_id.receipts) returns boolean language sql stable set search_path='' as $$
  select coalesce(g.revoked_at is null and g.expires_at>clock_timestamp()
    and g.app_id=c.app_id and g.version_id=c.app_version_id
    and g.installation::text=a->>'installation' and g.subject=a->>'subject'
    and (a->>'epoch')::integer=coalesce(r.link_epoch,g.epoch)
    and a->>'state'=case when r.grant_ref is null then g.state else 'linked' end
    and not atum_id.needs_terms(g.principal,c)
    and exists(select from atum_id.consents s join atum_id.interactions i on i.digest=s.interaction
      where s.interaction=g.interaction and i.metadata=c.metadata_sha256 and s.decision='approve'
        and s.terms=c.terms and s.connection=c.connection
        and s.copy_digest=case when s.locale='vi' then c.copy_vi else c.copy_en end
        and not exists(select from atum_id.withdrawals w where w.interaction=s.interaction)),false)
$$;

create or replace function atum_id.atum_id_revoke_grant(target_grant_ref uuid) returns jsonb
language plpgsql security definer set search_path='' set lock_timeout='2s' as $$
declare g atum_id.grants;
begin
  if $1 is null then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  select * into g from atum_id.grants where ref=$1;
  if found then
    perform atum_id.lock_identity(g.app_id,g.principal);
    update atum_id.grants set revoked_at=clock_timestamp() where ref=$1 and revoked_at is null;
  end if;
  return '{"outcome":"revoked"}';
exception when lock_not_available or deadlock_detected then raise exception 'atum_id_busy' using errcode='40001';
end $$;

create or replace function atum_id.atum_id_bind_token(target_grant_ref uuid,token_digest text,token_expires_at timestamptz)
returns jsonb language plpgsql security definer set search_path='' set lock_timeout='2s' as $$
declare g atum_id.grants; c atum_id.clients; a jsonb; issued timestamptz;
begin
  if num_nulls($1,$2,$3)>0 or $2 !~ '^[a-f0-9]{64}$' or not isfinite($3)
    then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  select * into g from atum_id.grants where ref=$1;
  if not found then return atum_id.refuse('grant_denied'); end if;
  select * into c from atum_id.clients where client_id=g.client_id for share;
  if c.status not in ('cohort','live') then return atum_id.refuse('client_denied'); end if;
  a:=atum_id.snapshot(c,g.principal);
  if a ? 'reason' then return atum_id.refuse('grant_denied'); end if;
  select * into g from atum_id.grants where ref=$1 for update;
  issued:=clock_timestamp();
  if g.token is not null then
    perform atum_id.atum_id_revoke_grant($1);
    return atum_id.refuse('grant_denied');
  end if;
  if not atum_id.current_grant(c,g,a,null) or $3<=issued or $3>issued+interval '300 seconds' or $3>g.expires_at
    then return atum_id.refuse('grant_denied'); end if;
  begin
    update atum_id.grants set token=$2,issued_at=issued,token_expires_at=$3 where ref=$1;
  exception when unique_violation then return atum_id.refuse('grant_denied'); end;
  return jsonb_build_object('outcome','bound','completion_authority',g.attempt is not null);
exception when lock_not_available or deadlock_detected then raise exception 'atum_id_busy' using errcode='40001';
end $$;

-- Caller holds the owner, identity and grant locks. Never supersede a
-- native row. Take the 0136 external-account lock BEFORE locking the claim,
-- matching create_bound_app_claim (which also serializes supersession).
create or replace function atum_id.redeem(g atum_id.grants,claim_id uuid,secret text)
returns integer language plpgsql security definer set search_path='' as $$
declare
  t text:=encode(sha256(extensions.gen_random_bytes(32)),'hex');
  i uuid; b jsonb; claim atum.app_claims; result jsonb; a jsonb; epoch integer; old_id uuid;
begin
  for old_id in select id from atum.app_link_initiations where principal=g.principal and app_id=g.app_id
    and state in ('issued','bound') order by id for update loop
    if atum_private.observe_app_link_initiation_expiry(old_id) in ('issued','bound')
      then raise exception using errcode='AI002'; end if;
  end loop;
  if exists(select from atum.app_link_initiations where provider_attempt_hash=g.attempt or attached_claim_id=$2)
    then raise exception using errcode='AI002'; end if;
  i:=(atum_private.issue_app_link_initiation_v2_owned(null,g.principal,g.app_id,'browser',t,g.attempt,120,300)->>'initiation_id')::uuid;
  update atum.app_link_initiations set origin='atum_id',id_grant_ref=g.ref
    where id=i and origin='browser' and principal=g.principal and app_id=g.app_id and state='issued'
    and provider_attempt_hash=g.attempt and ticket_hash=t and superseded_by_initiation_id is null;
  if not found then raise exception 'atum_id_issue_mismatch'; end if;
  b:=atum_private.bind_app_link_initiation_owned(t,g.attempt);
  if b->>'initiation_id' is distinct from i::text or b->>'principal' is distinct from g.principal::text
    or b->>'app_id' is distinct from g.app_id::text then raise exception 'atum_id_bind_mismatch'; end if;
  select * into claim from atum.app_claims where id=$2 and app_id=g.app_id and app_version_id=g.version_id
    and token_hash=secret and link_attempt_hash=g.attempt;
  if not found then raise exception using errcode='AI002'; end if;
  perform pg_advisory_xact_lock(hashtextextended('atum.claim:'||g.app_id::text||':'||claim.external_account_ref,0));
  perform 1 from atum.app_claims x where x.id=$2 and x.app_id=g.app_id and x.app_version_id=g.version_id
    and x.external_account_ref=claim.external_account_ref and x.status='pending' and x.expires_at>clock_timestamp()
    and x.principal is null and x.redeemed_user_id is null and x.token_hash=secret and x.link_attempt_hash=g.attempt for update;
  if not found or g.token_expires_at<=clock_timestamp() then raise exception using errcode='AI002'; end if;
  update atum.app_link_initiations set attached_claim_id=$2,return_code_hash=g.token,return_issued_at=g.issued_at
    where id=i and origin='atum_id' and state='bound' and id_grant_ref=g.ref and attached_claim_id is null
    and superseded_by_initiation_id is null and return_consumed_at is null;
  if not found then raise exception 'atum_id_attach_mismatch'; end if;
  result:=atum_id.consume_return(g.principal,g.app_id,i,g.token,true);
  a:=atum_private.app_connection_state_owned(null,g.principal,g.app_id);
  epoch:=(a->>'link_epoch')::integer;
  if result->>'claim_id' is distinct from $2::text or result->>'replay' is distinct from 'false'
    or result->>'installation_id' is distinct from g.installation::text or result->>'pairwise_subject' is distinct from g.subject
    or a->>'installation_id' is distinct from g.installation::text or a->>'pairwise_subject' is distinct from g.subject
    or a->>'state' is distinct from 'linked' or epoch is distinct from g.epoch+1
    or not exists(select from atum.app_link_initiations x where x.id=i and x.state='consumed'
      and x.claim_id=$2 and x.return_consumed_at is not null)
    or not exists(select from atum.app_claim_lifecycle_outbox e where e.claim_id=$2 and e.app_id=g.app_id
      and e.installation_id=g.installation and e.app_version_id=g.version_id and e.link_epoch=epoch
      and e.event_type='claim.redeemed' and e.wire_profile='atum.app-lifecycle/2'
      and e.payload->>'pairwise_subject'=g.subject and e.payload->>'external_account_ref_hash'=claim.external_account_ref)
    then raise exception 'atum_id_redemption_mismatch'; end if;
  return epoch;
end $$;

create or replace function atum_id.atum_id_complete_link(target_client_id text,token_digest text,target_claim_id uuid,
  claim_token_digest text,assertion_jti text,request_digest text) returns jsonb
language plpgsql security definer set search_path='' set lock_timeout='2s' as $$
declare c atum_id.clients; g atum_id.grants; a jsonb; r atum_id.receipts; epoch integer; result text:='replayed';
begin
  if num_nulls($1,$2,$3,$4,$5,$6)>0 or $1 !~ '^[a-z][a-z0-9-]{2,62}$' or $2 !~ '^[a-f0-9]{64}$'
    or $4 !~ '^[a-f0-9]{64}$' or $5 !~ '^[A-Za-z0-9_-]{22,128}$' or $6 !~ '^[a-f0-9]{64}$'
    then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  -- Independent of the adapter's cross-endpoint assertion check.
  delete from atum_id.assertions where expires_at<=clock_timestamp();
  insert into atum_id.assertions(digest) values(atum_id.digest($1||':'||$5)) on conflict do nothing;
  if not found then return atum_id.refuse('assertion_replayed'); end if;
  select * into c from atum_id.clients where client_id=$1 and status in ('live','cohort') for share;
  if not found then return atum_id.refuse('client_denied'); end if;
  if not atum_id.charge('complete:'||$1,300) then return atum_id.refuse('rate_limited'); end if;
  select * into g from atum_id.grants where token=$2 and client_id=$1;
  if not found or g.attempt is null or g.revoked_at is not null or g.token_expires_at<=clock_timestamp()
    then return atum_id.refuse('token_denied'); end if;
  if not atum_id.charge('principal:'||g.principal,30) then return atum_id.refuse('rate_limited'); end if;
  a:=atum_id.snapshot(c,g.principal,false,true);
  if a ? 'reason' then return atum_id.refuse('link_denied'); end if;
  select * into g from atum_id.grants where token=$2 and client_id=$1 for update;
  if not found or g.revoked_at is not null or g.token_expires_at<=clock_timestamp() or g.expires_at<=clock_timestamp()
    then return atum_id.refuse('token_denied'); end if;
  select * into r from atum_id.receipts where grant_ref=g.ref or claim_id=$3 or token=$2 limit 1;
  if found and (r.grant_ref<>g.ref or r.token<>$2 or r.claim_id<>$3 or r.claim_digest<>$4 or r.request_digest<>$6)
    then return atum_id.refuse('link_conflict'); end if;
  if not atum_id.current_grant(c,g,a,r) then return atum_id.refuse('link_denied'); end if;
  if r.grant_ref is null then
    begin
      epoch:=atum_id.redeem(g,$3,$4);
      insert into atum_id.receipts(grant_ref,token,claim_id,claim_digest,request_digest,installation_id,link_epoch)
        values(g.ref,$2,$3,$4,$6,g.installation,epoch) returning * into r;
      result:='committed';
    exception
      when sqlstate 'AI002' then return atum_id.refuse('link_denied');
      when sqlstate 'P0001' then
        if sqlerrm='link_initiation_rate_limited' then return atum_id.refuse('rate_limited'); end if;
        raise;
      when unique_violation or sqlstate '55000' or insufficient_privilege then
        if sqlerrm in ('external_account_already_linked','installation_link_conflict','app_account_link_is_terminal',
          'claim_reserved','claim_expired','claim_revoked','claim_superseded','claim_not_pending','claim_already_redeemed')
          then return atum_id.refuse('link_denied'); end if;
        raise;
    end;
  end if;
  return jsonb_build_object('outcome',result,'claim_id',r.claim_id,'installation_id',r.installation_id,'link_epoch',r.link_epoch);
exception when lock_not_available or deadlock_detected then raise exception 'atum_id_busy' using errcode='40001';
end $$;

-- Take a fresh read after the lock, even when the stable entrypoint started
-- before a concurrent completion committed. Never infer "fenced" from absence.
create or replace function atum_id.status_locked(g atum_id.grants,id uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare r atum_id.receipts; x atum.app_claims; result jsonb:=jsonb_build_object('outcome','ok','claim_id',id);
begin
  perform atum_id.lock_identity(g.app_id,g.principal);
  select * into r from atum_id.receipts where grant_ref=g.ref and claim_id=$2;
  if found then return result||jsonb_build_object('status','committed','installation_id',r.installation_id,'link_epoch',r.link_epoch); end if;
  select * into x from atum.app_claims q where q.id=$2 and q.app_id=g.app_id and q.app_version_id=g.version_id
    and q.link_attempt_hash=g.attempt;
  if not found or x.status='redeemed' then return result||'{"status":"unknown"}'::jsonb; end if;
  if exists(select from atum_id.grants y where y.ref=g.ref
    and (y.revoked_at is not null or y.token_expires_at<=clock_timestamp() or y.expires_at<=clock_timestamp()))
    or exists(select from atum_id.receipts where grant_ref=g.ref) then return result||'{"status":"fenced"}'::jsonb; end if;
  if g.token is null or x.status<>'pending' or x.expires_at<=clock_timestamp() then return result||'{"status":"unknown"}'::jsonb; end if;
  return result||'{"status":"open"}'::jsonb;
end $$;
create or replace function atum_id.atum_id_claim_status(target_client_id text,target_claim_id uuid,attempt_digest text)
returns jsonb language plpgsql stable security definer set search_path='' set lock_timeout='2s' as $$
declare g atum_id.grants;
begin
  if num_nulls($1,$2,$3)>0 or $1 !~ '^[a-z][a-z0-9-]{2,62}$' or $3 !~ '^[a-f0-9]{64}$'
    then raise exception 'atum_id_invalid_request' using errcode='22023'; end if;
  if not exists(select from atum_id.clients where client_id=$1 and status in ('live','cohort'))
    then return atum_id.refuse('client_denied'); end if;
  select * into g from atum_id.grants where client_id=$1 and attempt=$3;
  if not found then return jsonb_build_object('outcome','ok','claim_id',$2,'status','unknown'); end if;
  return atum_id.status_locked(g,$2);
exception when lock_not_available or deadlock_detected then raise exception 'atum_id_busy' using errcode='40001';
end $$;

-- No platform schema or table grants. Only named RPCs switch to the
-- constrained non-login owner. No EXECUTE on bridges through PUBLIC.

do $acl$
declare f record;
begin
  for f in select oid::regprocedure as fn,proname from pg_proc where pronamespace='atum_id'::regnamespace loop
    if f.proname in ('atum_id_client_states','atum_id_begin','atum_id_authorize','atum_id_bind_token',
      'atum_id_complete_link','atum_id_claim_status','atum_id_revoke_grant') then
      execute format('alter function %s owner to atum_id_owner',f.fn);
      execute format('revoke all on function %s from public,anon,authenticated,service_role,atum_id_login',f.fn);
      execute format('grant execute on function %s to atum_id_provider',f.fn);
    else
      execute format('revoke all on function %s from public,anon,authenticated,service_role,atum_id_login,atum_id_provider',f.fn);
      if f.proname not in ('immutable','consume_return','withdraw','fence_client') then
        execute format('grant execute on function %s to atum_id_owner',f.fn);
      end if;
    end if;
  end loop;
end $acl$;
revoke create on schema atum_id from atum_id_owner;
do $restore$
begin
  if not (select rolsuper from pg_roles where rolname=current_user) then
    execute format('grant atum_id_owner to %I with inherit false, set false',current_user);
  end if;
end $restore$;
commit;
