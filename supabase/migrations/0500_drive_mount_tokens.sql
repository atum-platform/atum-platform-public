-- Short-lived host-only personal-space bearer. No raw credential is persisted.
begin;
create table atum_private.drive_mount_tokens (
 digest text primary key check(digest ~ '^[a-f0-9]{64}$'),
 owner uuid not null references atum.principals(id),
 computer uuid not null, incarnation uuid not null,
 host_digest text not null, space_id text not null,
 created_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz not null, revoked_at timestamptz,
 check(expires_at > created_at and expires_at <= created_at + interval '3600 seconds')
);
create index drive_mount_tokens_owner on atum_private.drive_mount_tokens(owner,computer,created_at);
create index drive_mount_runtime_host on atum_private.agent_runtime(owner,computer,incarnation)
 where runtime='hermes' and state='active' and desired='running';
alter table atum_private.drive_mount_tokens enable row level security;
revoke all on atum_private.drive_mount_tokens from public,anon,authenticated,service_role,atum_drive_ingress;

create function atum.host_drive_token_mint(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare m atum_private.drive_mappings; raw text; issued timestamptz:=clock_timestamp();
 origin text:=coalesce(nullif(current_setting('atum.drive_origin',true),''),'https://drive.atumplatform.com');
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 perform pg_advisory_xact_lock(hashtextextended('atum.drive-mount:'||p_owner::text,0));
 perform atum.host_model_key_check(p_computer,p_incarnation,p_digest,p_owner,p_agent,p_generation);
 select * into m from atum_private.drive_mappings where principal=p_owner and state='active' for share;
 if m.personal_space_id is null or m.personal_space_id !~ '^[A-Za-z0-9$._:-]+$'
 or (atum.drive_ingress_subject_check(m.issuer,m.subject)->>'state') is distinct from 'active'
 or (atum.drive_ingress_subject_check(m.issuer,m.subject)->>'boundAsAgent')::boolean
 then raise exception 'runtime_binding_invalid'; end if;
 if origin !~ '^https://[A-Za-z0-9.-]+(:[0-9]+)?$' then raise exception 'invalid_drive_origin'; end if;
 -- Lost responses remain recoverable with fresh random credentials.
 delete from atum_private.drive_mount_tokens where owner=p_owner and (expires_at<=issued or revoked_at is not null);
 if (select count(*) from atum_private.drive_mount_tokens where owner=p_owner and computer=p_computer and revoked_at is null)>=2 then
  update atum_private.drive_mount_tokens set revoked_at=issued where digest=(
   select digest from atum_private.drive_mount_tokens where owner=p_owner and computer=p_computer and revoked_at is null
   order by created_at,digest limit 1);
 end if;
 raw:='atd1_'||encode(extensions.gen_random_bytes(32),'hex');
 insert into atum_private.drive_mount_tokens(digest,owner,computer,incarnation,host_digest,space_id,created_at,expires_at)
 values(encode(extensions.digest(raw,'sha256'),'hex'),p_owner,p_computer,p_incarnation,p_digest,m.personal_space_id,issued,issued+interval '3600 seconds');
 return jsonb_build_object('owner',p_owner,'url',origin||'/dav/spaces/'||m.personal_space_id||'/',
 'token',raw,'expires_at',floor(extract(epoch from issued+interval '3600 seconds')));
end $$;

create function atum.drive_mount_token_verify(p_digest text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare t atum_private.drive_mount_tokens; m atum_private.drive_mappings; facts jsonb;
begin
 select * into t from atum_private.drive_mount_tokens where digest=p_digest and revoked_at is null and expires_at>clock_timestamp();
 if not found then return null; end if;
 -- Fresh authority on every request also fences transitions racing issuance.
 if not exists(select 1 from atum_private.agent_runtime_hosts h
 where h.computer=t.computer and h.incarnation=t.incarnation and h.digest=t.host_digest)
 or not exists(select 1 from atum_private.agent_runtime r
 where r.owner=t.owner and r.computer=t.computer and r.incarnation=t.incarnation
 and r.runtime='hermes' and r.state='active' and r.desired='running' and r.audience='owner'
 and atum_private.agent_runtime_enrolled(r.owner,r.agent)) then return null; end if;
 select * into m from atum_private.drive_mappings where principal=t.owner and state='active' and personal_space_id=t.space_id;
 if not found then return null; end if;
 facts:=atum.drive_ingress_subject_check(m.issuer,m.subject);
 if facts->>'kind' is distinct from 'human' or facts->>'state' is distinct from 'active'
 or facts->>'boundAsAgent' is distinct from 'false' then return null; end if;
 return jsonb_build_object('subject',m.subject,'userId',m.opencloud_user_id,'spaceId',m.personal_space_id);
end $$;

create function atum.drive_mount_token_revoke(p_owner uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 delete from atum_private.drive_mount_tokens where expires_at<=clock_timestamp();
 update atum_private.drive_mount_tokens set revoked_at=clock_timestamp() where owner=p_owner and revoked_at is null;
end $$;
create function atum_private.drive_mount_token_fence() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if tg_table_name='agent_runtime_hosts' then
  update atum_private.drive_mount_tokens set revoked_at=clock_timestamp() where computer=old.computer and revoked_at is null;
 elsif tg_table_name='principals' then
  perform atum.drive_mount_token_revoke(old.id);
 elsif tg_table_name='drive_mappings' then
  perform atum.drive_mount_token_revoke(old.principal);
 else
  perform atum.drive_mount_token_revoke(old.owner);
 end if;
 return null;
end $$;
-- Individual runtime lifecycle changes preserve the shared host credential.
create trigger drive_mount_owner_fence after update of owner on atum_private.agent_runtime
 for each row when (old.owner is distinct from new.owner) execute function atum_private.drive_mount_token_fence();
create trigger drive_mount_host_delete after delete on atum_private.agent_runtime_hosts
 for each row execute function atum_private.drive_mount_token_fence();
create trigger drive_mount_host_fence after update of computer,incarnation,digest on atum_private.agent_runtime_hosts
 for each row when (old.computer is distinct from new.computer or old.incarnation is distinct from new.incarnation or old.digest is distinct from new.digest)
 execute function atum_private.drive_mount_token_fence();
create trigger drive_mount_mapping_delete after delete on atum_private.drive_mappings
 for each row execute function atum_private.drive_mount_token_fence();
create trigger drive_mount_mapping_fence after update of principal,state,personal_space_id,issuer,subject,opencloud_user_id on atum_private.drive_mappings
 for each row when (old.principal is distinct from new.principal or old.state is distinct from new.state or old.personal_space_id is distinct from new.personal_space_id
 or old.issuer is distinct from new.issuer or old.subject is distinct from new.subject
 or old.opencloud_user_id is distinct from new.opencloud_user_id) execute function atum_private.drive_mount_token_fence();
create trigger drive_mount_principal_fence after update of state on atum.principals
 for each row when (old.state is distinct from new.state) execute function atum_private.drive_mount_token_fence();

-- Requires 0492 from origin/feat/platform-assembly-20261116, including its eraser wrapper.
do $$ begin
 if md5((select prosrc from pg_proc where oid=to_regprocedure('atum_private.operator_erase_account_provider_location_state(uuid)'))) is distinct from 'a2a4fb728bba43e01ced78929464fa78' then
  raise exception '0500 predecessor drift: 0492 account eraser';
 end if;
end $$;

-- Join the established account erasure chain, retaining all predecessor effects.
alter function atum_private.operator_erase_account_provider_location_state(uuid) rename to operator_erase_account_pre_drive_mount;
create function atum_private.operator_erase_account_provider_location_state(p_owner uuid) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare had_tokens boolean; prior_erased boolean;
begin
 select exists(select 1 from atum_private.drive_mount_tokens where owner=p_owner and revoked_at is null) into had_tokens;
 delete from atum_private.drive_mount_tokens where owner=p_owner or expires_at<=clock_timestamp();
 prior_erased:=atum_private.operator_erase_account_pre_drive_mount(p_owner);
 return prior_erased or had_tokens;
end $$;
revoke all on function atum.host_drive_token_mint(uuid,uuid,text,uuid,uuid,bigint),
 atum.drive_mount_token_verify(text),atum.drive_mount_token_revoke(uuid),atum_private.drive_mount_token_fence(),
 atum_private.operator_erase_account_provider_location_state(uuid),atum_private.operator_erase_account_pre_drive_mount(uuid)
 from public,anon,authenticated,service_role,atum_drive_ingress,ledger_service;
-- Dedicated bridge login receives mint through deploy/activation/bridge-login.sql.
-- Revocation is definer/trigger/operator-only, with no Shell caller.
grant execute on function atum.drive_mount_token_verify(text) to atum_drive_ingress;
commit;
