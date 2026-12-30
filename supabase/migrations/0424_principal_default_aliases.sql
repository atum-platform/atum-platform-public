-- HANDLES-BELOW-NAMES: every live principal has a canonical public alias.
-- Reuse 0154's policy, lock, operator assignment and append-only audit. Never
-- reclaim held/reserved/quarantined names. Organizations are supported by the
-- existing alias policy (human/organization names omit _bot).
begin;
-- Fail closed on predecessor drift; verified against read-only production prosrc.
do $$ begin
  if (select md5(prosrc) from pg_proc where oid='atum_private.alias_principal_live(atum.principals)'::regprocedure) is distinct from 'd24849bde47d3e11d2c63ab8c72d5bbf' then raise exception '0424 predecessor drift: atum_private.alias_principal_live(atum.principals)'; end if;
  if (select md5(prosrc) from pg_proc where oid='atum.alias_directory_contacts(uuid,text[])'::regprocedure) is distinct from '5fb75509a81263a64eb5ab7b6beb28d3' then raise exception '0424 predecessor drift: atum.alias_directory_contacts(uuid,text[])'; end if;
end $$;
create or replace function atum_private.alias_principal_live(p atum.principals) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select p.state = 'active'
    and not exists (select 1 from atum_private.company_workspaces w
      where w.retired_at is not null and (w.principal=p.id
        or w.principal in (select m.owner from atum.matrix_agents m where m.principal=p.id)
        or w.principal in (select c.company from atum_private.company_ai_agents c where c.agent=p.id)
        or w.principal in (select b.company from atum_private.company_private_cos_bindings b where b.agent=p.id)))
    and (p.kind<>'app' or exists(select 1 from atum_private.app_bots b where b.principal=p.id)
      or exists(select 1 from atum.matrix_agents m where m.principal=p.id))
    and (p.kind <> 'agent'
      or exists (select 1 from atum.assistants s where s.principal=p.id and s.status='active')
      or exists (select 1 from atum_private.company_ai_agents c where c.agent=p.id and c.enabled)
      or exists (select 1 from atum_private.company_private_cos_bindings b
        join atum_private.company_private_cos_pairs c using(membership_incarnation)
        join atum_private.company_memberships m on m.company=b.company and m.member=b.member
        where b.agent=p.id and c.state in ('preparing','ready') and m.state='active'))
    and not exists (select 1 from atum.matrix_agents m join atum.principals o on o.id=m.owner
      where m.principal=p.id and o.state<>'active')
$$;

-- Profile facts supplied only by authenticated server provisioning or the reviewed
-- allocation manifest. No passwords, email addresses, Matrix credentials or legacy joins.
create table atum_private.principal_handle_names (
  principal uuid primary key references atum.principals(id),
  display_name text check(display_name is null or length(display_name)<=256),
  source text not null check(source in ('matrix_profile','provisioning','manifest')),
  updated_at timestamptz not null default clock_timestamp()
);
alter table atum_private.principal_handle_names enable row level security;
revoke all on atum_private.principal_handle_names from public, anon, authenticated, service_role;

-- Canonical principals deliberately have no auth.users/profile FK (0132/0135).
-- Human display names live in Synapse, not this SQL database; the recorded
-- Matrix localpart is the available server-side username fallback. Do not join
-- legacy auth.users/handles by a coincidentally equal UUID or email.
create function atum_private.alias_default_name(p atum.principals) returns text
language sql stable set search_path = pg_catalog, pg_temp as $$
  select coalesce(
    (select nullif(btrim(n.display_name),'') from atum_private.principal_handle_names n where n.principal=p.id),
    (select nullif(btrim(s.display_name),'') from atum.assistants s where s.principal=p.id),
    (select nullif(btrim(b.display_name),'') from atum_private.app_bots b where b.principal=p.id),
    (select nullif(btrim(a.display_name),'') from atum.matrix_agents m join atum.apps a on a.id=m.app_id where m.principal=p.id),
    (select nullif(btrim(c.display_name),'') from atum_private.company_workspaces c where c.principal=p.id),
    null::text)
