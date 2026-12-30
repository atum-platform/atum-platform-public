-- Prepared rollback for 0653 (Plug-and-Play Wave C, Slice C2): removes the intake functions,
-- the eleven intake tables and the quarantine bucket row.
--
-- Refuses, changing nothing, when:
--   - 0653 is not applied (also what a second run meets);
--   - any intake table holds a row. Submissions, review records, rechecks and intake events
--     are audit history; an operator who really means to discard them exports and empties
--     them deliberately first;
--   - the quarantine bucket still holds an object (delete bytes through the Storage API).
--
-- Re-running supabase/migrations/0653_app_submission_intake.sql afterwards re-applies 0653
-- cleanly. The authority role and every 0651/0652 object are untouched.
begin;
set local lock_timeout = '5s';

do $$
declare
  t text;
  n bigint;
begin
  if to_regclass('atum_private.app_submissions') is null
    or to_regprocedure('atum.app_submission_begin(uuid,text,text,uuid,uuid)') is null then
    raise exception '0653 rollback refused: 0653 is not applied';
  end if;
  -- Hold the locks DROP needs before testing emptiness, so no writer can commit history
  -- after its table was counted.
  lock table atum_private.app_review_records, atum_private.app_submission_domain_rechecks,
    atum_private.app_submission_challenges, atum_private.app_submission_files, atum_private.app_origin_owners,
    atum_private.app_submissions, atum_private.app_developer_budgets, atum_private.app_intake_failures,
    atum_private.app_intake_events, atum_private.app_developer_tokens, atum_private.app_developers
    in access exclusive mode;
  foreach t in array array[
    'app_review_records','app_submission_domain_rechecks','app_submission_challenges','app_submission_files',
    'app_origin_owners','app_submissions','app_developer_budgets','app_intake_failures','app_intake_events',
    'app_developer_tokens','app_developers'] loop
    execute format('select count(*) from atum_private.%I', t) into n;
    if n > 0 then
      raise exception '0653 rollback refused: atum_private.% holds % row(s)', t, n;
    end if;
  end loop;
  -- Serialize with Storage's bucket FK until the empty bucket is removed.
  perform 1 from storage.buckets where id = 'app-submission-quarantine' for update;
  select count(*) into n from storage.objects where bucket_id = 'app-submission-quarantine';
  if n > 0 then
    raise exception '0653 rollback refused: the quarantine bucket holds % object(s)', n;
  end if;
end $$;

drop function
  atum_private.app_submission_lock_for_apply(uuid, uuid, text, text, jsonb),
  atum.app_developer_create(text, text, uuid),
  atum.app_developer_set_state(text, text, uuid, text),
  atum.app_developer_token_issue(text, text, uuid, text, text, timestamptz),
  atum.app_developer_token_rotate(text, text, uuid, text, text, text, timestamptz, timestamptz),
  atum.app_developer_token_revoke(text, text, text),
  atum.app_developer_token_authenticate(text, text),
  atum.app_intake_failure_check(text, text, integer),
  atum.app_submission_begin(uuid, text, text, uuid, uuid),
  atum.app_developer_budget(uuid),
  atum.app_submission_file_stored(uuid, uuid, text, text, bigint),
  atum.app_submission_complete(uuid, uuid),
  atum.app_submission_status(uuid, uuid),
  atum.app_submission_list(uuid),
  atum.app_submission_challenge_issue(uuid, uuid, text, boolean),
  atum.app_submission_domain_verified(uuid, uuid, text),
  atum.app_submission_withdraw(uuid, uuid),
  atum.app_submission_admin_list(text, integer),
  atum.app_submission_admin_read(uuid),
  atum.app_submission_review(text, text, uuid, text, text),
  atum.app_submission_read_for_stage(uuid),
  atum.app_submission_mark(text, uuid, text),
  atum.app_origin_bind_app(text, text, uuid, text),
  atum.app_origin_transfer(text, text, uuid, text),
  atum.app_submission_cleanup(timestamptz, integer);

drop function
  atum_private.app_submission_admin_view(atum_private.app_submissions, boolean),
  atum_private.app_submission_view(atum_private.app_submissions),
  atum_private.app_developer_token_json(atum_private.app_developer_tokens),
  atum_private.app_submission_files_json(uuid, boolean),
  atum_private.app_submission_origin_of(uuid, uuid),
  atum_private.app_submission_manifest_problem(text, text),
  atum_private.app_intake_event(text, text, jsonb, text, text),
  atum_private.app_intake_object_present(uuid, text),
  atum_private.app_submission_open_states(),
  atum_private.app_intake_admin(text, text),
  atum_private.app_intake_ts(timestamptz);

-- Dropping a table drops its triggers; the trigger functions go after the tables.
drop table
  atum_private.app_review_records,
  atum_private.app_submission_domain_rechecks,
  atum_private.app_submission_challenges,
  atum_private.app_submission_files,
  atum_private.app_origin_owners,
  atum_private.app_developer_budgets,
  atum_private.app_intake_failures,
  atum_private.app_intake_events,
  atum_private.app_submissions,
  atum_private.app_developer_tokens,
  atum_private.app_developers;

drop function
  atum_private.app_intake_no_delete(),
  atum_private.app_developer_guard(),
  atum_private.app_developer_token_guard(),
  atum_private.app_submission_guard(),
  atum_private.app_submission_file_guard(),
  atum_private.app_submission_challenge_guard(),
  atum_private.app_origin_owner_guard();

-- As in 0574's Storage fixture, scope the metadata deletion to this transaction.
-- The bucket is locked and empty. Object bytes must be removed via Storage first.
set local storage.allow_delete_query = 'true';
delete from storage.buckets where id = 'app-submission-quarantine';

commit;
