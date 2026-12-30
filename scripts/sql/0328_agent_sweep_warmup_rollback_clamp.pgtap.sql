-- Run only after 0328_agent_sweep_warmup.down.sql on a disposable clone seeded with a state row
-- at the warm-up peak (24 source / 16 model counters).
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select ok(not exists(select 1 from atum_private.agent_sweep_state
    where checks_used>12 or checks_held>12 or models_used>8 or models_held>8
      or checks_used+checks_held>12 or models_used+models_held>8),
  'rollback clamps the warm-up peak counters to the 0316 ceilings');
select ok(not exists(select 1 from atum_private.agent_sweep_state
    where checks_used<>12 or checks_held<>0 or models_used<>8 or models_held<>0),
  'rollback preserves durable used counts and releases only the over-held budget');

select * from finish();
rollback;