$$;

-- No unaccent extension dependency. Explicit Vietnamese precomposed letters,
-- plus combining-mark removal for names received in decomposed Unicode form.
create function atum_private.alias_default_candidates(p_name text, p_kind text, p_id uuid) returns setof text
language plpgsql immutable set search_path = pg_catalog, pg_temp as $$
declare
  stem text;
  suffix text := case when p_kind in ('agent','app') then '_bot' else '' end;
  numbered text;
  n integer;
begin
  stem := lower(coalesce(p_name,''));
  stem := translate(stem,
    'àáạảãâầấậẩẫăằắặẳẵèéẹẻẽêềếệểễìíịỉĩòóọỏõôồốộổỗơờớợởỡùúụủũưừứựửữỳýỵỷỹđÀÁẠẢÃÂẦẤẬẨẪĂẰẮẶẲẴÈÉẸẺẼÊỀẾỆỂỄÌÍỊỈĨÒÓỌỎÕÔỒỐỘỔỖƠỜỚỢỞỠÙÚỤỦŨƯỪỨỰỬỮỲÝỴỶỸĐ',
    'aaaaaaaaaaaaaaaaaeeeeeeeeeeeiiiiiooooooooooooooooouuuuuuuuuuuyyyyydaaaaaaaaaaaaaaaaaeeeeeeeeeeeiiiiiooooooooooooooooouuuuuuuuuuuyyyyyd');
  stem := regexp_replace(normalize(stem,NFD), U&'[\0300-\036f]', '', 'g');
  stem := btrim(regexp_replace(stem, '[^a-z0-9]+', '_', 'g'),'_');
  if suffix <> '' then stem := regexp_replace(stem, '_bot$', ''); end if;
  if stem <> '' then
    if stem !~ '^[a-z]' then stem := 'user_' || stem; end if;
    if length(stem) < 3 and suffix = '' then stem := stem || '_user'; end if;
    for n in 0..31 loop
      numbered := case when n=0 then '' else (n+1)::text end;
      return next rtrim(left(stem,32-length(suffix)-length(numbered)),'_') || numbered || suffix;
    end loop;
  end if;
  -- Stable readable fallback; no transformed MXID or 30-character hex identity.
  for n in 0..99 loop
    return next case when suffix='' then 'user' else 'helper' end
      || ((('x'||substr(md5(p_id::text),1,8))::bit(32)::bigint + n) % 1000000)::text || suffix;
  end loop;
end $$;

-- Company aliases and member aliases are the authorities for CoS defaults.
-- Dependencies are allocated first, so backfill/provisioning order cannot produce
-- a generic CoS name. Existing agent assignments are never renamed here.
create function atum_private.alias_cos_candidates(p_company text,p_member text default null) returns setof text
language plpgsql immutable set search_path=pg_catalog,pg_temp as $$
declare n integer; numbered text; company_part text; member_part text; begin
  if p_company is null then raise exception 'alias_company_required'; end if;
  for n in 0..31 loop
    numbered:=case when n=0 then '' else (n+1)::text end;
    if p_member is null then
      return next rtrim(left(p_company,22-length(numbered)),'_') || '_cos' || numbered || '_bot';
    else
      -- Keep the company first; trim the member before trimming a too-long company.
      company_part:=rtrim(left(p_company,24-length(numbered)),'_');
      member_part:=rtrim(left(p_member,25-length(company_part)-length(numbered)),'_');
      return next company_part || '_' || member_part || numbered || '_bot';
    end if;
  end loop;
end $$;

