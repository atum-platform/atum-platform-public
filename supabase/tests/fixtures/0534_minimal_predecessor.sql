-- Isolated migration smoke fixture only, NOT an alternate production schema.
create role anon; create role authenticated; create role service_role;
create schema atum; create schema atum_private;
create table atum.principals(id uuid primary key);
create table atum_private.agent_runtime(owner uuid,agent uuid,runtime text,state text);
create table atum_private.hermes_usage_keys (
 key_hash text primary key, payer uuid references atum.principals,
 agent uuid references atum.principals,
 audience_type text check(audience_type in ('owner','company')),
 audience_scope_id uuid references atum.principals,state jsonb,purpose text default 'chat',
 check(payer=audience_scope_id));
create unique index hermes_one_spendable_key on atum_private.hermes_usage_keys(payer,purpose) where (state->>'final')::boolean is not true;
create table atum_private.hermes_cap_outbox(key_hash text,payer uuid,audience_type text,audience_scope_id uuid,revision bigint default 1);
