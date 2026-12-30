begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(37);

-- The mapping table is a private service-side fact, never a browser/API table.
select ok((select relrowsecurity from pg_class where oid='atum_private.drive_mappings'::regclass),
  'Drive mappings keep RLS enabled');
select ok(not has_table_privilege('service_role','atum_private.drive_mappings','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated','atum_private.drive_mappings','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon','atum_private.drive_mappings','SELECT,INSERT,UPDATE,DELETE'),
  'no runtime/client role has direct Drive mapping access');
select ok(has_function_privilege('service_role',f,'EXECUTE')
  and not has_function_privilege('authenticated',f,'EXECUTE')
  and not has_function_privilege('anon',f,'EXECUTE')
  and not has_function_privilege('public',f,'EXECUTE'), f || ' is service-only')
  from unnest(array[
    'atum.drive_mapping_provision_begin(text,text)',
    'atum.drive_mapping_provision_finish(uuid,text,text)',
    'atum.drive_mapping_read(text,text)',
    'atum.drive_ingress_subject_check(text,text)'
  ]) f;
select ok(not has_function_privilege('service_role','atum_private.fence_drive_mapping_principal_state()','EXECUTE'),
  'the principal-state fence is trigger-only');
select ok(has_function_privilege('atum_drive_ingress','atum.drive_ingress_subject_check(text,text)','EXECUTE'),
  'the ingress role can execute its sole authorization projection');
-- The ingress role's whole allow-set is this reviewed function set, pinned exactly: this authorization
-- projection, 0184's first-connect request (supabase/tests/0184_drive_first_connect.test.sql) and
-- 0279's four company-file functions (their ACLs are pinned in
-- supabase/tests/0279_team_space_conversations_files.test.sql). deploy/drive/ci/run.sh pins the
-- same set against the real stack, plus 0582's Team Space file-index functions and 0588's read-only Drive share projections.
select is((select array_agg(p.oid::regprocedure::text order by p.oid::regprocedure::text collate "C")
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='atum' and has_function_privilege('atum_drive_ingress',p.oid,'EXECUTE')),
  array[
    -- 0659: Wave U3b Company GBrain scan claim/guard/observe and single-use revision read check (ingress-only).
    'atum.company_brain_manifest_observe(uuid,uuid,boolean,jsonb,jsonb,boolean,text)',
    'atum.company_brain_read_check(uuid,uuid,bigint)',
    'atum.company_brain_scan_claim()',
    'atum.company_brain_scan_guard(uuid,uuid)',
    'atum.company_drive_file_download_check_v12(uuid,uuid)',
    'atum.company_drive_file_ingress_check_v12(uuid,uuid)',
    'atum.company_drive_file_ingress_settle_v12(uuid,uuid,text,jsonb,text,integer,text,text)',
    'atum.company_drive_file_preview_settle_v12(uuid,text,text,integer)',
    -- 0614: the read-only Company Drive mount bearer (atd2_) is verified per request by the ingress.
    'atum.company_drive_mount_token_verify(text)',
    -- 0618: internal voice-capture file broker resolves an active human owner's personal Drive space.
    'atum.drive_capture_owner_space(uuid)',
    'atum.drive_ingress_provision_begin(text,text)','atum.drive_ingress_subject_check(text,text)',
    -- 0500: the host Drive mount bearer is verified per request by the ingress.
    'atum.drive_mount_token_verify(text)',
    'atum.drive_share_ingress_check(text,uuid,text)',
    'atum.drive_share_ingress_storage(text,uuid,text)',
    -- 0644: RD-9 Drive + durable TUS upload and create receipts (ingress-only, §5.2 C-order).
    'atum.drive_write_advance(text,text,jsonb)',
    'atum.drive_write_claim(text,text,jsonb)',
    'atum.drive_write_live_reservations()',
    'atum.drive_write_open(text,text,jsonb)',
    'atum.drive_write_read(text,text,uuid)',
    'atum.drive_write_reap(integer)',
    'atum.drive_write_settle(text,text,jsonb)',
    -- 0582: the upload broker indexes settled text and the provisioner prunes and backfills it,
    -- both as this one Drive role. Search itself stays service_role-only.
    'atum.team_space_file_index_backfill(uuid,integer)',
    'atum.team_space_file_index_backfill_settle(uuid,integer,text,text,text)',
    'atum.team_space_file_index_prune()','atum.team_space_index_file(uuid,integer,text,text,text)'],
  'the ingress role cannot execute another domain function');
select ok(not has_table_privilege('atum_drive_ingress','atum_private.drive_mappings','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress','atum.principals','SELECT,INSERT,UPDATE,DELETE'),
  'the ingress role cannot read or mutate private mappings or principals');

-- Inspecting private fixture rows needs the migration owner. The service-only
-- grants above prove the runtime boundary; no client role gains direct access.
reset role;
select set_config('t.issuer','https://drive-test.example/',true);
select set_config('t.subject','01JDRVCMPNXQ7R8S9T0V2W3X4Y',true);
select set_config('t.owner',atum.matrix_resolve_principal(current_setting('t.issuer'),current_setting('t.subject'))->>'principal',true);
select set_config('t.begin',atum.drive_mapping_provision_begin(current_setting('t.issuer'),current_setting('t.subject'))::text,true);
select is(current_setting('t.begin')::jsonb->>'state','provisioning','an existing active human gets one pending mapping');
select ok((select count(*) from atum_private.drive_mappings where principal=current_setting('t.owner')::uuid)=1
  and (select opencloud_user_id is null and personal_space_id is null from atum_private.drive_mappings
       where principal=current_setting('t.owner')::uuid),
  'the pending mapping is singular and has no unpublished external owner');
