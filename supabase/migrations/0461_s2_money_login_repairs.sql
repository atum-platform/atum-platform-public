-- Review repairs. Payer stops are operator-reset only; no owner/token grant.
begin;
create table atum_private.hermes_payer_stops (
 payer uuid primary key, reason text not null, created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.hermes_payer_stops enable row level security;
revoke all on atum_private.hermes_payer_stops from public,anon,authenticated,service_role;
grant select,insert on atum_private.hermes_payer_stops to service_role;
insert into atum_private.hermes_payer_stops(payer,reason)
 select payer,min(state->>'disable_reason') from atum_private.hermes_usage_keys
 where state->>'disable_reason' in ('tick_loss_over_2_usd','owner_loss_over_10_usd_30d','counter_decreased','provider_limit_drift') group by payer;
alter table atum_private.hermes_usage_keys add column last_polled_at timestamptz, add column last_usage_at timestamptz not null default clock_timestamp(), add column retired_at timestamptz;
update atum_private.hermes_usage_keys set retired_at=clock_timestamp() where (state->>'final')::boolean is true;
alter table atum_private.shell_connection_mints add column created_at timestamptz not null default clock_timestamp();
alter table atum_private.shell_connection_receipts drop constraint shell_connection_receipts_state_check;
alter table atum_private.shell_connection_receipts add check(state in ('pending','completed','failed'));
create or replace function atum.provider_oauth_prepare(p_owner uuid) returns jsonb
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
   refresh_lease_until=clock_timestamp()+interval '5 minutes',refresh_tries=least(3,refresh_tries+1),
   lost_answer_retries=lost_answer_retries+case when r.refresh_attempt is null then 0 else 1 end
   where owner=p_owner and provider='openai_codex';
 insert into atum_private.provider_connection_audit(owner,provider,action,request_id,revision)
 values(p_owner,'openai_codex','refresh_attempt',v_attempt,r.revision);
 return jsonb_build_object('state','refresh','sealed',r.secret_ciphertext,'connectionId',r.connection_id,
   'revision',r.revision,'attempt',v_attempt,'leaseUntil',clock_timestamp()+interval '5 minutes');
end $$;

create or replace function atum.shell_connection_receipt(p_owner uuid,p_key text,p_fingerprint text,p_action text,
 p_retry boolean default false,p_attempt uuid default null,p_sealed text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.shell_connection_receipts; v_kind text:=split_part(p_key,':',1);
begin
 if p_owner is null or split_part(p_key,':',2) is distinct from p_owner::text
 or v_kind not in ('start','poll','connect','disconnect','stop-target','stop-result')
 or length(p_key)>512 or p_fingerprint is null or length(p_fingerprint) not between 1 and 128
 or p_action not in ('claim','finish','release','fail') or p_action is null then
 raise exception 'receipt_invalid' using errcode='22023'; end if;
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 update atum_private.shell_connection_receipts set state='failed' where owner=p_owner and state='pending' and expires_at<=clock_timestamp() and split_part(request_key,':',1) in ('connect','disconnect','poll');
 -- Expired ciphertext is scrubbed, while request identity remains as a tombstone.
 update atum_private.shell_connection_receipts set sealed=null,state='pending'
 where owner=p_owner and split_part(request_key,':',1)='start'
 and expires_at<=clock_timestamp() and sealed is not null;
 select * into r from atum_private.shell_connection_receipts where owner=p_owner and request_key=p_key for update;
 if found then
  if r.fingerprint<>p_fingerprint then return jsonb_build_object('state','conflict'); end if;
  if p_action='claim' then
   if r.expires_at<=clock_timestamp() and v_kind='start' then return jsonb_build_object('state','expired'); end if;
   if r.state='failed' then return jsonb_build_object('state','failed'); end if;
   if r.state='completed' then return jsonb_build_object('state','completed','sealed',r.sealed); end if;
   if p_retry and v_kind='stop-result' then
    update atum_private.shell_connection_receipts set attempt=gen_random_uuid() where owner=p_owner and request_key=p_key returning * into r;
    return jsonb_build_object('state','claimed','attempt',r.attempt);
   end if;
   return jsonb_build_object('state','pending');
  end if;
  if r.state<>'pending' or r.attempt is distinct from p_attempt then return 'false'::jsonb; end if;
  if p_action='fail' then
   update atum_private.shell_connection_receipts set state='failed' where owner=p_owner and request_key=p_key;
   return 'true'::jsonb;
  end if;
  if p_action='release' then
   delete from atum_private.shell_connection_receipts where owner=p_owner and request_key=p_key;
   return 'true'::jsonb;
  end if;
  if p_sealed is null or length(p_sealed)>12000 or p_sealed !~ '^v1\.' then return 'false'::jsonb; end if;
  update atum_private.shell_connection_receipts set state='completed',sealed=p_sealed where owner=p_owner and request_key=p_key;
  return 'true'::jsonb;
 end if;
 if p_action<>'claim' then return 'false'::jsonb; end if;
 -- Lifecycle claims persist across network I/O/crashes. They never time out into a new exchange.
 if v_kind in ('connect','disconnect','poll') and (
  exists(select 1 from atum_private.shell_connection_receipts where owner=p_owner and state='pending'
    and split_part(request_key,':',1) in ('connect','disconnect','poll'))
  or exists(select 1 from atum_private.provider_connections where owner=p_owner and provider='openai_codex'
    and refresh_attempt is not null and refresh_lease_until>clock_timestamp())) then return jsonb_build_object('state','pending'); end if;
 insert into atum_private.shell_connection_receipts(owner,request_key,fingerprint) values(p_owner,p_key,p_fingerprint) returning * into r;
 return jsonb_build_object('state','claimed','attempt',r.attempt);
end $$;

create or replace function atum.shell_connection_mint_claim(p_owner uuid,p_agent uuid,p_computer uuid,p_incarnation uuid,p_generation bigint,p_request uuid)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 if exists(select 1 from atum_private.shell_connection_receipts where owner=p_owner and state='pending'
 and split_part(request_key,':',1) in ('connect','disconnect','poll')) then return false; end if;
 perform atum.agent_runtime_guard(p_owner,p_agent,'hermes',p_generation,p_computer);
 if not exists(select 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and incarnation=p_incarnation) then return false; end if;
 delete from atum_private.shell_connection_mints where created_at < clock_timestamp()-interval '1 day';
 insert into atum_private.shell_connection_mints(owner,agent,computer,incarnation,generation,request_id) values(p_owner,p_agent,p_computer,p_incarnation,p_generation,p_request) on conflict do nothing;
 return found;
end $$;
commit;
