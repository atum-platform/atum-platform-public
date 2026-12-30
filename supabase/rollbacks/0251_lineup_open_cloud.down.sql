-- 0251 rollback: close the line-up on cloud again. Dispatch returns to the Default-only fence FIRST, then the live grants
-- that name a non-default alias are stopped (the order cloud-execution 1.10 and model-choice 1.1 prescribe), so no new
-- dispatch can mint one and none outlives the fence. A Default grant is untouched.
-- Accepted owner choices are never discarded: a saved choice (any alias) is kept, and while the fence is Default-only
-- an agent holding one is refused at dispatch (`model_not_allowed`) until dispatch names its alias again. The count is
-- reported. To narrow without stranding a Nguyệt Thực choice, set the row to ["default","nguyet-thuc"] instead.
-- Forward migration: supabase/migrations/0251_lineup_open_cloud.sql. A repeat is a no-op.
begin;

update atum_private.cloud_dispatch_policy
  set aliases='["default"]'::jsonb,updated_at=clock_timestamp()
  where singleton and aliases<>'["default"]'::jsonb;

update atum_private.cloud_model_grants set stopped_at=clock_timestamp()
  where stopped_at is null and expires_at>clock_timestamp() and model_alias<>'default';

do $$
declare unserved integer;
begin
  if exists(select 1 from atum_private.cloud_dispatch_policy where singleton and aliases<>'["default"]'::jsonb)
    or exists(select 1 from atum_private.cloud_model_grants
      where stopped_at is null and expires_at>clock_timestamp() and model_alias<>'default') then
    raise exception '0251 rollback: dispatch is not Default-only or a non-default grant is live';
  end if;
  select count(*) into unserved from atum_private.matrix_model_choices;
  if unserved>0 then
    raise notice '0251 rollback: % saved model choice(s) kept; those agents are refused at dispatch until their alias is named again',unserved;
  end if;
end $$;

commit;