select ok((current_setting('t.begin')::jsonb->>'storageIdentity')::uuid is not null,
  'private storage identity is opaque and allocated by the server');
select is(atum.drive_mapping_provision_begin(current_setting('t.issuer'),current_setting('t.subject')),
  current_setting('t.begin')::jsonb,'a begin retry returns the same pending identity');
select set_config('t.claim',atum.drive_provision_claim()::text,true);
select is(current_setting('t.claim')::jsonb->>'principalState','active','the claim carries the current human state');
update atum.principals set state='suspended' where id=current_setting('t.owner')::uuid;
select is(atum.drive_provision_guard((current_setting('t.claim')::jsonb->>'id')::uuid,
  (current_setting('t.claim')::jsonb->>'leaseToken')::uuid)->>'principalState','suspended',
  'a live guard sees suspension after an active claim');
update atum.principals set state='active' where id=current_setting('t.owner')::uuid;
select is(atum.drive_provision_guard((current_setting('t.claim')::jsonb->>'id')::uuid,gen_random_uuid()),null::jsonb,
  'the guard cannot authorize a different lease token');
select is(atum.drive_provision_guard((current_setting('t.claim')::jsonb->>'id')::uuid,
  (current_setting('t.claim')::jsonb->>'leaseToken')::uuid)->>'principalState','active',
  'restoration can resume the same unfinished mapping under its live lease');
select lives_ok(format('select atum.drive_provision_settle(%L,%L,%L,%L)',
  current_setting('t.claim')::jsonb->>'id',current_setting('t.claim')::jsonb->>'leaseToken',
  'blocked','cs3_identity_mismatch'),'a confirmed provisioning identity mismatch can be retained as blocked');
select is((select blocked_reason from atum_private.drive_provision_outbox
  where id=(current_setting('t.claim')::jsonb->>'id')::uuid),'cs3_identity_mismatch',
  'the blocked provisioning failure is durable');
select is(atum.drive_provision_claim(),null::jsonb,'blocked provisioning is not blindly retried');
select set_config('t.finish',atum.drive_mapping_provision_finish(current_setting('t.owner')::uuid,'DriveUser-001','personal-space-001')::text,true);
select is(current_setting('t.finish')::jsonb->>'state','active','the trusted provisioner publishes the pending mapping once');
select is((select state from atum_private.drive_mappings where principal=current_setting('t.owner')::uuid),'active','the database records the active mapping');
select is((select username from atum_private.drive_mappings where principal=current_setting('t.owner')::uuid),current_setting('t.subject'),
  'the OpenCloud username is byte-identical to the immutable MAS subject');
select is(atum.drive_mapping_provision_finish(current_setting('t.owner')::uuid,'DriveUser-001','personal-space-001'),
  current_setting('t.finish')::jsonb,'an exact Graph completion replay is harmless');
select throws_ok(format('select atum.drive_mapping_provision_finish(%L,%L,%L)',current_setting('t.owner'),'DriveUser-CHANGED','personal-space-001'),
  'P0001','matrix_conflict','a completion cannot replace the OpenCloud user ID');
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),current_setting('t.subject'))->'mappingState','"active"'::jsonb,
  'the ingress obtains active mapping state only through its narrow fact function');

-- Resolution remains separate from Drive: an identity without a mapping is not
-- silently provisioned by the ingress checker.
select set_config('t.unprovisioned',atum.matrix_resolve_principal(current_setting('t.issuer'),'01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'principal',true);
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),'01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'known','true',
  'an existing but unenrolled human is known to the domain');
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),'01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'mappingState','absent',
  'an unprovisioned human has no Drive mapping and is refused by ingress');

-- A MAS subject assigned to an agent cannot become a human Drive subject.
select lives_ok(format('select atum.matrix_assign_agent(%L,%L,%L,%L)',current_setting('t.owner'),current_setting('t.issuer'),
  '01JDRVCMPNXQ7R8S9T0V2W3X5A','@agent-drive:drive-test.example'),
  'the fixture has a distinct agent MAS subject');
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),'01JDRVCMPNXQ7R8S9T0V2W3X5A'),
  '{"known": false, "boundAsAgent": true}'::jsonb,'an agent subject is an explicit ingress refusal fact');

-- Principal suspension is an immediate mapping fence even before an external
-- OpenCloud disable delivery completes; restore reactivates this account mapping.
update atum.principals set state='suspended' where id=current_setting('t.owner')::uuid;
select is((select state from atum_private.drive_mappings where principal=current_setting('t.owner')::uuid),'suspended',
  'suspension fences the active Drive mapping in the same transaction');
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),current_setting('t.subject'))->>'mappingState','suspended',
  'ingress observes the suspension fence');
update atum.principals set state='active' where id=current_setting('t.owner')::uuid;
select is((select state from atum_private.drive_mappings where principal=current_setting('t.owner')::uuid),'active',
  'restoring the human restores its existing Drive account mapping');
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),current_setting('t.subject'))->>'state','active',
  'ingress facts return the restored human state');
select throws_ok(format('select atum.drive_mapping_provision_begin(%L,%L)',current_setting('t.issuer'),'01JDRVCMPNXQ7R8S9T0V2W3X5A'),
  'P0001','matrix_denied','an agent MAS subject never starts a Drive mapping');
select throws_ok(format('select atum.drive_ingress_subject_check(%L,%L)',current_setting('t.issuer'),'not-a-subject'),
  'P0001','matrix_invalid','invalid subjects cannot be used as an ingress lookup oracle');

select * from finish();
rollback;
