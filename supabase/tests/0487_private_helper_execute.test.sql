begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
create temporary table helper_targets(signature text primary key);
insert into helper_targets values
('atum_private.retire_private_advisory_owner_delete()'),
('atum_private.private_advisory_context_text(text)'),
('atum_private.bump_private_advisory_context()'),
('atum_private.private_advisory_assert_owner(uuid,uuid)'),
('atum_private.assert_private_advisory_roster(uuid)'),
('atum_private.enforce_private_advisory_conversation_roster()'),
('atum_private.enforce_private_advisory_member_roster()'),
('atum_private.private_advisory_human_guard()'),
('atum_private.reclaim_expired_private_advisory_leases()'),
('atum_private.agent_sweep_suppress_offer(uuid,text)'),
('atum_private.agent_sweep_settle_valid(jsonb)'),
('atum_private.agent_sweep_settle(uuid,uuid,text,jsonb)');

select ok(not exists(select 1 from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
  where a.grantee=0 and a.privilege_type='EXECUTE'), signature||' has no PUBLIC EXECUTE')
from helper_targets h join pg_proc p on p.oid=h.signature::regprocedure order by signature;
select ok(not has_function_privilege('service_role',signature,'EXECUTE'),
  signature||' needs no direct service_role grant') from helper_targets order by signature;
select ok(not has_function_privilege('authenticated',signature,'EXECUTE'),
  signature||' is not directly authenticated-executable') from helper_targets order by signature;
-- Every current SQL caller has its owner permission intact, including renamed
-- predecessors. Invoker validators inherit the outer definer's current_user.
select ok(has_function_privilege(c.proowner,p.oid,'EXECUTE'),
  c.oid::regprocedure::text||' owner can execute '||h.signature)
from helper_targets h join pg_proc p on p.oid=h.signature::regprocedure
join pg_proc c on c.prosrc ~ ('atum_private\.'||p.proname||'\s*\(')
join pg_namespace n on n.oid=c.pronamespace
where n.nspname in ('atum','atum_private') order by h.signature,c.oid::regprocedure::text;
-- Trigger dispatch is retained even though service_role cannot invoke the body.
select is(count(*)::integer,7,'all seven advisory trigger bindings survive')
from pg_trigger t join pg_proc p on p.oid=t.tgfoid join helper_targets h on p.oid=h.signature::regprocedure;
create function pg_temp.pa_user(n integer) returns uuid language sql immutable as $$
  select ('94870000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at) values
  (pg_temp.pa_user(1),'pa487-owner@example.test',now(),now()),(pg_temp.pa_user(2),'pa487-other@example.test',now(),now());
insert into atum.handles(user_id,handle,display_name) values
  (pg_temp.pa_user(1),'pa487-owner','PA Owner'),(pg_temp.pa_user(2),'pa487-other','PA Other');
insert into atum.account_memberships(user_id,status,email_verified) values
  (pg_temp.pa_user(1),'active',true),(pg_temp.pa_user(2),'active',true);
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.private_advisory_runtime_settings set enabled=true;
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision) values
  ('94870000-0000-4000-8000-000000000010',pg_temp.pa_user(1),'Advisor A','A',true,1),
  ('94870000-0000-4000-8000-000000000011',pg_temp.pa_user(1),'Advisor B','B',false,1),
  ('94870000-0000-4000-8000-000000000012',pg_temp.pa_user(2),'Foreign','F',true,1);


create temporary table pa_created(result jsonb);
grant select,insert on pa_created to service_role;
create function pg_temp.pa_room() returns uuid language sql stable as $$ select (result->>'conversation_id')::uuid from pa_created $$;
set local role service_role;
select lives_ok($q$insert into pa_created select atum.create_private_advisory_conversation(pg_temp.pa_user(1),'Private',jsonb_build_array(
 jsonb_build_object('target',jsonb_build_object('type','assistant','id','94870000-0000-4000-8000-000000000010'))),gen_random_uuid())$q$,
 'service_role advisory API creates room through revoked trigger helpers');
select lives_ok('set constraints all immediate','deferred advisory conversation/participant/advisor roster triggers still fire');
select throws_ok($q$insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name,role)
 values(pg_temp.pa_room(),'user',pg_temp.pa_user(2),'Other','member')$q$,
 '42501','private_advisory_human_roster_immutable','service_role DML still enforces human guard');
select lives_ok($q$select atum.desktop_send_private_advisory_message(pg_temp.pa_user(1),pg_temp.pa_room(),
 '94870000-0000-4000-8000-000000000020','Question','en',null,repeat('d',64),null)$q$,
 'service_role send enters owner assertion and context bump trigger');
select lives_ok($q$select atum.claim_private_advisory_owner_job(pg_temp.pa_user(1),30)$q$,
 'service_role claim reaches lease reclamation helper');
reset role;
select ok((select advisory_context_revision>1 from atum.conversations where id=pg_temp.pa_room()),
 'advisory context trigger advanced revision under service_role');
-- Compare owner-delete behavior against the original PUBLIC ACLs. Existing
-- group_account_deletion runs before private_advisory_owner_delete and hits the
-- immutable-human guard. This pre-existing failure must not be misattributed to
-- 0487, and changing either product function is outside this ACL-only repair.
create function pg_temp.owner_delete_result() returns text language plpgsql as $$
begin
 delete from auth.users where id=pg_temp.pa_user(1);
 return 'deleted';
exception when others then return sqlstate||':'||sqlerrm;
end $$;
create temporary table owner_delete_after as select pg_temp.owner_delete_result() result;
do $$ declare h record; begin
 for h in select signature from helper_targets loop
  execute format('grant execute on function %s to public',h.signature);
 end loop;
end $$;
select is(pg_temp.owner_delete_result(),(select result from owner_delete_after),
 'owner-delete behavior matches pre-0487 PUBLIC ACLs (existing roster guard refusal)');
do $$ declare h record; begin
 for h in select signature from helper_targets loop
  execute format('revoke execute on function %s from public',h.signature);
 end loop;
end $$;
select * from finish();
rollback;
