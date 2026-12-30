-- G6 persistence adapter for settlement.py. Private, service-only, no activation/backfill.
begin;
create table atum_private.hermes_usage_keys (
 key_hash text primary key check(key_hash ~ '^[a-f0-9]{64}$'),
 payer uuid not null references atum.principals(id),
 agent uuid not null references atum.principals(id),
 audience_type text not null check(audience_type='owner'),
 audience_scope_id uuid not null references atum.principals(id),
 state jsonb not null,
 check(payer=audience_scope_id)
);
create unique index hermes_one_spendable_key on atum_private.hermes_usage_keys(payer) where (state->>'final')::boolean is not true;
create table atum_private.hermes_cap_outbox (
 key_hash text primary key references atum_private.hermes_usage_keys(key_hash),
 payer uuid not null, audience_type text not null, audience_scope_id uuid not null,
 revision bigint not null default 1, delivered bigint not null default 0
);
create table atum_private.hermes_usage_receipts (
 key_hash text not null references atum_private.hermes_usage_keys(key_hash),
 usage_micro_usd bigint not null, payer uuid not null,
 audience_type text not null, audience_scope_id uuid not null,
 audit jsonb not null, ledger_operation uuid references ledger.operations(id),
 created_at timestamptz not null default clock_timestamp(),
 primary key(key_hash,usage_micro_usd)
);
create table atum_private.usage_overruns (
 key_hash text not null, usage_micro_usd bigint not null,
 payer uuid not null, audience_type text not null, audience_scope_id uuid not null,
 micro_protons bigint not null check(micro_protons>0),
 created_at timestamptz not null default clock_timestamp(),
 primary key(key_hash,usage_micro_usd),
 foreign key(key_hash,usage_micro_usd) references atum_private.hermes_usage_receipts
);
create table atum_private.hermes_key_writes (
 id bigint generated always as identity primary key,
 key_hash text not null references atum_private.hermes_usage_keys,
 payer uuid not null, audience_type text not null, audience_scope_id uuid not null,
 disabled boolean not null, created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.hermes_key_writes enable row level security;
revoke all on atum_private.hermes_key_writes from public,anon,authenticated;
grant select,insert on atum_private.hermes_key_writes to service_role;
grant usage on sequence atum_private.hermes_key_writes_id_seq to service_role;
-- Extend the current ledger implementation, retaining its bucket order, debt
-- behavior, locks, fingerprints and replay handling. Save exact rollback bodies.
create table atum_private.hermes_usage_predecessors(name text primary key, ddl text not null);
insert into atum_private.hermes_usage_predecessors values
 ('move',pg_get_functiondef('ledger._move(uuid,text,text,ledger.transfer_request[])'::regprocedure)),
 ('charge',pg_get_functiondef('ledger.charge(uuid,bigint,text,text,text)'::regprocedure)),
 ('kinds',(select pg_get_constraintdef(oid) from pg_constraint where conrelid='ledger.operations'::regclass and conname='operations_kind_check'));
do $$ declare body text; kinds text; begin
 select ddl into body from atum_private.hermes_usage_predecessors where name='charge';
 if position('''usage_email''' in body)=0 then raise exception 'G6 charge predecessor'; end if;
 execute replace(body,'''usage_email''','''usage_email'', ''usage_model'', ''usage_pet'', ''usage_embedding''');
 select ddl into kinds from atum_private.hermes_usage_predecessors where name='kinds';
 alter table ledger.operations drop constraint operations_kind_check;
 execute 'alter table ledger.operations add constraint operations_kind_check '||replace(kinds,'''usage_email''','''usage_email''::text, ''usage_model'', ''usage_pet'', ''usage_embedding''');
end $$;
-- Follow 0262's existing sweeper exclusion pattern. G6 owns recovery of
-- its native holds, so generic stale jobs must leave these identities alone.
insert into atum_private.hermes_usage_predecessors values
 ('release_stale',pg_get_functiondef('ledger.release_stale_holds(interval,integer)'::regprocedure)),
 ('settle_stale',pg_get_functiondef('ledger.settle_stale_usage_hold(interval)'::regprocedure));
do $$ declare body text; begin
 for body in select ddl from atum_private.hermes_usage_predecessors where name in ('release_stale','settle_stale') loop
 if position('order by candidate.created_at' in body)=0 then raise exception 'G6 sweeper predecessor'; end if;
 execute replace(body,'order by candidate.created_at',
 'and not exists(select 1 from ledger.operations opening where opening.id=candidate.opened_by and opening.idempotency_key like ''hermes-%'') order by candidate.created_at');
 end loop;
end $$;
-- Every native ledger transfer wakes the cap writer, including topups, grants,
-- releases and reversals. Wakeups contain identity/revision only.
create function atum_private.hermes_wallet_changed() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 update atum_private.hermes_usage_keys k
 set state=jsonb_set(k.state,'{desired_rev}',to_jsonb(coalesce((k.state->>'desired_rev')::bigint,0)+1))
 from ledger.principal_accounts a
 where a.principal=k.payer and (k.state->>'final')::boolean is not true
 and new.id in (a.paid,a.earned,a.promo,a.held_paid,a.held_earned,a.held_promo);
 insert into atum_private.hermes_cap_outbox(key_hash,payer,audience_type,audience_scope_id)
 select k.key_hash,k.payer,k.audience_type,k.audience_scope_id
 from atum_private.hermes_usage_keys k join ledger.principal_accounts a on a.principal=k.payer
 where new.id in (a.paid,a.earned,a.promo,a.held_paid,a.held_earned,a.held_promo)
 on conflict(key_hash) do update set revision=hermes_cap_outbox.revision+1;
 return new;
end $$;
-- Account balances are updated by pgledger for every transfer.
create trigger hermes_wallet_changed after update of balance on ledger.pgledger_accounts
 for each row when(old.balance is distinct from new.balance) execute function atum_private.hermes_wallet_changed();
-- Production adapter uses one transaction and these grants as service_role.
-- Account locks precede state locks everywhere. HTTP is serialized separately.
grant select,insert,update on atum_private.hermes_usage_keys,atum_private.hermes_cap_outbox to service_role;
grant select,insert on atum_private.hermes_usage_receipts,atum_private.usage_overruns to service_role;
grant select on atum_private.agent_runtime to service_role;
create function atum_private.hermes_wallet_lock(p_payer uuid) returns bigint
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform ledger._lock(ledger._ids(ledger._existing(p_payer)));
 return greatest(0,(ledger._balances(p_payer)->>'available')::bigint);
end $$;
revoke all on function atum_private.hermes_wallet_lock(uuid) from public,anon,authenticated;
grant execute on function atum_private.hermes_wallet_lock(uuid) to service_role;
do $$ declare t text; begin
 foreach t in array array['hermes_usage_predecessors','hermes_usage_keys','hermes_cap_outbox','hermes_usage_receipts','usage_overruns'] loop
 execute format('alter table atum_private.%I enable row level security',t);
 execute format('revoke all on atum_private.%I from public,anon,authenticated',t);
 end loop;
end $$;
revoke all on function atum_private.hermes_wallet_changed() from public,anon,authenticated,service_role;
-- Fence reverse moves at the row boundary under G12's authority lock.
create function atum_private.hermes_runtime_finish_guard() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
 if new.state='active' and new.runtime<>'hermes' and exists(
 select 1 from atum_private.hermes_usage_keys where agent=new.agent and (state->>'final')::boolean is not true)
 then raise exception 'hermes_final_settlement_required'; end if;
 return new;
end $$;
revoke all on function atum_private.hermes_runtime_finish_guard() from public,anon,authenticated,service_role;
create trigger hermes_runtime_finish_guard before update on atum_private.agent_runtime
 for each row execute function atum_private.hermes_runtime_finish_guard();
create index hermes_key_writes_created on atum_private.hermes_key_writes(created_at);
grant delete on atum_private.hermes_key_writes to service_role;
revoke all on atum_private.hermes_usage_predecessors from service_role;
create table atum_private.hermes_consumer_holds (
 hold uuid primary key references ledger.holds(id), key_hash text not null references atum_private.hermes_usage_keys,
 operation jsonb not null, created_at timestamptz not null default clock_timestamp()
);
alter table atum_private.hermes_consumer_holds enable row level security;
revoke all on atum_private.hermes_consumer_holds from public,anon,authenticated;
grant select,insert on atum_private.hermes_consumer_holds to service_role;
create table atum_private.hermes_billing_pages (
 event text not null, key_hash text not null references atum_private.hermes_usage_keys,
 day date not null default (clock_timestamp() at time zone 'UTC')::date,
 primary key(event,key_hash,day)
);
alter table atum_private.hermes_billing_pages enable row level security;
revoke all on atum_private.hermes_billing_pages from public,anon,authenticated;
grant select,insert on atum_private.hermes_billing_pages to service_role;
-- Retain native cron body for rollback; r5 makes no consumer changes.
insert into atum_private.hermes_usage_predecessors values
 ('renew_seat',pg_get_functiondef('atum_private.renew_agent_seat(uuid)'::regprocedure));
create function atum_private.hermes_due_seats(p_key text) returns jsonb
language sql security definer set search_path=pg_catalog,pg_temp as $$
 select coalesce(jsonb_agg(jsonb_build_object('seat',s.id,'period',s.period_number,
 'amount',s.price_micro_protons) order by s.next_attempt_at,s.id),'[]'::jsonb)
 from atum_private.agent_hire_seats s join atum_private.hermes_usage_keys k on k.payer=s.owner
 where k.key_hash=p_key and (k.state->>'final')::boolean is not true
 and s.renewal_enabled and s.period_end<=clock_timestamp() and s.next_attempt_at<=clock_timestamp()
 and exists(select 1 from atum.assistants a where a.id=s.assistant_id
 and a.owner_principal=s.owner and a.status='active')
$$;
create function atum_private.hermes_renew_seat(p_key text,p_seat uuid,p_period integer,p_amount bigint) returns text
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare s atum_private.agent_hire_seats; result text;
begin
 select * into s from atum_private.agent_hire_seats where id=p_seat for update;
 if not found or not exists(select 1 from atum_private.hermes_usage_keys k
 where k.key_hash=p_key and k.payer=s.owner and (k.state->>'final')::boolean is not true)
 or s.period_number<>p_period or s.price_micro_protons<>p_amount then
 raise exception 'hermes_renewal_changed'; end if;
 result:=atum_private.renew_agent_seat(p_seat);
 if result<>'renewed' then raise exception 'hermes_renewal_changed'; end if;
 return result;
end $$;
revoke all on function atum_private.hermes_due_seats(text),
 atum_private.hermes_renew_seat(text,uuid,integer,bigint) from public,anon,authenticated;
grant execute on function atum_private.hermes_due_seats(text),
 atum_private.hermes_renew_seat(text,uuid,integer,bigint) to service_role;
create function atum_private.hermes_seat_shortfall(p_key text,p_seat uuid) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare payer uuid; amount bigint;
begin
 select k.payer into payer from atum_private.hermes_usage_keys k where k.key_hash=p_key
 and (k.state->>'final')::boolean is not true;
 if payer is null then return; end if;
 perform atum_private.hermes_wallet_lock(payer);
 select s.price_micro_protons into amount from atum_private.agent_hire_seats s
 where s.id=p_seat and s.owner=payer and s.renewal_enabled
 and s.period_end<=clock_timestamp() and s.next_attempt_at<=clock_timestamp() for update;
 if amount is not null and (ledger._balances(payer)->>'available')::bigint<amount then
 update atum_private.agent_hire_seats set renewal_error='insufficient_protons',
 next_attempt_at=clock_timestamp()+interval '15 minutes' where id=p_seat;
 end if;
end $$;
revoke all on function atum_private.hermes_seat_shortfall(text,uuid) from public,anon,authenticated;
grant execute on function atum_private.hermes_seat_shortfall(text,uuid) to service_role;
commit;
