-- Loss-averse rollback for 0221.
begin;

do $$
begin
  if exists(select 1 from atum.assistant_avatar_uploads where owner_principal is not null) then
    raise exception '0221 rollback refused: principal-owned avatar history exists';
  end if;
end $$;

drop function atum.matrix_clear_agent_avatar(uuid,uuid,uuid);
drop function atum.matrix_complete_agent_avatar_upload(uuid,uuid,uuid,uuid,text,text,bigint);
drop function atum.matrix_reserve_agent_avatar_upload(uuid,uuid,uuid,text);
drop function atum_private.matrix_agent_avatar_target(uuid,uuid,uuid,boolean);
drop index atum.assistant_avatar_uploads_principal_idx;
alter table atum.assistant_avatar_uploads drop constraint assistant_avatar_uploads_one_owner;
alter table atum.assistant_avatar_uploads drop column owner_principal;
alter table atum.assistant_avatar_uploads alter column owner_user_id set not null;

commit;
