begin;
create extension if not exists pgtap with schema extensions;
select plan(10);

insert into auth.users(id,email,email_confirmed_at,created_at,updated_at) values
 ('10800000-0000-4000-8000-000000000001','group-avatar-owner@example.test',now(),now(),now());
insert into atum.handles(user_id,handle,display_name) values
 ('10800000-0000-4000-8000-000000000001','group-avatar-owner','Owner');
insert into atum.account_memberships(user_id,status,email_verified) values
 ('10800000-0000-4000-8000-000000000001','active',true);
insert into atum.assistants(id,owner_user_id,identity_id,display_name,avatar) values
 ('10800000-0000-4000-8000-000000000002','10800000-0000-4000-8000-000000000001','10800000-0000-4000-8000-000000000003','Harbor','');
update atum_private.group_runtime_settings set shared_agents_enabled=false;

create temporary table avatar_projection as select atum.shared_group_agent_json(
 '10800000-0000-4000-8000-000000000001','10800000-0000-4000-8000-000000000002',7) as body;
select ok(not (select body ? 'avatar' from avatar_projection),'an agent without a symbol uses the initial-letter fallback');
select ok(not (select body ? 'avatar_url' from avatar_projection),'an agent without a photo omits the optional URL');
select is((select body->>'membership_epoch' from avatar_projection),'7','membership identity survives optional-avatar normalization');
select is((select avatar from atum.assistants where id='10800000-0000-4000-8000-000000000002'),'','projection does not rewrite the stored registry value');

create temporary table avatar_capabilities as select atum.desktop_shared_group_capabilities(
 '10800000-0000-4000-8000-000000000001') as body;
select is((select body->'enabled' from avatar_capabilities),'false'::jsonb,'capability remains disabled');
select is((select jsonb_array_length(body->'assistant_catalog') from avatar_capabilities),1,'the disabled capability still returns the owner catalog');
select ok(not (select body->'assistant_catalog'->0 ? 'avatar' from avatar_capabilities),'the session catalog emits no invalid empty optional avatar');

update atum.assistants set avatar='☾',avatar_url='https://cdn.example.test/harbor.png'
 where id='10800000-0000-4000-8000-000000000002';
select is(atum.shared_group_agent_json('10800000-0000-4000-8000-000000000001','10800000-0000-4000-8000-000000000002')->>'avatar','☾','a configured symbol is preserved');
select is(atum.shared_group_agent_json('10800000-0000-4000-8000-000000000001','10800000-0000-4000-8000-000000000002')->>'avatar_url','https://cdn.example.test/harbor.png','a configured photo is preserved');
select ok(not has_function_privilege('authenticated','atum.shared_group_agent_json(uuid,uuid,bigint)','execute')
 and has_function_privilege('service_role','atum.shared_group_agent_json(uuid,uuid,bigint)','execute'),
 'replacing the projection preserves service-only access');
select * from finish();
rollback;
