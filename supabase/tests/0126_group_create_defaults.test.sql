begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
create function pg_temp.u(n integer) returns uuid language sql immutable as $$
 select ('12600000-0000-4000-8000-'||lpad(n::text,12,'0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at)
 select pg_temp.u(n),'group-default-'||n||'@example.test',now(),now() from generate_series(1,5) n;
insert into atum.handles(user_id,handle,display_name)
 select pg_temp.u(n),'group-default-'||n,(array['Alex','Bao','Chi','Dara','Echo'])[n] from generate_series(1,5) n;
insert into atum.contacts(owner_user_id,contact_user_id)
 select pg_temp.u(1),pg_temp.u(n) from generate_series(2,5) n;
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.group_runtime_settings set creation_enabled=true,addressing_enabled=true,shared_agents_enabled=true;
update atum_private.private_advisory_runtime_settings set enabled=true;
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision,shared_persona_digest) values
 (pg_temp.u(10),pg_temp.u(1),'Planning','P',true,1,repeat('a',64)),
 (pg_temp.u(11),pg_temp.u(1),'Research','R',false,1,repeat('b',64)),
 (pg_temp.u(12),pg_temp.u(2),'Planning','P',true,1,repeat('c',64));
create function pg_temp.ensure_room(actor uuid,title text,humans uuid[],apps text[] default '{}',agents uuid[] default '{}',mode atum.conversation_context_mode default 'ordinary',op uuid default gen_random_uuid())
returns jsonb language sql as $$ select atum.ensure_group_conversation(actor,title,humans,apps,agents,mode,op) $$;
create temp table outcomes(label text primary key,result jsonb);
create function pg_temp.room(label text) returns uuid language sql stable as $$
 select (result->>'conversation_id')::uuid from outcomes o where o.label=room.label;
$$;
insert into outcomes values('first',pg_temp.ensure_room(pg_temp.u(1),null,array[pg_temp.u(2),pg_temp.u(3)],op=>pg_temp.u(100)));
select is((select title from atum.conversations where id=pg_temp.room('first')),'Alex, Bao, Chi','unnamed group uses participant names');
select is((select result->>'reused' from outcomes where label='first'),'false','first operation creates');
create temp table before_reuse as select group_revision,audience_revision,updated_at from atum.conversations where id=pg_temp.room('first');
insert into outcomes values('reused',pg_temp.ensure_room(pg_temp.u(1),'Ignored new name',array[pg_temp.u(3),pg_temp.u(2)],op=>pg_temp.u(101)));
select is(pg_temp.room('reused'),pg_temp.room('first'),'same identities in different order reuse with a new operation id');
select is((select result->>'reused' from outcomes where label='reused'),'true','reuse is explicit');
select is((select title from atum.conversations where id=pg_temp.room('first')),'Alex, Bao, Chi','reuse does not rename');
select is((select count(*)::integer from atum.conversation_membership_events where conversation_id=pg_temp.room('first')),1,'reuse emits no membership event');
select is((select row(group_revision,audience_revision,updated_at)::text from atum.conversations where id=pg_temp.room('first')),(select row(group_revision,audience_revision,updated_at)::text from before_reuse),'reuse preserves revisions and updated time');
select is((pg_temp.ensure_room(pg_temp.u(1),'Ignored new name',array[pg_temp.u(3),pg_temp.u(2)],op=>pg_temp.u(101))->>'replayed')::boolean,true,'reuse itself is durably replayable');
select is((select count(*)::integer from atum.desktop_messaging_operations where actor_user_id=pg_temp.u(1) and operation_id in (pg_temp.u(100),pg_temp.u(101))),2,'separate intents share the room in the existing operation ledger');
update atum.handles set display_name='Alex renamed' where user_id=pg_temp.u(1);
select is((pg_temp.ensure_room(pg_temp.u(1),null,array[pg_temp.u(2),pg_temp.u(3)],op=>pg_temp.u(100))->>'conversation_id')::uuid,pg_temp.room('first'),'name changes do not change the original request fingerprint');
select throws_ok($$select pg_temp.ensure_room(pg_temp.u(1),'different',array[pg_temp.u(2),pg_temp.u(3)],op=>pg_temp.u(100))$$,'23505','idempotency_conflict','same operation cannot change its input');
select is((pg_temp.ensure_room(pg_temp.u(2),'',array[pg_temp.u(1),pg_temp.u(3)])->>'conversation_id')::uuid,pg_temp.room('first'),'another active member reuses without a contact edge');
select is((select user_id from atum.conversation_participants where conversation_id=pg_temp.room('first') and role='owner' and left_at is null),pg_temp.u(1),'reuse does not transfer ownership');
insert into outcomes values('different',pg_temp.ensure_room(pg_temp.u(1),'Different',array[pg_temp.u(2)]));
select isnt(pg_temp.room('different'),pg_temp.room('first'),'different human membership creates another group');
insert into outcomes values('shared',pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2)],mode=>'shared_group'));
select isnt(pg_temp.room('different'),pg_temp.room('shared'),'privacy/context mode is part of identity');
insert into outcomes values('app',pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2)],array['moon']));
select isnt(pg_temp.room('app'),pg_temp.room('different'),'complete app roster differs from the intermediate human roster');
select is((select count(*)::integer from atum.conversation_participants where conversation_id=pg_temp.room('different') and participant_type='specialist'),0,'adding apps at creation never mutates an existing human group');
select is((select title from atum.conversations where id=pg_temp.room('app')),'Alex renamed, Bao, Moon','default title includes apps');
select is((pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2)],array['moon'])->>'conversation_id')::uuid,pg_temp.room('app'),'same room-level app membership reuses');
insert into outcomes values('agent',pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2)],agents=>array[pg_temp.u(10)],mode=>'shared_group'));
select isnt(pg_temp.room('agent'),pg_temp.room('shared'),'agent identity is part of the complete roster');
select is((select title from atum.conversations where id=pg_temp.room('agent')),'Alex renamed, Bao, Planning','default title includes agents');
select is((pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2)],agents=>array[pg_temp.u(10)],mode=>'shared_group')->>'conversation_id')::uuid,pg_temp.room('agent'),'same shared agent reuses');
insert into outcomes values('private',pg_temp.ensure_room(pg_temp.u(1),'',array[]::uuid[],agents=>array[pg_temp.u(10),pg_temp.u(11)],mode=>'private_advisory'));
select is((pg_temp.ensure_room(pg_temp.u(1),null,array[]::uuid[],agents=>array[pg_temp.u(11),pg_temp.u(10)],mode=>'private_advisory')->>'conversation_id')::uuid,pg_temp.room('private'),'private apps/agents groups reuse independent of selection order');
select is((select title from atum.conversations where id=pg_temp.room('private')),'Alex renamed, Planning, Research','private default includes selected agents');
select isnt((pg_temp.ensure_room(pg_temp.u(2),'',array[]::uuid[],agents=>array[pg_temp.u(12)],mode=>'private_advisory')->>'conversation_id')::uuid,pg_temp.room('private'),'another owner and same display name cannot reuse private history');
select throws_ok($$select pg_temp.ensure_room(pg_temp.u(2),'',array[]::uuid[],agents=>array[pg_temp.u(10)],mode=>'private_advisory')$$,'55000','advisor_unavailable','foreign private agent is still rejected');
select throws_ok($$select pg_temp.ensure_room(pg_temp.u(1),'',array[]::uuid[],agents=>array[pg_temp.u(10),pg_temp.u(10)],mode=>'private_advisory')$$,'22023','invalid_request','duplicate targets cannot collapse into a reusable set');
select throws_ok($$select atum.rename_group_conversation(pg_temp.u(1),pg_temp.room('first'),'',gen_random_uuid())$$,'22023','invalid_request','explicit rename still requires a name');
select throws_ok($$select pg_temp.ensure_room(pg_temp.u(1),repeat('😀',81),array[pg_temp.u(2)])$$,'22023','invalid_request','overlong names are still rejected');
update atum.handles set display_name=repeat('😀',80) where user_id in (pg_temp.u(4),pg_temp.u(5));
insert into outcomes values('long',pg_temp.ensure_room(pg_temp.u(1),'   ',array[pg_temp.u(4),pg_temp.u(5)]));
select ok((select char_length(title)=80 and title=btrim(title) and right(title,1)='…' from atum.conversations where id=pg_temp.room('long')),'long participant names stay within 80 Unicode characters');
select atum.add_group_participant(pg_temp.u(1),pg_temp.room('first'),pg_temp.u(4),gen_random_uuid());
insert into outcomes values('after_change',pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2),pg_temp.u(3)]));
select isnt(pg_temp.room('after_change'),pg_temp.room('first'),'matching uses current membership after an addition');
select atum.retire_group_conversation(pg_temp.u(1),pg_temp.room('after_change'),gen_random_uuid());
select isnt((pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2),pg_temp.u(3)])->>'conversation_id')::uuid,pg_temp.room('after_change'),'retired groups are excluded');
select atum.leave_group_conversation(pg_temp.u(2),pg_temp.room('different'),gen_random_uuid());
insert into atum.contacts(owner_user_id,contact_user_id) values(pg_temp.u(2),pg_temp.u(1));
select isnt((pg_temp.ensure_room(pg_temp.u(2),'',array[pg_temp.u(1)])->>'conversation_id')::uuid,pg_temp.room('different'),'a former member is not re-admitted by reuse');
select isnt((atum.create_group_conversation(pg_temp.u(1),'Legacy',array[pg_temp.u(2)],gen_random_uuid())->>'conversation_id')::uuid,(atum.create_group_conversation(pg_temp.u(1),'Legacy',array[pg_temp.u(2)],gen_random_uuid())->>'conversation_id')::uuid,'legacy create remains unchanged');
select is((pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2)])->>'conversation_id')::uuid,
 (select c.id from atum.conversations c where c.kind='group' and c.context_mode='ordinary' and c.retired_at is null
   and atum_private.group_roster_key(c.id)=jsonb_build_object('context','ordinary','humans',jsonb_build_array(pg_temp.u(1),pg_temp.u(2)),'apps','[]'::jsonb,'agents','[]'::jsonb)
   order by c.created_at,c.id limit 1),'existing duplicates resolve deterministically without merging');
