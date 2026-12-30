-- Read-only predecessor and collision preflight for 0321_company_ai_identity.
-- It prints counts only and leaves no state behind.
begin read only;
set local statement_timeout = '60s';
set local lock_timeout = '2s';
set local search_path = pg_catalog, pg_temp;

do $preflight$
begin
  if to_regclass('atum_private.company_workspaces') is null
    or to_regclass('atum_private.company_channel_manager') is null
    or to_regclass('atum_private.company_project_readers') is null
    or to_regclass('atum_private.agent_home_placements') is null
    or to_regclass('atum_private.cloud_enrollments') is null
    or to_regprocedure('atum_private.cloud_controller_current(uuid,text)') is null
    or to_regprocedure('atum_private.company_project_reader_ready_room(uuid,uuid)') is null
  then raise exception '0321 preflight failed: predecessor surface is incomplete'; end if;
  if to_regclass('atum_private.company_ai_identity_jobs') is not null
    or to_regclass('atum_private.company_ai_agents') is not null
    or to_regprocedure('atum.company_ai_ensure(uuid)') is not null
  then raise exception '0321 preflight failed: 0321 is already applied or partial'; end if;
  if exists(select 1 from atum.matrix_agents m join atum.principals p on p.id=m.owner
      where p.kind='organization')
  then raise exception '0321 preflight failed: an organization already owns a Matrix agent'; end if;
end
$preflight$;

select jsonb_build_object(
  'activeCompanies',(select count(*) from atum_private.company_workspaces w
    join atum.principals p on p.id=w.principal
    where w.retired_at is null and p.kind='organization' and p.state='active'),
  'activeChannels',(select count(*) from atum_private.company_channels where state='active'),
  'organizationAgentCollisions',(select count(*) from atum.matrix_agents m
    join atum.principals p on p.id=m.owner where p.kind='organization')
) as company_ai_0321_preflight;
rollback;
