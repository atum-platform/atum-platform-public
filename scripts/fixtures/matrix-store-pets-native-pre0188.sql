-- Before 0188: prove 0171's seed body drops other assistants' pet choices, then leave
-- the states 0188's backfill must handle.  Each psql file is its own session, so the
-- rows the post-0188 proof compares against live in a disposable schema.
do $$
declare
  seeded uuid := '01880000-0000-4000-8000-000000000001';
  agent uuid := '01880000-0000-4000-8000-000000000002';
  f atum_private.account_preferences;
begin
  begin
    insert into atum.principals(id,kind) values(seeded,'human'),(agent,'agent');
    insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance) values(seeded,3,
      '{"schema_version":1,"assistants":{"01880000-0000-4000-8000-0000000000a1":{"pet":{"ref":{"kind":"bundled","slug":"cookie"},"enabled":true,"scale":1}},
        "01880000-0000-4000-8000-0000000000a2":{"pet":{"ref":null,"enabled":false,"scale":1.2}}}}',
      '{"01880000-0000-4000-8000-0000000000a1":"explicit","01880000-0000-4000-8000-0000000000a2":"explicit"}');
    insert into atum.assistants(owner_principal,principal,identity_id,is_default) values(seeded,agent,gen_random_uuid(),true);
    select * into f from atum_private.account_preferences where owner_principal=seeded;
    if f.snapshot->'assistants' ? '01880000-0000-4000-8000-0000000000a1' or f.snapshot->'assistants' ? '01880000-0000-4000-8000-0000000000a2' then
      raise exception '0171 seed kept the other choices: the precedence defect did not reproduce';
    end if;
    raise exception 'reproduced' using errcode = 'P0188';
  exception when sqlstate 'P0188' then null;  -- undo the reproduction
  end;
end $$;

-- Missed by the 0171 rollout: an active person with a default assistant and no visit row.
-- Not eligible: a suspended person, and an active person without a default assistant.
insert into atum.principals(id,kind) values
  ('01880000-0000-4000-8000-000000000011','human'),('01880000-0000-4000-8000-000000000012','agent'),
  ('01880000-0000-4000-8000-000000000021','human'),('01880000-0000-4000-8000-000000000022','agent'),
  ('01880000-0000-4000-8000-000000000031','human');
insert into atum.principal_identities(issuer,subject,principal) values
  ('https://fixture.pets','missed','01880000-0000-4000-8000-000000000011'),
  ('https://fixture.pets','suspended','01880000-0000-4000-8000-000000000021'),
  ('https://fixture.pets','no-default','01880000-0000-4000-8000-000000000031');
insert into atum.assistants(id,owner_principal,principal,identity_id,is_default) values
  ('01880000-0000-4000-8000-000000000013','01880000-0000-4000-8000-000000000011','01880000-0000-4000-8000-000000000012',gen_random_uuid(),true),
  ('01880000-0000-4000-8000-000000000023','01880000-0000-4000-8000-000000000021','01880000-0000-4000-8000-000000000022',gen_random_uuid(),true);
delete from atum_private.matrix_pet_visits where owner in ('01880000-0000-4000-8000-000000000011','01880000-0000-4000-8000-000000000021');
update atum.principals set state='suspended' where id='01880000-0000-4000-8000-000000000021';

create schema proof0188;
create table proof0188.visits_before as select * from atum_private.matrix_pet_visits;
