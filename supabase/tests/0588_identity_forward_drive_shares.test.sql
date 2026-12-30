begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

create temp table actors (label text primary key, principal uuid, subject text, mxid text);
insert into actors (label, subject, mxid) values
  ('A','01JDRVCMPNXQ7R8S9T0V2W3X4Y','@alice:matrix.example'),
  ('B','01JDRVCMPNXQ7R8S9T0V2W3X4Z','@bob:matrix.example'),
  ('C','01JDRVCMPNXQ7R8S9T0V2W3X50','@carol:matrix.example');
update actors set principal = (atum.matrix_resolve_principal('https://forward.example/',subject)->>'principal')::uuid;
do $$
declare a actors;
begin
  for a in select * from actors loop
    perform atum.matrix_human_user_record(a.principal,'https://forward.example/',a.subject,a.mxid);
  end loop;
  select * into a from actors where label='A';
  perform atum.drive_mapping_provision_begin('https://forward.example/',a.subject);
  perform atum.drive_mapping_provision_finish(a.principal,'DriveUser-001','storage$space');
end
$$;

create function pg_temp.actor(p_label text) returns uuid
language sql as $$ select principal from actors where label=p_label $$;
create function pg_temp.input(p_request uuid, p_node uuid default '00000000-0000-4000-8000-000000000010') returns jsonb
language sql as $$
  select jsonb_build_object('roomId','!dm:matrix.example','recipientMatrixUser','@bob:matrix.example',
    'requestId',p_request,'itemId','storage$space!'||p_node)
$$;
create function pg_temp.evidence() returns jsonb language sql as $$
  select '{"roomId":"!dm:matrix.example","members":["@bob:matrix.example","@alice:matrix.example"],
    "private":true,"name":"Sky.txt","sender":"@alice:matrix.example","eventId":"$sent"}'::jsonb
$$;
create temp table saved (stage text primary key, payload jsonb);
create function pg_temp.saved(p_stage text) returns jsonb language sql as $$ select payload from saved where stage=p_stage $$;

select ok(not has_table_privilege('authenticated','atum_private.drive_share_grants','SELECT')
  and not has_table_privilege('service_role','atum_private.drive_share_grants','SELECT')
  and not has_table_privilege('atum_drive_ingress','atum_private.drive_share_stream_grants','SELECT'),
  'no API role can read a grant table');
select ok(has_function_privilege('atum_drive_ingress','atum.drive_share_ingress_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.drive_share_ingress_check(text,uuid,text)','EXECUTE')
  and not has_function_privilege('atum_drive_ingress','atum.drive_share_open(uuid,uuid,text,text,jsonb)','EXECUTE'),
  'ingress role only has the share read projections');

select is(atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000001'), pg_temp.evidence() || '{"private":false}')->>'reason',
  'room_not_direct','prepare verifies a private, exact two-human room');
select is(atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000001') || '{"itemId":"other$space!00000000-0000-4000-8000-000000000010"}',
  pg_temp.evidence())->>'reason','item_not_owned','prepare never stats another space');
