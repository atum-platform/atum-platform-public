begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
create function pg_temp.ar_id(n integer) returns uuid language sql immutable as $$
  select ('98000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at) values
  (pg_temp.ar_id(1),'artifact-advisory-owner@example.test',now(),now()),
  (pg_temp.ar_id(2),'artifact-advisory-other@example.test',now(),now());
insert into atum.handles(user_id,handle,display_name) values
  (pg_temp.ar_id(1),'artifact-advisory-owner','Artifact Owner'),
  (pg_temp.ar_id(2),'artifact-advisory-other','Artifact Other');
insert into atum.account_memberships(user_id,status,email_verified) values
  (pg_temp.ar_id(1),'active',true),(pg_temp.ar_id(2),'active',true);
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.private_advisory_runtime_settings set enabled=true;

-- Real app/link rows: no replacement availability or membership functions.
create function pg_temp.ar_link(app_slug text, app_number integer) returns void language plpgsql as $$
declare resolved_app_id uuid; base integer := app_number*100;
begin
  select id into strict resolved_app_id from atum.apps where slug=app_slug;
  insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
    manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
    values(pg_temp.ar_id(base+1),resolved_app_id,'artifact-advisory-test','remote','https://' || app_slug || '.example',
      0,repeat('a',64),repeat('b',64),'approved','passed',repeat('c',64));
  update atum.apps set active_version_id=pg_temp.ar_id(base+1),status='active',
    advisory_context_profile='atum.turn-advisory/1' where id=resolved_app_id;
  insert into atum.app_subjects(id,app_id,user_id,subject_token)
    values(pg_temp.ar_id(base+2),resolved_app_id,pg_temp.ar_id(1),'ps_' || repeat(chr(65+app_number),43));
  insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch)
    values(pg_temp.ar_id(base+3),resolved_app_id,pg_temp.ar_id(1),pg_temp.ar_id(base+2),1);
  insert into atum.app_account_links(id,app_id,installation_id,subject_id,established_app_version_id,
    external_account_ref,link_origin,authority_state,linked_at)
    values(pg_temp.ar_id(base+4),resolved_app_id,pg_temp.ar_id(base+3),pg_temp.ar_id(base+2),pg_temp.ar_id(base+1),
      repeat(chr(70+app_number),43),'explicit','active',now());
