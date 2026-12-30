-- 0188: the default-pet seed keeps every other assistant's saved pet, and people the 0171
-- rollout missed get their one Gigi visit.
--
-- 1. Precedence.  0171 re-created atum_private.matrix_seed_default_pet from 0149 but dropped
--    the brackets 0149 had around (excluded.snapshot->'assistants').  `||` and `->` are both
--    "any other operator" in PostgreSQL, equal precedence and left-associative, so 0171 reads
--      (existing assistants || excluded.snapshot) -> 'assistants'
--    which is the new row's assistants alone.  Creating a default assistant for an owner who
--    already has a preference row therefore replaced every other assistant's pet choice with
--    nothing, while pet_provenance kept their keys.  The function below is 0171's text byte
--    for byte with those brackets restored (0149:90-91); nothing else changes.  The trigger,
--    owner, security definer, pinned search_path and grants are kept by create or replace.
--
-- 2. Backfill.  0171's rollout snapshot gave a visit row only to humans active at that
--    moment, and the creation trigger gives one only when a default assistant is created.
--    An active person with a default assistant and no visit row (one who was not active at
--    rollout) has neither the launch gift nor a visit, so matrix_pet_visit_start has nothing
--    to start.  They get exactly the row the creation trigger would have inserted:
--    (owner, default assistant), no gift, no clock.  The seven days still start at the
--    desktop's first display (atum.matrix_pet_visit_start); nothing is gifted, bought or
--    bound, and no existing row changes (on conflict do nothing).  The backfill is a private
--    function so the same statement is proven idempotent by pgTAP; it is safe to call again.
--
-- The guard refuses anything but 0171's seed body (md5 of its source).  A lane that changes
-- this function in a migration numbered below 0188 must rebase 0188 onto its body.
-- No rollback restores 0171's body: it is the defect.  Roll forward.
begin;
set local lock_timeout = '5s';
do $$
begin
  -- A missing function reads as null, which is distinct from the md5, so it refuses too.
  if md5((select prosrc from pg_proc where oid = to_regprocedure('atum_private.matrix_seed_default_pet()')))
      is distinct from '7223d62be33efbceadb2da423d83b673' then
    raise exception '0188 refused: atum_private.matrix_seed_default_pet is not 0171''s body';
  end if;
end $$;

create or replace function atum_private.matrix_seed_default_pet() returns trigger
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare f atum_private.account_preferences; initial_pet jsonb;
begin
  if new.owner_principal is null or not new.is_default then return new; end if;
  perform pg_advisory_xact_lock(hashtextextended('matrix-prefs:'||new.owner_principal::text,149));
  insert into atum_private.matrix_pet_visits(owner,assistant) values(new.owner_principal,new.principal) on conflict(owner) do nothing;
  select * into f from atum_private.account_preferences where owner_principal=new.owner_principal for update;
  if f.snapshot->'assistants' ? new.principal::text then return new; end if;
  initial_pet:=jsonb_build_object('pet',jsonb_build_object('ref',jsonb_build_object('kind','bundled','slug','gigi'),'enabled',true,'scale',1));
  insert into atum_private.account_preferences(owner_principal,revision,snapshot,pet_provenance)
    values(new.owner_principal,1,jsonb_build_object('schema_version',1,'assistants',jsonb_build_object(new.principal::text,initial_pet)),
      jsonb_build_object(new.principal::text,'default'))
    on conflict(owner_principal) do update set revision=atum_private.account_preferences.revision+1,
      snapshot=jsonb_build_object('schema_version',1,'assistants',coalesce(atum_private.account_preferences.snapshot->'assistants','{}'::jsonb)
        ||(excluded.snapshot->'assistants')),pet_provenance=atum_private.account_preferences.pet_provenance||excluded.pet_provenance,updated_at=now();
  return new;
end $$;

create function atum_private.matrix_pet_visit_backfill() returns integer
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare inserted integer;
begin
  insert into atum_private.matrix_pet_visits(owner,assistant)
  select p.id,a.principal from atum.principals p
    join atum.assistants a on a.owner_principal=p.id and a.is_default
    where p.kind='human' and p.state='active'
      and not exists(select 1 from atum_private.matrix_pet_visits v where v.owner=p.id)
  on conflict(owner) do nothing;
  get diagnostics inserted = row_count;
  return inserted;
end $$;
revoke all on function atum_private.matrix_pet_visit_backfill() from public,anon,authenticated,service_role,ledger_service;

select atum_private.matrix_pet_visit_backfill();
commit;
