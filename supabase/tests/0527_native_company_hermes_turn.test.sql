begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(18);
\ir fixtures/0467_company_host.seed.sql
create temp table turn_args as
select c.company, cr.room, jsonb_build_object('channelId',c.id,'memberPrincipal',a.member,
  'admissionGeneration',a.generation,'channelGeneration',c.generation,'threadRootEventId','$root') proof
from atum_private.company_channels c
join atum_private.company_channel_rooms cr on (cr.company,cr.channel)=(c.company,c.id)
join atum_private.company_channel_admissions a on (a.company,a.channel)=(c.company,c.id)
where c.id=current_setting('d0.channel')::uuid and a.member=current_setting('d0.member')::uuid;
select ledger._topup(company,3000000000,'disposable S2 turn','0527-company',atum_private.company_ledger_accounts(company)) from turn_args;
insert into atum_private.s2_company_turn_tariffs
select current_setting('d0.agent')::uuid, room, 0 from turn_args;
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
select repeat('a',64),company,current_setting('d0.agent')::uuid,'company',company,'{"settled":0,"raw_highwater":"0"}'::jsonb from turn_args;
create function pg_temp.turn(phase text, event_ref text default '$task', patch jsonb default '{}')
returns jsonb language sql as $$
  select atum.s2_company_turn('d0-company-runtime',room,event_ref,proof||patch,phase) from turn_args
$$;
select throws_ok($$select pg_temp.turn('reserve','$stranger',jsonb_build_object('memberPrincipal',gen_random_uuid()))$$,
 'P0001','matrix_denied','nonmember and never-admitted source cannot reserve');
select ok(not (select atum_private.s2_company_board_turn_current(current_setting('d0.binding')::jsonb,
 jsonb_build_object('room',room,'event','$unknown'),proof) from turn_args),'no receipt denies board effects');
select is(pg_temp.turn('reserve')->>'state','reserved','one real S2 wallet reservation opens');
select is(pg_temp.turn('reserve')->>'state','duplicate','duplicate Matrix source cannot open a second turn');
select throws_ok($$select pg_temp.turn('settle','$unknown')$$,'P0001','matrix_denied','unreserved source cannot settle');
select throws_ok($$select pg_temp.turn('settle',patch=>'{"threadRootEventId":"$different"}')$$,
  'P0001','matrix_denied','changed destination cannot settle');
create temp table settled as select pg_temp.turn('settle') receipt;
select is((select receipt->>'state' from settled),'settled','turn settles');
select is(pg_temp.turn('settle'),(select receipt from settled),'lost settlement acknowledgement returns its original receipt');
select is(atum.agent_runtime_credential_check('d0-company-runtime')->>'audience','company','live bearer projects the company audience');
select is((select atum.host_bridge_lease(r.computer,r.incarnation,
  encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),r.owner,r.agent,r.generation,
  gen_random_uuid(),'acquire')#>>'{binding,audience}'
  from atum_private.agent_runtime r where r.agent=current_setting('d0.agent')::uuid),'company',
  'host lease preserves the exact company audience');
select ok((select exists(select 1 from jsonb_array_elements(atum.agent_runtime_host_snapshot(r.computer,r.incarnation,
  encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'))) row
  where row->>'agent'=r.agent::text and row->>'audience'='company' and row->'company_binding' is not null)
  from atum_private.agent_runtime r where r.agent=current_setting('d0.agent')::uuid),'host discovery carries the company binding');
select is((select count(*) from ledger.operations where kind='settle_usage'),0::bigint,'native turn creates no fixed-tariff charge');
select is((select ledger._balances(company)->>'available' from turn_args),'3000000000','native receipt leaves company balance unchanged');
select ok((select hold is null and funding is null and amount=0 from atum_private.s2_company_turn_receipts where event='$task'),'receipt is identity only');
update atum_private.company_memberships set admission_epoch=admission_epoch+1
  where company=current_setting('d0.company')::uuid and member=current_setting('d0.member')::uuid;
select throws_ok($$select pg_temp.turn('settle')$$,'P0001','matrix_denied','revoked admission blocks disclosure on settlement replay');
select throws_ok($$select pg_temp.turn('reserve','$revoked')$$,'P0001','matrix_denied','revocation prevents new reserve');
select ok(not (select atum_private.s2_company_board_turn_current(current_setting('d0.binding')::jsonb,
 jsonb_build_object('room',room,'event','$task'),proof) from turn_args),'revocation prevents board effects');
delete from atum_private.s2_company_turn_tariffs;
select ok(not (select atum_private.s2_company_board_turn_current(current_setting('d0.binding')::jsonb,
 jsonb_build_object('room',room,'event','$task'),proof) from turn_args),'unenrolled room fails closed');
select * from finish();
rollback;
