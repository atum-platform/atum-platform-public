-- 0255: the owner's chat-view session fence (agent chat awareness S2). One stable device per owner;
-- begin proves the owner identity; create then rotate; a stale operation cannot finish; a lost create
-- is retried after 30 s with the same device; abandon makes the next begin a new generation; erase
-- returns the session to revoke. The table holds no token, no content and is invisible to every role.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;

select set_config('s.a',atum.matrix_resolve_principal('https://chatview.test/','CV-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://chatview.test/','CV-OWNER-B')->>'principal',true);

-- ── Shape and privileges ──
select has_table('atum_private','chat_view_sessions','the fence table exists');
select is((select string_agg(column_name,',' order by ordinal_position) from information_schema.columns
    where table_schema='atum_private' and table_name='chat_view_sessions'),
  'owner,device,session_id,state,operation,generation,expires_at,begun_at,updated_at',
  'no token, room, message or content column');
select ok((select relrowsecurity from pg_class where oid='atum_private.chat_view_sessions'::regclass),'RLS is enabled');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated','service_role']) r
    where has_table_privilege(r,'atum_private.chat_view_sessions','SELECT')
      or has_table_privilege(r,'atum_private.chat_view_sessions','INSERT')
      or has_table_privilege(r,'atum_private.chat_view_sessions','UPDATE')
      or has_table_privilege(r,'atum_private.chat_view_sessions','DELETE')),
  'every role is revoked from the table directly');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated','service_role']) r
    where has_function_privilege(r,'atum_private.chat_view_device()','EXECUTE')),'the device generator is not callable by any role');
select ok(
  (select bool_and(has_function_privilege('service_role',f,'EXECUTE')
      and not exists(select 1 from unnest(array['public','anon','authenticated']) r where has_function_privilege(r,f::regprocedure,'EXECUTE')))
   from unnest(array['atum.chat_view_begin(uuid,text,text)','atum.chat_view_finish(uuid,uuid,text,timestamptz)',
     'atum.chat_view_abandon(uuid,uuid,text)','atum.chat_view_erase(uuid)']) f),
  'only service_role may execute the four functions');
select is(left(pg_temp.err(format($q$insert into atum_private.chat_view_sessions(owner,device,state,operation)
    values(%L,'bad-device','creating',gen_random_uuid())$q$,current_setting('s.a'))),5),'23514','a device id outside ATUMCV<16 hex> is refused');

-- ── Begin: identity is proven by the database ──
select is(pg_temp.err(format($q$select atum.chat_view_begin(%L,'https://chatview.test/','WRONG')$q$,current_setting('s.a'))),
  'P0001/matrix_denied/','another subject is denied');
select is(pg_temp.err(format($q$select atum.chat_view_begin(%L,'https://elsewhere.test/','CV-OWNER-A')$q$,current_setting('s.a'))),
  'P0001/matrix_denied/','another issuer is denied');
select is(pg_temp.err($q$select atum.chat_view_begin(null,'https://chatview.test/','CV-OWNER-A')$q$),
  'P0001/matrix_invalid/','a null owner is invalid');
select is(pg_temp.err(format($q$select atum.chat_view_begin(%L,'https://chatview.test/','CV-OWNER-B')$q$,current_setting('s.a'))),
  'P0001/matrix_denied/','owner A with owner B''s identity is denied');
select is((select count(*)::int from atum_private.chat_view_sessions),0,'denied begins leave no row');

create temporary table s_first on commit drop as
  select atum.chat_view_begin(current_setting('s.a')::uuid,'https://chatview.test/','CV-OWNER-A') b;
select is((select b->>'action' from s_first),'create','the first begin is a create');
select ok((select b->>'deviceId' ~ '^ATUMCV[0-9A-F]{16}$' from s_first),'the device id has the reserved shape');
select ok((select b->'sessionId'='null'::jsonb from s_first),'a create has no session id yet');
select is((select b->>'generation' from s_first),'1','generation one');
select is(pg_temp.err(format($q$select atum.chat_view_begin(%L,'https://chatview.test/','CV-OWNER-A')$q$,current_setting('s.a'))),
  'P0001/matrix_pending/','a second begin inside 30 s is refused while the create is in flight');

-- ── Finish ──
select is(atum.chat_view_finish(current_setting('s.a')::uuid,gen_random_uuid(),'SESSIONA1',clock_timestamp()+interval '1 hour'),false,
  'a finish for another operation is refused');
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_first),'bad session!',clock_timestamp()+interval '1 hour'),false,
  'a session id outside the alphabet is refused');
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_first),'SESSIONA1',clock_timestamp()-interval '1 minute'),false,
  'an expiry in the past is refused');
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_first),'SESSIONA1',clock_timestamp()+interval '3 hours'),false,
  'an expiry beyond a personal session''s hour is refused');
