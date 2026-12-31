begin;

create extension if not exists pgtap with schema extensions;
select plan(85);

select has_column('atum', 'app_memory_grants', 'installation_id', 'grants have an installation pin');
select has_column('atum', 'app_memory_grants', 'subject_id', 'grants have a subject pin');
select has_column('atum', 'app_memory_grants', 'granted_app_version_id', 'grants have version provenance');
select has_column('atum', 'app_memory_grants', 'expires_at', 'grants have optional expiry');
select has_column('atum', 'memory_accesses', 'evidence_version', 'accesses have versioned evidence');
select has_column('atum', 'memory_accesses', 'evidence_digest', 'accesses hold an external keyed digest');
select has_column('atum', 'specialist_handoff_packets', 'revoked_at', 'packets have explicit revocation time');
select hasnt_column('atum', 'memory_accesses', 'content_hash', 'no bare content hash is introduced');
select ok(to_regclass('atum.memory_turn_contexts') is null, 'no parallel turn context truth exists');
select ok(to_regclass('atum.memory_context_releases') is null, 'no parallel context receipt truth exists');
select ok(to_regclass('atum.current_app_memory_grants') is null, 'no parallel current-grant view exists');
select ok(to_regclass('atum.agent_turn_jobs') is null, 'canonical specialist jobs remain the only job ledger');
select hasnt_column('atum', 'specialist_turn_jobs', 'memory_context_required', 'no second context-state flag exists');
select is(
  (select data_type from information_schema.columns where table_schema = 'atum' and table_name = 'memory_accesses' and column_name = 'evidence_digest'),
  'bytea', 'evidence digest is a binary externally produced value'
);
select is(
  (select column_default from information_schema.columns where table_schema = 'atum' and table_name = 'memory_accesses' and column_name = 'evidence_version'),
  '0', 'pre-R4 access rows default to evidence v0'
);
select ok(exists(select 1 from pg_constraint where conname = 'app_memory_grants_identity_binding_fk'), 'grant identity composite FK exists');
select ok(exists(select 1 from pg_constraint where conname = 'app_memory_grants_version_binding_fk'), 'grant version composite FK exists');
select ok(exists(select 1 from pg_constraint where conname = 'memory_accesses_identity_binding_fk'), 'access identity composite FK exists');
select ok(exists(select 1 from pg_constraint where conname = 'memory_accesses_version_binding_fk'), 'access version composite FK exists');
select ok(exists(select 1 from pg_constraint where conname = 'specialist_handoff_packets_identity_binding_fk'), 'packet identity composite FK exists');
select ok(exists(select 1 from pg_constraint where conname = 'specialist_handoff_packets_version_binding_fk'), 'packet version composite FK exists');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_memory_grants'::regclass), 'grant RLS remains enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.memory_accesses'::regclass), 'access RLS remains enabled');
select ok(has_table_privilege('service_role', 'atum.app_memory_grants', 'SELECT'), 'runtime can inspect grants');
select ok(not has_table_privilege('service_role', 'atum.app_memory_grants', 'INSERT'), 'runtime cannot insert grants directly');
select ok(not has_table_privilege('service_role', 'atum.app_memory_grants', 'UPDATE'), 'runtime cannot update grants directly');
select ok(not has_table_privilege('service_role', 'atum.app_memory_grants', 'DELETE'), 'runtime cannot delete grants directly');
select ok(not has_table_privilege('service_role', 'atum.specialist_handoff_packets', 'INSERT'), 'runtime cannot insert packets directly');
select ok(not has_table_privilege('service_role', 'atum.specialist_handoff_packets', 'UPDATE'), 'runtime cannot update packets directly');
select ok(not has_table_privilege('service_role', 'atum.specialist_handoff_packets', 'DELETE'), 'runtime cannot delete packets directly');
select ok(has_table_privilege('service_role', 'atum.memory_accesses', 'SELECT'), 'runtime can inspect accesses');
select ok(not has_table_privilege('service_role', 'atum.memory_accesses', 'INSERT'), 'runtime cannot insert accesses directly');
select ok(not has_table_privilege('service_role', 'atum.memory_accesses', 'UPDATE'), 'runtime cannot rewrite accesses directly');
select ok(not has_table_privilege('service_role', 'atum.memory_accesses', 'DELETE'), 'only the privacy lifecycle may remove accesses');
select ok(not has_table_privilege('authenticated', 'atum.app_memory_grants', 'SELECT'), 'browser has no table-wide grant read');
select ok(has_column_privilege('authenticated', 'atum.app_memory_grants', 'expires_at', 'SELECT'), 'browser may explain consent expiry');
select ok(not has_column_privilege('authenticated', 'atum.app_memory_grants', 'installation_id', 'SELECT'), 'browser cannot read grant identity pins');
select ok(not has_column_privilege('authenticated', 'atum.memory_accesses', 'evidence_digest', 'SELECT'), 'browser cannot read keyed evidence');
select ok(not has_table_privilege('authenticated', 'atum.specialist_handoff_packets', 'SELECT'), 'browser cannot read private packets');
select ok(not has_function_privilege('service_role', 'atum.identity_pin_is_live(uuid,uuid,uuid)', 'EXECUTE'), 'identity helper is private');
select ok(not has_function_privilege('service_role', 'atum.record_memory_disclosure_evidence(uuid,uuid,bytea,text,timestamptz)', 'EXECUTE'), 'evidence transition is dormant');
select ok(has_function_privilege('service_role', 'atum.persist_specialist_turn_reply(uuid,uuid,uuid,text,jsonb,jsonb)', 'EXECUTE'), 'public six-argument finalizer grant is unchanged');
select ok(not has_function_privilege('service_role', 'atum.persist_specialist_turn_reply_v1(uuid,uuid,uuid,text,jsonb)', 'EXECUTE'), 'owner-only finalizer remains private');
select is((select count(*)::integer from atum.app_memory_grants), 0, 'migration seeds no grants');
select is((select count(*)::integer from atum.memory_accesses), 0, 'migration seeds no access evidence');
select is((select count(*)::integer from atum.specialist_handoff_packets), 0, 'migration seeds no packets');
select is((select count(*)::integer from atum.app_versions), 0, 'migration fabricates no app version');
select is((select count(*)::integer from atum.specialist_turn_jobs where identity_installation_id is not null or identity_subject_id is not null), 0, 'R3 job pins remain dormant');
-- Unkeyed hashing for reviewed identifiers, request fingerprints and random
-- bearer-token verifiers is allowed in PostgreSQL; keyed or reversible
-- cryptography is not, and lives in the
-- signer. The set that hashes is asserted exactly, so a new one fails until
-- it is listed here on purpose, and a rename fails with it. (The older form
-- of this check matched the literal token `digest(`, which missed every
-- md5/sha256 call below and fired on a function whose name merely ends in
-- `digest`.)
-- S2 hashes the already-authorized message request for idempotency. It contains
-- user content, not signing keys or credentials; the hash is not an access token
-- and avoids retaining a second plaintext copy after edit/recall.
select is(
  (select coalesce(array_agg(distinct procedure.proname::text order by procedure.proname::text), array[]::text[])
   from pg_proc procedure join pg_namespace namespace on namespace.oid = procedure.pronamespace
   where namespace.nspname = 'atum'
     and procedure.prosrc ~* '(sha224|sha256|sha384|sha512|md5|digest)\s*\('
     and procedure.prosrc !~* '(hmac|pgp_[a-z_]*)\s*\('),
  array_remove(array[
    -- 0302 hashes the controller-signed archive import message (minus its signature meta) so a
    -- replay is recognised and a different body under the same move is refused; never a credential.
    'agent_home_archive_import_prepare',
    'agent_home_archive_import_store',
    -- 0442 binds native erasure inventory and the derived storage namespace
    -- with consistency digests, alongside the existing erasure authority.
    case when to_regprocedure('atum.company_agent_home(uuid,text,uuid,jsonb)') is not null
      then 'agent_home_erase' end,
    -- 0365 derives deterministic failover idempotency and move ids from the home,
    -- epoch, placement revision and target; identifiers, never a credential.
    'agent_home_failover_sweep',
    -- 0303 hashes the signed model-application report body for the same replay/conflict check.
    'agent_home_model_application_report',
    -- 0281 hashes the exact Matrix event bytes a Mac enqueues so the worker publishes
    -- only what was signed; a consistency check over the payload, never a credential.
    'agent_home_publication_enqueue',
    -- 0300 repeats that signed-payload consistency check for closed operation-free event kinds; never a credential.
    'agent_home_unledgered_publication_enqueue',
    -- 0637 fingerprints only the closed owner-authored withdrawal envelope (profile, requestId,
    -- expectedRevision) for exact replay/conflict detection via matrix_model_destination_gate.
    -- No credential, bearer token, secret, or signing key enters this hash.
    case when to_regprocedure('atum.agent_managed_selection_withdraw(uuid,uuid,jsonb)') is not null
      then 'agent_managed_selection_withdraw' end,
    -- 0446 hashes the validated canonical definition for quote-bound delivery.
    -- This digest is a consistency check, never authority or a bearer token.
    case when to_regprocedure('atum.agent_management_create_finish(uuid,uuid,text,text,text)') is not null
      then 'agent_management_create_finish' end,
    'agent_receipt_request_fingerprint',
    -- G12 hashes only the random process bearer for private credential lookup
    -- or rotation. No owner, message, source text or model data is hashed here.
    case when to_regprocedure('atum.agent_runtime_credential_check(text)') is not null then 'agent_runtime_credential_check' end,
    case when to_regprocedure('atum.agent_runtime_credential_renew(text)') is not null then 'agent_runtime_credential_renew' end,
    -- 0547 repeats G12's random process-bearer digest solely to read its expiry
    -- after credential_check validates it. That checker returns only the runtime
    -- binding, not the credential digest/expiry; no reusable hashing helper exists.
    -- No agentGeneration, owner content, provider token or signing key is hashed.
    -- 0548's agent_runtime_t3_mcp_servers delegates hashing entirely to credential_check.
    case when to_regprocedure('atum.agent_runtime_native_work_enrollments(text)') is not null then 'agent_runtime_native_work_enrollments' end,
    case when to_regprocedure('atum.agent_runtime_start(uuid,uuid,text,uuid,text,bigint)') is not null then 'agent_runtime_start' end,
    -- 0342 hashes authorized Matrix room identifiers into opaque binding scope refs; no room content or credential enters it.
    'agent_source_authority_snapshot',
    -- 0342 hashes the bounded six-gate owner write envelope for request replay/conflict detection; no source data or credential enters it.
    -- 0427 moves that hash into atum_private.agent_source_gates_write_0427; the public writer then only delegates.
    case when to_regprocedure('atum_private.agent_source_gates_write_0427(uuid,uuid,jsonb,text)') is null
      then 'agent_source_gates_write' else null end,
    -- 0208 derives the released handle's audit request ID from the person's validated
    -- rename request UUID (md5 → uuid), so a replay finds the same row. No credential,
    -- token or content enters the hash.
    'alias_rename',
    -- 0651 content-addresses an attestation evidence record: the SHA-256 of the exact record
    -- text is its primary key, so the bytes a statement cites cannot change. Reviewed operator
    -- evidence, never a credential, bearer or signing key.
    case when to_regprocedure('atum.app_attestation_evidence_put(text,uuid,text,text)') is not null
      then 'app_attestation_evidence_put' end,
    -- 0599 compares the SHA-256 of the random completion receipt with the
    -- supplied digest under the current intake binding. Form answers stay at the provider.
    case when to_regprocedure('atum.app_bot_intake_redeem(uuid,uuid,uuid,text,text,uuid,integer,uuid,text)') is not null
      then 'app_bot_intake_redeem' end,
    'app_launch_declaration_digest',
    -- 0651 records the SHA-256 of the exact signed approval statement text as
    -- statement_sha256, the value the Shell compares with the row it verifies. The statement
    -- is public binding data; the Ed25519 key never enters PostgreSQL.
    case when to_regprocedure('atum.app_registry_approval_bind(text,uuid,text,text)') is not null
      then 'app_registry_approval_bind' end,
    -- 0651 content-addresses the public app registration projection: the SHA-256 of the exact
    -- document text is manifest_digest. Public catalog data; private agentSources are refused.
    case when to_regprocedure('atum.app_registry_document_put(text,uuid,text,text)') is not null
      then 'app_registry_document_put' end,
    -- 0653 fingerprints the canonical submission and exact MANIFEST.json text
    -- for file receipts and review. Neither digest covers developer credentials.
    case when to_regprocedure('atum.app_submission_begin(uuid,text,text,uuid,uuid)') is not null
      then 'app_submission_begin' end,
    -- 0612 fingerprints only server-rendered Friends proposal cards and canonical
    -- completed turn receipts for approval binding and exact replay/conflict checks;
    -- no credential, bearer token or signing key enters these hashes.
    case when to_regprocedure('atum.audience_proposal_create(uuid,uuid,text,text,bigint,bigint,jsonb,jsonb)') is not null
      then 'audience_proposal_create' end,
    case when to_regprocedure('atum.audience_proposal_decide(uuid,uuid,uuid,text,boolean)') is not null
      then 'audience_proposal_decide' end,
    case when to_regprocedure('atum.audience_turn_complete(uuid,uuid,uuid,bigint,text,jsonb)') is not null
      then 'audience_turn_complete' end,
    -- 0656 compares stored content_sha256 against the fixed 'dismissed:'||revision
    -- sentinel written by 0622 to distinguish a set from a dismissal on 409; no
    -- credential, bearer token or secret enters this hash.
    case when to_regprocedure('atum.bot_api_chat_chips_revision_source(uuid,uuid,bigint)') is not null
      then 'bot_api_chat_chips_revision_source' end,
    -- 0315 hashes the exact serialized Bot API Update body stored with a
    -- webhook delivery so the leased bytes can be checked for consistency.
    -- Token and request digests are supplied by Shell, while file identifiers
    -- are generated from random bytes; no credential is hashed here.
    'bot_api_ingress_admit',
    -- 0283 checks that a computer's published HPKE key id is the SHA-256 of its 32-byte public
    -- key. Only public key bytes enter the hash; no secret, cookie or token does.
    'browser_import_recipient_publish',
    -- 0336 fingerprints only the bounded owner disable envelope (request id and revision fence)
    -- for replay/conflict; it contains no provider credential or authorization material.
    'chatgpt_relay_disable',
    -- 0336 fingerprints only the bounded owner relay-enable envelope (device id and safe model
    -- metadata) for request-id replay. ChatGPT OAuth and refresh material never enter SQL.
    'chatgpt_relay_enable',
    -- Cloud invocation stores a one-way verifier of a fresh 256-bit model grant,
    -- never a signing key or a reversible token. Enrollment and stop hash only
    -- their validated owner request fields for idempotency/conflict detection.
    -- 0229 hashes only the controller's bounded legacy-inventory snapshot and
    -- each validated routine definition. These digests prevent old/new
    -- scheduler overlap and stale dispatch; no credential or key enters them.
    -- 0252 hashes the import request (home generation and drafts) for replay/conflict evidence only.
    'cloud_controller_agent_routine_import',
    case when to_regprocedure('atum.cloud_controller_agent_sweep(uuid,text,uuid,jsonb)') is null
      then 'cloud_controller_agent_routine_inventory' else null end,
    -- 0263 wraps the reviewed body without changing its hashing inputs.
    case when to_regprocedure('atum.cloud_controller_agent_routines_pre_0263(uuid,uuid,text)') is null
      then 'cloud_controller_agent_routines' else 'cloud_controller_agent_routines_pre_0263' end,
    case when to_regprocedure('atum.cloud_controller_invocation_pre_0224(uuid,jsonb)') is null
      then 'cloud_controller_invocation' else 'cloud_controller_invocation_pre_0224' end,
    -- 0181 dispatches a scheduled occurrence with the same one-way verifier of a fresh
    -- 256-bit model grant as a turn's dispatch. 0226 moves that exact body private and
    -- adds a public choice writer whose digest is request replay/conflict evidence over
    -- the bounded owner-authored choice envelope, never a credential or access token.
    case when to_regprocedure('atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)') is null
      then 'cloud_controller_occurrence' else null end,
    -- 0427 compares the active lease's random 256-bit token with the one-way leaseTokenHash
    -- carried in the controller's signed writer epoch; the token itself is never stored or returned.
    -- 0433 hashes only random bearer tokens for the one-shot managed fallback exchange.
    'cloud_controller_model_fallback',
    case when to_regprocedure('atum.cloud_controller_source_authority(uuid,text,uuid,text,jsonb,text,bigint)') is not null
      then 'cloud_controller_source_authority' else null end,
    'cloud_enrollment_create',
    -- 0161 fingerprints only the owner's bounded resource/version grant request,
    -- never file bytes or a credential. Changed request-ID replay is refused.
    'cloud_file_grant_issue',
    -- Owner-reader enrollment uses the same validated request-id/body digest;
    -- the owner subject remains server-derived from its native issuer binding.
    'cloud_owner_reader_enrollment_create',
    -- 0246 hashes the default agent, its owner device and the disclosure version so an exact sign-up request
    -- replays and changed bytes conflict, as 0233's lifecycle begin does. No credential, token or content enters it.
    'cloud_signup_begin',
    'cloud_stop_request',
    -- 0267 derives one revocation request per company from the account-deletion request
    -- UUID and the company UUID so a retry replays the stored acknowledgement. No
    -- credential, token, content or message ever enters this hash.
    -- 0277 keeps that body as company_account_deletion_pre_0277 behind a wrapper
    -- that adds Team Space ownership checks; the hash is unchanged.
    'company_account_deletion_pre_0277',
    -- 0442 fingerprints bounded native-home requests for replay/conflict detection
    -- and hashes its fresh random model bearer for the existing grant chain.
    case when to_regprocedure('atum.company_agent_home(uuid,text,uuid,jsonb)') is not null
      then 'company_agent_home' end,
    case when to_regprocedure('atum.company_agent_native_dispatch(uuid,text,uuid,uuid,uuid)') is not null
      and to_regprocedure('atum.company_agent_native_recovery(uuid,text,uuid,jsonb)') is null
      then 'company_agent_native_dispatch' end,
    -- 0444 moves that hashing dispatch body to atum_private (…_pre_0444) behind a
    -- wrapper that hashes nothing. Its recovery operation fingerprints the bounded
    -- recovery request for replay/conflict detection and hashes the freshly rotated
    -- model bearer for the same grant chain as 0442; no human credential is hashed.
    case when to_regprocedure('atum.company_agent_native_recovery(uuid,text,uuid,jsonb)') is not null
      then 'company_agent_native_recovery' end,
    -- 0323 hashes a newly minted random Company AI model token before storing
    -- only its gateway-check digest. The bearer itself leaves SQL once in the
    -- dispatch response; no prompt, source excerpt or human credential is hashed.
    'company_ai_invocation',
    -- 0537 hashes the archived legacy rows into one evidence digest returned to the operator; never a credential.
    'company_archive_legacy_history',
    -- 0326 hashes only the trusted, source-text-free verified Matrix event
    -- authority document so exact controller retries cannot change identity.
    'company_board_evidence',
    -- 0351 fingerprints the Shell-verified board evidence event for request-id replay/conflict detection (same rule as company_board_evidence); never a credential.
    'company_board_evidence_v11',
    -- 0614 hashes only the bounded Wave A approval action payload into payload_digest for single-use binding; no credential or bearer is hashed.
    case when to_regprocedure('atum.company_board_wave_a_approval(uuid,uuid,uuid,jsonb)') is not null
      then 'company_board_wave_a_approval' end,
    -- 0614 mints a fresh random atd2_ read-only Company Drive mount bearer and stores only its SHA-256 digest (same pattern as host_drive_token_mint); raw bearer is returned once and never persisted.
    case when to_regprocedure('atum.company_board_wave_a_mount(text,jsonb)') is not null
      then 'company_board_wave_a_mount' end,
    -- 0659 verifies or mints a random single-use Drive grant by digest only.
    case when to_regprocedure('atum.company_brain_read_check(uuid,uuid,bigint)') is not null then 'company_brain_read_check' end,
    -- 0279 fingerprints a company conversation's validated participant set
    -- (company, kind, member principals) so equal opens converge. No content.
    'company_conversation_command_v15',
    -- 0279 binds a preview to its exact scope (file, viewer epoch, audience
    -- generation, transform version). No bytes, URL or credential.
    'company_drive_file_preview_v12',
    -- 0225 hashes only the bounded, validated company-file reserve metadata
    -- for request-id replay/conflict detection. File bytes and the raw upload
    -- grant never enter PostgreSQL; the grant arrives only as a one-way digest.
    'company_drive_file_reserve',
    -- 0279's 1.2 reserve does the same over its validated metadata.
    'company_drive_file_reserve_v12',
    -- D0 repeats G12's random-bearer lookup under company/member eligibility.
    case when to_regprocedure('atum.company_host_binding(text)') is not null then 'company_host_binding' end,
    -- 0472 hashes only the closed, authenticated erasure witness for an immutable receipt.
    case when to_regprocedure('atum.company_host_erasure(uuid,uuid,text,jsonb,text)') is not null then 'company_host_erasure' end,
    -- 0636 hashes the authorized Team Space people-roles snapshot (company, authority generation,
    -- viewer, visible channels, active member roles and descriptive titles/reporting edges) into
    -- snapshotDigest for client cache consistency; no credential, token or secret enters it.
    case when to_regprocedure('atum.company_people_roles_read(uuid,uuid)') is not null
      then 'company_people_roles_read' end,
    -- 0395 hashes fresh random model grants and deterministic welcome IDs; held 0404 moves that reviewed body private.
    case when to_regprocedure('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)') is null
      then 'company_private_cos_controller' end,
    -- 0325 hashes the authorized board task vector plus cited summary items to
    -- prevent polling-only brief churn. It contains no credential or source bytes.
    -- 0442 retains the same reviewed request hashing body on canonical history.
    case when to_regprocedure('atum_private.company_private_cos_controller_pre_0404(uuid,text,uuid,text,jsonb)') is null
      and to_regprocedure('atum.company_private_cos_controller_pre_0442(uuid,text,uuid,text,jsonb)') is not null
      then 'company_private_cos_controller_pre_0442' end,
    -- 0672 hashes a version tag, company, agent and membership incarnation UUIDs, plus
    -- profile and definition revisions. No credential, bearer, secret or user content enters it.
    case when to_regprocedure('atum_private.company_agent_room_profile_digest(uuid,uuid,uuid)') is not null
      then 'company_private_cos_ensure' end,
    -- 0625 re-derives the deterministic getting-started card ID (the same md5 UUID expression as
    -- 0368/0395/0432) to check the welcome's link against the verified event. It hashes the public
    -- company ID only; no credential, bearer or secret enters it.
    case when to_regprocedure('atum.company_private_cos_greeting_published(uuid,text,uuid,jsonb,jsonb)') is not null
      then 'company_private_cos_greeting_published' end,
    'company_project_summary_commit_v4',
    -- 0646 fingerprints the Shell-verified DesignateRequest (IDs, epochs, digests, nonce) so the same
    -- requestId with the same bytes replays its result and different bytes conflict. No key, grant or bearer.
    case when to_regprocedure('atum.company_work_host_designate(uuid,jsonb,text)') is not null
      then 'company_work_host_designate' end,
    -- 0646 hashes the public environment key PEM of a host statement to compare it with the digest the
    -- designation recorded (the 0641 environment-key-id rule). A public key; never a credential.
    case when to_regprocedure('atum.company_work_statement_set(uuid,jsonb,text,text,jsonb,text)') is not null
      then 'company_work_statement_set' end,
    -- 0658 fingerprints only the namespaced workspace-theme request ID and bounded OKLCH theme write
    -- envelope for exact replay/conflict detection in company_admin_requests; no credential, bearer, or content.
    case when to_regprocedure('atum.company_workspace_theme_write(uuid,uuid,jsonb,integer[])') is not null
      then 'company_workspace_theme_write' end,
    'decide_action_proposal',
    'desktop_enqueue_addressed_message',
    -- 0588 fingerprints the authorized, bounded personal-file share request (request id, room, recipient,
    -- item, role) for exact replay/changed-body conflict. File bytes, tokens and credentials never enter it;
    -- the stream-token digests are supplied by Shell and are not computed here.
    'drive_share_prepare',
    'fail_provider_action_execution',
    -- 0241 hashes only the bounded owner connect request's return target for
    -- request-ID replay/conflict detection. OAuth state and PKCE custody are
    -- already sealed by Shell; no code, credential or sealing key is hashed.
    'google_connection_begin',
    -- Canonical room mutation requests contain no credential/key bytes.
    'group_operation_commit',
    'group_operation_replay',
    -- 0659 verifies or mints a random single-use Drive grant by digest only.
    case when to_regprocedure('atum.host_company_brain(uuid,uuid,text,uuid,text,jsonb)') is not null then 'host_company_brain' end,
    -- 0500: mints a random 256-bit host Drive mount bearer and stores only its SHA-256 digest;
    -- the raw bearer is returned once and never persisted. Hashing protects the stored credential.
    'host_drive_token_mint',
    -- 0521 returns the SHA-256 of the replaced card persona so the S2 host can record which text it
    -- overwrote (audit/recovery). Persona prose only; no credential, key or bearer is hashed.
    case when to_regprocedure('atum.host_write_card_soul(uuid,uuid,text,uuid,uuid,bigint,bigint,bigint,text)') is not null
      then 'host_write_card_soul' end,
    -- 0384 (N7a4) fingerprints the managed job inventory (job id, definition digest, execution
    -- generation, enabled) into the snapshot's authoritative generation; identifiers only, never a
    -- token, grant or content.
    case when to_regprocedure('atum.matrix_agent_job_snapshot(uuid,uuid,jsonb,text,boolean)') is not null
      then 'matrix_agent_job_snapshot' else null end,
    -- The owner mutation digest is request replay/conflict evidence over the
    -- bounded routine definition and revision fence, not an access token.
    case when to_regprocedure('atum.matrix_agent_routine_mutate_pre_0263(uuid,uuid,jsonb)') is null
      then 'matrix_agent_routine_mutate' else 'matrix_agent_routine_mutate_pre_0263' end,
    -- 0316 hashes only strict setting/native execution envelopes for idempotent replay and
    -- changed-body conflict detection. Owner, assistant and runtime identity remain server-derived;
    -- no credential, provider token, message body or source evidence enters either fingerprint.
    case when to_regprocedure('atum.matrix_agent_sweep_executor(uuid,uuid,jsonb,text,boolean)') is not null
      then 'matrix_agent_sweep_executor' else null end,
    -- 0353 moved v2's reviewed hashing body behind the private
    -- matrix_agent_sweep_executor_v2_pre_0353 implementation. Its public v2.1
    -- compatibility wrapper validates outcome receipts but does not hash.
    case when to_regprocedure('atum.matrix_agent_sweep_setting_mutate(uuid,uuid,jsonb)') is not null
      then 'matrix_agent_sweep_setting_mutate' else null end,
    -- 0622 hashes the serialized chip_dismiss webhook payload (exact_body_sha256, mirroring
    -- bot_api_ingress_admit) and the post-dismiss revision sentinel; no credential or secret is hashed.
    case when to_regprocedure('atum.matrix_app_bot_chat_chips_dismiss(uuid,uuid,uuid,text,text,bigint)') is not null
      then 'matrix_app_bot_chat_chips_dismiss' else null end,
    -- Canonical native app-confirm request fingerprints use only owner/app/
    -- initiation/claim IDs; no tokens, secrets or signing bytes enter this hash.
    -- 0682 moves that body unchanged to the private atum_id.consume_return behind
    -- a wrapper that hashes nothing, so the public name leaves this set.
    case when to_regprocedure('atum_id.consume_return(uuid,uuid,uuid,text,boolean)') is null
      then 'matrix_confirm_app_link' else null end,
    -- 0238's off switch hashes the same strict envelope shape (a request ID and a revision
    -- fence) for the same replay/conflict detection; nothing else.
    'matrix_execution_policy_off',
    -- 0224 hashes only the strict owner-authored policy update envelope for
    -- request-id replay/conflict detection. It contains logical destinations
    -- and revision fences, never an executor ID, term, credential or content.
    'matrix_execution_policy_write',
    -- 0263 derives its idempotent request UUID from a fixed domain and owner
    -- UUID only; instructions, content and credentials do not enter this hash.
    case when to_regprocedure('atum.matrix_first_run_google(uuid,uuid,text,text)') is not null
      then 'matrix_first_run_google' else null end,
    -- 0206 hashes only its server-generated random notice UUID for a stable
    -- per-device Matrix transaction ID, never room content or credentials.
    'matrix_group_notice',
    case when to_regprocedure('atum_private.cloud_controller_occurrence_pre_0226(uuid,text,uuid,jsonb)') is not null
      then 'matrix_model_choice_write' else null end,
    -- 0249 fingerprints the owner-authored destination and daily-cap write envelopes with the same replay rule as 0226's choice write:
    -- an exact request id replays its snapshot, changed bytes conflict. Unkeyed, over owner input; never a credential.
    case when to_regprocedure('atum.matrix_model_daily_cap_write(uuid,uuid,jsonb)') is not null
      then 'matrix_model_daily_cap_write' else null end,
    case when to_regprocedure('atum.matrix_model_destination_write(uuid,uuid,jsonb)') is not null
      then 'matrix_model_destination_write' else null end,
    -- 0336 preserves 0335's bounded destination-write replay function as its fallback; the renamed
    -- body hashes the same owner-authored request envelope and never a credential or bearer.
    case when to_regprocedure('atum.matrix_model_destination_write_pre_0336(uuid,uuid,jsonb)') is not null
      then 'matrix_model_destination_write_pre_0336' else null end,
    -- 0233 hashes the owner-authored lifecycle begin envelope so an exact
    -- request UUID replays while changed begin bytes conflict. The envelope
    -- contains no credential, bearer, room content or memory/file bytes.
    'mobile_agent_lifecycle_begin',
    -- 0602 fingerprints only deterministic turn identifiers (room, event, agent, sender, revision)
    -- for canonical matrix_invocations.request_hash idempotency; no credential, token or content.
    case when to_regprocedure('atum.peer_bot_turn_admit(uuid,uuid,text,text,text)') is not null
      then 'peer_bot_turn_admit' end,
    -- Shared-room preflight and publication fence the same authorized group
    -- history. These digests are consistency checks, never access credentials.
    -- Room enqueue's request fingerprint now lives in the private shared helper.
    'persist_addressed_turn_reply',
    'preflight_addressed_turn_job',
    -- 0260 freezes an authorized bot event under a current delivery lease.
    -- Its content digest checks publication consistency; it is not a credential
    -- or an anonymization claim. Only the service role can prepare the event.
    case when to_regprocedure('atum.prepare_app_onboarding_first_value_delivery(uuid,uuid,jsonb)') is not null
      then 'prepare_app_onboarding_first_value_delivery' else null end,
    'propose_agent_grant',
    -- 0335 fingerprints only the bounded owner connect envelope (sealed ciphertext, revision) for request-id replay; no plaintext key.
    'provider_connection_connect',
    -- 0335 fingerprints only the bounded owner revoke envelope (request id, expected revision) for replay/conflict; no credential.
    'provider_connection_revoke',
    -- The store publish records a sha256 of the document it applied, as the
    -- audit row's `document_sha256`. Unkeyed, over a document the publisher
    -- authored and just applied; it is a consistency and provenance record,
    -- never a credential. The signing key for entitlement envelopes is not
    -- here — it lives in the route, outside the database, by design.
    -- 0507 uses pinned SHA-256 literals for video wording and introduces no digest caller.
    -- 0492: hashes the server-owned ChatGPT training/transfer wording text into
    -- wording_sha256/transfer_wording_sha256 as a consent provenance record; no credential.
    'provider_training_confirmation',
    'publish_store_catalog',
    'reconcile_action_proposal_state',
    'register_app_launch_endpoint',
    -- 0400: digests the launch declaration through app_launch_declaration_digest, like
    -- register_app_launch_endpoint; no credential is hashed.
    'register_bot_panel_launch',
    'revoke_agent_session_children',
    -- 0584 fingerprints the authorized scheduled-post mutation envelope for
    -- exact replay/conflict detection. The journal retains only the digest,
    -- including after cancellation clears the draft. No credential or bearer is hashed.
    case when to_regprocedure('atum.team_space_scheduled_command(uuid,uuid,text,uuid,jsonb)') is not null
      then 'team_space_scheduled_command' end
    -- 0533: company turns use identity receipts; no hashed financial replay key.
  ],null),
  'only reviewed identifier, request, random bearer and authorized-context fingerprint functions hash in PostgreSQL');

