begin;
set local lock_timeout='10s';

drop trigger if exists company_project_summary_board_change on atum_private.company_board_cards;
drop trigger if exists company_project_summary_project_insert on atum_private.company_projects;
drop function if exists atum.company_project_task_open_v4(uuid,uuid,uuid,uuid);
drop function if exists atum.company_project_brief_correct_v4(uuid,uuid,uuid,jsonb);
drop function if exists atum.company_project_brain_read_v4(uuid,uuid,uuid);
drop function if exists atum_private.company_project_brain_marker_v4(uuid,uuid,text,jsonb);
drop function if exists atum.company_project_summary_commit_v4(uuid,text,uuid,jsonb);
drop function if exists atum_private.company_project_summary_evidence_valid_v4(uuid,uuid,jsonb,text[]);
drop function if exists atum_private.company_project_board_snapshot_v4(uuid,uuid);
drop function if exists atum_private.company_project_task_ref_v4(atum_private.company_board_cards);
drop function if exists atum_private.company_project_board_card_publishable(atum_private.company_board_cards,uuid);
drop function if exists atum_private.company_project_summary_board_changed();
drop function if exists atum_private.company_project_summary_set_ensure();
drop table atum_private.company_project_summary_requests_v4;
drop table atum_private.company_project_summary_corrections_v4;
drop table atum_private.company_project_summary_versions_v4;
drop table atum_private.company_project_summary_sets_v4;

commit;