create function atum_private.alias_principal_candidates(p atum.principals) returns setof text
language plpgsql set search_path=pg_catalog,pg_temp as $$
declare company_id uuid; member_id uuid; registered text; company_handle text; member_handle text; begin
  select handle into registered from atum_private.app_bots where principal=p.id;
  if found then return next registered; return; end if;
  select company into company_id from atum_private.company_ai_agents where agent=p.id;
  if not found then
    select company,member into company_id,member_id from atum_private.company_private_cos_bindings where agent=p.id;
  end if;
  if company_id is not null then
    perform atum_private.ensure_principal_alias(company_id);
    select handle into company_handle from atum_private.aliases where principal=company_id and state='assigned';
    if member_id is not null then
      perform atum_private.ensure_principal_alias(member_id);
      select handle into member_handle from atum_private.aliases where principal=member_id and state='assigned';
      if member_handle is null then raise exception 'alias_member_required'; end if;
    end if;
    return query select * from atum_private.alias_cos_candidates(company_handle,member_handle);
    return;
  end if;
  return query select * from atum_private.alias_default_candidates(atum_private.alias_default_name(p),p.kind,p.id);
end $$;

create function atum_private.ensure_principal_alias(p_principal uuid) returns void
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  p atum.principals;
  a atum_private.aliases;
  h text;
  registered text;
  policy_exception boolean;
begin
  -- Same per-principal serialization as claims/renames. This function is private;
  -- callers cannot nominate another principal or bypass the naming policy.
  select * into p from atum.principals where id = p_principal;
  if not found or not atum_private.alias_principal_live(p) then return; end if;
  select handle into registered from atum_private.app_bots where principal=p.id;
  if registered is not null and exists(select 1 from atum_private.aliases where principal=p.id and state='assigned' and handle<>registered) then
    raise exception 'alias_app_bot_mismatch' using errcode='23514';
  end if;
  if exists (select 1 from atum_private.aliases where principal = p.id and state = 'assigned') then return; end if;
  for h in select * from atum_private.alias_principal_candidates(p) loop
    -- Adoption of an operator-registered app spelling uses the existing audited
    -- reserved-root exception, never a different derived spelling or suffix.
    policy_exception:=registered is not null and atum_private.alias_reserved_root(h,atum_private.alias_policy_version()) is not null;
    if atum_private.alias_refusal(h, p.kind, atum_private.alias_policy_version(), policy_exception) is not null then continue; end if;
    a := atum_private.alias_lock(h);
    if a.state <> 'available' then
      if registered is not null then raise exception 'alias_registered_handle_unavailable' using errcode='PT409'; end if;
      continue;
    end if;
    -- Canonical claim ordering: handle first, principal second. Recheck after
    -- waiting, so a concurrent claim/rename always wins without being replaced.
    perform pg_advisory_xact_lock(hashtextextended('alias-principal:' || p_principal::text, 154));
    if exists (select 1 from atum_private.aliases where principal = p.id and state = 'assigned') then return; end if;
    perform atum.alias_operator_assign('system:default-alias', h, p.id, a.generation,
      case when registered is null then 'Automatic public handle for a live principal (0424)' else 'Adopt existing registered app bot handle (0424)' end, policy_exception, gen_random_uuid());
    return;
  end loop;
  raise exception 'alias_default_exhausted';
end $$;

create function atum_private.principal_default_alias_trigger() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
begin
  if tg_table_name = 'principals' then
    perform atum_private.ensure_principal_alias(new.id);
    perform atum_private.ensure_principal_alias(m.principal) from atum.matrix_agents m where m.owner=new.id;
  elsif tg_table_name = 'company_workspaces' then
    perform atum_private.ensure_principal_alias(new.principal);
    perform atum_private.ensure_principal_alias(m.principal) from atum.matrix_agents m where m.owner=new.principal;
    perform atum_private.ensure_principal_alias(b.agent) from atum_private.company_private_cos_bindings b where b.company=new.principal;
    perform atum_private.ensure_principal_alias(c.agent) from atum_private.company_ai_agents c where c.company=new.principal;
  elsif tg_table_name in ('assistants','app_bots') then
    perform atum_private.ensure_principal_alias(new.principal);
  else
    perform atum_private.ensure_principal_alias(new.agent);
  end if;
  return null;
