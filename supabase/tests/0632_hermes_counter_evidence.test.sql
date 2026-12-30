\set ON_ERROR_STOP on
-- 0632: per-observation counter evidence. Any write naming the observation clears
-- the verdict, including identical values; only a later statement that leaves the
-- observation alone can set it. Money and the 0522 projection never read it.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(21);

select has_column('atum_private','hermes_usage_keys','counter_state','the poll can record a counter verdict');
select col_is_null('atum_private','hermes_usage_keys','counter_state','the verdict is nullable: null is unknown');
select col_hasnt_default('atum_private','hermes_usage_keys','counter_state','no default and so no backfill');
select has_trigger('atum_private','hermes_usage_keys','hermes_counter_evidence_clear','observation writes clear the verdict');
select ok((select tgtype::int & 2 = 2 and tgtype::int & 4 = 4 and tgtype::int & 16 = 16
    and array(select attname::text from pg_attribute a where a.attrelid=t.tgrelid and a.attnum = any(t.tgattr) order by 1)
      = array['observed_at','observed_micro_usd']
  from pg_trigger t where tgrelid='atum_private.hermes_usage_keys'::regclass and tgname='hermes_counter_evidence_clear'),
  'the trigger is BEFORE INSERT OR UPDATE OF exactly the two observation columns');
select ok(not has_function_privilege('authenticated','atum_private.hermes_counter_evidence_clear()','EXECUTE')
  and not has_function_privilege('anon','atum_private.hermes_counter_evidence_clear()','EXECUTE'),
  'the trigger function is not a client grant');
select is((select md5(prosrc) from pg_proc where oid='atum_private.hermes_unbilled_micro_protons(uuid)'::regprocedure),
  'f6e829ae8d948a81c1906e1052dd98fa', 'the 0522 projection is unchanged');
select is((select md5(prosrc) from pg_proc where oid='atum.matrix_wallet(uuid)'::regprocedure),
  'a1ce240f931d47c3c3262bc4fcdc0592', 'the 0522 wallet body is unchanged');

select set_config('e.owner',atum.matrix_resolve_principal('https://counter-evidence.invalid','OWNER')->>'principal',true);
select set_config('e.other',atum.matrix_resolve_principal('https://counter-evidence.invalid','OTHER')->>'principal',true);

-- A new row never starts with evidence, even if the insert names one.
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose,
    observed_micro_usd,observed_at,counter_state)
values (repeat('c',64),current_setting('e.owner')::uuid,current_setting('e.owner')::uuid,'owner',
  current_setting('e.owner')::uuid,jsonb_build_object('settled',100000,'final',false,'desired_rev',0),'chat',
  250000,statement_timestamp(),'verified');
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),null::text,
  'an inserted verdict is cleared');
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,purpose)
values (repeat('d',64),current_setting('e.other')::uuid,current_setting('e.other')::uuid,'owner',
  current_setting('e.other')::uuid,jsonb_build_object('settled',0,'final',false,'desired_rev',0),'chat');

-- The writer's order: observation, then verdict.
update atum_private.hermes_usage_keys set observed_micro_usd=250000, observed_at=clock_timestamp() where key_hash=repeat('c',64);
update atum_private.hermes_usage_keys set counter_state='verified' where key_hash=repeat('c',64);
update atum_private.hermes_usage_keys set observed_micro_usd=50000, observed_at=clock_timestamp() where key_hash=repeat('d',64);
update atum_private.hermes_usage_keys set counter_state='decreased' where key_hash=repeat('d',64);
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),'verified',
  'a verdict written after its observation stays');

-- Writes that do not name the observation keep the verdict: settlement, stops, polls.
update atum_private.hermes_usage_keys set state=jsonb_set(state,'{settled}','250000') where key_hash=repeat('c',64);
update atum_private.hermes_usage_keys set state=jsonb_set(state,'{disable_reason}','"counter_decreased"'),
  last_usage_at=clock_timestamp(), last_polled_at=clock_timestamp() where key_hash=repeat('c',64);
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),'verified',
  'settlement-only and stop writes keep the verdict');

-- Equality is not evidence: identical amount, identical timestamp, or both.
update atum_private.hermes_usage_keys set observed_micro_usd=observed_micro_usd where key_hash=repeat('c',64);
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),null::text,
  'an identical amount clears the verdict');
update atum_private.hermes_usage_keys set counter_state='verified' where key_hash=repeat('c',64);
update atum_private.hermes_usage_keys set observed_at=observed_at where key_hash=repeat('c',64);
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),null::text,
  'an identical timestamp clears the verdict');
update atum_private.hermes_usage_keys set counter_state='verified' where key_hash=repeat('c',64);
update atum_private.hermes_usage_keys set observed_micro_usd=observed_micro_usd, observed_at=observed_at where key_hash=repeat('c',64);
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),null::text,
  'a legacy rewrite of both identical values clears the verdict');

-- One statement cannot bind its own verdict to its own reading.
update atum_private.hermes_usage_keys set observed_micro_usd=260000, observed_at=clock_timestamp(), counter_state='verified'
  where key_hash=repeat('c',64);
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('c',64)),null::text,
  'a verdict in the observation statement itself is cleared');

-- Another key, and another payer, are untouched by this key's writes.
select is((select counter_state from atum_private.hermes_usage_keys where key_hash=repeat('d',64)),'decreased',
  'another key keeps its own verdict');
update atum_private.hermes_usage_keys set observed_micro_usd=60000 where key_hash=repeat('d',64);
select is((select count(*)::int from atum_private.hermes_usage_keys
  where key_hash in (repeat('c',64),repeat('d',64)) and counter_state is not null),0,
  'each key clears only its own verdict');

select throws_ok($$update atum_private.hermes_usage_keys set counter_state='unknown' where key_hash=repeat('c',64)$$,
  '23514', null, 'unknown is null, never a stored value');

-- The projection reads none of it: verdict and unbilled usage are independent.
update atum_private.hermes_usage_keys set observed_micro_usd=250000, observed_at=statement_timestamp(),
  state=jsonb_set(state,'{disable_reason}','null') where key_hash=repeat('c',64);
select set_config('e.unknown',atum_private.hermes_unbilled_micro_protons(current_setting('e.owner')::uuid)::text,true);
update atum_private.hermes_usage_keys set counter_state='decreased' where key_hash=repeat('c',64);
select is(atum_private.hermes_unbilled_micro_protons(current_setting('e.owner')::uuid)::text,current_setting('e.unknown'),
  'a decreased verdict leaves the 1.4 projection unchanged');
update atum_private.hermes_usage_keys set counter_state='verified' where key_hash=repeat('c',64);
select is(atum_private.hermes_unbilled_micro_protons(current_setting('e.owner')::uuid)::text,current_setting('e.unknown'),
  'a verified verdict leaves the 1.4 projection unchanged');
select ok(not (atum.matrix_wallet(current_setting('e.owner')::uuid) ? 'counter_state'),
  'the wallet payload carries no verdict');

select * from finish();
rollback;
