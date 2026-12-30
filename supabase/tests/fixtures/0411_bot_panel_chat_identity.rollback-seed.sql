-- Planless, COMMITTED seed for the 0411 standalone down/up proof (scripts/test-bot-panel-launch-native.sh).
-- Run on a disposable clone of the full lineage. State: a recorded human with a live 0411 (Matrix-ref) attempt; an
-- unrecorded human and another app's person with live principal-ID attempts; a receipted attempt.
begin;
insert into atum.principals(id,kind,state) values
 ('42000000-0000-4000-8000-000000000001','human','active'),('42000000-0000-4000-8000-000000000002','human','active'),
 ('42000000-0000-4000-8000-000000000003','human','active');
insert into atum.principal_identities(issuer,subject,principal) values
 ('https://mas.test','DOWN1','42000000-0000-4000-8000-000000000001'),('https://mas.test','DOWN2','42000000-0000-4000-8000-000000000002'),
 ('https://mas.test','DOWN3','42000000-0000-4000-8000-000000000003');
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
 values('42000000-0000-4000-8000-000000000001','https://mas.test','DOWN1','@down1:atumplatform.com');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,
 conformance_evidence_digest,conformance_checked_at,approved_at)
 values('42000000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000002','411.down','internal',2,repeat('1',64),'approved','passed',repeat('2',64),clock_timestamp(),clock_timestamp());
update atum.apps set status='active',active_version_id='42000000-0000-4000-8000-000000000010',launch_policy='linked_only' where id='00000000-0000-4000-8000-000000000002';
select atum.bot_api_app_register('00000000-0000-4000-8000-000000000002');
select atum.bot_api_operator_set_mode('00000000-0000-4000-8000-000000000002','bot_api','down seed');
select atum.bot_api_app_register('00000000-0000-4000-8000-000000000003');
-- live 0411 attempt for the recorded human (Matrix-ref id)
select atum.matrix_bot_panel_status('42000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002');
-- principal-ID attempts (the shape the restored 0400 function makes) for an unrecorded human, on both apps
insert into atum_private.bot_panel_bindings(app_id,principal) values
 ('00000000-0000-4000-8000-000000000002','42000000-0000-4000-8000-000000000002'),
 ('00000000-0000-4000-8000-000000000003','42000000-0000-4000-8000-000000000002'),
 ('00000000-0000-4000-8000-000000000002','42000000-0000-4000-8000-000000000003');
insert into atum_private.bot_panel_attempts(id,app_id,principal,app_version_id,user_id,revision) values
 ('42000000-0000-4000-8000-0000000000c1','00000000-0000-4000-8000-000000000002','42000000-0000-4000-8000-000000000002','42000000-0000-4000-8000-000000000010',
  atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person','42000000-0000-4000-8000-000000000002'),0),
 ('42000000-0000-4000-8000-0000000000c2','00000000-0000-4000-8000-000000000003','42000000-0000-4000-8000-000000000002','42000000-0000-4000-8000-000000000010',
  atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000003','person','42000000-0000-4000-8000-000000000002'),0);
insert into atum_private.bot_panel_attempts(id,app_id,principal,app_version_id,user_id,revision,receipt) values
 ('42000000-0000-4000-8000-0000000000c3','00000000-0000-4000-8000-000000000002','42000000-0000-4000-8000-000000000003','42000000-0000-4000-8000-000000000010',
  atum.bot_api_pairwise_id('00000000-0000-4000-8000-000000000002','person','42000000-0000-4000-8000-000000000003'),0,'{"state":"linked"}');
commit;
