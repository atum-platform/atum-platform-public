\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
create extension if not exists pgrowlocks with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0662 skips the scoped key row write only when every persisted value already
-- matches. Authority, locking, conflicts and the reply stay those of 0595.
select is((select md5(prosrc) from pg_proc
  where oid='atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer)'::regprocedure),
  '43694386b5ef4b19f5fe661289be49f8','installed publisher is the 0662 body');
select ok(not has_function_privilege('service_role','atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer)','execute')
  and not has_function_privilege('authenticated','atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer)','execute')
  and not has_function_privilege('anon','atum_private.native_mac_publish_key(uuid,uuid,text,text,uuid,integer)','execute')
  and has_function_privilege('service_role','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','execute')
  and not has_function_privilege('authenticated','atum.host_native_mac_publish_key(uuid,uuid,text,uuid,uuid,bigint,text,text,uuid,integer)','execute'),
  'grants are unchanged: private publisher closed, only the wrapper is callable');

select set_config('k.owner',atum.matrix_resolve_principal('https://noop0662.invalid','NOOP0662-OWNER')->>'principal',true);
select set_config('k.agent',atum.matrix_assign_agent(current_setting('k.owner')::uuid,
  'https://noop0662.invalid','noop0662','@noop0662:noop0662.invalid')::text,true);
