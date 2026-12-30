begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select set_config('s.owner',atum.matrix_resolve_principal('https://s2494.invalid','OWNER')->>'principal',true);
select set_config('s.agent',atum.matrix_assign_agent(current_setting('s.owner')::uuid,'https://s2494.invalid','AGENT','@agent:s2494.invalid')::text,true);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',994,true) on conflict do nothing;
-- Only the default row may be named Atum (0100); a hire needs its own name.
update atum.assistants set is_default=false,display_name='Hire' where principal=current_setting('s.agent')::uuid;
select is(atum.cloud_signup_eligible(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->>'eligible','true','later hire shares fresh eligibility');
select is(atum.agent_runtime_provision(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->>'state','capacity','no host stays capacity');
select is((select count(*) from atum_private.cloud_enrollments where agent=current_setting('s.agent')::uuid),0::bigint,'capacity creates no controller enrollment');
insert into atum_private.agent_runtime_hosts values('49400000-0000-4000-8000-000000000001','49400000-0000-4000-8000-000000000002',repeat('a',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
values('49400000-0000-4000-8000-000000000001',1,true,'image:test','/owners','binding');
select is(atum.agent_runtime_provision(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->>'state','placed','retry uses Hermes');
select is(atum.agent_runtime_provision(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->>'state','placed','duplicate provision replays same placement');
select is((select count(*) from atum_private.agent_runtime where agent=current_setting('s.agent')::uuid),1::bigint,'one runtime after replay');
select is(atum.cloud_signup_eligible(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid)->>'reason','has_history','preparing stopped Hermes fences controller eligibility');
select is((select desired from atum_private.agent_runtime where agent=current_setting('s.agent')::uuid),'stopped','preparation cannot start early');
select is((select count(*) from atum_private.agent_runtime_placements where agent=current_setting('s.agent')::uuid),1::bigint,'two SQL provisions create exactly one placement');
-- A complete placement replays before taking the MAS renewal lease.
update atum_private.agent_runtime_placements set state='active',room_id='!round3:test',
 session_id='Round3',sealed_session='synthetic-sealed-session',session_expires_at=clock_timestamp()+interval '1 hour'
 where agent=current_setting('s.agent')::uuid;
select is(atum.agent_runtime_signup_claim(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,gen_random_uuid())->>'state',
 'cloud','valid active placement short circuits');
select ok((select claim is null and claim_until is null from atum_private.agent_runtime_placements
 where agent=current_setting('s.agent')::uuid),'completed replay acquires no MAS lease');
update atum_private.agent_runtime_placements set session_expires_at=clock_timestamp()+interval '1 minute'
 where agent=current_setting('s.agent')::uuid;
select is(atum.agent_runtime_signup_claim(current_setting('s.owner')::uuid,current_setting('s.agent')::uuid,gen_random_uuid())->>'state',
 'active','expiring session enters renewal');
select ok((select claim is not null from atum_private.agent_runtime_placements
 where agent=current_setting('s.agent')::uuid),'renewal acquires its existing lease');
select * from finish();
rollback;
