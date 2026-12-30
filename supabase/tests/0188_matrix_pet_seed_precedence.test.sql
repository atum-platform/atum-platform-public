-- 0188: creating a default assistant keeps every other assistant's saved pet (0171 lost the
-- brackets 0149 had, so it kept only the new assistant), and the visit backfill gives exactly
-- the people 0171's rollout missed one clockless Gigi visit, once.
-- scripts/test-matrix-store-pets-native.sh proves the same on 0171's body before 0188 applies.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(20);

select ok((select prosecdef and proconfig @> array['search_path=pg_catalog, pg_temp'] from pg_proc
  where oid='atum_private.matrix_seed_default_pet()'::regprocedure),'the seed keeps its definer and pinned search path');
select ok(exists(select 1 from pg_trigger where tgrelid='atum.assistants'::regclass and tgname='matrix_seed_default_pet'
  and tgfoid='atum_private.matrix_seed_default_pet()'::regprocedure),'assistant creation still runs the seed');
select ok(not has_function_privilege(r,'atum_private.matrix_pet_visit_backfill()','EXECUTE'),r||' cannot run the visit backfill')
  from unnest(array['anon','authenticated','service_role']) r;

-- An owner whose preference row already holds two assistants' choices gets a default
-- assistant.  Under 0171 the row kept the new assistant alone.
select set_config('t.owner',atum.matrix_resolve_principal('https://pet-seed-0188.example','precedence')->>'principal',true);
insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
  values(current_setting('t.owner')::uuid,3,
    '{"schema_version":1,"assistants":{"01880000-0000-4000-8000-0000000000a1":{"pet":{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}},
      "01880000-0000-4000-8000-0000000000a2":{"pet":{"ref":null,"enabled":false,"scale":1.2}}}}',
    '{"01880000-0000-4000-8000-0000000000a1":"explicit","01880000-0000-4000-8000-0000000000a2":"explicit"}');
set local role service_role;
select set_config('t.agent',atum.matrix_assign_agent(current_setting('t.owner')::uuid,
  'https://pet-seed-0188.example','mas-precedence','@precedence-agent:pet-seed-0188.example')::text,true);
reset role;
select is((select snapshot->'assistants'->'01880000-0000-4000-8000-0000000000a1' from atum_private.account_preferences
  where owner_principal=current_setting('t.owner')::uuid),
  '{"pet":{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}}'::jsonb,'a new default assistant keeps another assistant''s chosen pet');
select is((select snapshot->'assistants'->'01880000-0000-4000-8000-0000000000a2' from atum_private.account_preferences
  where owner_principal=current_setting('t.owner')::uuid),
  '{"pet":{"ref":null,"enabled":false,"scale":1.2}}'::jsonb,'a new default assistant keeps another assistant''s explicit none');
select is((select snapshot->'assistants'->current_setting('t.agent') from atum_private.account_preferences
  where owner_principal=current_setting('t.owner')::uuid),
  '{"pet":{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}}'::jsonb,'the new default assistant receives the Gigi seed');
select is((select array(select jsonb_object_keys(snapshot) order by 1) from atum_private.account_preferences
  where owner_principal=current_setting('t.owner')::uuid),array['assistants','schema_version'],'the snapshot keeps its two-key shape');
select is((select revision from atum_private.account_preferences where owner_principal=current_setting('t.owner')::uuid),
  4::bigint,'the seed is one revision, so in-flight writes conflict');
select is((select pet_provenance from atum_private.account_preferences where owner_principal=current_setting('t.owner')::uuid),
  jsonb_build_object('01880000-0000-4000-8000-0000000000a1','explicit','01880000-0000-4000-8000-0000000000a2','explicit',
    current_setting('t.agent'),'default'),'provenance keeps every assistant and marks the seed as default');

