-- G6 allocation transfer receipts; no credit, charge, provider writer or activation.
-- 0467 is reserved for S5 D0 and is not a dependency of this additive migration.
begin;
set local lock_timeout='10s';
do $$ begin
 if (select md5(prosrc) from pg_proc where oid='atum_private.hermes_wallet_lock(uuid)'::regprocedure)
    is distinct from 'bf3e8ebbbac5ecf98d1b180227f4748c' then
  raise exception '0468 G6 wallet predecessor mismatch';
 end if;
end $$;
alter table atum_private.hermes_usage_keys add constraint hermes_refill_scope
 unique(key_hash,payer,audience_type,audience_scope_id);
create table atum_private.hermes_gateway_refills (
 key_hash text not null,
 request_id text not null check(length(request_id) between 1 and 120),
 hold uuid not null unique references ledger.holds(id),
 amount bigint not null check(amount>0 and amount<=2000000000),
 payer uuid not null,
 audience_type text not null check(audience_type='owner'),
 audience_scope_id uuid not null check(audience_scope_id=payer),
 outcome text check(outcome in ('refilled','refused_timeout','refused_insufficient',
   'refused_usage_priority','refused_retired','refused_stopped')),
 created_at timestamptz not null default clock_timestamp(),
 primary key(key_hash,request_id),
 foreign key(key_hash,payer,audience_type,audience_scope_id)
  references atum_private.hermes_usage_keys(key_hash,payer,audience_type,audience_scope_id)
);
create function atum_private.hermes_gateway_refill_binding() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if not exists(select 1 from ledger.holds h where h.id=new.hold
   and h.principal=new.payer and h.amount=new.amount and h.purpose='usage' and h.state='open') then
  raise exception 'hermes_refill_hold_mismatch';
 end if;
 return new;
end $$;
revoke all on function atum_private.hermes_gateway_refill_binding() from public,anon,authenticated,service_role;
create trigger hermes_gateway_refill_binding before insert on atum_private.hermes_gateway_refills
 for each row execute function atum_private.hermes_gateway_refill_binding();
alter table atum_private.hermes_gateway_refills enable row level security;
revoke all on atum_private.hermes_gateway_refills from public,anon,authenticated,service_role;
grant select,insert on atum_private.hermes_gateway_refills to service_role;
grant update(outcome) on atum_private.hermes_gateway_refills to service_role;
commit;
