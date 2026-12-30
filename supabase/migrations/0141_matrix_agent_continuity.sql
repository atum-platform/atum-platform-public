-- One canonical agent/definition/content store, now owned by Matrix principals.
-- Legacy rows are isolated until M4 retirement, never converted or dual-written.
begin;

alter table atum.assistants alter column owner_user_id drop not null;
alter table atum.assistants
  add column owner_principal uuid references atum.principals(id) on delete restrict,
  add column principal uuid unique references atum.principals(id) on delete restrict,
  add constraint assistants_one_owner check (num_nonnulls(owner_user_id,owner_principal)=1),
  add constraint assistants_principal_identity check
    ((owner_principal is null and principal is null) or
     (owner_principal is not null and principal is not null and identity_id is not null and owner_principal<>principal));
create unique index assistants_principal_identity_key on atum.assistants(owner_principal,identity_id);
create unique index assistants_principal_default_key on atum.assistants(owner_principal) where is_default;

create function atum_private.guard_assistant_principal_owner() returns trigger
language plpgsql set search_path='' as $$
begin
  if (old.owner_principal is not null or new.owner_principal is not null) and
     ((new.owner_user_id,new.owner_principal,new.principal) is distinct from
      (old.owner_user_id,old.owner_principal,old.principal) or new.identity_id is distinct from old.identity_id) then
    raise exception 'agent_owner_is_immutable' using errcode='22023';
  end if;
  return new;
end $$;
create trigger assistant_principal_owner_guard before update on atum.assistants
  for each row execute function atum_private.guard_assistant_principal_owner();
revoke all on function atum_private.guard_assistant_principal_owner() from public,anon,authenticated,service_role;

-- The provisioning transaction creates both the MAS binding and canonical
-- definition identity. GET never provisions; no device races to mint identity.
create function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
    values(new.owner,new.principal,gen_random_uuid(),'Trợ lý',true);
  return new;
end $$;
revoke all on function atum_private.matrix_default_assistant() from public,anon,authenticated,service_role;
create trigger matrix_default_assistant after insert on atum.matrix_agents
  for each row execute function atum_private.matrix_default_assistant();
-- Existing Matrix transport identities are not old-auth accounts. Preserve
-- their exact principal, and give them their first definition identity once.
insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
  select owner,principal,gen_random_uuid(),'Trợ lý',true from atum.matrix_agents;

alter table atum_private.assistant_skill_bundles drop constraint assistant_skill_bundles_pkey;
alter table atum_private.assistant_skill_bundles alter column owner_user_id drop not null;
alter table atum_private.assistant_skill_bundles
  add column owner_principal uuid references atum.principals(id) on delete restrict,
  add column available boolean not null default true,
  add constraint assistant_skill_bundles_one_owner check(num_nonnulls(owner_user_id,owner_principal)=1),
  add constraint assistant_skill_bundles_user_key unique(owner_user_id,sha256),
  add constraint assistant_skill_bundles_principal_key unique(owner_principal,sha256);

-- Share-lock principal authority before locking its agent row. Revocation
-- cannot race a read or write into an already suspended owner/agent.
create function atum_private.matrix_owned_assistant(p_owner uuid,p_assistant uuid)
returns atum.assistants language plpgsql security definer set search_path='' as $$
declare a atum.assistants; agent_id uuid;
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  select principal into agent_id from atum.assistants where id=p_assistant and owner_principal=p_owner;
  if not found then raise exception 'matrix_not_found'; end if;
  perform 1 from atum.principals where id=agent_id and kind='agent' and state='active' for share;
  if not found then raise exception 'matrix_denied'; end if;
  select * into a from atum.assistants where id=p_assistant and owner_principal=p_owner and status='active' for update;
  if not found then raise exception 'matrix_not_found'; end if;
  return a;
end $$;
revoke all on function atum_private.matrix_owned_assistant(uuid,uuid) from public,anon,authenticated,service_role;

