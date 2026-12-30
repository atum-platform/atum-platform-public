-- Disposable reset/seed test database only, following the existing race harnesses.
select set_config('s.owner',atum.matrix_resolve_principal('https://s2494-race.invalid','OWNER')->>'principal',false);
select set_config('s.agent',atum.matrix_assign_agent(current_setting('s.owner')::uuid,'https://s2494-race.invalid','AGENT','@agent:s2494-race.invalid')::text,false);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',994,true) on conflict do nothing;
insert into atum_private.agent_runtime_hosts values('49400000-0000-4000-8000-000000000031','49400000-0000-4000-8000-000000000032',repeat('a',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
values('49400000-0000-4000-8000-000000000031',1,true,'image:test','/owners','binding');