end $$;

-- Deferred until commit: agent principal insertion precedes its assistant row.
-- The assistant trigger also covers provisioning in separate transactions and
-- activation of a previously inactive assistant. Retired agents stay untouched.
create constraint trigger principal_default_alias
  after insert or update of state on atum.principals deferrable initially deferred
  for each row execute function atum_private.principal_default_alias_trigger();
create constraint trigger assistant_default_alias
  after insert or update of status on atum.assistants deferrable initially deferred
  for each row execute function atum_private.principal_default_alias_trigger();

create constraint trigger company_ai_default_alias
  after insert or update of enabled,state on atum_private.company_ai_agents deferrable initially deferred
  for each row execute function atum_private.principal_default_alias_trigger();
create constraint trigger company_private_cos_default_alias
  after insert or update on atum_private.company_private_cos_bindings deferrable initially deferred
  for each row execute function atum_private.principal_default_alias_trigger();

create constraint trigger app_bot_default_alias
  after insert or update of principal,handle,state on atum_private.app_bots deferrable initially deferred
  for each row execute function atum_private.principal_default_alias_trigger();
create constraint trigger company_workspace_default_alias
  after insert or update of retired_at on atum_private.company_workspaces deferrable initially deferred
  for each row execute function atum_private.principal_default_alias_trigger();

revoke all on function atum_private.alias_cos_candidates(text,text),
  atum_private.alias_principal_candidates(atum.principals), atum_private.alias_default_name(atum.principals),
  atum_private.alias_default_candidates(text,text,uuid), atum_private.ensure_principal_alias(uuid),
  atum_private.principal_default_alias_trigger() from public, anon, authenticated, service_role;

create or replace function atum.alias_directory_contacts(p_owner uuid, p_matrix_users text[]) returns jsonb
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  v_caller text;
begin
  -- Input first: a malformed request spends no budget and reads nothing.
  if p_owner is null or p_matrix_users is null or cardinality(p_matrix_users) not between 1 and 50
    or array_ndims(p_matrix_users) <> 1
    or exists (select 1 from unnest(p_matrix_users) u
      where u is null or length(u) > 255
        or u !~ '^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(:[0-9]{1,5})?$')
    or (select count(distinct u) from unnest(p_matrix_users) u) <> cardinality(p_matrix_users) then
    raise exception 'alias_invalid' using errcode = '22023';
  end if;
  perform 1 from atum.principals where id = p_owner and kind = 'human' and state = 'active';
  if not found then raise exception 'alias_denied' using errcode = '42501'; end if;
  perform atum_private.alias_contacts_bound(p_owner);

  select u.matrix_user into v_caller from atum_private.human_matrix_users u
    join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
    where u.principal = p_owner;

  return jsonb_build_object(
    'caller', to_jsonb(v_caller),
    'revision', (select coalesce(max(id),0) from atum_private.alias_events),
    'contacts', (
      select jsonb_agg(jsonb_build_object(
          'matrixUser', r.matrix_user,
          'handle', to_jsonb(r.handle),
          'generation', to_jsonb(r.generation),
          'linked', r.linked) order by r.ord)
      from (
        select req.matrix_user, req.ord, t.handle, t.generation,
          coalesce(t.principal is not null and (
            t.principal = p_owner
            or t.agent_owner = p_owner
            or exists (select 1 from atum_private.company_ai_agents ai
              join atum_private.company_memberships mine on mine.company=ai.company
              where ai.agent=t.principal and ai.enabled and mine.member=p_owner and mine.state='active')
            or exists (select 1 from atum_private.company_private_cos_bindings b
              join atum_private.company_private_cos_pairs pair using(membership_incarnation)
              join atum_private.company_memberships mine on mine.company=b.company and mine.member=b.member
              where b.agent=t.principal and b.member=p_owner and mine.state='active'
                and pair.state in ('preparing','ready'))
            or exists (select 1 from atum_private.company_memberships mine
              join atum_private.company_memberships theirs on theirs.company = mine.company
              where mine.member = p_owner and mine.state = 'active'
                and theirs.member = t.principal and theirs.state = 'active')), false) as linked
        from unnest(p_matrix_users) with ordinality as req(matrix_user, ord)
        left join lateral (
          -- The holder of this Matrix ID, a person (0177) or an agent or app proxy (0132),
          -- and only when that principal is live and holds an assigned handle (0154).
          select p.id as principal, a.handle, a.generation, c.agent_owner
          from (
            select u.principal, null::uuid as agent_owner from atum_private.human_matrix_users u
              join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
              where u.matrix_user = req.matrix_user
            union all
            select m.principal, m.owner from atum.matrix_agents m where m.matrix_user = req.matrix_user
            union all
            select b.principal, null::uuid from atum_private.app_bots b where b.matrix_user=req.matrix_user
          ) c
          join atum.principals p on p.id = c.principal
          left join atum_private.aliases a on a.principal = p.id and a.state = 'assigned'
            and atum_private.alias_principal_live(p)
          order by (a.handle is not null) desc, p.id limit 1
        ) t on true
      ) r
    )
  );