insert into saved values ('prepare',atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000001'),pg_temp.evidence()));
create function pg_temp.grant_id() returns uuid language sql as $$ select (pg_temp.saved('prepare')->>'grantId')::uuid $$;
create function pg_temp.confirmation() returns jsonb language sql as $$
  select jsonb_build_object('grantId',pg_temp.grant_id(),'roomId','!dm:matrix.example',
    'eventId','$sent','matrixTransactionId',pg_temp.saved('prepare')->>'matrixTransactionId')
$$;

select is(pg_temp.saved('prepare')->>'state','prepared','first prepare reserves one revision');
select is(pg_temp.saved('prepare')->'event',
  jsonb_build_object('msgtype','m.text','body','Shared a Drive item with you in Atum.',
    'io.atum.drive_share',jsonb_build_object('v',1,'grant_id',pg_temp.grant_id(),'kind','file')),
  'the Matrix event carries only the contract reference');
select is(atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000001'),null),
  pg_temp.saved('prepare') || '{"replayed":true}','retry_creates_one_share: prepare replay needs no provider call');
select is(atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000001') || '{"roomId":"!changed:matrix.example"}',null),
  '{"schemaVersion":1,"error":"matrix_409"}'::jsonb,'same request ID with a changed body conflicts');
select is(atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000002'),null),
  jsonb_build_object('schemaVersion',1,'error','matrix_409','reason','grant_exists','grantId',pg_temp.grant_id()),
  'retry_creates_one_share: another request ID returns the existing grant');
select is(atum.drive_share_open(pg_temp.actor('B'),pg_temp.grant_id(),null,null,null)->>'reason','share_unavailable',
  'orphan_prepared_is_cancelled: prepared cannot open');
select is(atum.drive_share_read(pg_temp.actor('B'),pg_temp.grant_id())->>'reason','share_unavailable',
  'recipient cannot read a prepared receipt');
select is(atum.drive_share_confirm(pg_temp.actor('B'),pg_temp.grant_id(),pg_temp.confirmation(),pg_temp.evidence())->>'reason',
  'share_unavailable','confirm_needs_the_real_event: recipient cannot confirm');
select is(atum.drive_share_confirm(pg_temp.actor('A'),pg_temp.grant_id(),pg_temp.confirmation(),
  pg_temp.evidence() || '{"sender":"@carol:matrix.example"}')->>'reason',
  'delivery_unconfirmed','confirm_needs_the_real_event: trusted sender must match');
select is(atum.drive_share_confirm(pg_temp.actor('A'),pg_temp.grant_id(),pg_temp.confirmation(),
  pg_temp.evidence() - 'eventId')->>'reason','delivery_unconfirmed','confirm_needs_the_real_event: delivery must exist');
select is(atum.drive_share_confirm(pg_temp.actor('A'),pg_temp.grant_id(),pg_temp.confirmation(),pg_temp.evidence())->>'revision','2',
  'b_opens: trusted delivery activates revision two');
select is(atum.drive_share_confirm(pg_temp.actor('A'),pg_temp.grant_id(),pg_temp.confirmation(),null),
  jsonb_build_object('schemaVersion',1,'state','active','grantId',pg_temp.grant_id(),'revision',2,'replayed',true),
  'retry_creates_one_share: confirm replay is one activation');
select is((select count(*) from atum_private.drive_share_grants where event='$sent'),1::bigint,
  'retry_creates_one_share: one row for one confirmed Matrix event');
select is(atum.drive_share_open(pg_temp.actor('C'),pg_temp.grant_id(),null,null,null),
  atum.drive_share_open(pg_temp.actor('C'),gen_random_uuid(),null,null,null),
  'c_copied_event_cannot_open: the copied event and an unknown grant answer identically');
select is(atum.drive_share_open(pg_temp.actor('A'),pg_temp.grant_id(),null,null,null)->>'reason','share_unavailable',
  'grantor is not a recipient');
insert into saved values ('open',atum.drive_share_open(pg_temp.actor('B'),pg_temp.grant_id(),repeat('a',64),repeat('b',64),
  '{"name":"Renamed.txt","size":5,"contentType":"text/plain"}'));
select is(pg_temp.saved('open')->>'state','ready','b_opens: the recipient gets a live credential');
select is(pg_temp.saved('open')->'item'->>'name','Renamed.txt','open returns the live display name');
select is((pg_temp.saved('open')->>'expiresAtMs')::bigint-(pg_temp.saved('open')->>'issuedAtMs')::bigint,120000::bigint,
  'b_opens: the TTL is 120 seconds');
select is(atum.drive_share_ingress_check(repeat('a',64),pg_temp.grant_id(),repeat('b',64)),
  jsonb_build_object('schemaVersion',1,'operation','read','grantId',pg_temp.grant_id(),'revision',2,
    'resource',jsonb_build_object('storage','storage','space','space','opaque','00000000-0000-4000-8000-000000000010'),
    'name','Sky.txt'),'b_opens: ingress gets one resource and no person or provider token');
select is(atum.drive_share_ingress_check(repeat('a',64),pg_temp.grant_id(),repeat('c',64))->>'error','matrix_403',
  'c_copied_event_cannot_open: even B''s stream grant cannot pair with C''s bearer');
update atum_private.drive_share_stream_grants set revision = 1;
select is(atum.drive_share_ingress_check(repeat('a',64),pg_temp.grant_id(),repeat('b',64))->>'reason',
  'revision_stale','a live grant cannot serve a token from a different revision');
update atum_private.drive_share_stream_grants set revision = 2;
select is(atum.drive_share_read(pg_temp.actor('B'),pg_temp.grant_id())->>'name','Sky.txt','active receipt is viewer-filtered');
select is(jsonb_array_length(atum.drive_share_list(pg_temp.actor('B'),'recipient',1,null)->'items'),1,
  'recipient list returns only this recipient''s shares');
select is(jsonb_array_length(atum.drive_share_list(pg_temp.actor('C'),'recipient',1,null)->'items'),0,
  'third party list does not enumerate shares');

-- An independently authorized reader lives outside forwarding's database authority.
create temp table independent_provider_access (holder uuid, item text, writes integer);
insert into independent_provider_access values (pg_temp.actor('B'),'storage$space!00000000-0000-4000-8000-000000000010',0);
select is(atum.drive_share_revoke(pg_temp.actor('A'),pg_temp.grant_id(),gen_random_uuid())->>'revision','3',
  'revoke_prevents_next_open: grantor revokes revision two');
select is(atum.drive_share_open(pg_temp.actor('B'),pg_temp.grant_id(),null,null,null)->>'reason','share_revoked',
  'revoke_prevents_next_open: B now gets 410');
select is(atum.drive_share_ingress_check(repeat('a',64),pg_temp.grant_id(),repeat('b',64))->>'reason','share_revoked',
  'revoke_prevents_next_open: the next byte range gets no resource');
select is(atum.drive_share_open(pg_temp.actor('C'),pg_temp.grant_id(),null,null,null)->>'reason','share_unavailable',
  'revoke does not let C distinguish this grant from an unknown ID');
select is(atum.drive_share_revoke(pg_temp.actor('A'),pg_temp.grant_id(),gen_random_uuid())->>'replayed','true',
  'a second revoke replays');
select results_eq('select holder,item,writes from independent_provider_access',
  $$values (pg_temp.actor('B'),'storage$space!00000000-0000-4000-8000-000000000010'::text,0)$$,
  'prior_independent_access_survives: revocation only updates grant state');

insert into saved values ('orphan',atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000003'),pg_temp.evidence()));
update atum_private.drive_share_grants set created_at = clock_timestamp()-interval '24 hours'
  where id=(pg_temp.saved('orphan')->>'grantId')::uuid;
update atum_private.drive_share_stream_grants set expires_at = clock_timestamp()-interval '1 second';
select is(atum.drive_share_cancel_orphans(100),1,'orphan_prepared_is_cancelled: the sweeper ends a 24-hour preparation');
select is(atum.drive_share_read(pg_temp.actor('A'),(pg_temp.saved('orphan')->>'grantId')::uuid)->>'state','cancelled',
  'orphan ends without ever being activated');
select is((select count(*) from atum_private.drive_share_stream_grants),0::bigint,'expired credentials are purged');

insert into saved values ('suspended',atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000004'),pg_temp.evidence()));
update atum.principals set state='suspended' where id=pg_temp.actor('B');
select is(atum.drive_share_read(pg_temp.actor('A'),(pg_temp.saved('suspended')->>'grantId')::uuid)->>'state','cancelled',
  'principal suspension cancels an outstanding preparation');

update atum.principals set state = 'active' where id=pg_temp.actor('B');
insert into saved values ('blockable',atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000005'),pg_temp.evidence()));
create function pg_temp.blockable() returns uuid language sql as $$ select (pg_temp.saved('blockable')->>'grantId')::uuid $$;
select is(atum.drive_share_confirm(pg_temp.actor('A'),pg_temp.blockable(),
  pg_temp.confirmation() || jsonb_build_object('grantId',pg_temp.blockable(),'eventId','$blockable',
    'matrixTransactionId',pg_temp.saved('blockable')->>'matrixTransactionId'),
  pg_temp.evidence() || '{"eventId":"$blockable"}')->>'state','active','fixture activates before the reverse block');
select to_regclass('atum_private.account_deletion_legacy_identity_links') is not null as has_links \gset
\if :has_links
insert into auth.users(id,email) select principal,lower(label)||'@forward.example' from actors where label in ('A','B');
insert into atum_private.account_deletion_legacy_identity_links(issuer,subject,auth_user)
  select 'https://forward.example/',subject,principal from actors where label in ('A','B');
insert into atum.blocks(blocker_user_id,blocked_user_id) values (pg_temp.actor('B'),pg_temp.actor('A'));
select ok(atum_private.drive_share_blocked(pg_temp.actor('A'),pg_temp.actor('B'))
  and atum_private.drive_share_blocked(pg_temp.actor('B'),pg_temp.actor('A')),'the legacy fence applies in both directions');
select is(atum.drive_share_read(pg_temp.actor('A'),pg_temp.blockable())->>'state','revoked','the legacy block terminally revokes a share');
select is(atum.drive_share_prepare(pg_temp.actor('A'),
  pg_temp.input('00000000-0000-4000-8000-000000000006'),null)->>'reason','recipient_unavailable',
  'a block does not disclose why the recipient is unavailable');
delete from atum.blocks where blocker_user_id=pg_temp.actor('B');
select is(atum.drive_share_open(pg_temp.actor('B'),pg_temp.blockable(),null,null,null)->>'reason','share_revoked',
  'removing a block cannot reactivate a revoked share');

-- 0588 does not depend on 0573: without the link table no block is attributable, and nothing errors.
insert into atum.blocks(blocker_user_id,blocked_user_id) values (pg_temp.actor('B'),pg_temp.actor('A'));
select ok(atum_private.drive_share_blocked(pg_temp.actor('A'),pg_temp.actor('B')),'the proven link makes the block apply again');
alter table atum_private.account_deletion_legacy_identity_links rename to account_deletion_legacy_identity_links_hidden;
select ok(not atum_private.drive_share_blocked(pg_temp.actor('A'),pg_temp.actor('B')),
  'without the link table a block is not attributable and the check does not fail');
select is(atum_private.drive_share_legacy_principal(pg_temp.actor('A')),null,'the reverse seam is null without the link table');
alter table atum_private.account_deletion_legacy_identity_links_hidden rename to account_deletion_legacy_identity_links;
\else
-- Production before 0573: the link table is absent. Legacy blocks cannot be attributed to a principal, so a block
-- row neither blocks a share nor breaks the block insert trigger.
insert into auth.users(id,email) select principal,lower(label)||'@forward.example' from actors where label in ('A','B');
insert into atum.blocks(blocker_user_id,blocked_user_id) values (pg_temp.actor('B'),pg_temp.actor('A'));
select ok(not atum_private.drive_share_blocked(pg_temp.actor('A'),pg_temp.actor('B'))
  and not atum_private.drive_share_blocked(pg_temp.actor('B'),pg_temp.actor('A')),'without the link table no block is attributable');
select is(atum.drive_share_read(pg_temp.actor('A'),pg_temp.blockable())->>'state','active',
  'a block row with no proven link does not revoke the share');
\endif

select * from finish();
rollback;
