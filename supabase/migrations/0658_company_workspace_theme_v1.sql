-- Logo-derived Team Space appearance. The workspace already has RLS and no
-- client grants. Changing appearance never bumps membership or room generation.
begin;
set local lock_timeout = '10s';

alter table atum_private.company_workspaces
  add column theme_state text not null default 'neutral' check (theme_state in ('neutral','derived','off')),
  add column theme_revision bigint not null default 0 check (theme_revision between 0 and 9007199254740991),
  add column theme_avatar_revision bigint,
  add column theme_seed jsonb,
  add column theme_tokens jsonb,
  add column theme_updated_at timestamptz,
  add column theme_updated_by uuid references atum.principals(id),
  add constraint company_theme_complete check (
    (theme_state = 'derived' and theme_avatar_revision is not null and theme_avatar_revision > 0
      and theme_seed is not null and theme_tokens is not null)
    or (theme_state <> 'derived' and theme_avatar_revision is null and theme_seed is null and theme_tokens is null));

create function atum.company_workspace_theme_read(p_actor uuid, p_company uuid)
returns jsonb language plpgsql stable security definer set search_path=pg_catalog,pg_temp as $$
declare w atum_private.company_workspaces; current_logo boolean;
begin
  perform atum_private.company_role_v13(p_actor,p_company);
  select * into strict w from atum_private.company_workspaces where principal=p_company and retired_at is null;
  current_logo := w.theme_state='derived' and w.theme_avatar_revision=w.avatar_revision;
  return jsonb_build_object('companyId',p_company,'theme',jsonb_build_object(
    'avatarRevision',w.avatar_revision,'themeRevision',w.theme_revision,
    'state',case when current_logo then 'derived' when w.theme_state='off' then 'off' else 'neutral' end,
    'tokens',case when current_logo then w.theme_tokens end));
end $$;

-- p_rgb is separate from the untrusted input. Only the Shell service supplies
-- these twelve packed sRGB integers in the fixed light-then-dark order.
create function atum.company_workspace_theme_write(p_actor uuid,p_company uuid,p_input jsonb,p_rgb integer[])
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare
  w atum_private.company_workspaces; prior atum_private.company_admin_requests;
  request_key uuid; fingerprint jsonb; conflict jsonb;
  swatch jsonb; seed jsonb; tokens jsonb; next_state text := 'neutral';
  keys constant text[] := array['accent','onAccent','accentText','accentSoft','focusRing','sidebarWash'];
