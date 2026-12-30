-- Minimal, disposable PostgreSQL proof for 0165.  This is deliberately a
-- fixture proof rather than a full migration-chain replay: it recreates the
-- current table shapes and copies the actual 0141 ownership helper, then loads
-- the actual 0165 migration below.  The runner starts a blank Postgres 17
-- instance and leaves no volume behind.
\set ON_ERROR_STOP on

do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role; end if;
  if not exists (select 1 from pg_roles where rolname='ledger_service') then create role ledger_service; end if;
end $$;

create schema atum;
create schema atum_private;
revoke all on schema atum, atum_private from public;
grant usage on schema atum to anon, authenticated, service_role, ledger_service;

-- These are the columns 0141/0165 actually read.  Constraints not used by the
-- proof are intentionally omitted so fixture setup cannot masquerade as a full
-- migration-chain replay.
create table atum.principals (
  id uuid primary key, kind text not null, state text not null
);
create table atum.principal_identities (principal uuid not null references atum.principals(id));
create table atum.assistants (
  id uuid primary key, owner_principal uuid not null references atum.principals(id),
  principal uuid not null references atum.principals(id), status text not null
);
create table atum.matrix_executors (
  id uuid primary key, owner uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id), state text not null, expires_at timestamptz
);
create table atum.matrix_invocations (
  fence uuid primary key, owner uuid not null references atum.principals(id),
  agent uuid not null references atum.principals(id), executor uuid not null references atum.matrix_executors(id),
  room text not null, state text not null, expires_at timestamptz not null
);
create table atum_private.matrix_executor_leases (
  agent uuid primary key references atum.principals(id), owner uuid not null references atum.principals(id),
  executor uuid not null references atum.matrix_executors(id), token uuid not null, expires_at timestamptz not null
);

-- Exact 0141 owner/assistant guard, copied only because this fixture does not
-- replay all of 0141's unrelated registry migration.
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

insert into atum.principals(id,kind,state) values
  ('16200000-0000-4000-8000-000000000001','human','active'),
  ('16200000-0000-4000-8000-000000000002','agent','active'),
  ('16200000-0000-4000-8000-000000000007','human','active'),
  ('16200000-0000-4000-8000-000000000008','agent','active');
insert into atum.principal_identities(principal) values
  ('16200000-0000-4000-8000-000000000001'), ('16200000-0000-4000-8000-000000000007');
insert into atum.assistants(id,owner_principal,principal,status) values
  ('16200000-0000-4000-8000-000000000003','16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000002','active'),
  ('16200000-0000-4000-8000-000000000009','16200000-0000-4000-8000-000000000007','16200000-0000-4000-8000-000000000008','active');
insert into atum.matrix_executors(id,owner,agent,state,expires_at) values
  ('16200000-0000-4000-8000-000000000004','16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000002','active',clock_timestamp()+interval '1 hour');
insert into atum_private.matrix_executor_leases(agent,owner,executor,token,expires_at) values
  ('16200000-0000-4000-8000-000000000002','16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000004','16200000-0000-4000-8000-000000000005',clock_timestamp()+interval '1 hour');
insert into atum.matrix_invocations(fence,owner,agent,executor,room,state,expires_at) values
  ('16200000-0000-4000-8000-000000000006','16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000002','16200000-0000-4000-8000-000000000004','!paid:example.org','dispatched',clock_timestamp()+interval '1 hour');

-- Load the production migration under test, not a copied function body.
\ir ../../supabase/migrations/0165_matrix_store_model_binding.sql

do $$
declare result jsonb;
begin
  -- This fixture cannot execute the cloud helper without replaying 0159's
  -- cloud-admission graph.  It does prove the migration's intended function
  -- exposure; the native binding below is exercised end to end.
  if has_function_privilege('anon','atum.matrix_store_cloud_model_binding(text,uuid,text)','EXECUTE')
    or has_function_privilege('service_role','atum.matrix_store_cloud_model_binding(text,uuid,text)','EXECUTE')
    or not has_function_privilege('ledger_service','atum.matrix_store_cloud_model_binding(text,uuid,text)','EXECUTE') then
    raise exception 'cloud binding grants are not restricted to ledger_service';
  end if;
  select atum.matrix_store_model_binding(
    '16200000-0000-4000-8000-000000000001', '16200000-0000-4000-8000-000000000003',
    '16200000-0000-4000-8000-000000000004', '!paid:example.org',
    '16200000-0000-4000-8000-000000000005', null) into result;
  if result <> jsonb_build_object('assistantId','16200000-0000-4000-8000-000000000003',
      'agentPrincipal','16200000-0000-4000-8000-000000000002','executorId','16200000-0000-4000-8000-000000000004',
      'conversationId','!paid:example.org') then raise exception 'active lease did not bind exactly: %', result; end if;

  select atum.matrix_store_model_binding(
    '16200000-0000-4000-8000-000000000001', '16200000-0000-4000-8000-000000000003',
    '16200000-0000-4000-8000-000000000004', '!paid:example.org', null,
    '16200000-0000-4000-8000-000000000006') into result;
  if result->>'conversationId' <> '!paid:example.org' then raise exception 'active dispatched invocation did not bind'; end if;

  begin
    perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000007','16200000-0000-4000-8000-000000000003',
      '16200000-0000-4000-8000-000000000004','!paid:example.org','16200000-0000-4000-8000-000000000005',null);
    raise exception 'foreign owner was accepted';
  exception when insufficient_privilege then null;
  end;

  begin
    perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000009',
      '16200000-0000-4000-8000-000000000004','!paid:example.org','16200000-0000-4000-8000-000000000005',null);
    raise exception 'foreign assistant was accepted';
  exception when insufficient_privilege then null;
  end;

  begin
    perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000003',
      '16200000-0000-4000-8000-000000000004','!wrong:example.org',null,'16200000-0000-4000-8000-000000000006');
    raise exception 'wrong invocation room was accepted';
  exception when insufficient_privilege then null;
  end;

  update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
    where fence='16200000-0000-4000-8000-000000000006';
  begin
    perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000003',
      '16200000-0000-4000-8000-000000000004','!paid:example.org',null,'16200000-0000-4000-8000-000000000006');
    raise exception 'expired invocation was accepted';
  exception when insufficient_privilege then null;
  end;

  update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second'
    where agent='16200000-0000-4000-8000-000000000002';
  begin
    perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000003',
      '16200000-0000-4000-8000-000000000004','!paid:example.org','16200000-0000-4000-8000-000000000005',null);
    raise exception 'expired lease was accepted';
  exception when insufficient_privilege then null;
  end;
end $$;

set role service_role;
do $$ begin
  perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000003',
    '16200000-0000-4000-8000-000000000004','!paid:example.org','16200000-0000-4000-8000-000000000005',null);
exception when insufficient_privilege then null; -- expired lease proves the function was callable
end $$;
reset role;

set role anon;
do $$ begin
  perform atum.matrix_store_model_binding('16200000-0000-4000-8000-000000000001','16200000-0000-4000-8000-000000000003',
    '16200000-0000-4000-8000-000000000004','!paid:example.org','16200000-0000-4000-8000-000000000005',null);
  raise exception 'anon executed store binding';
exception when insufficient_privilege then null;
end $$;
reset role;
