begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
  values(194,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true),('owner_reader',1,true);
insert into atum_private.cloud_controllers(id,active,capacity) values('19400000-0000-4000-8000-000000000001',true,4);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values('19400000-0000-4000-8000-000000000001',repeat('c',64));
select set_config('f.owner',atum.matrix_resolve_principal('https://authority.test/','handoff-owner')->>'principal',true);
select set_config('f.other',atum.matrix_resolve_principal('https://authority.test/','handoff-other')->>'principal',true);
select set_config('f.agent',atum.matrix_assign_agent(current_setting('f.owner')::uuid,
  'https://authority.test/','handoff-agent','@handoff-agent:authority.test')::text,true);
select atum.cloud_trial_decide(current_setting('f.owner')::uuid,gen_random_uuid(),'accept',194,1);

create function pg_temp.handoff_proof() returns setof text language plpgsql as $$
declare kind text; e jsonb; started jsonb; finished boolean; enrollment_id uuid; executor uuid; attempted timestamptz; refusal text;
  controller uuid:='19400000-0000-4000-8000-000000000001'; owner uuid:=current_setting('f.owner')::uuid;
begin
  foreach kind in array array['cloud','owner_reader'] loop
    if kind='cloud' then
      e:=atum.cloud_enrollment_create(owner,jsonb_build_object('requestId',gen_random_uuid(),
        'kind',kind,'agentPrincipal',current_setting('f.agent'),'ownerDevice','OWNER','disclosureVersion',1));
    else
      e:=atum.cloud_owner_reader_enrollment_create(owner,'https://authority.test/',jsonb_build_object(
        'requestId',gen_random_uuid(),'kind',kind,'ownerDevice','OWNER','disclosureVersion',1));
    end if;
    enrollment_id:=(e->'enrollment'->>'enrollmentId')::uuid;
    executor:=(e->'enrollment'->>'executorId')::uuid;
    return next is(atum.cloud_enrollment_handoff(owner,enrollment_id,'OWNER')->'enrollment'->>'state','provisioning',
      kind||': handoff before first poll does not invent a session');
    return next ok((select handoff_until>clock_timestamp() and handoff_until<=clock_timestamp()+interval '10 minutes'
      and owner_device='OWNER' and session_attempted_at is null from atum_private.cloud_enrollments where cloud_enrollments.id=enrollment_id),
      kind||': live owner handoff window is recorded before issuance');
    return next throws_ok(format('select atum.cloud_enrollment_handoff(%L,%L,%L)',current_setting('f.other'),enrollment_id,'OTHER'),
      'P0001','matrix_denied',kind||': foreign owner cannot alter handoff');
    started:=atum.cloud_controller_session_begin(controller,executor,repeat('c',64),'create');
    return next is(started->>'action','create',kind||': first session create survives early handoff');
    select session_attempted_at into attempted from atum_private.cloud_enrollments where cloud_enrollments.id=enrollment_id;
    return next is(atum.cloud_enrollment_handoff(owner,enrollment_id,'OWNER')->'enrollment'->>'state','provisioning',
      kind||': handoff during unknown issuance preserves provisioning');
    return next is((select session_attempted_at from atum_private.cloud_enrollments where cloud_enrollments.id=enrollment_id),attempted,
      kind||': handoff never resets the issuance fence');
    return next throws_ok(format('select atum.cloud_controller_session_begin(%L,%L,%L,%L)',controller,executor,repeat('c',64),'create'),
      'P0001','matrix_pending',kind||': unknown issuance never creates a second session');
    finished:=atum.cloud_controller_session_finish(controller,executor,repeat('c',64),(started->>'operationId')::uuid,
      case when kind='cloud' then 'Cloud194' else 'Reader194' end,clock_timestamp()+interval '30 minutes');
    return next ok(finished,kind||': exact session finishes after early handoff');
    -- 0212: a reader's first session makes it active; a cloud agent still
    -- waits for its controller's trust report, which needs no hand-off now.
    return next is((select state from atum_private.cloud_enrollments where cloud_enrollments.id=enrollment_id),
      case when kind='cloud' then 'awaiting_trust' else 'active' end,
      kind||': only session finish advances past provisioning');
    if kind='cloud' then
      return next is(atum.cloud_enrollment_handoff(owner,enrollment_id,'OWNER')->'enrollment'->>'state','awaiting_trust',
        kind||': handoff after session finish preserves awaiting trust');
    else
      refusal:='none';
      begin
        perform atum.cloud_enrollment_handoff(owner,enrollment_id,'OTHER');
      exception when others then get stacked diagnostics refusal=pg_exception_detail;
      end;
      return next is(refusal,'wrong_state',kind||': an active reader gets no handoff, so it is never rebound');
      return next is((select owner_device from atum_private.cloud_enrollments where cloud_enrollments.id=enrollment_id),'OWNER',
        kind||': the refused handoff leaves the reader bound to its Mac');
    end if;
    return next is((select trust from atum_private.cloud_enrollments where cloud_enrollments.id=enrollment_id),'pending',
      kind||': opening a window does not grant trust');
    perform atum.cloud_enrollment_revoke(owner,enrollment_id);
    return next throws_ok(format('select atum.cloud_enrollment_handoff(%L,%L,%L)',owner,enrollment_id,'OWNER'),
      'P0001','matrix_denied',kind||': revocation blocks handoff');
  end loop;
end $$;
select * from pg_temp.handoff_proof();
select ok(has_function_privilege('service_role','atum.cloud_enrollment_handoff(uuid,uuid,text)','EXECUTE'),
  'existing server handoff grant retained');
select ok(not has_function_privilege('authenticated','atum.cloud_enrollment_handoff(uuid,uuid,text)','EXECUTE'),
  'browser cannot bypass native owner authentication');
select ok(not has_function_privilege('anon','atum.cloud_enrollment_handoff(uuid,uuid,text)','EXECUTE'),
  'anonymous callers cannot open handoff');
select * from finish();
rollback;
