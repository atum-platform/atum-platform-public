-- Gateway custody. The executor bridge can authorize a binding but cannot read ciphertext.
begin;
alter table atum_private.hermes_usage_keys add column sealed_key text
 check(sealed_key is null or sealed_key ~ '^v1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]+$');
create function atum.host_model_key_check(p_computer uuid,p_incarnation uuid,p_digest text,
 p_owner uuid,p_agent uuid,p_generation bigint) returns boolean
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb;
begin
 perform pg_advisory_xact_lock_shared(hashtextextended('atum.answering:'||p_agent::text,0));
 r:=atum_private.host_bridge_binding(p_computer,p_incarnation,p_digest,p_owner,p_agent);
 if r->>'desired' is distinct from 'running' or r->>'state' is distinct from 'active'
 or r->>'runtime' is distinct from 'hermes'
 or (r->>'generation')::bigint is distinct from p_generation
 or r->>'computer' is distinct from p_computer::text
 or r->>'incarnation' is distinct from p_incarnation::text
 then raise exception 'runtime_binding_invalid'; end if;
 return true;
end $$;
revoke all on function atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)
 from public,anon,authenticated,ledger_service,atum_drive_ingress;
grant execute on function atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint) to service_role;
-- A finish becomes visible atomically. The gateway loop picks it up in <=15s,
-- and the host pull retries unavailable until sealed enrollment and cap readback.
create function atum_private.hermes_model_key_wake() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.runtime='hermes' and new.state='active' then
  perform pg_notify('hermes_model_key',new.owner::text);
 end if;
 return new;
end $$;
revoke all on function atum_private.hermes_model_key_wake() from public,anon,authenticated,service_role;
create trigger hermes_model_key_wake after insert or update on atum_private.agent_runtime
 for each row execute function atum_private.hermes_model_key_wake();
create table atum_private.hermes_provision_writes (
 payer uuid not null references atum.principals(id), writes integer not null check(writes>0),
 created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.hermes_provision_writes enable row level security;
revoke all on atum_private.hermes_provision_writes from public,anon,authenticated;
grant select,insert on atum_private.hermes_provision_writes to service_role;
create function atum_private.hermes_billing_alert() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 insert into atum_private.host_alerts(agent,owner,code,since)
 select k.agent,k.payer,left(regexp_replace(lower(new.event),'[^a-z0-9_]','_','g'),64),clock_timestamp()
 from atum_private.hermes_usage_keys k join atum_private.agent_runtime r on r.agent=k.agent and r.owner=k.payer
 where k.key_hash=new.key_hash
 on conflict do nothing;
 return new;
end $$;
revoke all on function atum_private.hermes_billing_alert() from public,anon,authenticated,service_role;
create trigger hermes_billing_alert after insert on atum_private.hermes_billing_pages
 for each row execute function atum_private.hermes_billing_alert();
create function atum_private.hermes_provision_notice(p_owner uuid,p_agent uuid,p_resolved boolean)
returns void language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not exists(select 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent
   and runtime='hermes' and state='active') then raise exception 'runtime_binding_invalid'; end if;
 if p_resolved then
  update atum_private.host_alerts set resolved=true,updated_at=clock_timestamp()
   where agent=p_agent and owner=p_owner and code='hermes_provision_failure' and not resolved;
 else
  insert into atum_private.host_alerts(agent,owner,code,since)
   values(p_agent,p_owner,'hermes_provision_failure',date_trunc('day',clock_timestamp()))
   on conflict do nothing;
 end if;
end $$;
revoke all on function atum_private.hermes_provision_notice(uuid,uuid,boolean) from public,anon,authenticated;
grant execute on function atum_private.hermes_provision_notice(uuid,uuid,boolean) to service_role;
commit;