insert into auth.users (id, email, created_at, updated_at)
values ('28000000-0000-4000-8000-000000000001', 'r4-owner@example.test', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('28000000-0000-4000-8000-000000000001');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('28000000-0000-4000-8000-000000000001');
insert into atum.apps (id, slug, display_name, verification_tier)
values ('28000000-0000-4000-8000-000000000010', 'r4-probe', 'R4 Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '28000000-0000-4000-8000-000000000011',
  '28000000-0000-4000-8000-000000000010',
  '4.0.0', 'internal', 2, repeat('4', 64), 'approved', 'passed', repeat('5', 64)
);
update atum.apps set active_version_id = '28000000-0000-4000-8000-000000000011',
  status = 'active', disabled_reason = null
where id = '28000000-0000-4000-8000-000000000010';
select set_config('test.r4_installation', (select installation_id::text from atum.resolve_or_create_app_installation(
  '28000000-0000-4000-8000-000000000010', '28000000-0000-4000-8000-000000000001'
)), true);
select set_config('test.r4_subject', (select subject_id::text from atum.app_installations where id = current_setting('test.r4_installation')::uuid), true);
select set_config('test.r4_moon_installation', (select installation_id::text from atum.resolve_or_create_app_installation(
  '00000000-0000-4000-8000-000000000002', '28000000-0000-4000-8000-000000000001'
)), true);
select set_config('test.r4_moon_subject', (select subject_id::text from atum.app_installations where id = current_setting('test.r4_moon_installation')::uuid), true);

select ok(atum.identity_pin_is_live(null, null, '28000000-0000-4000-8000-000000000010'), 'null identity pins preserve compatibility');
select ok(atum.identity_pin_is_live(current_setting('test.r4_installation')::uuid, current_setting('test.r4_subject')::uuid, '28000000-0000-4000-8000-000000000010'), 'active identity pins are live');
select ok(not atum.identity_pin_is_live(current_setting('test.r4_installation')::uuid, null, '28000000-0000-4000-8000-000000000010'), 'partial identity pins fail closed');

select throws_ok(
  format('insert into atum.app_memory_grants(user_id,app_id,category,installation_id) values (%L::uuid,%L::uuid,%L,%L::uuid)',
    '28000000-0000-4000-8000-000000000001', '28000000-0000-4000-8000-000000000010', 'fact', current_setting('test.r4_installation')),
  '23514', null, 'grant rejects a partial identity pin'
);
select throws_ok(
  $$insert into atum.app_memory_grants(user_id,app_id,category,granted_at,expires_at) values ('28000000-0000-4000-8000-000000000001','28000000-0000-4000-8000-000000000010','fact',now(),now())$$,
  '23514', null, 'grant expiry must follow grant time'
);
select throws_ok(
  $$insert into atum.app_memory_grants(user_id,app_id,category,granted_app_version_id) values ('28000000-0000-4000-8000-000000000001','28000000-0000-4000-8000-000000000010','fact','26000000-0000-4000-8000-000000000902')$$,
  '23503', null, 'grant rejects a cross-app version pin'
);
select throws_ok(
  format('insert into atum.app_memory_grants(user_id,app_id,category,installation_id,subject_id) values (%L::uuid,%L::uuid,%L,%L::uuid,%L::uuid)',
    '28000000-0000-4000-8000-000000000001', '28000000-0000-4000-8000-000000000010', 'fact',
    current_setting('test.r4_moon_installation'), current_setting('test.r4_moon_subject')),
  '23503', null, 'grant rejects a cross-app identity pin'
);

insert into atum.memory_accesses (
  id, user_id, entry_id, source_app_id, target_app_id, category, turn_id, job_id, grant_version
) values (
  '28000000-0000-4000-8000-000000000020', '28000000-0000-4000-8000-000000000001',
  '28000000-0000-4000-8000-000000000021', '00000000-0000-4000-8000-000000000002',
  '28000000-0000-4000-8000-000000000010', 'fact',
  '28000000-0000-4000-8000-000000000022', '28000000-0000-4000-8000-000000000023', 1
);
select is((select evidence_version::integer from atum.memory_accesses where id = '28000000-0000-4000-8000-000000000020'), 0, 'new access rows begin at evidence v0');
select throws_ok(
  $$update atum.memory_accesses set evidence_key_id = 'partial' where id = '28000000-0000-4000-8000-000000000020'$$,
  '22023', 'memory_access_evidence_is_immutable', 'partial evidence cannot bypass the transition'
);
select throws_ok(
  $$select atum.record_memory_disclosure_evidence('28000000-0000-4000-8000-000000000020','28000000-0000-4000-8000-000000000010',decode(repeat('aa',31),'hex'),'r4-key',now())$$,
  '23514', null, 'evidence rejects the wrong digest length'
);
select set_config('test.r4_evidence_time', now()::text, true);
select ok(atum.record_memory_disclosure_evidence(
  '28000000-0000-4000-8000-000000000020', '28000000-0000-4000-8000-000000000010',
  decode(repeat('aa',32),'hex'), 'r4-key', current_setting('test.r4_evidence_time')::timestamptz
), 'complete external evidence records once');
select is((select evidence_version::integer from atum.memory_accesses where id = '28000000-0000-4000-8000-000000000020'), 1, 'complete evidence advances to v1');
select ok(atum.record_memory_disclosure_evidence(
  '28000000-0000-4000-8000-000000000020', '28000000-0000-4000-8000-000000000010',
  decode(repeat('aa',32),'hex'), 'r4-key', current_setting('test.r4_evidence_time')::timestamptz
), 'identical evidence replay is idempotent');
select throws_ok(
  $$select atum.record_memory_disclosure_evidence('28000000-0000-4000-8000-000000000020','28000000-0000-4000-8000-000000000010',decode(repeat('bb',32),'hex'),'r4-key',current_setting('test.r4_evidence_time')::timestamptz)$$,
  '22023', 'memory_access_evidence_is_immutable', 'v1 evidence cannot be rewritten'
);
select throws_ok(
  $$update atum.memory_accesses set grant_version = 2 where id = '28000000-0000-4000-8000-000000000020'$$,
  '22023', 'memory_access_provenance_is_immutable', 'access provenance is immutable'
);
delete from atum.memory_accesses where id = '28000000-0000-4000-8000-000000000020';
select is((select count(*)::integer from atum.memory_accesses where id = '28000000-0000-4000-8000-000000000020'), 0, 'privacy lifecycle deletion remains possible');

select set_config('test.r4_conversation', atum.ensure_specialist_conversation(
  '28000000-0000-4000-8000-000000000001', 'r4-probe', 'R4 Probe'
)::text, true);
insert into atum.memory_entries (
  id, user_id, content, category, sensitivity, source_app_id, source_specialist, source_kind, source_date
) values (
  '28000000-0000-4000-8000-000000000030', '28000000-0000-4000-8000-000000000001',
  'R4 consent fixture', 'career', 'normal', '00000000-0000-4000-8000-000000000002',
  'moon', 'user_stated', current_date
);
select is(atum.set_app_memory_grant('28000000-0000-4000-8000-000000000001','r4-probe','career','normal')->>'state', 'granted', 'baseline grant remains writable through its RPC');
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  '28000000-0000-4000-8000-000000000031', current_setting('test.r4_conversation')::uuid,
  'user', '28000000-0000-4000-8000-000000000001', 'R4 baseline turn'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job('28000000-0000-4000-8000-000000000031','r4-probe',300)), 1, 'baseline job claims');
