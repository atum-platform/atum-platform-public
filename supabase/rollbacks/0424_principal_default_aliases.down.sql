-- Stop future automatic assignment. Keep assigned handles and their audit:
-- users may already have shared them; deleting them would break identity links.
begin;
drop trigger if exists app_bot_default_alias on atum_private.app_bots;
drop trigger if exists company_workspace_default_alias on atum_private.company_workspaces;
drop trigger if exists zz_app_bot_handle_required on atum_private.app_bots;
drop trigger if exists zz_company_workspace_handle_required on atum_private.company_workspaces;
drop trigger if exists zz_alias_required on atum_private.aliases;
drop trigger if exists zz_principal_handle_required on atum.principals;
drop trigger if exists zz_assistant_handle_required on atum.assistants;
drop trigger if exists zz_company_ai_handle_required on atum_private.company_ai_agents;
drop trigger if exists zz_private_cos_handle_required on atum_private.company_private_cos_bindings;
drop trigger if exists zz_private_pair_handle_required on atum_private.company_private_cos_pairs;
drop trigger if exists zz_membership_handle_required on atum_private.company_memberships;
drop function if exists atum_private.alias_required_trigger();
drop function if exists atum_private.assert_principal_handle(uuid);
drop function if exists atum.matrix_identity_handle(text,text);
drop function if exists atum.matrix_resolve_principal_named(text,text,text);
drop function if exists atum.company_ai_identity_bound_named(uuid,text,uuid,uuid,uuid,text,text,text,text);
drop function if exists atum.company_private_cos_identity_bound_named(uuid,text,uuid,jsonb,text);
drop trigger if exists company_ai_default_alias on atum_private.company_ai_agents;
drop trigger if exists company_private_cos_default_alias on atum_private.company_private_cos_bindings;
drop trigger if exists assistant_default_alias on atum.assistants;
drop trigger if exists principal_default_alias on atum.principals;
drop function if exists atum_private.principal_default_alias_trigger();
drop function if exists atum_private.ensure_principal_alias(uuid);
drop function if exists atum_private.alias_principal_candidates(atum.principals);
drop function if exists atum_private.alias_cos_candidates(text,text);
drop function if exists atum_private.alias_default_name(atum.principals);
drop function if exists atum_private.alias_default_candidates(text,text,uuid);
drop table if exists atum_private.principal_handle_names;
create or replace function atum_private.alias_principal_live(p atum.principals) returns boolean
language sql stable set search_path = pg_catalog, pg_temp as $$
  select p.state = 'active'
    and (p.kind <> 'agent' or exists (select 1 from atum.assistants s where s.principal = p.id and s.status = 'active'))
    and not exists (select 1 from atum.matrix_agents m join atum.principals o on o.id = m.owner
      where m.principal = p.id and o.state <> 'active')
$$;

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
    'contacts', (
      select jsonb_agg(jsonb_build_object(
          'matrixUser', r.matrix_user,
          'handle', to_jsonb(r.handle),
          'linked', r.linked) order by r.ord)
      from (
        select req.matrix_user, req.ord, t.handle,
          coalesce(t.principal is not null and (
            t.principal = p_owner
            or t.agent_owner = p_owner
            or exists (select 1 from atum_private.company_memberships mine
              join atum_private.company_memberships theirs on theirs.company = mine.company
              where mine.member = p_owner and mine.state = 'active'
                and theirs.member = t.principal and theirs.state = 'active')), false) as linked
        from unnest(p_matrix_users) with ordinality as req(matrix_user, ord)
        left join lateral (
          -- The holder of this Matrix ID, a person (0177) or an agent or app proxy (0132),
          -- and only when that principal is live and holds an assigned handle (0154).
          select p.id as principal, a.handle, c.agent_owner
          from (
            select u.principal, null::uuid as agent_owner from atum_private.human_matrix_users u
              join atum.principal_identities i on i.principal = u.principal and i.issuer = u.issuer and i.subject = u.mas_user
              where u.matrix_user = req.matrix_user
            union all
            select m.principal, m.owner from atum.matrix_agents m where m.matrix_user = req.matrix_user
          ) c
          join atum.principals p on p.id = c.principal
          left join atum_private.aliases a on a.principal = p.id and a.state = 'assigned'
            and atum_private.alias_principal_live(p)
        ) t on true
      ) r
    )
  );
end $$;

commit;