end $$;

create function atum.matrix_identity_handle(p_issuer text,p_subject text) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
  select jsonb_build_object('issuer',i.issuer,'subject',i.subject,'principal',p.id,'handle',atum.alias_of(p.id))
  from atum.principal_identities i join atum.principals p on p.id=i.principal
  where i.issuer=p_issuer and i.subject=p_subject and p.kind='human' and p.state='active'
    and exists(select 1 from atum_private.aliases a where a.principal=p.id and a.state='assigned')
$$;
revoke all on function atum.matrix_identity_handle(text,text) from public,anon,authenticated;
grant execute on function atum.matrix_identity_handle(text,text) to service_role;

-- Profile-named first sign-in is one transaction: identity resolution, trusted
-- profile fact and assignment all precede returning a usable Atum identity.
create function atum.matrix_resolve_principal_named(p_issuer text,p_subject text,p_display_name text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare identity jsonb; target uuid; begin
  identity:=atum.matrix_resolve_principal(p_issuer,p_subject);
  target:=(identity->>'principal')::uuid;
  insert into atum_private.principal_handle_names(principal,display_name,source)
    values(target,nullif(btrim(p_display_name),''),'matrix_profile') on conflict(principal) do nothing;
  perform atum_private.ensure_principal_alias(target);
  return identity || jsonb_build_object('handle',atum.alias_of(target));
end $$;
create function atum.company_ai_identity_bound_named(p_controller uuid,p_credential_digest text,
 p_company uuid,p_agent uuid,p_executor uuid,p_issuer text,p_mas_user text,p_matrix_user text,p_display_name text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; begin
  result:=atum.company_ai_identity_bound(p_controller,p_credential_digest,p_company,p_agent,p_executor,p_issuer,p_mas_user,p_matrix_user);
  insert into atum_private.principal_handle_names(principal,display_name,source)
    values(p_agent,nullif(btrim(p_display_name),''),'provisioning') on conflict(principal) do nothing;
  perform atum_private.ensure_principal_alias(p_agent);
  return result || jsonb_build_object('_handle',atum.alias_of(p_agent));
end $$;
create function atum.company_private_cos_identity_bound_named(p_controller uuid,p_credential_digest text,
 p_executor uuid,p_input jsonb,p_display_name text) returns jsonb
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare result jsonb; target uuid; begin
  result:=atum.company_private_cos_identity_bound(p_controller,p_credential_digest,p_executor,p_input);
  select agent into target from atum_private.company_private_cos_bindings where executor=p_executor;
  insert into atum_private.principal_handle_names(principal,display_name,source)
    values(target,nullif(btrim(p_display_name),''),'provisioning') on conflict(principal) do nothing;
  perform atum_private.ensure_principal_alias(target);
  return result || jsonb_build_object('_handle',atum.alias_of(target));
end $$;
revoke all on function atum.matrix_resolve_principal_named(text,text,text),
 atum.company_ai_identity_bound_named(uuid,text,uuid,uuid,uuid,text,text,text,text),
 atum.company_private_cos_identity_bound_named(uuid,text,uuid,jsonb,text) from public,anon,authenticated;
grant execute on function atum.matrix_resolve_principal_named(text,text,text),
 atum.company_ai_identity_bound_named(uuid,text,uuid,uuid,uuid,text,text,text,text),
 atum.company_private_cos_identity_bound_named(uuid,text,uuid,jsonb,text) to service_role;

-- The reviewed manifest is a JSON array passed transaction-locally by the apply
-- procedure. Names are matched to the exact recorded MXID, never guessed from IDs.
do $$ declare item jsonb; target uuid; mxid text; begin
  for item in select * from jsonb_array_elements(coalesce(nullif(current_setting('atum.handle_manifest',true),''),'[]')::jsonb) loop
    if item->>'reviewed' is distinct from 'true' or not (item ? 'proposedHandle') then raise exception 'alias_manifest_review_required'; end if;
    target := (item->>'principal')::uuid;
    select matrix_user into mxid from (
      select matrix_user from atum_private.human_matrix_users where principal=target
      union select matrix_user from atum.matrix_agents where principal=target
      union select matrix_user from atum_private.app_bots where principal=target
    ) ids limit 1;
    if mxid is distinct from item->>'matrixUser' then raise exception 'alias_manifest_binding_mismatch'; end if;
    insert into atum_private.principal_handle_names(principal,display_name,source)
      values(target,item->>'displayName','manifest') on conflict(principal) do nothing;
  end loop;
  -- A production human needs a reviewed profile fact before backfill. Fresh empty
  -- databases need no manifest. null displayName explicitly means no profile name.
  if exists(select 1 from atum.principals p where p.kind='human' and p.state='active'
    and not exists(select 1 from atum_private.aliases a where a.principal=p.id and a.state='assigned')
    and not exists(select 1 from atum_private.principal_handle_names n where n.principal=p.id)) then
    raise exception 'alias_manifest_required';
  end if;
end $$;

-- One-time repair, using the identical future-provisioning path. Existing
-- assignments are no-ops, including official/reserved-root exceptions.
do $$ declare p record; begin
  for p in select id from atum.principals order by id loop
    perform atum_private.ensure_principal_alias(p.id);
  end loop;
end $$;
do $$ declare item jsonb; begin
  for item in select * from jsonb_array_elements(coalesce(nullif(current_setting('atum.handle_manifest',true),''),'[]')::jsonb) loop
    if atum.alias_of((item->>'principal')::uuid)->>'handle' is distinct from item->>'proposedHandle' then
      raise exception 'alias_manifest_allocation_changed';
    end if;
  end loop;
end $$;

-- The unique partial index enforces at most one. This deferred check enforces
-- at least one at every transition into usability and every alias mutation.
create function atum_private.assert_principal_handle(p_id uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare p atum.principals; begin
  -- Serialize eligibility with alias removal. Without these row locks, a
  -- quarantine and a concurrent activation could each validate the other's old
  -- snapshot and both commit a live identity with no alias.
  select * into p from atum.principals where id=p_id for share;
  if not found then return; end if;
  perform 1 from atum.principals o where o.id in
    (select m.owner from atum.matrix_agents m where m.principal=p_id) for share;
  perform 1 from atum_private.company_workspaces w where w.principal=p_id
    or w.principal in (select m.owner from atum.matrix_agents m where m.principal=p_id)
    or w.principal in (select c.company from atum_private.company_ai_agents c where c.agent=p_id)
    or w.principal in (select b.company from atum_private.company_private_cos_bindings b where b.agent=p_id) for share;
  perform 1 from atum_private.app_bots b where b.principal=p_id for share;
  perform 1 from atum_private.company_ai_agents ai where ai.agent=p_id for share;
  perform 1 from atum_private.company_private_cos_pairs pair
    join atum_private.company_private_cos_bindings b using(membership_incarnation)
    join atum_private.company_memberships member on member.company=b.company and member.member=b.member
    where b.agent=p_id for share of pair,member;
  if atum_private.alias_principal_live(p) and not exists(
    select 1 from atum_private.aliases a where a.principal=p.id and a.state='assigned') then
    raise exception 'alias_required' using errcode='23514';
  end if;
  if atum_private.alias_principal_live(p) and exists(select 1 from atum_private.app_bots b
    left join atum_private.aliases a on a.principal=b.principal and a.state='assigned'
    where b.principal=p_id and a.handle is distinct from b.handle) then
    raise exception 'alias_app_bot_mismatch' using errcode='23514';
  end if;
end $$;
create function atum_private.alias_required_trigger() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if tg_table_name='aliases' then
    if tg_op<>'INSERT' then
      perform atum_private.ensure_principal_alias(old.principal);
      perform atum_private.assert_principal_handle(old.principal);
    end if;
    if tg_op<>'DELETE' then perform atum_private.assert_principal_handle(new.principal); end if;
  elsif tg_table_name='principals' then
    perform atum_private.assert_principal_handle(new.id);
    perform atum_private.assert_principal_handle(m.principal) from atum.matrix_agents m where m.owner=new.id;
  elsif tg_table_name='company_workspaces' then
    perform atum_private.assert_principal_handle(new.principal);
    perform atum_private.assert_principal_handle(m.principal) from atum.matrix_agents m where m.owner=new.principal;
    perform atum_private.assert_principal_handle(b.agent) from atum_private.company_private_cos_bindings b where b.company=new.principal;
    perform atum_private.assert_principal_handle(c.agent) from atum_private.company_ai_agents c where c.company=new.principal;
  elsif tg_table_name in ('assistants','app_bots') then perform atum_private.assert_principal_handle(new.principal);
  elsif tg_table_name='company_memberships' then
    -- Membership activation can make a private CoS live again.
    perform atum_private.ensure_principal_alias(b.agent) from atum_private.company_private_cos_bindings b
      where b.company=new.company and b.member=new.member;
    perform atum_private.assert_principal_handle(b.agent) from atum_private.company_private_cos_bindings b
      where b.company=new.company and b.member=new.member;
  elsif tg_table_name='company_private_cos_pairs' then
    perform atum_private.ensure_principal_alias(b.agent) from atum_private.company_private_cos_bindings b
      where b.membership_incarnation=new.membership_incarnation;
    perform atum_private.assert_principal_handle(b.agent) from atum_private.company_private_cos_bindings b
      where b.membership_incarnation=new.membership_incarnation;
  else perform atum_private.assert_principal_handle(new.agent);
  end if;
  return null;
end $$;
create constraint trigger zz_alias_required after insert or update or delete on atum_private.aliases
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_principal_handle_required after insert or update of state on atum.principals
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_assistant_handle_required after insert or update of status on atum.assistants
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_company_ai_handle_required after insert or update of enabled,state on atum_private.company_ai_agents
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_private_cos_handle_required after insert or update on atum_private.company_private_cos_bindings
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_private_pair_handle_required after update of state on atum_private.company_private_cos_pairs
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_membership_handle_required after update of state on atum_private.company_memberships
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_app_bot_handle_required after insert or update of principal,handle,state on atum_private.app_bots
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
create constraint trigger zz_company_workspace_handle_required after insert or update of retired_at on atum_private.company_workspaces
  deferrable initially deferred for each row execute function atum_private.alias_required_trigger();
revoke all on function atum_private.assert_principal_handle(uuid),atum_private.alias_required_trigger()
 from public,anon,authenticated,service_role;
commit;
