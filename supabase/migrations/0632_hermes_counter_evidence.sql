-- Wallet 1.5 groundwork (coordinator decision 2026-12-12): per-observation counter
-- evidence on the row the billing poll already writes.
--
-- `counter_state` says whether the reading currently cached in observed_micro_usd /
-- observed_at passed settlement's own counter check (atum_gateway.settlement
-- counter_regressed, the predicate `settle` applies) when the poll wrote it, under
-- the key advisory lock and the row lock: 'verified' or 'decreased'. Null is unknown.
--
-- Binding is structural, not by value. Any write that names observed_micro_usd or
-- observed_at clears the verdict, including an assignment of identical values and
-- every write by a worker that predates this migration. The current worker writes
-- the observation and then the verdict in the same locked transaction, so a reader
-- sees either the previous pair or the new pair. A new row never starts with one.
--
-- Display evidence only. Settlement, limits, charging, stops, admission, the 0522
-- projection (atum_private.hermes_unbilled_micro_protons) and atum.matrix_wallet do
-- not read it and are not changed here. No backfill: rows observed before this
-- migration, or last written by an older worker, stay unknown until the next poll.
-- Nothing reads the column yet; the Wallet 1.5 reader is a separate, later slice.
begin;
set local lock_timeout = '5s';

do $guard$
begin
  if (select count(*) from pg_catalog.pg_attribute
      where attrelid = 'atum_private.hermes_usage_keys'::regclass
        and attname in ('observed_micro_usd', 'observed_at') and not attisdropped) <> 2 then
    raise exception '0632 refused: the 0522 observation cache is absent';
  end if;
end $guard$;

alter table atum_private.hermes_usage_keys
  add column counter_state text check (counter_state in ('verified', 'decreased'));
comment on column atum_private.hermes_usage_keys.counter_state is
  'Whether the cached observation passed settlement''s counter check when the poll wrote it: verified or decreased. Null is unknown. Cleared by every observation write; display evidence only, never money authority.';

create function atum_private.hermes_counter_evidence_clear() returns trigger
language plpgsql set search_path = pg_catalog, pg_temp as $$
begin
  new.counter_state := null;
  return new;
end $$;
revoke all on function atum_private.hermes_counter_evidence_clear() from public, anon, authenticated;

-- UPDATE OF fires whenever the statement's SET list names either column, whether
-- or not the value changes. That is the point: equality is not evidence.
create trigger hermes_counter_evidence_clear
  before insert or update of observed_micro_usd, observed_at on atum_private.hermes_usage_keys
  for each row execute function atum_private.hermes_counter_evidence_clear();

commit;
