-- W8 durable owner receipts. Ciphertext custody stays in Shell's existing envelope store.
begin;
create table atum_private.shell_connection_receipts (
 owner uuid not null,
 request_key text not null check(length(request_key) between 8 and 512),
 fingerprint text not null check(length(fingerprint) between 1 and 128),
 attempt uuid not null default gen_random_uuid(),
 state text not null default 'pending' check(state in ('pending','completed')),
 sealed text,
 created_at timestamptz not null default clock_timestamp(),
 expires_at timestamptz not null default clock_timestamp()+interval '15 minutes',
 primary key(owner,request_key),
 check((state='completed')=(sealed is not null))
);
alter table atum_private.shell_connection_receipts enable row level security;
revoke all on atum_private.shell_connection_receipts from public,anon,authenticated,service_role;
create table atum_private.shell_connection_polls (
 owner uuid not null, ticket_hash text not null, interval_seconds integer not null check(interval_seconds between 3 and 60),
 next_poll timestamptz not null, expires_at timestamptz not null,
 primary key(owner,ticket_hash)
);
alter table atum_private.shell_connection_polls enable row level security;
revoke all on atum_private.shell_connection_polls from public,anon,authenticated,service_role;
create table atum_private.shell_connection_mints (
 owner uuid not null, agent uuid not null, computer uuid not null, incarnation uuid not null,
 generation bigint not null, request_id uuid not null, primary key(owner,agent,computer,incarnation,generation,request_id)
);
alter table atum_private.shell_connection_mints enable row level security;
revoke all on atum_private.shell_connection_mints from public,anon,authenticated,service_role;

create function atum.shell_connection_receipt(p_owner uuid,p_key text,p_fingerprint text,p_action text,
 p_retry boolean default false,p_attempt uuid default null,p_sealed text default null) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r atum_private.shell_connection_receipts; v_kind text:=split_part(p_key,':',1);
begin
 if p_owner is null or split_part(p_key,':',2) is distinct from p_owner::text
 or v_kind not in ('start','poll','connect','disconnect','stop-target','stop-result')
 or length(p_key)>512 or p_fingerprint is null or length(p_fingerprint) not between 1 and 128
 or p_action not in ('claim','finish','release') or p_action is null then
 raise exception 'receipt_invalid' using errcode='22023'; end if;
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 -- Expired ciphertext is scrubbed, while request identity remains as a tombstone.
 update atum_private.shell_connection_receipts set sealed=null,state='pending'
 where owner=p_owner and split_part(request_key,':',1)='start'
 and expires_at<=clock_timestamp() and sealed is not null;
 select * into r from atum_private.shell_connection_receipts where owner=p_owner and request_key=p_key for update;
 if found then
  if r.fingerprint<>p_fingerprint then return jsonb_build_object('state','conflict'); end if;
  if p_action='claim' then
   if r.expires_at<=clock_timestamp() and v_kind='start' then return jsonb_build_object('state','expired'); end if;
   if r.state='completed' then return jsonb_build_object('state','completed','sealed',r.sealed); end if;
   if p_retry and v_kind='stop-result' then
    update atum_private.shell_connection_receipts set attempt=gen_random_uuid() where owner=p_owner and request_key=p_key returning * into r;
    return jsonb_build_object('state','claimed','attempt',r.attempt);
   end if;
   return jsonb_build_object('state','pending');
  end if;
  if r.state<>'pending' or r.attempt is distinct from p_attempt then return 'false'::jsonb; end if;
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

create function atum.shell_connection_status(p_owner uuid) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 return coalesce((select case when state='connected' then
 jsonb_build_object('state',case when oauth_health='ready' then 'connected' else oauth_health end,
 'connection_id',connection_id,'revision',revision) else jsonb_build_object('state','disconnected') end
 from atum_private.provider_connections where owner=p_owner and provider='openai_codex'),jsonb_build_object('state','disconnected'));
end $$;