select atum.set_conversation_block(pg_temp.u(2),atum.ensure_direct_conversation(pg_temp.u(2),pg_temp.u(3)),true);
select throws_ok($$select pg_temp.ensure_room(pg_temp.u(1),'',array[pg_temp.u(2),pg_temp.u(3),pg_temp.u(4)])$$,
 '42501','group_admission_blocked','blocked participants cannot turn create into successful reuse');
select ok(not has_function_privilege('anon','atum.ensure_group_conversation(uuid,text,uuid[],text[],uuid[],atum.conversation_context_mode,uuid)','execute'),'anonymous cannot use the service RPC');
select ok(not has_function_privilege('authenticated','atum.ensure_group_conversation(uuid,text,uuid[],text[],uuid[],atum.conversation_context_mode,uuid)','execute'),'authenticated role cannot forge the service actor');
select ok(has_function_privilege('service_role','atum.ensure_group_conversation(uuid,text,uuid[],text[],uuid[],atum.conversation_context_mode,uuid)','execute'),'service role can invoke guarded creation');
update atum.handles set display_name='Zed' where user_id=pg_temp.u(1);
select is(atum_private.group_default_title(array[pg_temp.u(1),pg_temp.u(2)],'{}','{}'),'Bao, Zed','default names sort by display name rather than identity');
select * from finish();
rollback;
