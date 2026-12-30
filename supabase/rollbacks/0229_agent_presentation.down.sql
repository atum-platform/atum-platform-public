-- Presentation data is removable only while it remains entirely generated.
begin;

do $$ begin
  if exists(select 1 from atum.assistants where title is not null
    or mark_shape<>atum_private.assistant_default_mark_shape(id)
    or mark_color<>atum_private.assistant_default_mark_color(id)) then
    raise exception '0229 rollback refused: owner presentation data exists';
  end if;
end $$;

drop function atum.matrix_write_agent_presentation(uuid,uuid,bigint,text,text,text);
drop function atum.matrix_read_agent_presentation(uuid,uuid);

create or replace function atum_private.assistant_owner_projection(a atum.assistants)
returns jsonb language sql immutable set search_path='' as $$
  select jsonb_build_object('id',a.id,'identity_id',a.identity_id,
    'display_name',a.display_name,'slug',a.slug,'avatar',a.avatar,
    'avatar_url',a.avatar_url,'is_default',a.is_default,
    'lifecycle_revision',a.lifecycle_revision,'status',a.status,
    'identity_revision',a.identity_revision,'definition_revision',a.definition_revision);
$$;

create or replace function atum_private.assistant_identity_version()
returns trigger language plpgsql set search_path='' as $$
begin
  if old.status='retired' and new.status<>'retired' then
    raise exception 'assistant_retired' using errcode='55000';
  end if;
  if (new.display_name,new.avatar,new.avatar_url,new.status,new.identity_id)
     is distinct from
     (old.display_name,old.avatar,old.avatar_url,old.status,old.identity_id) then
    new.identity_revision:=old.identity_revision+1;
  else
    new.identity_revision:=old.identity_revision;
  end if;
  return new;
end $$;

drop trigger assistant_presentation_defaults on atum.assistants;
drop function atum_private.assistant_presentation_defaults();
alter table atum.assistants
  drop constraint assistants_mark_color_valid,
  drop constraint assistants_mark_shape_valid,
  drop constraint assistants_title_valid,
  drop column mark_color,
  drop column mark_shape,
  drop column title;
drop function atum_private.assistant_default_mark_color(uuid);
drop function atum_private.assistant_default_mark_shape(uuid);

commit;