-- Visit backfill.  Each owner gets a default assistant, which inserts a visit row; the rows
-- are then shaped into the states production can hold.
create function pg_temp.owner_with_default(p_name text) returns uuid language plpgsql as $$
declare v_owner uuid;
begin
  v_owner:=(atum.matrix_resolve_principal('https://pet-seed-0188.example',p_name)->>'principal')::uuid;
  perform atum.matrix_assign_agent(v_owner,'https://pet-seed-0188.example','mas-'||p_name,'@'||p_name||'-agent:pet-seed-0188.example');
  return v_owner;
end $$;
select set_config('t.missed',pg_temp.owner_with_default('missed')::text,true);
select set_config('t.suspended',pg_temp.owner_with_default('suspended')::text,true);
select set_config('t.gifted',pg_temp.owner_with_default('gifted')::text,true);
select set_config('t.started',pg_temp.owner_with_default('started')::text,true);
select set_config('t.no_default',atum.matrix_resolve_principal('https://pet-seed-0188.example','no-default')->>'principal',true);
select set_config('t.missed_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('t.missed')::uuid and is_default),true);
select set_config('t.missed_agent',(select principal::text from atum.assistants
  where owner_principal=current_setting('t.missed')::uuid and is_default),true);
-- Not active when 0171's rollout ran: no visit row.
delete from atum_private.matrix_pet_visits where owner in (current_setting('t.missed')::uuid,current_setting('t.suspended')::uuid);
update atum.principals set state='suspended' where id=current_setting('t.suspended')::uuid;
-- Active at rollout: the launch gift.  Already visited: a running clock.
update atum_private.matrix_pet_visits set assistant=null,gift_slugs=array['gigi','cookie']
  where owner=current_setting('t.gifted')::uuid;
select ok((atum.matrix_pet_visit_start(current_setting('t.started')::uuid,(select id from atum.assistants
  where owner_principal=current_setting('t.started')::uuid and is_default))->>'endsAt') is not null,'a visit already running before the backfill');
create temporary table visits_before on commit drop as select * from atum_private.matrix_pet_visits;

select cmp_ok(atum_private.matrix_pet_visit_backfill(),'>=',1,'the backfill inserts the missed rows');
select is((select to_jsonb(v)-'created_at' from atum_private.matrix_pet_visits v where owner=current_setting('t.missed')::uuid),
  jsonb_build_object('owner',current_setting('t.missed'),'assistant',current_setting('t.missed_agent'),'gift_slugs','[]'::jsonb,
    'started_at',null,'ends_at',null),'a missed active person gets the creation trigger''s row: their default, no gift, no clock');
select ok(not exists(select 1 from atum_private.matrix_pet_visits where owner in
  (current_setting('t.suspended')::uuid,current_setting('t.no_default')::uuid)),
  'no visit for a suspended person or a person without a default assistant');
select is((select count(*) from visits_before b left join atum_private.matrix_pet_visits cur on cur.owner=b.owner
  where cur.owner is null or to_jsonb(b) is distinct from to_jsonb(cur)),0::bigint,
  'every existing row, gifted and running ones included, is unchanged');
select ok(exists(select 1 from atum_private.matrix_pet_visits where owner=current_setting('t.gifted')::uuid
  and assistant is null and gift_slugs=array['gigi','cookie'] and started_at is null),'the gifted owner is untouched');
select is(atum_private.matrix_pet_visit_backfill(),0,'a second run inserts nothing');

-- The seven days start on the first desktop display, as for every new person.
select is((select (r->>'endsAt')::timestamptz-(r->>'startedAt')::timestamptz from (select
  atum.matrix_pet_visit_start(current_setting('t.missed')::uuid,current_setting('t.missed_assistant')::uuid) r) s),
  interval '7 days','the missed person''s visit starts on first display and lasts seven days');
select is((atum.matrix_pet_catalog(current_setting('t.missed')::uuid,current_setting('t.missed_assistant')::uuid,'[]'::jsonb)
  ->'visit'->>'state'),'visiting','Gigi is visiting the missed person');

select * from finish();
rollback;
