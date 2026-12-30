-- After 0188: a new default assistant keeps every other assistant's saved pet, and the
-- backfill gives only the missed person a clockless visit row, once.
do $$
declare
  seeded uuid := '01880000-0000-4000-8000-000000000041';
  agent uuid := '01880000-0000-4000-8000-000000000042';
  fresh uuid := '01880000-0000-4000-8000-000000000051';
  fresh_agent uuid := '01880000-0000-4000-8000-000000000052';
  missed uuid := '01880000-0000-4000-8000-000000000011';
  f atum_private.account_preferences;
  v atum_private.matrix_pet_visits;
  result jsonb;
begin
  insert into atum.principals(id,kind) values(seeded,'human'),(agent,'agent'),(fresh,'human'),(fresh_agent,'agent');
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance) values(seeded,3,
    '{"schema_version":1,"assistants":{"01880000-0000-4000-8000-0000000000a1":{"pet":{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}},
      "01880000-0000-4000-8000-0000000000a2":{"pet":{"ref":null,"enabled":false,"scale":1.2}}}}',
    '{"01880000-0000-4000-8000-0000000000a1":"explicit","01880000-0000-4000-8000-0000000000a2":"explicit"}');
  insert into atum.assistants(owner_principal,principal,identity_id,is_default) values(seeded,agent,gen_random_uuid(),true);
  select * into f from atum_private.account_preferences where owner_principal=seeded;
  if f.snapshot <> jsonb_build_object('schema_version',1,'assistants',jsonb_build_object(
      '01880000-0000-4000-8000-0000000000a1','{"pet":{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}}'::jsonb,
      '01880000-0000-4000-8000-0000000000a2','{"pet":{"ref":null,"enabled":false,"scale":1.2}}'::jsonb,
      agent::text,'{"pet":{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}}'::jsonb)) then
    raise exception 'seed did not keep the other assistants'' choices: %', f.snapshot; end if;
  if f.revision<>4 or f.pet_provenance<>jsonb_build_object('01880000-0000-4000-8000-0000000000a1','explicit',
      '01880000-0000-4000-8000-0000000000a2','explicit',agent::text,'default') then
    raise exception 'seed revision/provenance mismatch: % %',f.revision,f.pet_provenance; end if;
  insert into atum.assistants(owner_principal,principal,identity_id,is_default) values(fresh,fresh_agent,gen_random_uuid(),true);
  if (select snapshot from atum_private.account_preferences where owner_principal=fresh) <> jsonb_build_object('schema_version',1,
      'assistants',jsonb_build_object(fresh_agent::text,'{"pet":{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}}'::jsonb)) then
    raise exception 'first seed for an owner without preferences changed'; end if;

  select * into v from atum_private.matrix_pet_visits where owner=missed;
  if not found or v.assistant<>'01880000-0000-4000-8000-000000000012' or v.gift_slugs<>'{}'::text[] or v.started_at is not null then
    raise exception 'missed person did not get a clockless visit row'; end if;
  if exists(select 1 from atum_private.matrix_pet_visits where owner in
      ('01880000-0000-4000-8000-000000000021','01880000-0000-4000-8000-000000000031')) then
    raise exception 'backfill gave a visit to a suspended person or one without a default assistant'; end if;
  if exists(select 1 from proof0188.visits_before b left join atum_private.matrix_pet_visits cur on cur.owner=b.owner
      where cur.owner is null or to_jsonb(b) is distinct from to_jsonb(cur)) then
    raise exception 'backfill changed an existing visit row'; end if;
  if atum_private.matrix_pet_visit_backfill()<>0 then raise exception 'backfill is not idempotent'; end if;
  result:=atum.matrix_pet_visit_start(missed,'01880000-0000-4000-8000-000000000013');
  if (result->>'endsAt')::timestamptz-(result->>'startedAt')::timestamptz<>interval '7 days' then
    raise exception 'missed person''s visit does not start on first display'; end if;
end $$;
drop table proof0188.visits_before;
drop schema proof0188;
