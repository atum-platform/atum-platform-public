-- Roll back T3b3 only before any brief or correction has been accepted.
begin;

do $$
begin
  if exists(select 1 from atum_private.company_project_brief_versions)
    or exists(select 1 from atum_private.company_project_brief_items)
    or exists(select 1 from atum_private.company_project_brief_corrections)
    or exists(select 1 from atum_private.company_project_brief_requests)
    or exists(select 1 from atum_private.company_project_brief_sets
      where current_version<>0 or current_base_version<>0) then
    raise exception 'unsafe_0232_rollback';
  end if;
end $$;

drop function atum.company_project_brief_correct(uuid,uuid,uuid,jsonb);
drop function atum.company_project_brief_read(uuid,uuid,uuid);
drop function atum.company_project_brief_commit(uuid,text,uuid,jsonb);
drop function atum_private.company_project_brief_document(uuid,uuid,uuid);
drop function atum_private.company_project_brief_commit(uuid,text,uuid,jsonb);
drop function atum_private.company_project_brief_generation_valid(jsonb);
drop function atum_private.company_project_brief_gap_valid(jsonb);

drop table atum_private.company_project_brief_requests;
drop table atum_private.company_project_brief_corrections;
drop table atum_private.company_project_brief_items;
drop table atum_private.company_project_brief_versions;
drop table atum_private.company_project_brief_sets;

commit;
