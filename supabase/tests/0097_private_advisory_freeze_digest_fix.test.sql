begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function pg_temp.freeze_user() returns uuid language sql immutable as $$
  select '97000000-0000-4000-8000-000000000001'::uuid;
$$;

insert into auth.users(id,email,created_at,updated_at)
  values(pg_temp.freeze_user(),'private-advisory-freeze@example.test',now(),now());
insert into atum.handles(user_id,handle,display_name)
  values(pg_temp.freeze_user(),'private-advisory-freeze','Private Advisory Freeze');
insert into atum.account_memberships(user_id,status,email_verified)
  values(pg_temp.freeze_user(),'active',true);
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.private_advisory_runtime_settings set enabled=true;
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision)
  values('97000000-0000-4000-8000-000000000002',pg_temp.freeze_user(),'Freeze Advisor','F',true,1);

create temporary table freeze_room(result jsonb);
insert into freeze_room
  select atum.create_private_advisory_conversation(
    pg_temp.freeze_user(),
    'Freeze digest',
    jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id','97000000-0000-4000-8000-000000000002'))),
    '97000000-0000-4000-8000-000000000003');
create function pg_temp.freeze_room() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from freeze_room;
$$;

create temporary table freeze_sent(result jsonb);
insert into freeze_sent
  select atum.desktop_send_private_advisory_message(
    pg_temp.freeze_user(),pg_temp.freeze_room(),'97000000-0000-4000-8000-000000000004',
    'Freeze this provider request','en',null,repeat('a',64),null);
create temporary table freeze_job as
  select * from atum.claim_private_advisory_owner_job(pg_temp.freeze_user(),30);
select is((select status from freeze_job),'running','fixture claims a leased private-advisory job');
select ok((select lease_token from freeze_job) is not null,'fixture captures the original lease token');

create function pg_temp.freeze_payload() returns jsonb language sql immutable as $$
  select jsonb_build_object('request','canonical','sequence',1);
$$;
create function pg_temp.freeze_digest() returns text language sql immutable as $$
  select repeat('b',64);
$$;

select is(
  atum.freeze_private_advisory_turn_request(
    (select id from freeze_job),(select lease_token from freeze_job),pg_temp.freeze_payload(),pg_temp.freeze_digest()),
  pg_temp.freeze_payload(),
  'freeze accepts a leased job request');
select is(
  (select request_digest from atum.private_advisory_turn_jobs where id=(select id from freeze_job)),
  pg_temp.freeze_digest(),
  'freeze stores the supplied request digest');
select is(
  atum.freeze_private_advisory_turn_request(
    (select id from freeze_job),(select lease_token from freeze_job),jsonb_build_object('request','changed','sequence',2),repeat('c',64)),
  pg_temp.freeze_payload(),
  'freeze replay returns the original snapshot');
select is(
  (select request_digest from atum.private_advisory_turn_jobs where id=(select id from freeze_job)),
  pg_temp.freeze_digest(),
  'freeze replay preserves the original digest');

update atum.private_advisory_turn_jobs
  set lease_expires_at=clock_timestamp()-interval '1 second'
  where id=(select id from freeze_job);
create temporary table freeze_released as
  select * from atum.claim_private_advisory_owner_job(pg_temp.freeze_user(),30);
select isnt((select lease_token from freeze_released),(select lease_token from freeze_job),
  'reclaim issues a new lease token');
select is(
  atum.freeze_private_advisory_turn_request(
    (select id from freeze_job),(select lease_token from freeze_job),jsonb_build_object('request','stale'),repeat('d',64)),
  null::jsonb,
  'freeze rejects the stale lease token');
select is(
  (select request_digest from atum.private_advisory_turn_jobs where id=(select id from freeze_job)),
  pg_temp.freeze_digest(),
  'stale freeze attempt preserves the frozen digest');

select * from finish();
rollback;
