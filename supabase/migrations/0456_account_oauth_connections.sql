-- G13: extend the account connection, never create a second secret store.
-- Revises 0335 custody: owner processes may receive BYOK at start and borrowed access tokens.
-- Refresh tokens remain Shell-only. ChatGPT falls back to the managed model on expiry.
-- Disconnect is local; copied access tokens live until expiry, BYOK until provider rotation.
alter table atum_private.provider_connections drop constraint provider_connections_provider_check;
alter table atum_private.provider_connections add constraint provider_connections_provider_check check(provider in ('opencode_go','openai_codex'));
alter table atum_private.provider_connection_audit drop constraint provider_connection_audit_provider_check;
alter table atum_private.provider_connection_audit add constraint provider_connection_audit_provider_check check(provider in ('opencode_go','openai_codex'));
alter table atum_private.provider_connection_audit drop constraint provider_connection_audit_action_check;
alter table atum_private.provider_connection_audit add constraint provider_connection_audit_action_check
 check(action in ('connect','revoke','erase','edge_refused','refresh_attempt','refresh_success','refresh_retry','refresh_ambiguous','refresh_reconnect'));
alter table atum_private.provider_connections
  add column connection_id uuid not null default gen_random_uuid(),
  add column token_expires_at timestamptz,
  add column token_lifetime_seconds integer check(token_lifetime_seconds > 0),
  add column oauth_health text not null default 'ready' check(oauth_health in ('ready','degraded','reconnect')),
  add column refresh_attempt uuid,
  add column refresh_started_at timestamptz,
  add column refresh_lease_until timestamptz,
  add column refresh_tries integer not null default 0 check(refresh_tries between 0 and 3),
  add column lost_answer_retries integer not null default 0 check(lost_answer_retries between 0 and 1);
create table atum_private.provider_connection_policy (
  provider text primary key,
  terms text not null check(terms in ('allowed','not_allowed','unchecked')),
  google_data text not null check(google_data in ('allowed','not_allowed','unchecked')),
  source text, checked_on date
);
insert into atum_private.provider_connection_policy values
 ('openai_codex','allowed','unchecked','Owner accepted cloud business risk; Google review pending',date '2026-11-12'),
 ('opencode_go','unchecked','unchecked',null,null);
alter table atum_private.provider_connection_policy enable row level security;
revoke all on atum_private.provider_connection_policy from public,anon,authenticated,service_role;

-- Called only by Shell after authenticated owner sign-in, with an already sealed token set.
create function atum.provider_oauth_connect(p_owner uuid,p_sealed text,p_key_version integer,
 p_expiry timestamptz,p_lifetime integer) returns uuid
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_id uuid := gen_random_uuid();
begin
 if p_expiry is null or p_lifetime is null or p_expiry <= clock_timestamp() or p_lifetime <= 0 then raise exception 'invalid expiry'; end if;
 insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at,
   connection_id,token_expires_at,token_lifetime_seconds)
 values(p_owner,'openai_codex',1,'connected',p_sealed,p_key_version,clock_timestamp(),v_id,p_expiry,p_lifetime)
 on conflict(owner,provider) do update set revision=atum_private.provider_connections.revision+1,
   state='connected',secret_ciphertext=p_sealed,key_version=p_key_version,connected_at=clock_timestamp(),revoked_at=null,
   connection_id=v_id,token_expires_at=p_expiry,token_lifetime_seconds=p_lifetime,oauth_health='ready',
   refresh_attempt=null,refresh_started_at=null,refresh_lease_until=null,refresh_tries=0,lost_answer_retries=0;
 insert into atum_private.provider_connection_audit(owner,provider,action) values(p_owner,'openai_codex','connect');
 return v_id;
end $$;