begin
  if p_input is null or jsonb_typeof(p_input)<>'object' or octet_length(p_input::text)>8192
    or not p_input ?& array['action','expectedAvatarRevision','expectedThemeRevision','requestId']
    or jsonb_typeof(p_input->'requestId')<>'string' or p_input->>'requestId' !~ '^[A-Za-z0-9_-]{1,128}$'
    or jsonb_typeof(p_input->'expectedAvatarRevision')<>'number'
    or jsonb_typeof(p_input->'expectedThemeRevision')<>'number'
    or p_input->>'expectedAvatarRevision' !~ '^[0-9]{1,16}$'
    or p_input->>'expectedThemeRevision' !~ '^[0-9]{1,16}$'
    or (p_input->>'expectedAvatarRevision')::numeric > 9007199254740991
    or (p_input->>'expectedThemeRevision')::numeric > 9007199254740991
    then raise exception 'matrix_invalid'; end if;
  if p_input->>'action'='reset' and (select count(*) from jsonb_object_keys(p_input))=4 then
    next_state := 'off';
  elsif p_input->>'action'='set' and (select count(*) from jsonb_object_keys(p_input))=6
    and jsonb_typeof(p_input->'selection')='number' and p_input->>'selection' ~ '^[0-3]$'
    and jsonb_typeof(p_input->'swatches')='array' then
    if jsonb_array_length(p_input->'swatches')>4 then raise exception 'matrix_invalid'; end if;
    for swatch in select value from jsonb_array_elements(p_input->'swatches') loop
      if jsonb_typeof(swatch)<>'object' or not swatch ?& array['l','c','h']
        or swatch - array['l','c','h'] <> '{}'::jsonb
        or jsonb_typeof(swatch->'l')<>'number' or (swatch->>'l')::numeric not between 0 and 1
        or jsonb_typeof(swatch->'c')<>'number' or (swatch->>'c')::numeric not between 0 and 0.4
        or jsonb_typeof(swatch->'h')<>'number' or (swatch->>'h')::numeric not between 0 and 360
        then raise exception 'matrix_invalid'; end if;
    end loop;
    swatch := p_input->'swatches'->((p_input->>'selection')::integer);
    if swatch is null and p_input->'swatches'<>'[]'::jsonb then raise exception 'matrix_invalid'; end if;
    if (swatch->>'c')::numeric>=0.04 and (swatch->>'l')::numeric between 0.15 and 0.93
      and (p_input->>'expectedAvatarRevision')::bigint>0 then
      next_state := 'derived';
      seed := swatch || jsonb_build_object('selection',p_input->'selection');
      if p_rgb is null or array_dims(p_rgb) is distinct from '[1:12]'
        or exists(select from unnest(p_rgb) n where n is null or n not between 0 and 16777215)
        then raise exception 'matrix_invalid'; end if;
      select jsonb_build_object(
        'light',jsonb_object_agg(keys[i],'#'||lpad(to_hex(p_rgb[i]),6,'0')),
        'dark',jsonb_object_agg(keys[i],'#'||lpad(to_hex(p_rgb[i+6]),6,'0')))
        into tokens from generate_series(1,6) i;
    end if;
  else raise exception 'matrix_invalid';
  end if;
  if tokens is null and p_rgb is not null then raise exception 'matrix_invalid'; end if;

  select * into w from atum_private.company_workspaces
    where principal=p_company and retired_at is null for update;
  if not found or atum_private.company_role_v13(p_actor,p_company) not in ('owner','admin')
    then raise exception 'matrix_denied'; end if;
  conflict := jsonb_build_object('error','matrix_409','avatarRevision',w.avatar_revision,
    'themeRevision',w.theme_revision);
  if w.avatar_revision<>(p_input->>'expectedAvatarRevision')::bigint then return conflict; end if;

  -- Namespace arbitrary request IDs for the existing UUID journal. Retain only
  -- a payload digest and revision, never a second palette or unselected swatches.
  request_key := substr(encode(sha256(convert_to('theme:'||p_company||':'||p_actor||':'||
    (p_input->>'requestId'),'UTF8')),'hex'),1,32)::uuid;
  fingerprint := to_jsonb(encode(sha256(convert_to(p_input::text,'UTF8')),'hex'));
  select * into prior from atum_private.company_admin_requests where request=request_key;
  if found then
    if prior.actor=p_actor and prior.company=p_company and prior.operation='workspace-theme'
      and prior.input=fingerprint and prior.result=to_jsonb(w.theme_revision)
      then return atum.company_workspace_theme_read(p_actor,p_company); end if;
    return conflict;
  end if;
  if w.theme_revision<>(p_input->>'expectedThemeRevision')::bigint then return conflict; end if;
  update atum_private.company_workspaces set theme_state=next_state,theme_revision=theme_revision+1,
    theme_avatar_revision=case when next_state='derived' then avatar_revision end,
    theme_seed=seed,theme_tokens=tokens,theme_updated_at=clock_timestamp(),theme_updated_by=p_actor
    where principal=p_company;
  insert into atum_private.company_admin_requests(actor,request,operation,company,input,result)
    values(p_actor,request_key,'workspace-theme',p_company,fingerprint,to_jsonb(w.theme_revision+1));
  return atum.company_workspace_theme_read(p_actor,p_company);
end $$;

revoke all on function atum.company_workspace_theme_read(uuid,uuid),
  atum.company_workspace_theme_write(uuid,uuid,jsonb,integer[]) from public,anon,authenticated,service_role;
grant execute on function atum.company_workspace_theme_read(uuid,uuid),
  atum.company_workspace_theme_write(uuid,uuid,jsonb,integer[]) to service_role;
commit;
