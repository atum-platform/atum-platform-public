-- 0558 personal contact invitations: authority, budgets, acceptance and at-most-once delivery.
-- Every call runs as service_role, the role the Shell uses in production.
begin;
select plan(25);

insert into atum.principals(id,kind) values
  ('a5500000-0000-4000-8000-000000000001','human'),
  ('a5500000-0000-4000-8000-000000000002','human'),
  ('a5500000-0000-4000-8000-000000000003','human');
insert into atum.principal_identities(issuer,subject,principal) values
  ('https://auth.test/','inviter0558','a5500000-0000-4000-8000-000000000001');
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user) values
  ('a5500000-0000-4000-8000-000000000001','https://auth.test/','inviter0558','@user-inviter:atum.test');

create temporary table t0558(name text primary key, value jsonb) on commit drop;
grant all on t0558 to service_role;

select ok(not has_function_privilege('anon','atum.contact_invitation_create(uuid,uuid,bytea,integer,text,bytea,bytea,text)','execute')
  and not has_function_privilege('authenticated','atum.contact_invitation_accept(uuid,text)','execute')
  and not has_function_privilege('authenticated','atum.contact_invitation_deliver_claim(uuid,integer)','execute'),
  'only service_role may call the contact invitation functions');
select ok(not has_table_privilege('service_role','atum_private.contact_invitations','select')
  and not has_table_privilege('service_role','atum_private.contact_invitation_outbox','select'),
  'the ledger and outbox are private to the functions');

set local role service_role;

insert into t0558 select 'first', atum.contact_invitation_create('a5500000-0000-4000-8000-000000000001',
  'b5500000-0000-4000-8000-000000000001', decode(repeat('11',32),'hex'), 1, repeat('a',64),
  '\x01aa'::bytea, '\x01bb'::bytea, 'en');
select is((select value->>'state' from t0558 where name='first'), 'queued', 'an unknown address is invited');
select is((select (value->>'replayed')::boolean from t0558 where name='first'), false, 'the first request is not a replay');

select is(atum.contact_invitation_create('a5500000-0000-4000-8000-000000000001',
  'b5500000-0000-4000-8000-000000000001', decode(repeat('11',32),'hex'), 1, repeat('a',64),
  '\x01aa'::bytea, '\x01bb'::bytea, 'en')->>'invitationId',
  (select value->>'invitationId' from t0558 where name='first'), 'the same request replays the same invitation');
select is(atum.contact_invitation_create('a5500000-0000-4000-8000-000000000001',
  'b5500000-0000-4000-8000-000000000002', decode(repeat('11',32),'hex'), 1, repeat('c',64),
  '\x01aa'::bytea, '\x01bb'::bytea, 'en')->>'invitationId',
  (select value->>'invitationId' from t0558 where name='first'), 'a repeat for the same address answers the live invitation, no new mail');

select is(atum.contact_invitation_create('a5500000-0000-4000-8000-000000000002',
  'b5500000-0000-4000-8000-000000000003', decode(repeat('11',32),'hex'), 1, repeat('d',64),
  '\x01aa'::bytea, '\x01bb'::bytea, 'vi')->>'state', 'limited', 'one address receives at most one invitation an hour');

select is(atum.contact_invitation_landing(repeat('a',64))->>'kind', 'contact', 'the landing sees a live invitation');
select is(atum.contact_invitation_landing(repeat('e',64))->>'kind', 'unavailable', 'an unknown bearer is unavailable');

-- Delivery: claim, begin, finish, at most once.
insert into t0558 select 'claim', atum.contact_invitation_deliver_claim('c5500000-0000-4000-8000-000000000001', 5);
select is(jsonb_array_length((select value->'items' from t0558 where name='claim')), 1, 'the worker leases the queued mail');
select is((select value->'items'->0->>'kind' from t0558 where name='claim'), 'contact', 'the item is a contact invitation');
select is(jsonb_array_length(atum.contact_invitation_deliver_claim('c5500000-0000-4000-8000-000000000002', 5)->'items'), 0,
  'a leased row is not handed to a second worker');
select is(atum.contact_invitation_deliver_begin('c5500000-0000-4000-8000-000000000002',
  ((select value->'items'->0->>'outboxId' from t0558 where name='claim'))::uuid), false, 'another worker cannot begin it');
select is(atum.contact_invitation_deliver_begin('c5500000-0000-4000-8000-000000000001',
  ((select value->'items'->0->>'outboxId' from t0558 where name='claim'))::uuid), true, 'the leasing worker begins once');
select is(atum.contact_invitation_deliver_begin('c5500000-0000-4000-8000-000000000001',
  ((select value->'items'->0->>'outboxId' from t0558 where name='claim'))::uuid), false, 'a second begin is refused');
select lives_ok($$select atum.contact_invitation_deliver_finish('c5500000-0000-4000-8000-000000000001',
  ((select value->'items'->0->>'outboxId' from t0558 where name='claim'))::uuid, '{"result":"sent","messageId":"m-0558"}')$$,
  'the worker records the send');
select is(jsonb_array_length(atum.contact_invitation_deliver_claim('c5500000-0000-4000-8000-000000000001', 5)->'items'), 0,
  'sent mail is never handed out again');

-- Acceptance.
select is(atum.contact_invitation_accept('a5500000-0000-4000-8000-000000000001', repeat('a',64))->>'state', 'self',
  'the inviter cannot accept their own invitation');
select is(atum.contact_invitation_accept('a5500000-0000-4000-8000-000000000002', repeat('a',64))->>'inviterMatrixUser',
  '@user-inviter:atum.test', 'the invitee accepts and learns the inviter to message');
select is((atum.contact_invitation_accept('a5500000-0000-4000-8000-000000000002', repeat('a',64))->>'replayed')::boolean, true,
  'accepting again is a replay');
select is(atum.contact_invitation_accept('a5500000-0000-4000-8000-000000000003', repeat('a',64))->>'state', 'unavailable',
  'a link is one person''s');
select is(atum.contact_invitation_landing(repeat('a',64))->>'kind', 'contact',
  'the landing still opens the app for the accepted invitee');

-- An invitation accepted before its mail went out never sends.
select is(atum.contact_invitation_create('a5500000-0000-4000-8000-000000000001',
  'b5500000-0000-4000-8000-000000000004', decode(repeat('22',32),'hex'), 1, repeat('f',64),
  '\x01aa'::bytea, '\x01bb'::bytea, 'en')->>'state', 'queued', 'a second address is invited');
select lives_ok($$select atum.contact_invitation_accept('a5500000-0000-4000-8000-000000000003', repeat('f',64))$$,
  'the shared link is accepted before the mail is sent');
select is(jsonb_array_length(atum.contact_invitation_deliver_claim('c5500000-0000-4000-8000-000000000001', 5)->'items'), 0,
  'the mail of an accepted invitation is cancelled');

select * from finish();
rollback;
