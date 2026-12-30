begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(22);

-- The public ingress's whole database authority: the reviewed function set, no table. Its fact projection, this
-- first-connect request and, since 0279, the four company-file functions that check and settle
-- uploads, downloads and previews (0160 and deploy/drive/ci/run.sh pin the same set).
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
    -- 0588: the ingress checks and serves a revocable Drive share by its bearer (identity-forward).
    'atum.drive_share_ingress_check(text,uuid,text)','atum.drive_share_ingress_storage(text,uuid,text)',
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
  'the ingress role executes exactly its fact projection, the first-connect request, the four company-file functions, the two Drive share functions and the four Team Space file-index functions');
select ok(not has_function_privilege('anon','atum.drive_ingress_provision_begin(text,text)','EXECUTE')
  and not has_function_privilege('authenticated','atum.drive_ingress_provision_begin(text,text)','EXECUTE')
  and not has_function_privilege('public','atum.drive_ingress_provision_begin(text,text)','EXECUTE'),
  'no client role can request Drive provisioning');
select ok(not has_table_privilege('atum_drive_ingress','atum_private.drive_mappings','SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress','atum_private.drive_provision_outbox','SELECT,INSERT,UPDATE,DELETE'),
  'the ingress role still reads and writes no table');

select set_config('t.issuer','https://drive-first.example/',true);
select set_config('t.subject','01JF1RSTC0NNECT00000000001',true);
select set_config('t.person',atum.matrix_resolve_principal(current_setting('t.issuer'),current_setting('t.subject'))->>'principal',true);

select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),current_setting('t.subject')),'{"state": "provisioning"}'::jsonb,
  'a known, active human without a mapping gets a pending one; the ingress learns only its state');
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),current_setting('t.subject')),'{"state": "provisioning"}'::jsonb,
  'a retry, or a concurrent first request, answers the same');
select is((select count(*)::integer from atum_private.drive_mappings where principal=current_setting('t.person')::uuid),1,
  'one mapping per person');
select is((select count(*)::integer from atum_private.drive_provision_outbox where principal=current_setting('t.person')::uuid and action='provision'),1,
  'one provisioning event for the private worker');
select is(atum.drive_mapping_provision_begin(current_setting('t.issuer'),current_setting('t.subject'))->>'state','provisioning',
  'the shell''s drive/account route meets the same canonical mapping');
select is((select count(*)::integer from atum_private.drive_provision_outbox where principal=current_setting('t.person')::uuid),1,
  'and adds no second event');
select is((select username from atum_private.drive_mappings where principal=current_setting('t.person')::uuid),current_setting('t.subject'),
  'the OpenCloud username is the person''s own MAS subject, byte for byte');

select lives_ok(format('select atum.drive_mapping_provision_finish(%L,%L,%L)',current_setting('t.person'),'FirstUser-001','storage$first-space'),
  'the private provisioner publishes the account');
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),current_setting('t.subject')),'{"state": "active"}'::jsonb,
  'a published account answers active');
select is(atum.drive_ingress_subject_check(current_setting('t.issuer'),current_setting('t.subject'))->>'personalSpaceId','storage$first-space',
  'the ingress authorizes space paths by the published personal space');

-- Nobody else qualifies, and nothing is recorded for them.
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),'01JF1RSTC0NNECT0000000000X'),'{"state": "refused"}'::jsonb,
  'a subject the platform never resolved is refused (no principal is minted)');
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),'not-a-subject'),'{"state": "refused"}'::jsonb,
  'a malformed subject is refused');
select is(atum.drive_ingress_provision_begin('https://other-issuer.example/',current_setting('t.subject')),'{"state": "refused"}'::jsonb,
  'the same subject under another issuer is refused');
select lives_ok(format('select atum.matrix_assign_agent(%L,%L,%L,%L)',current_setting('t.person'),current_setting('t.issuer'),
  '01JF1RSTC0NNECT0000000000A','@agent-first:drive-first.example'),'the fixture has an agent MAS subject');
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),'01JF1RSTC0NNECT0000000000A'),'{"state": "refused"}'::jsonb,
  'an agent''s MAS account never gets a Drive account');
select set_config('t.suspended',atum.matrix_resolve_principal(current_setting('t.issuer'),'01JF1RSTC0NNECT00000000002')->>'principal',true);
update atum.principals set state='suspended' where id=current_setting('t.suspended')::uuid;
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),'01JF1RSTC0NNECT00000000002'),'{"state": "refused"}'::jsonb,
  'a suspended human is refused');
select is((select count(*)::integer from atum_private.drive_mappings
  where subject in ('01JF1RSTC0NNECT0000000000X','01JF1RSTC0NNECT0000000000A','01JF1RSTC0NNECT00000000002')),0,
  'nothing was recorded for anyone refused');

-- A deleted account keeps its tombstone and its space: never provisioned again, never reused.
update atum_private.drive_mappings set state='deleted',updated_at=clock_timestamp() where principal=current_setting('t.person')::uuid;
select is(atum.drive_ingress_provision_begin(current_setting('t.issuer'),current_setting('t.subject')),'{"state": "refused"}'::jsonb,
  'a deletion tombstone is never provisioned again');
select set_config('t.third',atum.matrix_resolve_principal(current_setting('t.issuer'),'01JF1RSTC0NNECT00000000003')->>'principal',true);
select set_config('t.third_begin',atum.drive_mapping_provision_begin(current_setting('t.issuer'),'01JF1RSTC0NNECT00000000003')::text,true);
select throws_ok(format('select atum.drive_mapping_provision_finish(%L,%L,%L)',current_setting('t.third'),'ThirdUser-001','storage$first-space'),
  '23505',null,'a personal space already published for one person is never published for another');

select * from finish();
rollback;
