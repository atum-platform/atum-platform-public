-- The exact Matrix owner/assistant authority shape used by 0149 and 0171.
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

create function atum_private.matrix_default_assistant() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  insert into atum.assistants(owner_principal,principal,identity_id,display_name,is_default)
    values(new.owner,new.principal,gen_random_uuid(),'Trợ lý',true);
  return new;
end $$;
create trigger matrix_default_assistant after insert on atum.matrix_agents
  for each row execute function atum_private.matrix_default_assistant();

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