create function pg_temp.owner() returns uuid language sql as $$ select current_setting('k.owner')::uuid $$;
create function pg_temp.agent() returns uuid language sql as $$ select current_setting('k.agent')::uuid $$;
create function pg_temp.host() returns uuid language sql as $$ select '06620000-0000-4000-8000-000000000101'::uuid $$;
create function pg_temp.inc() returns uuid language sql as $$ select '06620000-0000-4000-8000-000000000102'::uuid $$;
create function pg_temp.device(n integer) returns uuid language sql
as $$ select ('06620000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid $$;
create function pg_temp.key(n integer) returns text language sql as $$
  select 'ssh-ed25519 '||encode(decode('0000000b7373682d6564323535313900000020'||repeat(lpad(to_hex(n),2,'0'),32),'hex'),'base64')
$$;

insert into atum_private.cloud_controllers(id,capacity) values(pg_temp.device(111),10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
  values(pg_temp.device(112),pg_temp.owner(),pg_temp.agent(),'noop0662',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
  values(pg_temp.owner(),pg_temp.agent(),'cloud',pg_temp.device(112),pg_temp.device(111),gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
  values(pg_temp.agent(),pg_temp.owner(),'hermes',7,pg_temp.host(),pg_temp.inc(),'hermes:test-0662','/agents/noop0662','opaque');
select atum.agent_runtime_host_register(pg_temp.host(),pg_temp.inc(),repeat('a',64));

-- Four eligible Macs, so each concurrent withdrawal below owns its own device.
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
 identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
 matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,
 ssh_host,ssh_user,ssh_host_key,ssh_epoch,ssh_state,ssh_updated_at)
select pg_temp.device(n),pg_temp.owner(),'Mac '||n,'26.6.2',
  k,atum_private.key_id(k),k,atum_private.key_id(k),'@noop0662:noop0662.invalid','MAC'||n,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['fixture'],'active',
  'mac-'||repeat(n::text,32)||'.atumplatform.com','NM',pg_temp.key(n),1,'active',now()
from generate_series(1,4) n
cross join lateral (select set_byte(atum_private.p256_spki(
 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEn7MS_Ta1NcBesRiLAERvMa8mF_C4HIXDTWMQNKoAG53QotMH0l6fM9PMoM3sLL9Fss8ZWenswDiW5Fod98NpNg'),90,n+60) k) keys;
insert into atum_private.mac_routes(device,owner,label,tunnel_id,dns_id,state)
select pg_temp.device(n),pg_temp.owner(),repeat(n::text,32),gen_random_uuid(),repeat(n::text,32),'prepared'
from generate_series(1,4) n;

create function pg_temp.publish(device integer,key integer,purpose text default 'shell',epoch integer default 1,
  generation bigint default 7) returns jsonb language sql as $$
  select atum.host_native_mac_publish_key(pg_temp.host(),pg_temp.inc(),repeat('a',64),
    pg_temp.owner(),pg_temp.agent(),generation,pg_temp.key(key),purpose,pg_temp.device(device),epoch)
$$;
-- Positional parameters: a bare name would resolve to the column first.
create function pg_temp.row(integer) returns atum_private.device_ssh_agent_keys language sql as $$
  select k from atum_private.device_ssh_agent_keys k where k.owner=pg_temp.owner() and k.agent=pg_temp.agent()
    and k.purpose='shell' and k.device_service_id=pg_temp.device($1) and k.enrollment_epoch=1
$$;
-- Tuple version identity. xmax is excluded: a row lock legitimately sets it.
create function pg_temp.identity(integer) returns text language sql as $$
  select k.ctid::text||'/'||k.xmin::text from atum_private.device_ssh_agent_keys k
  where k.owner=pg_temp.owner() and k.agent=pg_temp.agent() and k.purpose='shell'
    and k.device_service_id=pg_temp.device($1) and k.enrollment_epoch=1
$$;
create function pg_temp.reply(k atum_private.device_ssh_agent_keys) returns jsonb language sql as $$
  select jsonb_build_object('agentId',k.agent,'publicKey',k.public_key,'updatedAt',floor(extract(epoch from k.updated_at)*1000))
$$;
create function pg_temp.updates() returns bigint language sql as $$
  select pg_stat_get_xact_tuples_updated('atum_private.device_ssh_agent_keys'::regclass)
$$;
create function pg_temp.row_lock(device integer) returns text[] language sql as $$
  select l.modes from pgrowlocks('atum_private.device_ssh_agent_keys') l
    join atum_private.device_ssh_agent_keys k on k.ctid=l.locked_row
    where k.agent=pg_temp.agent() and k.device_service_id=pg_temp.device(device)
$$;

-- First publication inserts through the narrow service role.
set local role service_role;
select pg_temp.publish(1,10) as first_reply \gset
reset role;
select is(:'first_reply'::jsonb,pg_temp.reply(pg_temp.row(1)),'first publication inserts and replies with the stored row');
select is(pg_temp.row_lock(1),null::text[],'the fresh insert carries no separate row lock yet');
select pg_temp.identity(1) as first_identity, pg_temp.row(1) as first_row, pg_temp.updates() as updates_0 \gset

-- Identical republication: no tuple version, timestamp or statistics change.
set local role service_role;
select pg_temp.publish(1,10) as noop_reply \gset
reset role;
select is(:'noop_reply'::jsonb,:'first_reply'::jsonb,'identical republication returns the byte-identical reply');
select is(pg_temp.identity(1),:'first_identity','identical republication keeps the same tuple version (ctid, xmin)');
select is(pg_temp.row(1),:'first_row'::atum_private.device_ssh_agent_keys,'every persisted column, including updated_at, is unchanged');
select is(pg_temp.updates()-:updates_0,0::bigint,'identical republication records zero row updates');
select is(pg_temp.row_lock(1),array['For Update'],'the skipped conflict row is still locked through the reply');
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=pg_temp.agent()),1::bigint,
  'identical republication adds no row');

-- A different persisted value is a real write with 0595's timestamp rules.
update atum_private.device_ssh_agent_keys set computer=gen_random_uuid()
  where agent=pg_temp.agent() and device_service_id=pg_temp.device(1);
select pg_temp.updates() as updates_1 \gset
select is(pg_temp.publish(1,10),:'first_reply'::jsonb,'stale computer is rewritten; same key keeps the reply and updated_at');
select is((pg_temp.row(1)).computer,pg_temp.host(),'stale computer is replaced by the locked runtime binding');
select is(pg_temp.updates()-:updates_1,1::bigint,'stale computer records exactly one row update');
update atum_private.device_ssh_agent_keys set incarnation=null
  where agent=pg_temp.agent() and device_service_id=pg_temp.device(1);
select pg_temp.updates() as updates_2 \gset
select is(pg_temp.publish(1,10),:'first_reply'::jsonb,'null incarnation is a difference, not an equality');
select is((pg_temp.row(1)).incarnation,pg_temp.inc(),'missing incarnation is restored from the runtime binding');
select is(pg_temp.updates()-:updates_2,1::bigint,'null incarnation records exactly one row update');
select is(pg_temp.row(1),:'first_row'::atum_private.device_ssh_agent_keys,'restored row equals the original row');

select pg_temp.identity(1) as before_key, pg_temp.updates() as updates_3 \gset
select pg_temp.publish(1,20) as rotated_reply \gset
select is(:'rotated_reply'::jsonb->>'publicKey',pg_temp.key(20),'a new key replaces the stored key');
select ok((pg_temp.row(1)).updated_at>(:'first_row'::atum_private.device_ssh_agent_keys).updated_at,
  'a new key advances updated_at');
select is(:'rotated_reply'::jsonb,pg_temp.reply(pg_temp.row(1)),'the rotated reply is read from the written row');
select isnt(pg_temp.identity(1),:'before_key','a new key writes a new tuple version');
select is(pg_temp.updates()-:updates_3,1::bigint,'a new key records exactly one row update');

-- Authority still runs before any skip; conflicts keep their reply.
select throws_ok($$select pg_temp.publish(1,20,'shell',2)$$,'P0001','matrix_denied','stale epoch is denied before the skip');
select throws_ok($$select pg_temp.publish(1,20,'shell',1,6)$$,'P0001','runtime_binding_invalid','stale generation is denied before the skip');
select throws_ok($$select pg_temp.publish(1,20,'bogus')$$,'P0001','matrix_invalid','invalid purpose is denied before the skip');
select throws_ok($$select pg_temp.publish(2,20)$$,'PT409','matrix_conflict','an owner key reused on another Mac still conflicts');
select throws_ok($$select pg_temp.publish(1,20,'relay')$$,'PT409','matrix_conflict','an owner key reused for another purpose still conflicts');
select lives_ok($$select pg_temp.publish(2,30)$$,'Mac 2 accepts an independent key');
select throws_ok($$select pg_temp.publish(1,30)$$,'PT409','matrix_conflict','rotating onto a key held by another row still conflicts');
select is(pg_temp.reply(pg_temp.row(1)),:'rotated_reply'::jsonb,'the conflicting rotation leaves the stored row unchanged');

savepoint withdrawals;
update atum_private.device_services set ssh_state='revoked' where device_service_id=pg_temp.device(1);
select ok(pg_temp.row(1) is null,'revocation still withdraws the published key');
select throws_ok($$select pg_temp.publish(1,20)$$,'P0001','matrix_denied','a revoked route cannot republish the identical key');
rollback to withdrawals;
update atum_private.device_services set ssh_host='mac-'||repeat('9',32)||'.atumplatform.com' where device_service_id=pg_temp.device(1);
select ok(pg_temp.row(1) is null,'an SSH host change still withdraws the published key');
rollback to withdrawals;
update atum_private.agent_runtime set incarnation=gen_random_uuid() where agent=pg_temp.agent();
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=pg_temp.agent()),0::bigint,
  'a runtime move still withdraws every key for the agent');
rollback to withdrawals;
select throws_ok($$select atum_private.native_mac_publish_key(gen_random_uuid(),pg_temp.agent(),pg_temp.key(20),'shell',pg_temp.device(1),1)$$,
  'P0001','matrix_denied','another owner cannot republish the identical key');
release savepoint withdrawals;
select is(pg_temp.publish(1,20),:'rotated_reply'::jsonb,'the identical republication after the checks still matches');

-- Separate native backends, opt-in for a disposable cluster: this section commits its fixture.
\getenv native_key_race ATUM_NATIVE_KEY_NOOP_RACE
\if :{?native_key_race}
\if :native_key_race
create extension if not exists dblink with schema extensions;
select current_setting('k.owner') as k_owner, current_setting('k.agent') as k_agent \gset
select format('host=127.0.0.1 port=%s dbname=%L user=%L options=%L',
  inet_server_port(),current_database(),current_user,'-c statement_timeout=12000') as race_conn \gset
select pg_temp.publish(3,40), pg_temp.publish(4,50);
commit;
begin;
set local search_path=public,extensions;
select set_config('k.owner',:'k_owner',true), set_config('k.agent',:'k_agent',true);
create function pg_temp.call(device integer,key integer) returns text language sql as $$
  select format('select atum.host_native_mac_publish_key(%L,%L,%L,%L,%L,7,%L,%L,%L,1)',pg_temp.host(),pg_temp.inc(),repeat('a',64),
    pg_temp.owner(),pg_temp.agent(),pg_temp.key(key),'shell',pg_temp.device(device))
$$;
create function pg_temp.blocked(waiter text,holder text) returns boolean language plpgsql as $$
declare deadline timestamptz:=clock_timestamp()+interval '5 seconds';
begin
  loop
    perform pg_stat_clear_snapshot();
    if exists(select from pg_stat_activity a join pg_stat_activity b on b.pid=any(pg_blocking_pids(a.pid))
      where a.application_name=waiter and b.application_name=holder) then return true; end if;
    if clock_timestamp()>deadline then return false; end if;
    perform pg_sleep(0.02);
  end loop;
end $$;
-- The holder runs its statement in an open transaction; the waiter is sent
-- asynchronously, must block on the holder, and is released by its commit.
create function pg_temp.race(holder_sql text,waiter_sql text) returns jsonb language plpgsql as $$
declare v_holder jsonb; v_blocked boolean;
begin
  perform dblink_exec('race_holder','begin');
  select r into v_holder from dblink('race_holder',holder_sql) t(r jsonb);
  perform dblink_send_query('race_waiter',waiter_sql);
  v_blocked:=pg_temp.blocked('atum_0662_waiter','atum_0662_holder');
  perform dblink_exec('race_holder','commit');
  return jsonb_build_object('holder',v_holder,'blocked',v_blocked);
end $$;
-- Rows come back as text; a command returns its status tag; an error returns no row.
create function pg_temp.drain() returns text language plpgsql as $$
declare v text;
begin
  select r into v from dblink_get_result('race_waiter',false) t(r text);
  perform 1 from dblink_get_result('race_waiter',false) t(r text);
  return coalesce(v,'');
end $$;
select dblink_connect('race_holder',:'race_conn'||' application_name=atum_0662_holder');
select dblink_connect('race_waiter',:'race_conn'||' application_name=atum_0662_waiter');

-- Identical republication over a committed row holds its row lock until commit.
select pg_temp.identity(1) as committed_identity, pg_temp.reply(pg_temp.row(1)) as committed_reply \gset
select pg_temp.race(pg_temp.call(1,20),pg_temp.call(1,20)) as same_key_race \gset
select is(:'same_key_race'::jsonb->'holder',:'committed_reply'::jsonb,'committed row: identical republication replies unchanged');
select ok((:'same_key_race'::jsonb->>'blocked')::boolean,'a concurrent same-key publisher waits on the skipped row lock');
select is(pg_temp.drain()::jsonb,:'committed_reply'::jsonb,'the waiting same-key publisher gets the same reply');
select is(pg_temp.identity(1),:'committed_identity','neither committed identical republication wrote a tuple version');

select pg_temp.race(pg_temp.call(1,20),format('delete from atum_private.device_ssh_agent_keys where device_service_id=%L',
  pg_temp.device(2))) as delete_probe \gset
select pg_temp.drain() as delete_probe_status \gset
select is(:'delete_probe_status'::text,'DELETE 1','another Mac key withdrawal proceeds');
select ok(not (:'delete_probe'::jsonb->>'blocked')::boolean,'the skipped row lock covers only the published row');

select pg_temp.race(pg_temp.call(1,20),pg_temp.call(1,21)) as key_race \gset
select ok((:'key_race'::jsonb->>'blocked')::boolean,'a concurrent key rotation waits on the skipped row lock');
select is(pg_temp.drain()::jsonb->>'publicKey',pg_temp.key(21),'the waiting rotation then writes its new key');
select isnt(pg_temp.identity(1),:'committed_identity','the committed rotation wrote a new tuple version');

select pg_temp.race(pg_temp.call(3,40),format('update atum_private.device_services set enrollment_epoch=2,ssh_epoch=2 where device_service_id=%L',
  pg_temp.device(3))) as epoch_race \gset
select ok((:'epoch_race'::jsonb->>'blocked')::boolean,'a concurrent epoch rotation waits on the identical republication');
select is(pg_temp.drain(),'UPDATE 1','the epoch rotation commits after it');
select is((select count(*) from atum_private.device_ssh_agent_keys where device_service_id=pg_temp.device(3)),0::bigint,
  'the epoch rotation then withdraws the republished key');

select pg_temp.race(pg_temp.call(4,50),format('update atum_private.device_services set ssh_state=%L where device_service_id=%L',
  'revoked',pg_temp.device(4))) as revoke_race \gset
select ok((:'revoke_race'::jsonb->>'blocked')::boolean,'a concurrent revocation waits on the identical republication');
select is(pg_temp.drain(),'UPDATE 1','the revocation commits after it');
select is((select count(*) from atum_private.device_ssh_agent_keys where device_service_id=pg_temp.device(4)),0::bigint,
  'the revocation then withdraws the republished key');

-- Repeatable read: a skipped write must not answer from an older snapshot.
select dblink_exec('race_holder','begin isolation level repeatable read');
select r from dblink('race_holder','select 1') t(r int);
select is((select r->>'publicKey' from dblink('race_waiter',pg_temp.call(1,22)) t(r jsonb)),pg_temp.key(22),'a rotation commits after the repeatable-read snapshot');
select dblink_send_query('race_holder',pg_temp.call(1,22));
select is((select count(*) from dblink_get_result('race_holder',false) t(r jsonb)),0::bigint,
  'repeatable read: an identical republication over a row committed after the snapshot returns no reply');
select matches(dblink_error_message('race_holder'),'could not serialize access due to concurrent update',
  'repeatable read: it keeps the concurrent-update serialization failure');
select count(*) from dblink_get_result('race_holder',false) t(r jsonb);
select dblink_exec('race_holder','rollback');
select dblink_exec('race_holder','begin isolation level repeatable read');
select is((select r from dblink('race_holder',pg_temp.call(1,22)) t(r jsonb)),pg_temp.reply(pg_temp.row(1)),
  'repeatable read: identical republication of a visible row replies from that row');
select dblink_exec('race_holder','commit');

select pg_temp.race(pg_temp.call(1,22),format('update atum_private.agent_runtime set incarnation=gen_random_uuid() where agent=%L',
  pg_temp.agent())) as move_race \gset
select ok((:'move_race'::jsonb->>'blocked')::boolean,'a concurrent runtime move waits on the identical republication');
select is(pg_temp.drain(),'UPDATE 1','the runtime move commits after it');
select is((select count(*) from atum_private.device_ssh_agent_keys where agent=pg_temp.agent()),0::bigint,
  'the runtime move then withdraws every republished key');
select dblink_disconnect('race_holder'),dblink_disconnect('race_waiter');
\endif
\endif

select * from finish();
rollback;