create function atum.shell_connection_oauth(p_name text,p_input jsonb,p_key text default null,p_attempt uuid default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare v_owner uuid:=(p_input->>'p_owner')::uuid; v_result jsonb;
begin
 if v_owner is null then raise exception 'receipt_invalid' using errcode='22023'; end if;
 if not atum_private.cloud_owner_serial(v_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||v_owner::text,0));
 if exists(select 1 from atum_private.shell_connection_receipts where owner=v_owner and state='pending'
 and split_part(request_key,':',1) in ('connect','disconnect','poll')
 and (request_key is distinct from p_key or attempt is distinct from p_attempt)) then
 raise exception 'connection_busy' using errcode='55000'; end if;
 if p_name in ('provider_oauth_connect','provider_oauth_disconnect') and not exists(
 select 1 from atum_private.shell_connection_receipts where owner=v_owner and request_key=p_key
 and attempt=p_attempt and state='pending' and split_part(request_key,':',1) in ('connect','disconnect','poll')) then
 raise exception 'connection_busy' using errcode='55000'; end if;
 case p_name
 when 'provider_oauth_connect' then return to_jsonb(atum.provider_oauth_connect(v_owner,p_input->>'p_sealed',
 (p_input->>'p_key_version')::integer,(p_input->>'p_expiry')::timestamptz,(p_input->>'p_lifetime')::integer));
 when 'provider_oauth_disconnect' then perform atum.provider_oauth_disconnect(v_owner); return 'null'::jsonb;
 when 'provider_oauth_prepare' then return atum.provider_oauth_prepare(v_owner);
 when 'provider_oauth_finish' then return to_jsonb(atum.provider_oauth_finish(v_owner,(p_input->>'p_connection')::uuid,
 (p_input->>'p_attempt')::uuid,p_input->>'p_outcome',p_input->>'p_sealed',
 (p_input->>'p_expiry')::timestamptz,(p_input->>'p_lifetime')::integer));
 else raise exception 'receipt_invalid' using errcode='22023'; end case;
end $$;

create function atum.shell_connection_poll(p_owner uuid,p_hash text,p_interval integer default null) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 if p_hash is null or p_hash !~ '^[a-f0-9]{64}$' then return false; end if;
 if p_interval is not null then
 insert into atum_private.shell_connection_polls values(p_owner,p_hash,p_interval,clock_timestamp()+make_interval(secs=>p_interval),clock_timestamp()+interval '15 minutes')
 on conflict(owner,ticket_hash) do nothing;
 return true;
 end if;
 update atum_private.shell_connection_polls set next_poll=clock_timestamp()+make_interval(secs=>interval_seconds)
 where owner=p_owner and ticket_hash=p_hash and next_poll<=clock_timestamp() and expires_at>clock_timestamp();
 return found;
end $$;
create function atum.shell_connection_mint_claim(p_owner uuid,p_agent uuid,p_computer uuid,p_incarnation uuid,p_generation bigint,p_request uuid)
returns boolean language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not atum_private.cloud_owner_serial(p_owner) then raise exception 'matrix_denied'; end if;
 perform pg_advisory_xact_lock(hashtextextended('shell-connection:'||p_owner::text,0));
 if exists(select 1 from atum_private.shell_connection_receipts where owner=p_owner and state='pending'
 and split_part(request_key,':',1) in ('connect','disconnect','poll')) then return false; end if;
 perform atum.agent_runtime_guard(p_owner,p_agent,'hermes',p_generation,p_computer);
 if not exists(select 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and incarnation=p_incarnation) then return false; end if;
 insert into atum_private.shell_connection_mints values(p_owner,p_agent,p_computer,p_incarnation,p_generation,p_request) on conflict do nothing;
 return found;
end $$;
revoke all on function atum.shell_connection_receipt(uuid,text,text,text,boolean,uuid,text),
 atum.shell_connection_status(uuid),atum.shell_connection_oauth(text,jsonb,text,uuid),
 atum.shell_connection_poll(uuid,text,integer),atum.shell_connection_mint_claim(uuid,uuid,uuid,uuid,bigint,uuid) from public,anon,authenticated;
grant execute on function atum.shell_connection_receipt(uuid,text,text,text,boolean,uuid,text),
 atum.shell_connection_status(uuid),atum.shell_connection_oauth(text,jsonb,text,uuid),
 atum.shell_connection_poll(uuid,text,integer),atum.shell_connection_mint_claim(uuid,uuid,uuid,uuid,bigint,uuid) to service_role;
commit;
