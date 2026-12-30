-- Committed Team Space state for the 0278 rollback proof in scripts/test-cloud-native.sh.
-- Run it against a disposable clone at the 0279 head. It drives only shipped RPCs and, on
-- purpose, only the pre-C2 channel entry point: the 1.4 channel commands journal every call
-- in company_channel_v14_requests, and 0278's rollback refuses that journal by design.
--
-- Result: one company with #general plus one public channel (both bound to a room), two
-- members who still hold first-generation admissions in both, and one member who left
-- through a recorded Matrix ban in both rooms (membership `removed`).
begin;
create function pg_temp.reconcile_channel(p_company uuid,p_channel uuid) returns jsonb language plpgsql as $$
declare v_plan jsonb; v_invited jsonb; v_banned jsonb; v_possible jsonb;
begin
  v_plan:=atum.company_channel_room_plan_v11(current_setting('s.controller')::uuid,repeat('c',64),
    p_company,p_channel,1);
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_invited from jsonb_array_elements(v_plan->'desiredRecipients') e;
  select coalesce(jsonb_agg(to_jsonb(e->>'memberRef') order by e->>'memberRef'),'[]'::jsonb)
    into v_banned from jsonb_array_elements(v_plan->'exclusions') e where e ? 'userId';
  select coalesce(jsonb_agg(to_jsonb(e->>'userId') order by e->>'userId'),'[]'::jsonb)
    into v_possible from jsonb_array_elements(v_plan->'possibleGrants') e;
  return atum.company_channel_room_reconciled_v11(current_setting('s.controller')::uuid,repeat('c',64),
    p_company,p_channel,jsonb_build_object('schemaVersion',2,'companyId',p_company,'channelId',p_channel,
      'planGeneration',(v_plan->>'planGeneration')::bigint,'invitedMemberRefs',v_invited,
      'bannedMemberRefs',v_banned,'witnessedPossibleGrantUserIds',v_possible,
      'metadataRevision',(v_plan#>>'{metadata,metadataRevision}')::bigint,'policyWitness',repeat('a',64),
      'fence',jsonb_build_object('assignmentEpoch',1,'holderId',current_setting('s.holder')::uuid,
        'leaseToken',current_setting('s.lease'))));
end $$;

select set_config('s.issuer','https://rollback-seed.invalid/'||gen_random_uuid(),true);
select set_config('s.owner',atum.matrix_resolve_principal(current_setting('s.issuer'),'owner')->>'principal',true);
select set_config('s.stay',atum.matrix_resolve_principal(current_setting('s.issuer'),'stay')->>'principal',true);
select set_config('s.leaver',atum.matrix_resolve_principal(current_setting('s.issuer'),'leaver')->>'principal',true);
insert into atum_private.aliases(handle,state,principal,generation,policy_version) values
  ('seed_stay','assigned',current_setting('s.stay')::uuid,1,1),
  ('seed_leaver','assigned',current_setting('s.leaver')::uuid,1,1);
insert into atum_private.company_creation_allowlist(principal,note) values(current_setting('s.owner')::uuid,'rollback seed');
select set_config('s.company',(atum.company_workspace_command_v11(current_setting('s.owner')::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Rollback seed'))#>>'{company,id}'),true);

-- The room manager that reconciles both rooms.
select set_config('s.controller',gen_random_uuid()::text,true);
insert into atum_private.cloud_controllers(id) values(current_setting('s.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('s.controller')::uuid,repeat('c',64));
select atum.company_channel_manager_assign(current_setting('s.controller')::uuid,repeat('c',64),
  current_setting('s.issuer'),'ROLLBACKSEEDMANAGER','@manager:rollback-seed.invalid');
select set_config('s.executor',(select executor::text from atum_private.company_channel_manager where singleton),true);
select set_config('s.holder',gen_random_uuid()::text,true);
select set_config('s.lease',atum.company_channel_manager_controller(current_setting('s.controller')::uuid,repeat('c',64),
  current_setting('s.executor')::uuid,jsonb_build_object('operation','lease-acquire','holderId',
    current_setting('s.holder')::uuid,'assignmentEpoch',1))#>>'{leaseToken}',true);

do $seed$
declare v_company uuid:=current_setting('s.company')::uuid; v_owner uuid:=current_setting('s.owner')::uuid;
  v_invitation uuid; v_general uuid; v_public uuid; v_subject text; v_state text;
begin
  -- Hire first: the pre-C2 create below admits exactly the roster active at that moment.
  foreach v_subject in array array['stay','leaver'] loop
    v_invitation:=(atum.company_admin_command(v_owner,'invitation-create',v_company,null,jsonb_build_object(
      'requestId',gen_random_uuid(),'memberHandle','seed_'||v_subject,'role','member'))#>>'{invitation,id}')::uuid;
    perform atum.company_admin_command(current_setting('s.'||v_subject)::uuid,'invitation-accept',v_company,
      v_invitation,jsonb_build_object('requestId',gen_random_uuid(),'action','accept'));
  end loop;
  foreach v_subject in array array['owner','stay','leaver'] loop
    perform atum.matrix_human_user_record(current_setting('s.'||v_subject)::uuid,current_setting('s.issuer'),
      v_subject,'@'||v_subject||':rollback-seed.invalid');
  end loop;

  select id into v_general from atum_private.company_channels where company=v_company and system_key='default';
  v_public:=(atum.company_channel_command(v_owner,'create',v_company,null,jsonb_build_object(
    'requestId',gen_random_uuid(),'displayName','Seed public'))#>>'{channel,id}')::uuid;
  update atum_private.company_channels set state='active' where id in (v_general,v_public);
  update atum_private.company_channel_rooms set create_attempted=true,
    room='!seed-'||channel::text||':rollback-seed.invalid',room_digest=repeat('7',64)
    where channel in (v_general,v_public);
  perform pg_temp.reconcile_channel(v_company,v_general);
  perform pg_temp.reconcile_channel(v_company,v_public);

  perform atum.company_workspace_command_v11(v_owner,'remove-member',v_company,jsonb_build_object(
    'requestId',gen_random_uuid(),'memberRef',atum_private.company_member_ref(v_company,
      current_setting('s.leaver')::uuid)));
  select state into v_state from atum_private.company_memberships
    where company=v_company and member=current_setting('s.leaver')::uuid;
  if v_state<>'revoking' then raise exception 'seed: the removal did not wait for the ban witness (%)',v_state; end if;
  perform pg_temp.reconcile_channel(v_company,v_general);
  perform pg_temp.reconcile_channel(v_company,v_public);
  select state into v_state from atum_private.company_memberships
    where company=v_company and member=current_setting('s.leaver')::uuid;
  if v_state<>'removed' then raise exception 'seed: the removal did not complete (%)',v_state; end if;
end $seed$;
commit;
