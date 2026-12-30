-- Committed (not rolled back) rows for the 0409 rollback/reapply proof: a company, a directly added
-- member, and a non-default direct-add policy. Not a pgTAP file: it has no plan.
\set ON_ERROR_STOP on
select atum.matrix_resolve_principal('https://add-rollback.test','owner')->>'principal' as owner \gset
select atum.matrix_resolve_principal('https://add-rollback.test','added')->>'principal' as added \gset
select atum.matrix_human_user_record(:'owner'::uuid,'https://add-rollback.test','owner','@owner:add-rollback.test') \gset
select atum.matrix_human_user_record(:'added'::uuid,'https://add-rollback.test','added','@added:add-rollback.test') \gset
insert into atum_private.company_creation_allowlist(principal,note) values(:'owner'::uuid,'0409 rollback');
select atum.company_workspace_command_v11(:'owner'::uuid,'create',null,
  jsonb_build_object('requestId',gen_random_uuid(),'displayName','Rollback'))#>>'{company,id}' as company \gset
select atum.company_member_add_v112(:'owner'::uuid,:'company'::uuid,
  jsonb_build_object('requestId',gen_random_uuid(),'target',jsonb_build_object('kind','matrixUser','memberMatrixUser','@added:add-rollback.test'),'role','member'))->>'outcome' as outcome \gset
\if :{?outcome}
\else
\quit 1
\endif
update atum_private.company_workspaces set company_direct_add_policy='admins' where principal=:'company'::uuid;
