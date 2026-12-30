\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

select set_config('work.other',atum.matrix_resolve_principal('https://chats.invalid','OTHERHUMAN')->>'principal',true);
insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
select owner,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
  'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
  'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now()
from unnest(array[current_setting('ch.owner')::uuid,current_setting('work.other')::uuid]) owner;

create function pg_temp.work_propose(p_revision bigint default 1) returns uuid language sql as $$
  select atum.google_mcp_work_propose(current_setting('ch.owner')::uuid,p_revision,
    '{"action":"send_email","sourceId":"google:gmail","attachments":[{"filename":"export.txt","data":"YWJj"}]}'::jsonb,repeat('a',64),
    '{"attachments":[{"filename":"export.txt","size":3}]}'::jsonb,repeat('b',64))
$$;
create function pg_temp.work_approve(p_revision bigint default 1, p_digest text default repeat('b',64)) returns jsonb language sql as $$
  select atum.google_mcp_work_approve(current_setting('ch.owner')::uuid,current_setting('work.operation')::uuid,p_digest,p_revision)
$$;

set local role service_role;
select set_config('work.operation',pg_temp.work_propose()::text,true);
reset role;
select is((select state from atum_private.google_mcp_effects where operation_id=current_setting('work.operation')::uuid),
  'proposed','Work mutation starts pending');
set local role service_role;
select is(atum.google_mcp_owner_cards(current_setting('ch.owner')::uuid)->0,
  jsonb_build_object('proposalId',current_setting('work.operation'),'operationId',current_setting('work.operation'),
    'source','work','agent',null,'room',null,'draft','{"attachments":[{"filename":"export.txt","size":3}]}'::jsonb,
    'digest',repeat('b',64),'status','awaiting_owner'),
  'the existing owner card reads Work source and exact display, without request bytes');
select is(atum.google_mcp_owner_cards(current_setting('work.other')::uuid),'[]'::jsonb,'other owner cannot list the card');
select is(atum.google_mcp_work_approve(current_setting('work.other')::uuid,current_setting('work.operation')::uuid,repeat('b',64),1),
  null::jsonb,'other connected owner cannot approve');
select is(pg_temp.work_approve(1,repeat('f',64)),null::jsonb,'wrong digest cannot approve');
select ok(atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('work.operation')::uuid,
  repeat('b',64),'delivered',0),'same delivery endpoint records presentation without a Matrix room');
reset role;
select is((select state from atum_private.google_mcp_effects where operation_id=current_setting('work.operation')::uuid),
  'proposed','delivery has no dispatch authority');
set local role service_role;
select is(pg_temp.work_approve()->'request'->'attachments'->0->>'data','YWJj','owner approval claims unchanged request once');
select is(pg_temp.work_approve(),null::jsonb,'approval replay cannot claim a write');
reset role;
select ok((select state='dispatched' and decision='approved' and decided_by=owner and draft is null
  from atum_private.google_mcp_effects where operation_id=current_setting('work.operation')::uuid),
  'the shared journal records owner approval and consumption and clears the draft');
set local role service_role;
select ok(atum.google_mcp_effect_finish(current_setting('ch.owner')::uuid,null,current_setting('work.operation')::uuid,'{"done":true}'),
  'the existing journal finalizer stores the receipt');
select ok(not atum.google_mcp_effect_finish(current_setting('ch.owner')::uuid,null,current_setting('work.operation')::uuid,'{"done":true}'),
  'the final write receipt is single-use');

select set_config('work.operation',pg_temp.work_propose()::text,true);
select ok(atum.google_mcp_owner_decide(current_setting('ch.owner')::uuid,current_setting('work.operation')::uuid,
  repeat('b',64),'decline',null),'the existing owner decision declines Work');
select is(pg_temp.work_approve(),null::jsonb,'declined Work proposal cannot dispatch');
reset role;
select ok((select draft is null from atum_private.google_mcp_effects where operation_id=current_setting('work.operation')::uuid),
  'declining erases preview and raw request');
set local role service_role;
select set_config('work.operation',pg_temp.work_propose()::text,true);
reset role;
update atum_private.google_mcp_effects set created_at=now()-interval '25 hours'
  where operation_id=current_setting('work.operation')::uuid;
set local role service_role;
select is(atum.google_mcp_owner_cards(current_setting('ch.owner')::uuid),'[]'::jsonb,'expired card is unlisted');
select is(pg_temp.work_approve(),null::jsonb,'expired Work proposal cannot dispatch');
reset role;
select atum_private.google_mcp_prune();
select ok((select draft is null from atum_private.google_mcp_effects where operation_id=current_setting('work.operation')::uuid),
  'existing prune erases expired Work request');

set local role service_role;
select set_config('work.operation',pg_temp.work_propose()::text,true);
reset role;
update atum_private.google_connections set revision=2 where owner=current_setting('ch.owner')::uuid;
set local role service_role;
select is(pg_temp.work_approve(),null::jsonb,'old connection can no longer dispatch');
select is(pg_temp.work_approve(2),null::jsonb,'new connection cannot inherit the old approval');
select throws_ok($$select pg_temp.work_propose()$$,'P0001','owner_turn_required','stale custody cannot propose');
select pg_temp.work_propose(2);
reset role;
select is((select state from atum_private.google_mcp_effects where operation_id=current_setting('work.operation')::uuid),
  'superseded','new Work proposal replaces the previous pending card');
delete from atum_private.google_connections where owner=current_setting('ch.owner')::uuid;
select is((select count(*) from atum_private.google_mcp_effects where owner=current_setting('ch.owner')::uuid),0::bigint,
  'existing disconnect purge removes Work proposals and receipts');

select ok(bool_and(has_function_privilege('service_role',signature,'execute')
  and not has_function_privilege('anon',signature,'execute')
  and not has_function_privilege('authenticated',signature,'execute')
  and not has_function_privilege('ledger_service',signature,'execute')
  and not has_function_privilege('atum_drive_ingress',signature,'execute')),
  'the new proposal and approval RPCs are Shell service-only')
from unnest(array['atum.google_mcp_work_propose(uuid,bigint,jsonb,text,jsonb,text)',
  'atum.google_mcp_work_approve(uuid,uuid,text,bigint)']) signature;
select * from finish();
rollback;