create function atum.matrix_agents_projection(p_owner uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare a atum.assistants; result jsonb := '[]';
begin
  perform 1 from atum.principals p join atum.principal_identities i on i.principal=p.id
    where p.id=p_owner and p.kind='human' and p.state='active' for share of p;
  if not found then raise exception 'matrix_denied'; end if;
  for a in select * from atum.assistants where owner_principal=p_owner order by is_default desc,id loop
    a := atum_private.matrix_owned_assistant(p_owner,a.id);
    result := result || jsonb_build_array(atum_private.assistant_owner_projection(a) || jsonb_build_object('principal',a.principal));
  end loop;
  return result;
end $$;

create function atum.matrix_read_agent_definition(p_owner uuid,p_assistant uuid) returns jsonb
language plpgsql security definer set search_path='' as $$
declare a atum.assistants; body jsonb;
begin
  a := atum_private.matrix_owned_assistant(p_owner,p_assistant);
  select definition into body from atum_private.assistant_definitions where assistant_id=a.id;
  return jsonb_build_object('assistant',atum_private.assistant_owner_projection(a) || jsonb_build_object('principal',a.principal),
    'definition',body,'definition_revision',a.definition_revision,'identity_revision',a.identity_revision);
end $$;

create function atum.matrix_write_agent_definition(p_owner uuid,p_assistant uuid,
  expected_definition_revision bigint,expected_identity_revision bigint,new_display_name text,new_avatar text,new_definition jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare a atum.assistants; old_body jsonb;
begin
  a := atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if not atum_private.valid_assistant_definition(new_definition)
    or expected_definition_revision is null or expected_definition_revision<0
    or expected_identity_revision is null or expected_identity_revision<1
    or new_display_name is null or new_avatar is null then raise exception 'matrix_invalid'; end if;
  -- No dangling reservation, another owner's bundle, or protected catalog source.
  if exists(select 1 from jsonb_array_elements(new_definition->'skills') s
    join atum_private.catalog_item_hashes h on h.sha256=s->>'sha256') then
    raise exception 'catalog_owned' using errcode='PT409'; end if;
  if exists(select 1 from jsonb_array_elements(new_definition->'skills') s where not exists
    (select 1 from atum_private.assistant_skill_bundles b where b.owner_principal=p_owner
      and b.sha256=s->>'sha256' and b.available)) then
    raise exception 'content_unavailable' using errcode='PT409'; end if;
  select definition into old_body from atum_private.assistant_definitions where assistant_id=a.id;
  if a.definition_revision in (expected_definition_revision,expected_definition_revision+1)
    and a.identity_revision in (expected_identity_revision,expected_identity_revision+1)
    and old_body=new_definition and a.display_name=btrim(new_display_name) and a.avatar=btrim(new_avatar) then
    return atum.matrix_read_agent_definition(p_owner,p_assistant);
  end if;
  if a.definition_revision<>expected_definition_revision or a.identity_revision<>expected_identity_revision then
    raise exception 'revision_conflict' using errcode='PT409'; end if;
  update atum.assistants set display_name=btrim(new_display_name),avatar=btrim(new_avatar),
    definition_revision=definition_revision+1,updated_at=now() where id=a.id;
  insert into atum_private.assistant_definitions(assistant_id,definition) values(a.id,new_definition)
    on conflict(assistant_id) do update set definition=excluded.definition,updated_at=now();
  return atum.matrix_read_agent_definition(p_owner,p_assistant);
end $$;

create function atum.matrix_agent_skill(p_owner uuid,p_assistant uuid,p_sha256 text,p_operation text,p_bytes integer default null)
returns jsonb language plpgsql security definer set search_path='' as $$
declare existing atum_private.assistant_skill_bundles; total_bytes bigint;
begin
  perform atum_private.matrix_owned_assistant(p_owner,p_assistant);
  if p_sha256 is null or p_sha256 !~ '^[a-f0-9]{64}$' or p_operation is null
    or p_operation not in ('reserve','confirm','read') then raise exception 'matrix_invalid'; end if;
  if exists(select 1 from atum_private.catalog_item_hashes where sha256=p_sha256) then
    raise exception 'catalog_owned' using errcode='PT409'; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-skill:'||p_owner::text,141));
  select * into existing from atum_private.assistant_skill_bundles where owner_principal=p_owner and sha256=p_sha256;
  if p_operation='reserve' then
    if p_bytes is null or p_bytes not between 1 and 3145728 or
      (existing.byte_size is not null and existing.byte_size<>p_bytes) then raise exception 'matrix_invalid'; end if;
    if existing.sha256 is null then
      select coalesce(sum(byte_size),0) into total_bytes from atum_private.assistant_skill_bundles where owner_principal=p_owner;
      if total_bytes+p_bytes>134217728 then raise exception 'matrix_quota' using errcode='PT409'; end if;
      insert into atum_private.assistant_skill_bundles(owner_principal,sha256,byte_size,available)
        values(p_owner,p_sha256,p_bytes,false);
    end if;
  elsif existing.sha256 is null then raise exception 'matrix_not_found';
  elsif p_operation='confirm' then
    if p_bytes is null or p_bytes<>existing.byte_size then raise exception 'matrix_invalid'; end if;
    update atum_private.assistant_skill_bundles set available=true where owner_principal=p_owner and sha256=p_sha256;
  elsif not existing.available then raise exception 'content_unavailable' using errcode='PT409';
  end if;
  return jsonb_build_object('sha256',p_sha256,'storage_path','p/'||p_owner::text||'/'||p_sha256||'.json');
end $$;

revoke all on function atum.matrix_agents_projection(uuid),atum.matrix_read_agent_definition(uuid,uuid),
  atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb),
  atum.matrix_agent_skill(uuid,uuid,text,text,integer) from public,anon,authenticated;
grant execute on function atum.matrix_agents_projection(uuid),atum.matrix_read_agent_definition(uuid,uuid),
  atum.matrix_write_agent_definition(uuid,uuid,bigint,bigint,text,text,jsonb),
  atum.matrix_agent_skill(uuid,uuid,text,text,integer) to service_role;
commit;
