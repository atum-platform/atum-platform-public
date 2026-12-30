-- Roll back T3b1 only before any source, withdrawal or accepted request exists.
begin;

do $$
begin
  if exists(select 1 from atum_private.company_project_sources)
    or exists(select 1 from atum_private.company_project_source_requests) then
    raise exception 'unsafe_0227_rollback';
  end if;
end $$;

drop function if exists atum.company_project_sources_command(uuid,uuid,uuid,jsonb);
drop function if exists atum.company_project_sources_read(uuid,uuid,uuid);
drop function if exists atum_private.company_project_sources_document(uuid,uuid,uuid);
drop function if exists atum_private.company_project_source_authority(uuid,uuid,uuid,boolean);

drop table if exists atum_private.company_project_source_requests;
drop table if exists atum_private.company_project_sources;
drop table if exists atum_private.company_project_source_sets;

commit;