end; $$;
select pg_temp.ar_link('moon',2);
select pg_temp.ar_link('andy',3);
create temporary table ar_room as select (atum.create_private_advisory_conversation(
  pg_temp.ar_id(1),'Artifact advisors','[{"target":{"type":"specialist","id":"moon"}},
  {"target":{"type":"specialist","id":"andy"}}]'::jsonb,pg_temp.ar_id(10))->>'conversation_id')::uuid as id;
create function pg_temp.ar_room() returns uuid language sql stable as $$ select id from ar_room $$;
select ok(atum.desktop_send_private_advisory_message(pg_temp.ar_id(1),pg_temp.ar_room(),pg_temp.ar_id(11),
  'Fixture artifact request','en',null,repeat('a',64),null) is not null,'owner send creates the canonical advisory round');

-- Publish through the real lease/provenance path, one serial advisor at a time.
create function pg_temp.ar_publish(job atum.private_advisory_turn_jobs) returns jsonb language sql as $$
  select atum.persist_private_advisory_turn_reply(job.id,job.lease_token,
    pg_temp.ar_id(case when job.specialist_id='moon' then 12 else 13 end),
    job.specialist_id || ' artifact',jsonb_build_array(
      jsonb_build_object('kind','artifact','resource_id',job.specialist_id || '-report',
        'type','document','title',initcap(job.specialist_id) || ' report','status','ready'),
      jsonb_build_object('kind','artifact','resource_id','shared-id',
        'type','document','title',initcap(job.specialist_id) || ' shared','status','ready')));
$$;
create temporary table ar_first as select * from atum.claim_private_advisory_specialist_jobs(1,30,pg_temp.ar_id(1),pg_temp.ar_room());
select ok((select specialist_id in ('moon','andy') from ar_first),'first serial advisor is claimed');
select is((select pg_temp.ar_publish(job)->>'state' from atum.private_advisory_turn_jobs job where id=(select id from ar_first)),
  'completed','first canonical reply is published');
create temporary table ar_second as select * from atum.claim_private_advisory_specialist_jobs(1,30,pg_temp.ar_id(1),pg_temp.ar_room());
select isnt((select specialist_id from ar_second),(select specialist_id from ar_first),'second claim targets the other advisor');
select is((select pg_temp.ar_publish(job)->>'state' from atum.private_advisory_turn_jobs job where id=(select id from ar_second)),
  'completed','second canonical reply is published');
create function pg_temp.ar_resolve(resource text) returns jsonb language sql stable as $$
  select atum.resolve_desktop_artifact_ref(pg_temp.ar_id(1),pg_temp.ar_room(),resource,null);
$$;
select is(pg_temp.ar_resolve('moon-report')->>'specialist','moon','private panel resolves Moon from the canonical reply');
select is(pg_temp.ar_resolve('andy-report')->>'specialist','andy','private panel resolves Andy independently');
select is(pg_temp.ar_resolve('moon-report')#>>'{resource_ref,title}','Moon report','canonical resource reference is preserved');
select is(pg_temp.ar_resolve('shared-id'),null::jsonb,'cross-app opaque id collision is denied');
select is(pg_temp.ar_resolve('unknown'),null::jsonb,'an unpublished resource cannot be resolved');
select is(atum.resolve_desktop_artifact_ref(pg_temp.ar_id(2),pg_temp.ar_room(),'moon-report',null),null::jsonb,'another user has no private artifact authority');
select is(atum.resolve_desktop_artifact_ref(pg_temp.ar_id(1),pg_temp.ar_room(),'moon-report','unexpected'),null::jsonb,'unsupported revision stays denied');

savepoint removed;
update atum.private_advisory_advisors set removed_at=clock_timestamp() where conversation_id=pg_temp.ar_room() and specialist_id='moon';
select is(pg_temp.ar_resolve('moon-report'),null::jsonb,'removing the source advisor revokes resolution');
select is(pg_temp.ar_resolve('andy-report')->>'specialist','andy','removing Moon preserves Andy authority');
select is(pg_temp.ar_resolve('shared-id'),null::jsonb,'removal cannot reinterpret an ambiguous resource as another app');
rollback to removed;
savepoint unlinked;
update atum.app_account_links set authority_state='unlinked',unlinked_at=clock_timestamp() where id=pg_temp.ar_id(204);
select is(pg_temp.ar_resolve('moon-report'),null::jsonb,'unlinking the source app revokes resolution');
rollback to unlinked;
savepoint retired;
update atum.conversations set retired_at=clock_timestamp() where id=pg_temp.ar_room();
select is(pg_temp.ar_resolve('moon-report'),null::jsonb,'retired advisory rooms cannot resolve private app artifacts');
rollback to retired;
savepoint recalled;
update atum.messages set recalled_at=clock_timestamp(),version=version+1 where id=pg_temp.ar_id(12);
select is(pg_temp.ar_resolve('moon-report'),null::jsonb,'recalled source reply cannot resolve an artifact');
rollback to recalled;
savepoint unproven;
update atum.private_advisory_turn_jobs set terminal_reply_id=null where terminal_reply_id=pg_temp.ar_id(12);
select is(pg_temp.ar_resolve('moon-report'),null::jsonb,'a reply without completed publication binding is denied');
rollback to unproven;
savepoint app_disabled;
update atum.apps set advisory_context_profile=null where slug='moon';
select is(pg_temp.ar_resolve('moon-report'),null::jsonb,'a disabled advisory app cannot resolve private artifacts');
rollback to app_disabled;
update atum_private.private_advisory_runtime_settings set enabled=false;
select is(pg_temp.ar_resolve('moon-report')->>'specialist','moon','pausing new advisory generation preserves existing authorized artifacts');

-- Ordinary multi-human groups retain the previous exclusion.
update atum_private.group_runtime_settings set creation_enabled=true;
insert into atum.contacts(owner_user_id,contact_user_id) values
  (pg_temp.ar_id(1),pg_temp.ar_id(2)),(pg_temp.ar_id(2),pg_temp.ar_id(1));
create temporary table ar_ordinary as select (atum.create_group_conversation(
  pg_temp.ar_id(1),'Ordinary room',array[pg_temp.ar_id(2)],pg_temp.ar_id(20))->>'conversation_id')::uuid as id;
insert into atum.messages(conversation_id,sender_type,sender_id,content,metadata)
  select id,'user',pg_temp.ar_id(1)::text,'Shared pointer',
    '{"resource_refs":[{"kind":"artifact","resource_id":"moon-report","type":"document","title":"Moon report","status":"ready"}]}'::jsonb
  from ar_ordinary;
select is(atum.resolve_desktop_artifact_ref(pg_temp.ar_id(1),(select id from ar_ordinary),'moon-report',null),null::jsonb,
  'ordinary shared rooms cannot resolve private specialist artifacts');
select ok(not has_function_privilege('authenticated','atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)','EXECUTE'),
  'authenticated browsers cannot bypass the desktop server');
select ok(has_function_privilege('service_role','atum.resolve_desktop_artifact_ref(uuid,uuid,text,text)','EXECUTE'),
  'the desktop server retains resolver execution');
select * from finish();
rollback;