select set_config('test.r4_job', (select id::text from atum.specialist_turn_jobs where source_message_id = '28000000-0000-4000-8000-000000000031'), true);
select set_config('test.r4_lease', (select lease_token::text from atum.specialist_turn_jobs where id = current_setting('test.r4_job')::uuid), true);
select set_config('test.r4_context', atum.load_specialist_turn_context(current_setting('test.r4_job')::uuid,current_setting('test.r4_lease')::uuid)::text, true);
select is(jsonb_array_length(current_setting('test.r4_context')::jsonb->'shared_memory'), 1, 'null-pin compatibility discloses the same memory');
select ok((select evidence_version = 0 and target_installation_id is null from atum.memory_accesses where job_id = current_setting('test.r4_job')::uuid), 'load writes only v0 unpinned access evidence');
select is(atum.persist_specialist_turn_reply(
  current_setting('test.r4_job')::uuid,current_setting('test.r4_lease')::uuid,gen_random_uuid(),'R4 baseline reply',null,'[]'::jsonb
)->>'state', 'completed', 'public six-argument finalizer remains compatible');

update atum.app_memory_grants set granted_at = now() - interval '2 hours', expires_at = now() - interval '1 hour'
where user_id = '28000000-0000-4000-8000-000000000001' and app_id = '28000000-0000-4000-8000-000000000010' and category = 'career';
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  '28000000-0000-4000-8000-000000000032', current_setting('test.r4_conversation')::uuid,
  'user', '28000000-0000-4000-8000-000000000001', 'Expired load turn'
);
select is((select count(*)::integer from atum.claim_specialist_turn_job('28000000-0000-4000-8000-000000000032','r4-probe',300)), 1, 'expired-load job claims');
select set_config('test.r4_expired_job', (select id::text from atum.specialist_turn_jobs where source_message_id = '28000000-0000-4000-8000-000000000032'), true);
select is(jsonb_array_length(atum.load_specialist_turn_context(
  current_setting('test.r4_expired_job')::uuid,
  (select lease_token from atum.specialist_turn_jobs where id=current_setting('test.r4_expired_job')::uuid)
)->'shared_memory'), 0, 'expired consent is filtered at context load');