-- RPC transaction commits this claim BEFORE Shell makes any upstream request. The active lease
-- owns the row across the network gap; every completion is fenced by attempt and connection ID.
create function atum.provider_oauth_prepare(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.provider_connections; v_attempt uuid;
begin
 select * into r from atum_private.provider_connections where owner=p_owner and provider='openai_codex' for update;
 if not found or r.state <> 'connected' then return jsonb_build_object('state','disconnected'); end if;
 if r.oauth_health='reconnect' then return jsonb_build_object('state','reconnect'); end if;
 if r.refresh_lease_until > clock_timestamp() then
   if r.token_expires_at > clock_timestamp() then
     return jsonb_build_object('state','cached','sealed',r.secret_ciphertext,'connectionId',r.connection_id,
       'revision',r.revision,'expiresAt',r.token_expires_at,'lifetimeSeconds',r.token_lifetime_seconds);
   end if;
   return jsonb_build_object('state','busy');
 end if;
 -- Known 429s never consume the ambiguous/lost-answer replay budget.
 if r.refresh_attempt is null and r.refresh_tries >= 3 then
   update atum_private.provider_connections set refresh_tries=0,oauth_health='ready'
     where owner=p_owner and provider='openai_codex';
   r.refresh_tries := 0;
 end if;
 if r.refresh_attempt is null and r.token_expires_at-clock_timestamp() > make_interval(secs=>greatest(600,r.token_lifetime_seconds*.2)) then
   return jsonb_build_object('state','cached','sealed',r.secret_ciphertext,'connectionId',r.connection_id,
     'revision',r.revision,'expiresAt',r.token_expires_at,'lifetimeSeconds',r.token_lifetime_seconds); end if;
 if r.refresh_attempt is not null and r.lost_answer_retries >= 1 then
   update atum_private.provider_connections set oauth_health=case when r.refresh_attempt is null then 'degraded' else 'reconnect' end where owner=p_owner and provider='openai_codex';
   insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
   values(p_owner,'openai_codex','refresh_reconnect',r.refresh_attempt,r.revision);
   return jsonb_build_object('state','reconnect');
 end if;
 v_attempt := gen_random_uuid();
 update atum_private.provider_connections set refresh_attempt=v_attempt,refresh_started_at=clock_timestamp(),
   refresh_lease_until=clock_timestamp()+interval '5 minutes',refresh_tries=refresh_tries+1,
   lost_answer_retries=lost_answer_retries+case when r.refresh_attempt is null then 0 else 1 end
   where owner=p_owner and provider='openai_codex';
 insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
 values(p_owner,'openai_codex','refresh_attempt',v_attempt,r.revision);
 return jsonb_build_object('state','refresh','sealed',r.secret_ciphertext,'connectionId',r.connection_id,
   'revision',r.revision,'attempt',v_attempt,'leaseUntil',clock_timestamp()+interval '5 minutes');
end $$;

create function atum.provider_oauth_finish(p_owner uuid,p_connection uuid,p_attempt uuid,p_outcome text,
 p_sealed text default null,p_expiry timestamptz default null,p_lifetime integer default null) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.provider_connections;
begin
 select * into r from atum_private.provider_connections where owner=p_owner and provider='openai_codex' for update;
 if p_attempt is null or not found or r.state <> 'connected' or r.connection_id <> p_connection or r.refresh_attempt is distinct from p_attempt then return false; end if;
 if p_outcome='success' then
   if p_sealed is null or p_expiry <= clock_timestamp() or p_lifetime <= 0 or p_expiry is null or p_lifetime is null then raise exception 'invalid token'; end if;
   update atum_private.provider_connections set secret_ciphertext=p_sealed,revision=revision+1,
    token_expires_at=p_expiry,token_lifetime_seconds=p_lifetime,refresh_attempt=null,refresh_started_at=null,
    refresh_lease_until=null,refresh_tries=0,lost_answer_retries=0,oauth_health='ready' where owner=p_owner and provider='openai_codex';
 elsif p_outcome='retry' then
   update atum_private.provider_connections set refresh_attempt=null,refresh_lease_until=clock_timestamp()+make_interval(secs=>30*r.refresh_tries),oauth_health='degraded' where owner=p_owner and provider='openai_codex';
 elsif p_outcome='reconnect' then
   update atum_private.provider_connections set oauth_health='reconnect',refresh_lease_until=null where owner=p_owner and provider='openai_codex';
 elsif p_outcome <> 'ambiguous' then raise exception 'invalid outcome'; end if;
 insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
 values(p_owner,'openai_codex','refresh_'||p_outcome,p_attempt,r.revision);
 return true;
end $$;

create function atum.provider_oauth_disconnect(p_owner uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,
   connected_at=null,revoked_at=clock_timestamp(),revision=revision+1,refresh_attempt=null,refresh_lease_until=null
   where owner=p_owner and provider='openai_codex';
 insert into atum_private.provider_connection_audit(owner,provider,action) values(p_owner,'openai_codex','revoke');
end $$;
revoke all on function atum.provider_oauth_connect(uuid,text,integer,timestamptz,integer),atum.provider_oauth_prepare(uuid),
 atum.provider_oauth_finish(uuid,uuid,uuid,text,text,timestamptz,integer),atum.provider_oauth_disconnect(uuid) from public,anon,authenticated;
grant execute on function atum.provider_oauth_connect(uuid,text,integer,timestamptz,integer),atum.provider_oauth_prepare(uuid),
 atum.provider_oauth_finish(uuid,uuid,uuid,text,text,timestamptz,integer),atum.provider_oauth_disconnect(uuid) to service_role;
