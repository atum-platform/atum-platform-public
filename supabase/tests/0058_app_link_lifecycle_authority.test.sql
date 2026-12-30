begin;

create extension if not exists pgtap with schema extensions;
select plan(33);

select has_column('atum', 'app_installations', 'link_epoch',
  'installations carry the monotonic lifecycle epoch');
select col_type_is('atum', 'app_installations', 'link_epoch', 'integer',
  'link epoch uses the frozen int32 wire domain');
select has_column('atum', 'app_claim_lifecycle_outbox', 'wire_profile',
  'the existing queue freezes a wire profile per row');
select has_column('atum', 'app_claim_lifecycle_outbox', 'identity_event_id',
  'queue work binds the server-owned transition event');
select has_column('atum', 'app_claim_lifecycle_outbox', 'installation_id',
  'queue work binds the stable installation');
select has_column('atum', 'app_claim_lifecycle_outbox', 'link_epoch',
  'v2 queue work carries its minted epoch');
select has_column('atum', 'app_lifecycle_endpoints', 'accepted_profiles',
  'receivers explicitly opt into wire profiles');
select is((select accepted_profiles from atum.app_lifecycle_endpoints limit 1), null::text[],
  'an empty database has no fabricated endpoint');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where event_type = 'link.unlinked'), 0,
  'the migration fabricates no unlink event');

select has_function('atum', 'app_link_state', array['uuid','uuid'],
  'service callers have a four-state resolver');
select has_function('atum_private', 'app_link_state', array['uuid','uuid'],
  'resolver authority remains private');
select has_function('atum', 'quarantine_app_lifecycle_envelope', array['uuid','text','text'],
  'the signer can quarantine poison payloads');
select has_function('atum', 'claim_app_lifecycle_delivery', array['integer'],
  'delivery keeps its stable public RPC');
select has_function('atum_private', 'complete_app_match_link',
  array['uuid','uuid','uuid','text','text'],
  'the historical match entrypoint remains upgrade-compatible');
select has_function('atum', 'configure_app_lifecycle_profiles', array['uuid','text[]'],
  'profile opt-in has a targeted operator RPC');
select has_function('atum', 'app_lifecycle_unroutable_backlog', array[]::text[],
  'unroutable default-dark work has an operator signal');
select has_function('atum', 'requeue_app_lifecycle_envelope', array['uuid'],
  'poison quarantine has a recoverable operator path');

select ok(has_function_privilege('service_role', 'atum.app_link_state(uuid,uuid)', 'EXECUTE'),
  'service runtime may resolve a targeted link state');
select ok(not has_function_privilege('authenticated', 'atum.app_link_state(uuid,uuid)', 'EXECUTE'),
  'browser clients cannot inspect link authority');
select ok(has_function_privilege('atum_lifecycle_signing_authority',
  'atum.quarantine_app_lifecycle_envelope(uuid,text,text)', 'EXECUTE'),
  'only the signer boundary receives quarantine authority');
select ok(not has_function_privilege('service_role',
  'atum.quarantine_app_lifecycle_envelope(uuid,text,text)', 'EXECUTE'),
  'the service runtime cannot quarantine signer work');
select ok(not has_function_privilege('service_role',
  'atum_private.mint_app_link_epoch(uuid)', 'EXECUTE'),
  'the service runtime cannot mint epochs directly');
select ok(has_function_privilege('service_role',
  'atum.configure_app_lifecycle_profiles(uuid,text[])', 'EXECUTE'),
  'service operators may explicitly opt a reviewed receiver into v2');
select ok(has_function_privilege('service_role',
  'atum.app_lifecycle_unroutable_backlog()', 'EXECUTE'),
  'service operators may observe unroutable lifecycle work');
select ok(has_function_privilege('service_role',
  'atum.requeue_app_lifecycle_envelope(uuid)', 'EXECUTE'),
  'service operators may recover a quarantined envelope');
select ok(not has_function_privilege('service_role',
  'atum.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)', 'EXECUTE'),
  'public service authority cannot invoke the founder operator-link shortcut');
select ok(not has_function_privilege('service_role',
  'atum_private.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)', 'EXECUTE'),
  'public service authority cannot invoke the private operator-link implementation');
select ok(not has_function_privilege('service_role',
  'atum.complete_app_match_link(uuid,uuid,uuid,text,text)', 'EXECUTE'),
  'public discovery completion cannot mint a link');
select ok(not has_function_privilege('service_role',
  'atum_private.complete_app_match_link(uuid,uuid,uuid,text,text)', 'EXECUTE'),
  'public service authority cannot invoke the private discovery shortcut');

select ok((select prosecdef from pg_proc where oid =
  'atum.unlink_app_account(uuid,uuid,text,text)'::regprocedure),
  'forward-replaced unlink retains definer authority');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid =
  'atum.unlink_app_account(uuid,uuid,text,text)'::regprocedure),
  'forward-replaced unlink pins an empty search path');
select ok((select prosecdef from pg_proc where oid =
  'atum_private.complete_app_match_link(uuid,uuid,uuid,text,text)'::regprocedure),
  'claim-only match refusal retains definer authority');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid =
  'atum_private.complete_app_match_link(uuid,uuid,uuid,text,text)'::regprocedure),
  'claim-only match refusal pins an empty search path');

select * from finish();
rollback;