select is(atum.set_app_memory_grant('28000000-0000-4000-8000-000000000001','r4-probe','career','normal')->>'state', 'granted', 're-consent clears expiry');
select is((select expires_at from atum.app_memory_grants where user_id='28000000-0000-4000-8000-000000000001' and app_id='28000000-0000-4000-8000-000000000010' and category='career'), null::timestamptz, 're-consent leaves no stale expiry');
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  '28000000-0000-4000-8000-000000000033', current_setting('test.r4_conversation')::uuid,
  'user', '28000000-0000-4000-8000-000000000001', 'Expiry race turn'
);
select set_config('test.r4_expiry_race_job', (select id::text from atum.claim_specialist_turn_job('28000000-0000-4000-8000-000000000033','r4-probe',300)), true);
select set_config('test.r4_expiry_race_lease', (select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.r4_expiry_race_job')::uuid), true);
select is(jsonb_array_length(atum.load_specialist_turn_context(
  current_setting('test.r4_expiry_race_job')::uuid,current_setting('test.r4_expiry_race_lease')::uuid
)->'shared_memory'), 1, 'live consent enters the snapshot before an expiry race');
update atum.app_memory_grants set granted_at=now()-interval '2 hours', expires_at=now()-interval '1 hour'
where user_id='28000000-0000-4000-8000-000000000001' and app_id='28000000-0000-4000-8000-000000000010' and category='career';
select is(atum.persist_specialist_turn_reply(
  current_setting('test.r4_expiry_race_job')::uuid,current_setting('test.r4_expiry_race_lease')::uuid,
  gen_random_uuid(),'must not publish expired context',null,'[]'::jsonb
)->>'reason', 'memory_grant_expired', 'expiry racing finalization has a distinct terminal fence');

select set_config('test.r4_reconsent_result', atum.set_app_memory_grant(
  '28000000-0000-4000-8000-000000000001','r4-probe','career','normal'
)::text, true);
update atum.app_memory_grants set installation_id=current_setting('test.r4_installation')::uuid, subject_id=current_setting('test.r4_subject')::uuid
where user_id='28000000-0000-4000-8000-000000000001' and app_id='28000000-0000-4000-8000-000000000010' and category='career';
select ok((select atum.identity_pin_is_live(installation_id,subject_id,app_id) from atum.app_memory_grants where user_id='28000000-0000-4000-8000-000000000001' and app_id='28000000-0000-4000-8000-000000000010' and category='career'), 'live grant pin authorizes disclosure');
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  '28000000-0000-4000-8000-000000000034', current_setting('test.r4_conversation')::uuid,
  'user', '28000000-0000-4000-8000-000000000001', 'Identity race turn'
);
select set_config('test.r4_identity_race_job', (select id::text from atum.claim_specialist_turn_job('28000000-0000-4000-8000-000000000034','r4-probe',300)), true);
select set_config('test.r4_identity_race_lease', (select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.r4_identity_race_job')::uuid), true);
select is(jsonb_array_length(atum.load_specialist_turn_context(
  current_setting('test.r4_identity_race_job')::uuid,current_setting('test.r4_identity_race_lease')::uuid
)->'shared_memory'), 1, 'live identity enters the snapshot before a lifecycle race');
select ok(atum.revoke_app_installation('28000000-0000-4000-8000-000000000010','28000000-0000-4000-8000-000000000001','r4 test','r4-test-revoke'), 'identity lifecycle revokes the installation');
select ok(not (select atum.identity_pin_is_live(installation_id,subject_id,app_id) from atum.app_memory_grants where user_id='28000000-0000-4000-8000-000000000001' and app_id='28000000-0000-4000-8000-000000000010' and category='career'), 'revoked installation fails the shared liveness fence');
select is(atum.persist_specialist_turn_reply(
  current_setting('test.r4_identity_race_job')::uuid,current_setting('test.r4_identity_race_lease')::uuid,
  gen_random_uuid(),'must not publish dead identity context',null,'[]'::jsonb
)->>'reason', 'identity_pin_not_live', 'identity lifecycle racing finalization has a distinct terminal fence');

insert into atum.introductions (
  id,user_id,from_specialist,to_specialist,reason,context_summary,status,accepted_at,
  from_app_id,to_app_id,target_conversation_id,memory_opt_in,memory_consent_at
) values (
  '28000000-0000-4000-8000-000000000040','28000000-0000-4000-8000-000000000001',
  'moon','r4-probe','R4 packet','R4 packet','accepted',now(),
  '00000000-0000-4000-8000-000000000002','28000000-0000-4000-8000-000000000010',
  current_setting('test.r4_conversation')::uuid,false,now()
);
select throws_ok(
  $$insert into atum.specialist_handoff_packets(introduction_id,user_id,target_app_id,conversation_id,preamble,status) values ('28000000-0000-4000-8000-000000000040','28000000-0000-4000-8000-000000000001','28000000-0000-4000-8000-000000000010',current_setting('test.r4_conversation')::uuid,'revoked without time','revoked')$$,
  '23514', null, 'revoked packet requires its paired timestamp'
);
select throws_ok(
  $$insert into atum.specialist_handoff_packets(introduction_id,user_id,target_app_id,conversation_id,preamble,revoked_at) values ('28000000-0000-4000-8000-000000000040','28000000-0000-4000-8000-000000000001','28000000-0000-4000-8000-000000000010',current_setting('test.r4_conversation')::uuid,'time without revoked',now())$$,
  '23514', null, 'revocation time requires the revoked packet state'
);
insert into atum.specialist_handoff_packets (
  id,introduction_id,user_id,target_app_id,conversation_id,preamble
) values (
  '28000000-0000-4000-8000-000000000041','28000000-0000-4000-8000-000000000040',
  '28000000-0000-4000-8000-000000000001','28000000-0000-4000-8000-000000000010',
  current_setting('test.r4_conversation')::uuid,'revocation race packet'
);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  '28000000-0000-4000-8000-000000000042', current_setting('test.r4_conversation')::uuid,
  'user', '28000000-0000-4000-8000-000000000001', 'Packet race turn'
);
select set_config('test.r4_packet_job', (select id::text from atum.claim_specialist_turn_job('28000000-0000-4000-8000-000000000042','r4-probe',300)), true);
select set_config('test.r4_packet_lease', (select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.r4_packet_job')::uuid), true);
select is(atum.load_specialist_turn_context(
  current_setting('test.r4_packet_job')::uuid,current_setting('test.r4_packet_lease')::uuid
)#>>'{handoff,introduction_id}', '28000000-0000-4000-8000-000000000040', 'pending packet enters the context once');
update atum.specialist_handoff_packets set status='revoked', revoked_at=now()
where id='28000000-0000-4000-8000-000000000041';
select is(atum.persist_specialist_turn_reply(
  current_setting('test.r4_packet_job')::uuid,current_setting('test.r4_packet_lease')::uuid,
  gen_random_uuid(),'must not publish revoked packet context',null,'[]'::jsonb
)->>'reason', 'handoff_revoked', 'packet revocation racing finalization remains fenced');

select * from finish();
rollback;
