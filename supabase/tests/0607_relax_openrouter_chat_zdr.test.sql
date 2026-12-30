\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(11);
\ir fixtures/0465_hermes_chats.seed.sql

create function pg_temp.eligible() returns boolean language sql as $$
 select atum_private.owner_chat_key_policy_attested(current_setting('ch.owner')::uuid) $$;

select ok(not pg_temp.eligible(),'no owner chat key fails closed');
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
 values(repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'owner',current_setting('ch.owner')::uuid,'{}');
select ok(not pg_temp.eligible(),'missing attestation fails closed');
insert into atum_private.chat_key_policy_attestations(key_hash,digest,attested_at,status)
 values(repeat('a',64),'3f1bce8ed543237303cfa3d535296695dd55722d027fb85cccb16255e4af97a9',clock_timestamp(),'ok');
select ok(not pg_temp.eligible(),'legacy strict ZDR digest fails closed');

\set policy_fixture `cat services/gateway/tests/fixtures/native-openrouter-key-policy.json`
update atum_private.chat_key_policy_attestations
 set digest=(:'policy_fixture'::jsonb#>>'{attestation,digest}'),attested_at=clock_timestamp()
 where key_hash=repeat('a',64);
select ok(pg_temp.eligible(),'fresh relaxed policy digest qualifies');
update atum_private.chat_key_policy_attestations set attested_at=clock_timestamp()-interval '5 minutes' where key_hash=repeat('a',64);
select ok(not pg_temp.eligible(),'five-minute-old attestation fails closed');
update atum_private.chat_key_policy_attestations set attested_at=clock_timestamp()+interval '1 minute' where key_hash=repeat('a',64);
select ok(not pg_temp.eligible(),'future attestation fails closed');
update atum_private.chat_key_policy_attestations set attested_at=clock_timestamp(),status='unknown' where key_hash=repeat('a',64);
select ok(not pg_temp.eligible(),'unknown status fails closed');
update atum_private.chat_key_policy_attestations set status='violated' where key_hash=repeat('a',64);
select ok(not pg_temp.eligible(),'violated status fails closed');
update atum_private.chat_key_policy_attestations set status='ok' where key_hash=repeat('a',64);
update atum_private.hermes_usage_keys set state='{"policy_violated":true}' where key_hash=repeat('a',64);
select ok(not pg_temp.eligible(),'key with a policy stop fails closed despite fresh evidence');
update atum_private.hermes_usage_keys set state='{"final":true}' where key_hash=repeat('a',64);
select ok(not pg_temp.eligible(),'final key alone is ineligible');
select ok(not exists(
 select 1 from unnest(array['anon','authenticated','service_role','ledger_service','atum_drive_ingress']) as role_name
 where has_function_privilege(role_name,'atum_private.owner_chat_key_policy_attested(uuid)','EXECUTE')
),'predicate remains private');
select * from finish();
rollback;
