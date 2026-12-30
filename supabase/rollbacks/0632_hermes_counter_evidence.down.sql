-- Remove 0632's counter evidence. 0522's observation cache and projection stay
-- installed: the guest month reconciliation reads both 0522 columns on every tick,
-- so this rollback must never reach them.
--
-- The evidence is regenerable display state with no money authority; nothing is
-- preserved. A worker that writes it notices the missing column per tick and writes
-- only the 0522 observation, so no restart is required and no tick fails.
--
-- A SQL-language reader records no column dependency, so a dropped column would
-- break it only at call time. Refuse while any other function body still names the
-- column: remove the Wallet 1.5 reader first.
begin;
set local lock_timeout = '5s';

do $guard$
declare v_readers text;
begin
  select string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) into v_readers
  from pg_catalog.pg_proc p
  where p.prosrc like '%counter_state%'
    and p.oid is distinct from to_regprocedure('atum_private.hermes_counter_evidence_clear()');
  if v_readers is not null then
    raise exception '0632 rollback refused: counter evidence readers remain (%)', v_readers;
  end if;
end $guard$;

drop trigger if exists hermes_counter_evidence_clear on atum_private.hermes_usage_keys;
drop function if exists atum_private.hermes_counter_evidence_clear();
alter table atum_private.hermes_usage_keys drop column if exists counter_state;

commit;
