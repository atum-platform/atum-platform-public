-- Talk-only guests: owner-authenticated account route calls guest_contact_set.
-- Service-only RPCs; Matrix evidence must be fetched by the trusted host, not
-- accepted from a guest request. No automatic enrollment or funding on migrate.
begin;
set local lock_timeout='5s';
create table atum_private.guest_contacts (
 id uuid primary key default gen_random_uuid(),
 owner uuid not null references atum.principals(id),
 agent uuid not null references atum.principals(id),
 mxid text not null check(mxid ~ '^@[^[:space:]]+:[^[:space:]]+$'),
 room text not null check(room ~ '^![^[:space:]]+:[^[:space:]]+$'),
 enabled boolean not null default false,
 monthly_micro_usd bigint not null check(monthly_micro_usd between 1 and 10000000),
 revision bigint not null default 1,
 unique(agent,mxid), unique(agent,room)
);
create table atum_private.guest_events (
 agent uuid not null references atum.principals(id), room text not null, event text not null,
 contact uuid not null references atum_private.guest_contacts(id), revision bigint not null,
 state text not null default 'reserved' check(state in ('reserved','running','completed','delivered')),
 result text, publication jsonb, lease_until timestamptz,
 created_at timestamptz not null default clock_timestamp(), primary key(agent,room,event)
);
create table atum_private.guest_declines (
 agent uuid not null references atum.principals(id), room text not null, sender text not null,
 primary key(agent,room,sender)
);
create table atum_private.guest_key_months (
 key_hash text not null references atum_private.hermes_usage_keys(key_hash),
 month date not null, baseline bigint not null check(baseline>=0), primary key(key_hash,month)
);
alter table atum_private.guest_contacts enable row level security;
alter table atum_private.guest_events enable row level security;
alter table atum_private.guest_declines enable row level security;
alter table atum_private.guest_key_months enable row level security;
revoke all on atum_private.guest_contacts,atum_private.guest_events,atum_private.guest_declines,atum_private.guest_key_months from public,anon,authenticated;
grant select,insert,update on atum_private.guest_contacts,atum_private.guest_events,atum_private.guest_declines,atum_private.guest_key_months to service_role;

-- Guest scope IDs are contact entitlements, rather than principal IDs.
alter table atum_private.hermes_usage_keys drop constraint hermes_usage_keys_audience_type_check;
alter table atum_private.hermes_usage_keys add constraint hermes_usage_keys_audience_type_check check(audience_type in ('owner','company','guest'));
alter table atum_private.hermes_usage_keys drop constraint hermes_usage_keys_audience_scope_id_fkey;
alter table atum_private.hermes_usage_keys drop constraint hermes_usage_keys_check;
alter table atum_private.hermes_usage_keys add constraint hermes_usage_scope check(audience_type='guest' or payer=audience_scope_id);
drop index atum_private.hermes_one_spendable_key;
create unique index hermes_one_spendable_key on atum_private.hermes_usage_keys(payer,purpose) where audience_type<>'guest' and (state->>'final')::boolean is not true;
create unique index hermes_one_guest_key on atum_private.hermes_usage_keys(audience_scope_id) where audience_type='guest' and (state->>'final')::boolean is not true;

create function atum.guest_contact_set(p_owner uuid,p_agent uuid,p_mxid text,p_room text,p_enabled boolean,p_monthly_micro_usd bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.guest_contacts;
begin
 perform 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and runtime='hermes' and (not p_enabled or state='active') for share;
 if not found then raise exception 'matrix_denied'; end if;
 insert into atum_private.guest_contacts(owner,agent,mxid,room,enabled,monthly_micro_usd)
 values(p_owner,p_agent,p_mxid,p_room,p_enabled,p_monthly_micro_usd)
 on conflict(agent,mxid) do update set room=excluded.room,enabled=excluded.enabled,
 monthly_micro_usd=excluded.monthly_micro_usd,revision=guest_contacts.revision+1
 where guest_contacts.owner=p_owner returning * into c;
 if c.id is null then raise exception 'matrix_denied'; end if;
 update atum_private.hermes_cap_outbox set revision=revision+1 where audience_type='guest' and audience_scope_id=c.id;
 return to_jsonb(c);
end $$;

create function atum.guest_usage_ceiling(p_owner uuid,p_agent uuid,p_contact uuid,p_key text)
returns bigint language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare c atum_private.guest_contacts; baseline bigint; month_start date := date_trunc('month',clock_timestamp() at time zone 'UTC')::date;
begin
 select * into c from atum_private.guest_contacts where id=p_contact and owner=p_owner and agent=p_agent for share;
 if not found or not c.enabled then return null; end if;
 perform 1 from atum_private.hermes_usage_keys where key_hash=p_key and payer=p_owner and agent=p_agent
   and audience_type='guest' and audience_scope_id=p_contact and (state->>'final')::boolean is not true;
 if not found then return null; end if;
 perform 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and runtime='hermes' and state='active' for share;
 if not found then return null; end if;
 -- Reuse the provider's cumulative meter, not a resettable provider key limit.
 -- First observation in a month establishes the preceding lifetime baseline;
 -- rollout must settle/read the key before opening its next-month allowance.
 select m.baseline into baseline from atum_private.guest_key_months m where m.key_hash=p_key and m.month=month_start;
 if baseline is null then return null; end if;
 return baseline+c.monthly_micro_usd;
end $$;
revoke all on function atum.guest_contact_set(uuid,uuid,text,text,boolean,bigint),atum.guest_usage_ceiling(uuid,uuid,uuid,text) from public,anon,authenticated;
grant execute on function atum.guest_contact_set(uuid,uuid,text,text,boolean,bigint),atum.guest_usage_ceiling(uuid,uuid,uuid,text) to service_role;
create function atum.guest_contact_list(p_owner uuid,p_agent uuid)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not exists(select 1 from atum_private.agent_runtime where owner=p_owner and agent=p_agent and runtime='hermes') then raise exception 'matrix_denied'; end if;
 return (select coalesce(jsonb_agg(to_jsonb(c) order by c.mxid),'[]'::jsonb) from atum_private.guest_contacts c where c.owner=p_owner and c.agent=p_agent);
end $$;
revoke all on function atum.guest_contact_list(uuid,uuid) from public,anon,authenticated;
grant execute on function atum.guest_contact_list(uuid,uuid) to service_role;
alter table atum_private.hermes_usage_keys add column guest_model text;
notify pgrst,'reload schema';
commit;
