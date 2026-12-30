-- Owner-editable assistant presentation metadata for phone and desktop.
--
-- The existing avatar URL remains the photo authority.  These fields are the
-- durable generated-mark fallback plus an optional title; they are identity
-- presentation, not model instructions and not Matrix profile state.
begin;

create function atum_private.assistant_default_mark_shape(p_id uuid)
returns text language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select (array[
    'circle','rounded_square','diamond','spark','clover','heart','flower',
    'drop','pebble','triangle','pentagon','star','hexagon'
  ]::text[])[1 + get_byte(uuid_send(p_id),0) % 13];
$$;

create function atum_private.assistant_default_mark_color(p_id uuid)
returns text language sql immutable strict set search_path=pg_catalog,pg_temp as $$
  select (array[
    'snow','earth','coral','orange','amber','mint','teal','blue','violet','pink','stone'
  ]::text[])[1 + get_byte(uuid_send(p_id),1) % 11];
$$;

alter table atum.assistants
  add column title text,
  add column mark_shape text,
  add column mark_color text;

create function atum_private.assistant_presentation_defaults()
returns trigger language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if new.mark_shape is null then
    new.mark_shape:=atum_private.assistant_default_mark_shape(new.id);
  end if;
  if new.mark_color is null then
    new.mark_color:=atum_private.assistant_default_mark_color(new.id);
  end if;
  return new;
end $$;

create trigger assistant_presentation_defaults
  before insert on atum.assistants for each row
  execute function atum_private.assistant_presentation_defaults();

update atum.assistants set
  mark_shape=atum_private.assistant_default_mark_shape(id),
  mark_color=atum_private.assistant_default_mark_color(id)
where mark_shape is null or mark_color is null;

alter table atum.assistants
  alter column mark_shape set not null,
  alter column mark_color set not null,
  add constraint assistants_title_valid check (
    title is null or (
      title=btrim(title) and char_length(title) between 1 and 80
      and title !~ '[\x00-\x1F\x7F]'
    )
  ),
  add constraint assistants_mark_shape_valid check (mark_shape in (
    'circle','rounded_square','diamond','spark','clover','heart','flower',
    'drop','pebble','triangle','pentagon','star','hexagon'
  )),
  add constraint assistants_mark_color_valid check (mark_color in (
    'snow','earth','coral','orange','amber','mint','teal','blue','violet','pink','stone'
  ));

-- Presentation edits share the existing identity CAS clock.  A concurrent
-- persona/name write therefore conflicts instead of silently overwriting a
-- title or mark chosen on another device.
create or replace function atum_private.assistant_identity_version()
returns trigger language plpgsql set search_path='' as $$
begin
  if old.status='retired' and new.status<>'retired' then
    raise exception 'assistant_retired' using errcode='55000';
  end if;
  if (new.display_name,new.avatar,new.avatar_url,new.status,new.identity_id,
      new.title,new.mark_shape,new.mark_color)
     is distinct from
     (old.display_name,old.avatar,old.avatar_url,old.status,old.identity_id,
      old.title,old.mark_shape,old.mark_color) then
    new.identity_revision:=old.identity_revision+1;
  else
    new.identity_revision:=old.identity_revision;
  end if;
  return new;
end $$;

create or replace function atum_private.assistant_owner_projection(a atum.assistants)
returns jsonb language sql immutable set search_path='' as $$
  select jsonb_build_object(
    'id',a.id,'identity_id',a.identity_id,'display_name',a.display_name,
    'slug',a.slug,'avatar',a.avatar,'avatar_url',a.avatar_url,
    'title',a.title,'mark_shape',a.mark_shape,'mark_color',a.mark_color,
    'is_default',a.is_default,'lifecycle_revision',a.lifecycle_revision,
    'status',a.status,'identity_revision',a.identity_revision,
    'definition_revision',a.definition_revision
  );
$$;

create function atum.matrix_read_agent_presentation(p_owner uuid,p_assistant uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants;
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  return jsonb_build_object(
    'profile','atum.agent-presentation/1',
    'assistant_id',a.id,
    'assistant_principal',a.principal,
    'title',a.title,
    'mark',jsonb_build_object('shape',a.mark_shape,'color',a.mark_color),
    'default_mark',jsonb_build_object(
      'shape',atum_private.assistant_default_mark_shape(a.id),
      'color',atum_private.assistant_default_mark_color(a.id)),
    'avatar_url',a.avatar_url,
    'identity_revision',a.identity_revision
  );
end $$;

create function atum.matrix_write_agent_presentation(
  p_owner uuid,p_assistant uuid,p_expected_identity_revision bigint,
  p_title text,p_mark_shape text,p_mark_color text)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare a atum.assistants; v_title text:=nullif(btrim(p_title),'');
begin
  a:=atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if p_expected_identity_revision is null or p_expected_identity_revision<1
    or (v_title is not null and (
      char_length(v_title)>80 or v_title ~ '[\x00-\x1F\x7F]'))
    or p_mark_shape not in (
      'circle','rounded_square','diamond','spark','clover','heart','flower',
      'drop','pebble','triangle','pentagon','star','hexagon')
    or p_mark_color not in (
      'snow','earth','coral','orange','amber','mint','teal','blue','violet','pink','stone')
  then raise exception 'matrix_invalid'; end if;

  if a.identity_revision in (p_expected_identity_revision,p_expected_identity_revision+1)
    and a.title is not distinct from v_title
    and a.mark_shape=p_mark_shape and a.mark_color=p_mark_color then
    return atum.matrix_read_agent_presentation(p_owner,p_assistant);
  end if;
  if a.identity_revision<>p_expected_identity_revision then
    raise exception 'revision_conflict' using errcode='PT409';
  end if;
  update atum.assistants set
    title=v_title,mark_shape=p_mark_shape,mark_color=p_mark_color,updated_at=now()
    where id=a.id;
  return atum.matrix_read_agent_presentation(p_owner,p_assistant);
end $$;

revoke all on function atum_private.assistant_default_mark_shape(uuid),
  atum_private.assistant_default_mark_color(uuid),
  atum_private.assistant_presentation_defaults()
  from public,anon,authenticated,service_role;
revoke all on function atum.matrix_read_agent_presentation(uuid,uuid),
  atum.matrix_write_agent_presentation(uuid,uuid,bigint,text,text,text)
  from public,anon,authenticated;
grant execute on function atum.matrix_read_agent_presentation(uuid,uuid),
  atum.matrix_write_agent_presentation(uuid,uuid,bigint,text,text,text)
  to service_role;

commit;
