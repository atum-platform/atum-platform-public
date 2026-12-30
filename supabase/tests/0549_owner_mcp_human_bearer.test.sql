\set ON_ERROR_STOP on
begin;
set local search_path=public,extensions;
create extension if not exists pgtap with schema extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql

select set_config('mcp.other',atum.matrix_resolve_principal('https://chats.invalid','OTHERHUMAN')->>'principal',true);
select set_config('mcp.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('mcp.company')::uuid,'organization');
insert into atum.principal_identities(issuer,subject,principal)
 values('https://chats.invalid','COMPANY',current_setting('mcp.company')::uuid);

set local role service_role;
select is(atum.owner_mcp_human_binding('https://chats.invalid','CHATOWNER'),current_setting('ch.owner')::uuid,
 'existing human binds to their own principal');
select is(atum.owner_mcp_human_binding('https://chats.invalid','OTHERHUMAN'),current_setting('mcp.other')::uuid,
 'a different human can bind only their own principal');
select is(atum.owner_mcp_human_binding('https://foreign.invalid','CHATOWNER'),null::uuid,'wrong issuer refused');
select is(atum.owner_mcp_human_binding('https://chats.invalid','UNKNOWN'),null::uuid,'unknown subject refused');
select is(atum.owner_mcp_human_binding('https://chats.invalid','COMPANY'),null::uuid,'company subject refused');
select is(atum.owner_mcp_human_binding('https://chats.invalid','CHATAGENT'),null::uuid,'runtime subject refused');
reset role;
select ok(not exists(select 1 from atum.principal_identities where issuer='https://chats.invalid' and subject='UNKNOWN'),
 'unknown MAS subject did not provision an identity');

insert into atum_private.google_connections(owner,revision,state,refresh_ciphertext,key_version,scopes,connected_at)
 values(current_setting('ch.owner')::uuid,1,'ready','v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',24),1,array[
  'openid','https://www.googleapis.com/auth/userinfo.email','https://www.googleapis.com/auth/gmail.readonly',
  'https://www.googleapis.com/auth/gmail.send','https://www.googleapis.com/auth/calendar.calendarlist.readonly',
  'https://www.googleapis.com/auth/calendar.events','https://www.googleapis.com/auth/drive.readonly',
  'https://www.googleapis.com/auth/gmail.modify','https://www.googleapis.com/auth/calendar','https://www.googleapis.com/auth/drive',
  'https://www.googleapis.com/auth/contacts.readonly','https://www.googleapis.com/auth/spreadsheets','https://www.googleapis.com/auth/documents'],now());

set local role service_role;
select is(atum.google_mcp_human_prepare(current_setting('ch.owner')::uuid)->>'ownerPrincipal',
 current_setting('ch.owner'),'human mints from the owning account');
select ok(not (atum.google_mcp_human_prepare(current_setting('ch.owner')::uuid) ?| array['agentPrincipal','latchedAt']),
 'human grant has no agent or latch metadata');
select throws_ok($$select atum.google_mcp_human_prepare(current_setting('mcp.other')::uuid)$$,
 'P0001','matrix_denied','other human cannot use the connected account');
select throws_ok($$select atum.google_mcp_human_prepare(current_setting('mcp.company')::uuid)$$,
 '42501','matrix_denied','company cannot mint through the human RPC');
select ok(atum.google_mcp_human_confirm(current_setting('ch.owner')::uuid,1),'own current revision confirms');
select ok(not atum.google_mcp_human_confirm(current_setting('mcp.other')::uuid,1),'foreign revision fails');
reset role;
update atum_private.google_connections set revision=2 where owner=current_setting('ch.owner')::uuid;
update atum.principals set state='suspended' where id=current_setting('mcp.other')::uuid;
set local role service_role;
select ok(not atum.google_mcp_human_confirm(current_setting('ch.owner')::uuid,1),'stale revision fails');
select is(atum.owner_mcp_human_binding('https://chats.invalid','OTHERHUMAN'),null::uuid,'suspended human refused');
reset role;
select ok(bool_and(has_function_privilege('service_role',signature,'execute')
  and not has_function_privilege('anon',signature,'execute')
  and not has_function_privilege('authenticated',signature,'execute')
  and not has_function_privilege('ledger_service',signature,'execute')
  and not has_function_privilege('atum_drive_ingress',signature,'execute')),
 'only the Shell service role is granted the new RPCs')
from unnest(array['atum.owner_mcp_human_binding(text,text)','atum.google_mcp_human_prepare(uuid)',
 'atum.google_mcp_human_confirm(uuid,bigint)']) signature;
select * from finish();
rollback;