select is((select state from atum_private.chat_view_sessions where owner=current_setting('s.a')::uuid),'creating','refused finishes did not activate it');
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_first),'SESSIONA1',clock_timestamp()+interval '1 hour'),true,
  'the matching finish activates');
select is((select state||'/'||session_id from atum_private.chat_view_sessions where owner=current_setting('s.a')::uuid),'active/SESSIONA1','active with the session recorded');

-- ── Rotate: same device, same session id ──
create temporary table s_rotate on commit drop as
  select atum.chat_view_begin(current_setting('s.a')::uuid,'https://chatview.test/','CV-OWNER-A') b;
select is((select b->>'action' from s_rotate),'rotate','an active session rotates');
select is((select b->>'deviceId' from s_rotate),(select b->>'deviceId' from s_first),'the device is stable across rotations');
select is((select b->>'sessionId' from s_rotate),'SESSIONA1','the rotate names the MAS session to regenerate');
create temporary table s_rotate2 on commit drop as
  select atum.chat_view_begin(current_setting('s.a')::uuid,'https://chatview.test/','CV-OWNER-A') b;
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_rotate),'SESSIONA1',clock_timestamp()+interval '1 hour'),false,
  'a superseded rotation cannot finish (its token is dead after the newer regenerate)');
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_rotate2),'OTHERSESSION',clock_timestamp()+interval '1 hour'),false,
  'a rotation cannot swap in a different session id');
select is(atum.chat_view_finish(current_setting('s.a')::uuid,(select (b->>'operationId')::uuid from s_rotate2),'SESSIONA1',clock_timestamp()+interval '1 hour'),true,
  'the latest rotation finishes');
select is((select count(*)::int from atum_private.chat_view_sessions where owner=current_setting('s.a')::uuid),1,'still exactly one row for the owner');

-- ── A lost create: retry after 30 s keeps the same device ──
create temporary table s_b1 on commit drop as
  select atum.chat_view_begin(current_setting('s.b')::uuid,'https://chatview.test/','CV-OWNER-B') b;
update atum_private.chat_view_sessions set begun_at=clock_timestamp()-interval '31 seconds' where owner=current_setting('s.b')::uuid;
create temporary table s_b2 on commit drop as
  select atum.chat_view_begin(current_setting('s.b')::uuid,'https://chatview.test/','CV-OWNER-B') b;
select is((select b->>'action' from s_b2),'create','a create stuck past 30 s is begun again');
select is((select b->>'deviceId' from s_b2),(select b->>'deviceId' from s_b1),'with the same device id');
select isnt((select b->>'operationId' from s_b2),(select b->>'operationId' from s_b1),'under a new operation');
select is(atum.chat_view_finish(current_setting('s.b')::uuid,(select (b->>'operationId')::uuid from s_b1),'SESSIONB1',clock_timestamp()+interval '1 hour'),false,
  'the first, lost create can no longer finish');

-- ── Abandon: the next begin is a fresh generation and device ──
select is(atum.chat_view_abandon(current_setting('s.b')::uuid,gen_random_uuid(),null),false,'a stale abandon does nothing');
select is(atum.chat_view_abandon(current_setting('s.b')::uuid,(select (b->>'operationId')::uuid from s_b2),'SESSIONB2'),true,'abandon records the session and revokes');
select is((select state||'/'||session_id from atum_private.chat_view_sessions where owner=current_setting('s.b')::uuid),'revoked/SESSIONB2','revoked, keeping the session id to revoke');
create temporary table s_b3 on commit drop as
  select atum.chat_view_begin(current_setting('s.b')::uuid,'https://chatview.test/','CV-OWNER-B') b;
select is((select b->>'action'||'/'||(b->>'generation') from s_b3),'create/2','a revoked owner begins generation two with a create');
select isnt((select b->>'deviceId' from s_b3),(select b->>'deviceId' from s_b2),'on a new device');

-- ── A suspended principal cannot begin ──
update atum.principals set state='suspended' where id=current_setting('s.a')::uuid;
select is(pg_temp.err(format($q$select atum.chat_view_begin(%L,'https://chatview.test/','CV-OWNER-A')$q$,current_setting('s.a'))),
  'P0001/matrix_denied/','a suspended principal is denied');
update atum.principals set state='active' where id=current_setting('s.a')::uuid;

-- ── Erase ──
select is(atum.chat_view_erase(current_setting('s.a')::uuid),'SESSIONA1','erase returns the session to revoke');
select is((select count(*)::int from atum_private.chat_view_sessions where owner=current_setting('s.a')::uuid),0,'and removes the row');
select is(atum.chat_view_erase(current_setting('s.a')::uuid),null,'a second erase returns null');
select ok(exists(select 1 from atum.principals where id=current_setting('s.a')::uuid),'the principal tombstone is retained');

select * from finish();
rollback;
