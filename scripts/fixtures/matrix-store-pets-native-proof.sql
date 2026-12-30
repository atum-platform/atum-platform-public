do $$
declare
  grandfather uuid := '01710000-0000-4000-8000-000000000101';
  new_owner uuid := '01710000-0000-4000-8000-000000000201';
  other uuid := '01710000-0000-4000-8000-000000000301';
  agent uuid := '01710000-0000-4000-8000-000000000202';
  other_agent uuid := '01710000-0000-4000-8000-000000000302';
  assistant_id uuid := '01710000-0000-4000-8000-000000000203';
  other_assistant uuid := '01710000-0000-4000-8000-000000000303';
  personal uuid := '01710000-0000-4000-8000-000000000204';
  sha text := repeat('b',64);
  result jsonb;
  reservation uuid;
begin
  if not exists(select 1 from atum_private.matrix_pet_visits v where v.owner=grandfather
    and gift_slugs @> array['gigi','cookie']::text[]) then
    raise exception 'grandfathered choices were not snapshotted';
  end if;
  if exists(select 1 from atum_private.matrix_pet_visits v where v.owner=grandfather and v.started_at is not null) then
    raise exception 'migration started a grandfathered visit clock';
  end if;

  insert into atum.principals(id,kind) values(new_owner,'human'),(agent,'agent'),(other,'human'),(other_agent,'agent');
  insert into atum.principal_identities(issuer,subject,principal) values
    ('https://fixture.pets','new-owner',new_owner),('https://fixture.pets','other-owner',other);
  insert into atum.assistants(id,owner_principal,principal,identity_id,display_name,is_default)
    values(assistant_id,new_owner,agent,'01710000-0000-4000-8000-000000000205','Trợ lý',true),
      (other_assistant,other,other_agent,'01710000-0000-4000-8000-000000000305','Trợ lý',true);
  if not exists(select 1 from atum_private.matrix_pet_visits v where v.owner=new_owner and v.gift_slugs='{}'::text[]
    and v.started_at is null and v.assistant=agent) then raise exception 'new owner visit was not creation-seeded'; end if;
  result:=atum.matrix_pet_read(new_owner,assistant_id,'[]'::jsonb);
  if result->'pet' <> 'null'::jsonb then raise exception 'read granted Gigi before a visit'; end if;
  result:=atum.matrix_pet_visit_start(new_owner,assistant_id);
  if (result->>'endsAt') is null or (result->>'endsAt')::timestamptz-(result->>'startedAt')::timestamptz<>interval '7 days' then
    raise exception 'visit deadline is not server-side seven days';
  end if;
  if atum_private.matrix_pet_access(new_owner,agent,'{"kind":"bundled","slug":"gigi"}'::jsonb,'[]'::jsonb)<>'visiting' then
    raise exception 'new visit does not expose Gigi'; end if;
  if atum_private.matrix_pet_access(new_owner,agent,'{"kind":"bundled","slug":"gigi"}'::jsonb,
    jsonb_build_array(jsonb_build_object('itemId','pet/gigi','petId','gigi','sha256',repeat('a',64))))<>'owned' then
    raise exception 'exact house proof does not grant Gigi'; end if;
  result:=atum.matrix_pet_write(new_owner,assistant_id,1,'{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb,
    jsonb_build_array(jsonb_build_object('itemId','pet/gigi','petId','gigi','sha256',repeat('a',64))));
  if result->>'revision'<>'2' then raise exception 'paid selection did not use CAS revision'; end if;
  begin
    perform atum.matrix_pet_write(new_owner,assistant_id,1,'{"ref":{"kind":"bundled","slug":"gigi"},"enabled":true,"scale":1}'::jsonb,
      jsonb_build_array(jsonb_build_object('itemId','pet/gigi','petId','gigi','sha256',repeat('a',64))));
    raise exception 'stale selection was accepted';
  exception when sqlstate 'PT409' then null; end;

  perform atum.matrix_pet_stage(new_owner,personal,sha,64,'Hatchling','fixture');
  perform atum.matrix_pet_content(new_owner,sha,'[]'::jsonb,true);
  if (atum.matrix_pet_content(new_owner,sha,jsonb_build_array(jsonb_build_object('petId',personal,'requestId',personal,'sha256',sha)))->>'storage_path')
    <> 'p/'||new_owner::text||'/'||sha||'.json' then raise exception 'personal storage path mismatch'; end if;
  begin
    perform atum.matrix_pet_content(other,sha,jsonb_build_array(jsonb_build_object('petId',personal,'requestId',personal,'sha256',sha)));
    raise exception 'cross-owner personal content was exposed';
  exception when sqlstate 'P0002' then null; end;

  -- The Shell's gift read (apps/shell/src/lib/matrix-store-gifts.ts): matrix_pet_catalog for any
  -- of the owner's assistants with no Store proofs answers 'owned' only for a launch gift. A
  -- 7-day visit stays 'visiting' (still purchasable) and a paid proof is not needed for a gift.
  result:=atum.matrix_pet_catalog(grandfather,(select id from atum.assistants where owner_principal=grandfather limit 1),'[]'::jsonb);
  if (select jsonb_object_agg(i->>'slug',i->>'access') from jsonb_array_elements(result->'items') i)
    <> '{"gigi":"owned","cookie":"owned","mochi":"available","bailey":"available"}'::jsonb then
    raise exception 'launch gifts are not owned without Store proofs: %',result->'items'; end if;
  result:=atum.matrix_pet_catalog(new_owner,assistant_id,'[]'::jsonb);
  if (select jsonb_object_agg(i->>'slug',i->>'access') from jsonb_array_elements(result->'items') i)
    <> '{"gigi":"visiting","cookie":"available","mochi":"available","bailey":"available"}'::jsonb then
    raise exception 'a visit or an unowned pet reads as a gift: %',result->'items'; end if;

  update atum_private.matrix_pet_subsidy_policy set enabled=true,daily_limit=1000 where singleton;
  reservation:=(atum.matrix_pet_draft_reserve(new_owner,'01710000-0000-4000-8000-000000000206',100)->>'reservation')::uuid;
  perform atum.matrix_pet_draft_reserve(new_owner,'01710000-0000-4000-8000-000000000206',100);
  begin
    perform atum.matrix_pet_draft_reserve(new_owner,'01710000-0000-4000-8000-000000000206',100);
    raise exception 'third subsidy call was accepted';
  exception when sqlstate '42501' then null; end;
  if (atum.matrix_pet_draft_settle(reservation,80)->>'amount')::bigint<>80 then raise exception 'draft settlement mismatch'; end if;
  update atum_private.matrix_pet_draft_rounds set expires_at=clock_timestamp()-interval '1 second'
    where operation='01710000-0000-4000-8000-000000000206';
  begin
    perform atum.matrix_pet_draft_reserve(new_owner,'01710000-0000-4000-8000-000000000206',1);
    raise exception 'expired subsidy round was accepted';
  exception when sqlstate '42501' then null; end;
end $$;
