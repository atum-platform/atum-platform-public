SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $app_promote_first$
DECLARE
  v_reg_review text;
  v_reg_submission uuid;
  v_plan jsonb;
  v_expect text;
  v_op text;
  v_app_id uuid;
  v_slug text;
  v_draft_id uuid;
  v_successor_id uuid;
  v_app atum.apps%rowtype;
  v_draft atum.app_versions%rowtype;
  v_active uuid;
  v_succ atum.app_versions%rowtype;
  v_succ_found boolean;
  v_succ_state text;
  v_has_history boolean;
  v_transition text;
  v_written boolean := false;

  v_live_other_apps jsonb;
  v_source_draft jsonb;
  v_evidence jsonb;
  v_grants jsonb;
  v_api boolean;
  v_open jsonb;
  v_stop jsonb;
  v_pause_webhook boolean := false;
  v_prior jsonb;
  v_restored jsonb;
  v_exp_bot jsonb;
  v_exp_creds jsonb;

  v_exp_ver jsonb;
  v_exp_return_uris jsonb;
  v_exp_lifecycle jsonb;
  v_exp_launch jsonb;
  v_exp_launch_state text;
  v_exp_launch_profile text;
  v_exp_launch_path text;
  v_exp_launch_routes text[];
  v_exp_launch_audience text;
  v_exp_launch_embed boolean;
  v_exp_network_origins jsonb;
  v_exp_action_caps jsonb;
  v_exp_panel jsonb;

  v_grants_tier text;
  v_grants_policy text;
  v_grants_elig_enabled boolean;
  v_grants_elig_cohort_gated boolean;
  v_grants_elig_reason text;
  v_grants_roster_audience text;
  v_grants_roster_default boolean;
  v_grants_roster_state text;
  v_grants_roster_order integer;
  v_grants_roster_note text;
  v_grants_bot_state text;
  v_grants_operator text;

  v_prior_policy text;
  v_prior_tier text;
  v_prior_roster jsonb;
  v_restored_tier text;
  v_restored_roster jsonb;
  v_restored_bot_state text;
  v_rollback_reason text;
  v_restored_roster_note text;
  v_expected_active_roster jsonb;

  v_live_succ_ver jsonb;
  v_live_succ_uris jsonb;
  v_live_succ_lc_count integer;
  v_live_succ_lc jsonb;
  v_live_succ_lc_enabled boolean;
  v_live_succ_launch_count integer;
  v_live_succ_launch record;
  v_live_succ_launch_enabled boolean;
  v_live_succ_net jsonb;
  v_live_succ_caps jsonb;
  v_live_succ_panel_count integer;
  v_live_succ_panel jsonb;

  v_live_creds jsonb;
  v_bot_row atum_private.app_bots%rowtype;
  v_dev_row atum_private.app_bot_devices%rowtype;
  v_live_acceptance jsonb;
  v_exp_acceptance jsonb;
  v_live_roster jsonb;
  v_live_elig atum.app_launch_eligible_apps%rowtype;
  v_live_elig_found boolean;
  v_live_cohort_count integer;
  v_live_catalog_eligible boolean;
  v_live_catalog_transport text;
  v_elig_res jsonb;

  v_cnt integer;
  v_row_count integer;
  v_rec record;
  v_cred_item jsonb;
  v_cred_id uuid;
  v_cred_dir text;
  v_cred_scopes text[];

  v_decl_launch jsonb;
  v_decl_panel jsonb;
  v_decl_network jsonb;
  v_panel_status text;
  v_activation_event_id uuid;
  v_activation_occurred_at timestamptz;
  v_activation_seq integer;
  v_disabled_event_id uuid;
  v_disabled_seq integer;
  v_trust_event_id uuid;
  v_trust_event_seq integer;
  v_post_lc_enabled boolean;
  v_post_launch_enabled boolean;
  v_result jsonb;

  -- Registry approval step (Plug-and-Play Wave B, B5; migration 0651).
  v_reg_plan_sha text;
  v_reg_operation uuid;
  v_reg_label text;
  v_reg_statement text;
  v_reg_signature text;
  v_reg_current text;
  v_reg_signed boolean := false;
  v_reg_prior jsonb;
  v_reg_approval jsonb;
  v_reg_receipt jsonb;
  v_reg_from text;
  v_reg_to text;
BEGIN
  -- 1. Parse bound parameters (never spliced into SQL text) ------------------
  BEGIN
    v_plan := current_setting('app_promotion.plan', false)::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'refused:invalid_plan: app_promotion.plan setting missing or invalid jsonb';
  END;

  BEGIN
    v_expect := current_setting('app_promotion.expect', false);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'refused:invalid_expect: app_promotion.expect setting missing';
  END;

  -- Registry inputs are bound beside the plan, never inside it: the plan file's bytes
  -- and hash are the same before and after signing. An empty value means "not supplied".
  v_reg_plan_sha := NULLIF(current_setting('app_promotion.plan_sha256', true), '');
  IF v_reg_plan_sha IS NULL OR v_reg_plan_sha !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'refused:invalid_plan: app_promotion.plan_sha256 must be the 64-hex SHA-256 of the unsigned plan file';
  END IF;
  BEGIN
    v_reg_operation := NULLIF(current_setting('app_promotion.operation_id', true), '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'refused:invalid_operation: app_promotion.operation_id is not a uuid';
  END;
  v_reg_label := NULLIF(current_setting('app_promotion.operator_label', true), '');
  v_reg_statement := NULLIF(current_setting('app_promotion.approval_statement', true), '');
  v_reg_signature := NULLIF(current_setting('app_promotion.approval_signature', true), '');
  v_reg_current := NULLIF(current_setting('app_promotion.approval_current_sha256', true), '');

  IF v_plan IS NULL OR jsonb_typeof(v_plan) <> 'object'
     OR v_plan ->> 'profile' IS DISTINCT FROM 'atum.app-promotion-plan/1'
     OR v_plan ->> 'kind' IS DISTINCT FROM 'first' THEN
    RAISE EXCEPTION 'refused:invalid_plan: unsupported profile or kind (expected kind=first)';
  END IF;

  IF v_expect IN ('first_activate', 'already_first_activated', 'first_reactivate') THEN
    v_op := 'activate';
  ELSIF v_expect IN ('first_rollback', 'already_first_rolled_back') THEN
    v_op := 'rollback';
  ELSE
    RAISE EXCEPTION 'refused:invalid_expect: unknown expected first-activation transition %', v_expect;
  END IF;

  v_app_id := (v_plan -> 'app' ->> 'id')::uuid;
  v_slug := v_plan -> 'app' ->> 'slug';
  v_successor_id := (v_plan -> 'successor' ->> 'version_id')::uuid;
  v_source_draft := v_plan -> 'source_draft';
  v_evidence := v_plan -> 'evidence';
  v_grants := v_plan -> 'grants';
  v_prior := v_plan -> 'prior';
  v_restored := v_plan -> 'restored';
  v_exp_bot := v_plan -> 'bot';

  IF v_app_id IS NULL OR v_slug IS NULL OR v_successor_id IS NULL THEN
    RAISE EXCEPTION 'refused:invalid_plan: missing app or successor identifiers';
  END IF;
  IF v_source_draft IS NULL OR jsonb_typeof(v_source_draft) <> 'object'
     OR (v_source_draft ->> 'id') IS NULL THEN
    RAISE EXCEPTION 'refused:invalid_plan: source_draft object with id is required';
  END IF;
  v_draft_id := (v_source_draft ->> 'id')::uuid;
  IF v_draft_id = v_successor_id THEN
    RAISE EXCEPTION 'refused:invalid_plan: source_draft.id must not equal successor.version_id';
  END IF;

  -- Validate evidence (always fresh, never empty)
  IF v_evidence IS NULL OR jsonb_typeof(v_evidence) <> 'object'
     OR COALESCE(v_evidence ->> 'config_digest', '') !~ '^[0-9a-f]{64}$'
     OR COALESCE(v_evidence ->> 'evidence_digest', '') !~ '^[0-9a-f]{64}$'
     OR COALESCE(btrim(v_evidence ->> 'evidence_record'), '') = '' THEN
    RAISE EXCEPTION 'refused:invalid_plan: evidence requires fresh 64-hex config_digest, evidence_digest, and evidence_record';
  END IF;

  -- Validate expected.version & digest equality
  v_exp_ver := v_plan -> 'expected' -> 'version';
  IF v_exp_ver IS NULL OR jsonb_typeof(v_exp_ver) <> 'object' THEN
    RAISE EXCEPTION 'refused:invalid_plan: expected.version object is required';
  END IF;
  IF COALESCE(v_plan -> 'successor' ->> 'manifest_digest', '') !~ '^[0-9a-f]{64}$'
     OR COALESCE(v_exp_ver ->> 'manifest_digest', '') !~ '^[0-9a-f]{64}$'
     OR (v_plan -> 'successor' ->> 'manifest_digest') IS DISTINCT FROM (v_exp_ver ->> 'manifest_digest') THEN
    RAISE EXCEPTION 'refused:plan_digest_mismatch: successor.manifest_digest disagrees with expected.version.manifest_digest';
  END IF;
  IF (v_exp_ver ->> 'id')::uuid IS DISTINCT FROM v_successor_id
     OR (v_exp_ver ->> 'version') IS DISTINCT FROM (v_plan -> 'successor' ->> 'label')
     OR (v_exp_ver ->> 'config_digest') IS DISTINCT FROM (v_evidence ->> 'config_digest')
     OR (v_exp_ver ->> 'conformance_evidence_digest') IS DISTINCT FROM (v_evidence ->> 'evidence_digest')
     OR (v_exp_ver ->> 'status') IS DISTINCT FROM 'approved'
     OR (v_exp_ver ->> 'conformance_status') IS DISTINCT FROM 'passed' THEN
    RAISE EXCEPTION 'refused:invalid_plan: expected.version fields disagree with successor or evidence';
  END IF;

  -- 2. Lock app row and assert identity --------------------------------------
  PERFORM 1 FROM atum_private.bot_api_apps WHERE app_id=v_app_id FOR UPDATE;
  SELECT * INTO v_app FROM atum.apps WHERE id = v_app_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'refused:app_missing: app id % not found', v_app_id;
  END IF;
  IF v_app.slug IS DISTINCT FROM v_slug THEN
    RAISE EXCEPTION 'refused:app_slug_mismatch: app % has slug %, plan asserts %', v_app_id, v_app.slug, v_slug;
  END IF;

  -- An app whose Bot API access was revoked is terminal on every transition (plan 2.8).
  PERFORM atum_private.app_registry_require_not_revoked(v_app_id);

  v_api := COALESCE(v_plan->>'transport' = 'bot_api', false);
  IF v_api IS DISTINCT FROM EXISTS (SELECT FROM atum_private.bot_api_apps
      WHERE app_id=v_app_id AND transport_mode='bot_api') THEN
    RAISE EXCEPTION 'refused:transport_mode';
  END IF;
  IF v_api THEN
    IF NOT COALESCE(v_grants @> '{"bot_state":"paused","launch_policy":"disabled","eligibility":{"enabled":false},
         "roster":{"state":"coming_soon","default":false}}', false) THEN
      RAISE EXCEPTION 'refused:first_activation_must_be_closed';
    END IF;
    v_open := v_plan->'open';
    IF NOT COALESCE(v_open->>'bot_state' IN ('active','acceptance')
        AND v_open->>'launch_policy' IN ('disabled','linked_only','active_member')
        AND jsonb_typeof(v_open#>'{eligibility,enabled}')='boolean'
        AND jsonb_typeof(v_open#>'{eligibility,cohort_gated}')='boolean'
        AND jsonb_typeof(v_open#>'{eligibility,reason}')='string'
        AND length(btrim(v_open#>>'{eligibility,reason}')) BETWEEN 1 AND 200
        AND (v_open#>>'{eligibility,enabled}'='true' OR v_open->>'launch_policy'='disabled')
        AND v_open#>>'{roster,state}' IN ('available','coming_soon')
        AND jsonb_typeof(v_open#>'{roster,default}')='boolean'
        AND (v_open->'roster') - ARRAY['state','default'] = '{}', false) THEN
      RAISE EXCEPTION 'refused:open_grants_required';
    END IF;
    SELECT body->'open' INTO v_open FROM atum_private.app_promotion_records
      WHERE app_id=v_app_id AND kind='open' AND body->>'successor_version_id'=v_successor_id::text
        AND plan_sha256=v_reg_plan_sha ORDER BY created_at DESC,id DESC LIMIT 1;
    IF FOUND THEN
      IF v_open IS DISTINCT FROM v_plan->'open' THEN RAISE EXCEPTION 'refused:open_plan_mismatch'; END IF;
      v_grants := v_grants || v_open || jsonb_build_object('roster',(v_grants->'roster') || (v_open->'roster'));
    END IF;
    IF v_expect='first_reactivate' THEN
      SELECT body INTO v_stop FROM atum_private.app_promotion_records
        WHERE app_id=v_app_id AND kind='stop' AND plan_sha256=v_reg_plan_sha
          AND body->>'transition'='first_rollback' AND body->>'successor_version_id'=v_successor_id::text
        ORDER BY created_at DESC,id DESC LIMIT 1;
      IF NOT FOUND OR (v_stop->>'opened_before_rollback')::boolean IS DISTINCT FROM (v_open IS NOT NULL)
         OR v_stop->>'prior_bot_state' NOT IN ('paused', v_grants->>'bot_state') THEN
        RAISE EXCEPTION 'refused:rollback_record_mismatch';
      END IF;
      v_grants := v_grants || jsonb_build_object('bot_state',v_stop->>'prior_bot_state');
    END IF;
  END IF;

  -- Validate grants (every field required, zero defaults)
  IF v_grants IS NULL OR jsonb_typeof(v_grants) <> 'object' THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants object is required';
  END IF;
  v_grants_tier := v_grants ->> 'verification_tier';
  v_grants_policy := v_grants ->> 'launch_policy';
  v_grants_bot_state := v_grants ->> 'bot_state';
  v_grants_operator := v_grants ->> 'operator';
  IF v_grants_tier IS NULL OR v_grants_tier NOT IN ('unverified', 'verified', 'official') THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants.verification_tier is missing or invalid';
  END IF;
  IF v_grants_policy IS NULL OR v_grants_policy NOT IN ('disabled', 'linked_only', 'active_member') THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants.launch_policy is missing or invalid';
  END IF;
  IF v_grants_bot_state IS NULL OR v_grants_bot_state NOT IN ('paused', 'acceptance', 'active') THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants.bot_state is missing or invalid';
  END IF;
  IF v_grants_operator IS NULL OR btrim(v_grants_operator) = '' THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants.operator is required';
  END IF;
  IF jsonb_typeof(v_grants -> 'eligibility') <> 'object'
     OR jsonb_typeof(v_grants -> 'eligibility' -> 'enabled') <> 'boolean'
     OR jsonb_typeof(v_grants -> 'eligibility' -> 'cohort_gated') <> 'boolean'
     OR COALESCE(char_length(btrim(v_grants -> 'eligibility' ->> 'reason')), 0) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants.eligibility requires boolean enabled, boolean cohort_gated, and reason';
  END IF;
  v_grants_elig_enabled := (v_grants -> 'eligibility' ->> 'enabled')::boolean;
  v_grants_elig_cohort_gated := (v_grants -> 'eligibility' ->> 'cohort_gated')::boolean;
  v_grants_elig_reason := v_grants -> 'eligibility' ->> 'reason';
  IF NOT v_grants_elig_enabled AND v_grants_policy <> 'disabled' THEN
    RAISE EXCEPTION 'refused:invalid_plan: non-disabled grants.launch_policy requires grants.eligibility.enabled=true';
  END IF;

  IF jsonb_typeof(v_grants -> 'roster') <> 'object'
     OR (v_grants -> 'roster' ->> 'audience') NOT IN ('internal', 'public')
     OR jsonb_typeof(v_grants -> 'roster' -> 'default') <> 'boolean'
     OR (v_grants -> 'roster' ->> 'state') NOT IN ('available', 'coming_soon')
     OR jsonb_typeof(v_grants -> 'roster' -> 'order') <> 'number'
     OR COALESCE(char_length(btrim(v_grants -> 'roster' ->> 'note')), 0) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'refused:invalid_plan: grants.roster requires audience, default, state, order, and note';
  END IF;
  v_grants_roster_audience := v_grants -> 'roster' ->> 'audience';
  v_grants_roster_default := (v_grants -> 'roster' ->> 'default')::boolean;
  v_grants_roster_state := v_grants -> 'roster' ->> 'state';
  v_grants_roster_order := (v_grants -> 'roster' ->> 'order')::integer;
  v_grants_roster_note := v_grants -> 'roster' ->> 'note';

  -- Validate prior and restored explicit snapshots
  IF v_prior IS NULL OR jsonb_typeof(v_prior) <> 'object'
     OR (v_prior ->> 'status') IS DISTINCT FROM 'disabled'
     OR (v_prior -> 'active_version_id') IS DISTINCT FROM 'null'::jsonb
     OR (v_prior ->> 'launch_policy') NOT IN ('disabled', 'linked_only', 'active_member')
     OR (v_prior ->> 'verification_tier') NOT IN ('unverified', 'verified', 'official')
     OR jsonb_typeof(v_prior -> 'roster') <> 'array'
     OR COALESCE((v_prior ->> 'eligibility_exists')::boolean, true) IS DISTINCT FROM false
     OR COALESCE((v_prior ->> 'cohort_member_count')::integer, -1) <> 0 THEN
    RAISE EXCEPTION 'refused:invalid_plan: prior snapshot is missing or invalid';
  END IF;
  v_prior_policy := v_prior ->> 'launch_policy';
  v_prior_tier := v_prior ->> 'verification_tier';
  v_prior_roster := COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'audience', r ->> 'audience',
          'roster_default', (r ->> 'roster_default')::boolean,
          'roster_order', (r ->> 'roster_order')::integer,
          'roster_state', r ->> 'roster_state'
        )
        ORDER BY r ->> 'audience'
      )
      FROM jsonb_array_elements(v_prior -> 'roster') r
    ),
    '[]'::jsonb
  );

  IF v_restored IS NULL OR jsonb_typeof(v_restored) <> 'object'
     OR (v_restored ->> 'status') IS DISTINCT FROM 'disabled'
     OR (v_restored -> 'active_version_id') IS DISTINCT FROM 'null'::jsonb
     OR (v_restored ->> 'launch_policy') IS DISTINCT FROM 'disabled'
     OR (v_restored ->> 'verification_tier') IS DISTINCT FROM v_prior_tier
     OR (v_restored ->> 'bot_state') IS DISTINCT FROM 'paused'
     OR jsonb_typeof(v_restored -> 'roster') <> 'array'
     OR COALESCE((v_restored ->> 'eligibility_exists')::boolean, true) IS DISTINCT FROM false
     OR COALESCE((v_restored ->> 'cohort_member_count')::integer, -1) <> 0
     OR COALESCE((v_restored ->> 'launch_endpoints_enabled')::boolean, true) IS DISTINCT FROM false
     OR COALESCE((v_restored ->> 'lifecycle_endpoint_enabled')::boolean, true) IS DISTINCT FROM false
     OR COALESCE(char_length(btrim(v_restored ->> 'rollback_reason')), 0) NOT BETWEEN 1 AND 200
     OR COALESCE(char_length(btrim(v_restored ->> 'roster_note')), 0) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'refused:invalid_plan: restored snapshot is missing or invalid';
  END IF;
  v_restored_tier := v_restored ->> 'verification_tier';
  v_restored_bot_state := v_restored ->> 'bot_state';
  v_rollback_reason := v_restored ->> 'rollback_reason';
  v_restored_roster_note := v_restored ->> 'roster_note';
  v_restored_roster := COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'audience', r ->> 'audience',
          'roster_default', (r ->> 'roster_default')::boolean,
          'roster_order', (r ->> 'roster_order')::integer,
          'roster_state', r ->> 'roster_state'
        )
        ORDER BY r ->> 'audience'
      )
      FROM jsonb_array_elements(v_restored -> 'roster') r
    ),
    '[]'::jsonb
  );

  -- Compute expected activated roster (prior.roster with grants.roster upserted)
  v_expected_active_roster := COALESCE(
    (
      SELECT jsonb_agg(item ORDER BY item ->> 'audience')
      FROM (
        SELECT item
        FROM jsonb_array_elements(v_prior_roster) item
        WHERE item ->> 'audience' <> v_grants_roster_audience
        UNION ALL
        SELECT jsonb_build_object(
          'audience', v_grants_roster_audience,
          'roster_default', v_grants_roster_default,
          'roster_order', v_grants_roster_order,
          'roster_state', v_grants_roster_state
        )
      ) merged
    ),
    '[]'::jsonb
  );

  -- Validate expected credentials and bot specs
  IF jsonb_typeof(v_plan -> 'credentials') IS DISTINCT FROM 'array'
     OR (NOT v_api AND jsonb_array_length(v_plan -> 'credentials') = 0) THEN
    RAISE EXCEPTION 'refused:invalid_plan: credentials must be a non-empty array';
  END IF;
  v_exp_creds := COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', (c ->> 'id')::uuid,
          'direction', c ->> 'direction',
          'scopes', COALESCE(
            (SELECT jsonb_agg(s ORDER BY s) FROM jsonb_array_elements_text(c -> 'scopes') s),
            '[]'::jsonb
          )
        )
        ORDER BY (c ->> 'id')::uuid
      )
      FROM jsonb_array_elements(v_plan -> 'credentials') c
    ),
    '[]'::jsonb
  );

  IF v_api AND NOT COALESCE(
      CASE WHEN v_plan#>'{expected,lifecycle}'='null'::jsonb THEN v_exp_creds='[]'
      ELSE jsonb_array_length(v_exp_creds)=2
        AND EXISTS (SELECT FROM jsonb_array_elements(v_exp_creds) c WHERE c->>'direction'='platform_to_app'
          AND c->'scopes'='["lifecycle.deliver"]' AND c->>'id'=v_plan#>>'{expected,lifecycle,credential_id}')
        AND EXISTS (SELECT FROM jsonb_array_elements(v_exp_creds) c WHERE c->>'direction'='app_to_platform'
          AND c->'scopes'='["identity.claim.create"]') END, false) THEN
    RAISE EXCEPTION 'refused:credential_inventory';
  END IF;

  IF v_exp_bot IS NULL OR jsonb_typeof(v_exp_bot) <> 'object'
     OR (v_exp_bot ->> 'state') IS DISTINCT FROM 'paused'
     OR (v_exp_bot ->> 'slug') IS DISTINCT FROM v_slug
     OR (v_exp_bot ->> 'device_id') IS NULL
     OR (v_exp_bot ->> 'matrix_user') IS NULL
     OR (v_exp_bot ->> 'issuer') IS NULL
     OR jsonb_typeof(v_exp_bot -> 'acceptance_principals') <> 'array' THEN
    RAISE EXCEPTION 'refused:invalid_plan: bot specification is missing or invalid';
  END IF;
  v_exp_acceptance := COALESCE(
    (SELECT jsonb_agg(ap::uuid ORDER BY ap::uuid) FROM jsonb_array_elements_text(v_exp_bot -> 'acceptance_principals') ap),
    '[]'::jsonb
  );

  -- Parse expected 6 declarations
  v_exp_return_uris := COALESCE(
    (SELECT jsonb_agg(u ORDER BY u) FROM jsonb_array_elements_text(COALESCE(v_plan -> 'expected' -> 'return_uris', '[]'::jsonb)) u),
    '[]'::jsonb
  );
  IF jsonb_typeof(v_plan -> 'expected' -> 'lifecycle') = 'object' THEN
    v_exp_lifecycle := jsonb_build_object(
      'issuer', v_plan -> 'expected' -> 'lifecycle' ->> 'issuer',
      'audience', v_plan -> 'expected' -> 'lifecycle' ->> 'audience',
      'delivery_url', v_plan -> 'expected' -> 'lifecycle' ->> 'delivery_url',
      'credential_id', v_plan -> 'expected' -> 'lifecycle' ->> 'credential_id',
      'accepted_profiles', COALESCE(
        (SELECT jsonb_agg(ap ORDER BY ap) FROM jsonb_array_elements_text(v_plan -> 'expected' -> 'lifecycle' -> 'accepted_profiles') ap),
        '[]'::jsonb
      )
    );
  ELSE
    v_exp_lifecycle := NULL;
  END IF;

  v_exp_launch := v_plan -> 'expected' -> 'launch';
  v_exp_launch_state := v_exp_launch ->> 'state';
  IF v_exp_launch_state IS NULL OR v_exp_launch_state NOT IN ('absent', 'disabled', 'enabled') THEN
    RAISE EXCEPTION 'refused:invalid_plan: expected.launch.state must be absent, disabled, or enabled';
  END IF;
  IF v_exp_launch_state <> 'absent' THEN
    v_exp_launch_profile := v_exp_launch ->> 'profile';
    v_exp_launch_path := v_exp_launch ->> 'path';
    SELECT COALESCE(array_agg(r ORDER BY ord), '{}'::text[])
      INTO v_exp_launch_routes
      FROM jsonb_array_elements_text(COALESCE(v_exp_launch -> 'session_route_ids', '[]'::jsonb)) WITH ORDINALITY AS t(r, ord);
    v_exp_launch_audience := v_exp_launch ->> 'audience';
    IF jsonb_typeof(v_exp_launch -> 'embed') = 'boolean' THEN
      v_exp_launch_embed := (v_exp_launch ->> 'embed')::boolean;
    ELSE
      v_exp_launch_embed := NULL;
    END IF;
  END IF;

  v_exp_network_origins := COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'origin', item ->> 'origin',
          'kinds', COALESCE(
            (SELECT jsonb_agg(k ORDER BY k) FROM jsonb_array_elements_text(item -> 'kinds') k),
            '[]'::jsonb
          )
        )
        ORDER BY item ->> 'origin'
      )
      FROM jsonb_array_elements(COALESCE(v_plan -> 'expected' -> 'network_origins', '[]'::jsonb)) item
    ),
    '[]'::jsonb
  );
  v_exp_action_caps := COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'action_kind', item ->> 'action_kind',
          'action_domain', item ->> 'action_domain',
          'executor_kind', item ->> 'executor_kind',
          'policy_expires_at', to_char((item ->> 'policy_expires_at')::timestamptz AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        )
        ORDER BY item ->> 'action_kind'
      )
      FROM jsonb_array_elements(COALESCE(v_plan -> 'expected' -> 'action_capabilities', '[]'::jsonb)) item
    ),
    '[]'::jsonb
  );
  IF jsonb_typeof(v_plan -> 'expected' -> 'panel') = 'object' THEN
    v_exp_panel := v_plan -> 'expected' -> 'panel';
  ELSE
    v_exp_panel := NULL;
  END IF;

  -- Verify other_apps pins have not drifted
  SELECT COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object('id', oa.id, 'active_version_id', oa.active_version_id)
        ORDER BY oa.id
      )
      FROM atum.apps oa
      WHERE oa.id <> v_app_id
    ),
    '[]'::jsonb
  ) INTO v_live_other_apps;
  IF v_live_other_apps IS DISTINCT FROM (v_plan -> 'observed' -> 'other_apps') THEN
    RAISE EXCEPTION 'refused:context_drift: other apps active pins differ from observed snapshot';
  END IF;

  -- Check pin state (must be NULL or v_successor_id)
  v_active := v_app.active_version_id;
  IF v_active IS NOT NULL AND v_active IS DISTINCT FROM v_successor_id THEN
    RAISE EXCEPTION 'refused:third_pin: active_version_id=% is neither NULL nor successor=%',
      v_active, v_successor_id;
  END IF;

  -- Inspect successor row under lock
  SELECT * INTO v_succ FROM atum.app_versions WHERE id = v_successor_id AND app_id = v_app_id;
  v_succ_found := FOUND;
  IF NOT v_succ_found THEN
    IF EXISTS (SELECT 1 FROM atum.app_versions WHERE id = v_successor_id) THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor id % belongs to another app', v_successor_id;
    END IF;
    IF EXISTS (
      SELECT 1 FROM atum.app_versions
      WHERE app_id = v_app_id AND version = (v_exp_ver ->> 'version')
    ) THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: label_collision: version label % already exists for app %',
        v_exp_ver ->> 'version', v_app_id;
    END IF;
    v_succ_state := 'absent';
    v_has_history := false;
  ELSE
    IF v_succ.first_activated_at IS NULL THEN
      RAISE EXCEPTION 'refused:successor_unactivated: successor % exists with first_activated_at IS NULL', v_successor_id;
    END IF;
    v_has_history := EXISTS (
      SELECT 1 FROM atum.app_trust_events
      WHERE app_id = v_app_id AND app_version_id = v_successor_id AND event_type = 'version_activated'
    );
    IF NOT v_has_history THEN
      RAISE EXCEPTION 'refused:successor_history_missing: successor % activated without version_activated trust event', v_successor_id;
    END IF;
    v_succ_state := 'activated';
  END IF;

  -- 3. Classify transition under lock and verify agreement with expect -------
  IF v_op = 'activate' THEN
    IF v_active IS NULL AND v_succ_state = 'absent' THEN
      v_transition := 'first_activate';
    ELSIF v_active = v_successor_id AND v_succ_state = 'activated' THEN
      v_transition := 'already_first_activated';
    ELSIF v_active IS NULL AND v_succ_state = 'activated' THEN
      v_transition := 'first_reactivate';
    ELSE
      RAISE EXCEPTION 'refused:third_pin: unreachable activate state active=% succ=%', v_active, v_succ_state;
    END IF;
  ELSE
    IF v_active = v_successor_id AND v_succ_state = 'activated' THEN
      v_transition := 'first_rollback';
    ELSIF v_active IS NULL AND v_succ_state = 'activated' THEN
      v_transition := 'already_first_rolled_back';
    ELSIF v_active IS NULL AND v_succ_state = 'absent' THEN
      RAISE EXCEPTION 'refused:context_drift: first activation successor % does not exist; nothing to roll back', v_successor_id;
    ELSE
      RAISE EXCEPTION 'refused:third_pin: unreachable rollback state active=% succ=%', v_active, v_succ_state;
    END IF;
  END IF;

  IF v_transition IS DISTINCT FROM v_expect THEN
    RAISE EXCEPTION 'refused:transition_changed: locked=% expected=%', v_transition, v_expect;
  END IF;

  -- 4. Successor immutable row & 6-declaration parity when successor exists --
  IF v_succ_state = 'activated' THEN
    v_live_succ_ver := jsonb_build_object(
      'id', v_succ.id,
      'version', v_succ.version,
      'runtime_kind', v_succ.runtime_kind,
      'runtime_base_url', v_succ.runtime_base_url,
      'protocol_version', v_succ.protocol_version,
      'manifest_digest', v_succ.manifest_digest,
      'config_digest', v_succ.config_digest,
      'status', v_succ.status,
      'conformance_status', v_succ.conformance_status,
      'conformance_evidence_digest', v_succ.conformance_evidence_digest
    );
    IF v_live_succ_ver IS DISTINCT FROM v_exp_ver THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor version row differs from expected';
    END IF;

    SELECT COALESCE(jsonb_agg(r.return_uri ORDER BY r.return_uri), '[]'::jsonb)
      INTO v_live_succ_uris
      FROM atum.app_claim_return_uris r
      WHERE r.app_id = v_app_id AND r.app_version_id = v_successor_id;
    IF v_live_succ_uris IS DISTINCT FROM v_exp_return_uris THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor return_uris differ from expected';
    END IF;

    SELECT count(*)::integer INTO v_live_succ_lc_count
      FROM atum.app_lifecycle_endpoints e
      WHERE e.app_id = v_app_id AND e.app_version_id = v_successor_id;
    IF v_exp_lifecycle IS NULL THEN
      IF v_live_succ_lc_count <> 0 THEN
        RAISE EXCEPTION 'refused:successor_divergent: unexpected lifecycle endpoint on successor';
      END IF;
      v_live_succ_lc_enabled := NULL;
    ELSE
      IF v_live_succ_lc_count <> 1 THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor lifecycle endpoint count=% expected 1', v_live_succ_lc_count;
      END IF;
      SELECT
        jsonb_build_object(
          'issuer', e.issuer,
          'audience', e.audience,
          'delivery_url', e.delivery_url,
          'credential_id', e.credential_id,
          'accepted_profiles', COALESCE(
            (SELECT jsonb_agg(ap ORDER BY ap) FROM unnest(e.accepted_profiles) ap),
            '[]'::jsonb
          )
        ),
        e.enabled
      INTO v_live_succ_lc, v_live_succ_lc_enabled
      FROM atum.app_lifecycle_endpoints e
      WHERE e.app_id = v_app_id AND e.app_version_id = v_successor_id;
      IF v_live_succ_lc IS DISTINCT FROM v_exp_lifecycle THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor lifecycle endpoint fields differ from expected';
      END IF;
    END IF;

    SELECT count(*)::integer INTO v_live_succ_launch_count
      FROM atum.app_launch_endpoints l
      WHERE l.app_id = v_app_id AND l.app_version_id = v_successor_id;
    IF v_exp_launch_state = 'absent' THEN
      IF v_live_succ_launch_count <> 0 THEN
        RAISE EXCEPTION 'refused:successor_divergent: unexpected launch endpoint on successor';
      END IF;
      v_live_succ_launch_enabled := NULL;
    ELSE
      IF v_live_succ_launch_count <> 1 THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor launch endpoint count=% expected 1', v_live_succ_launch_count;
      END IF;
      SELECT l.* INTO v_live_succ_launch
        FROM atum.app_launch_endpoints l
        WHERE l.app_id = v_app_id AND l.app_version_id = v_successor_id;
      v_live_succ_launch_enabled := v_live_succ_launch.enabled;
      IF v_live_succ_launch.launch_profile IS DISTINCT FROM v_exp_launch_profile
         OR v_live_succ_launch.path IS DISTINCT FROM v_exp_launch_path
         OR v_live_succ_launch.session_route_ids IS DISTINCT FROM v_exp_launch_routes
         OR v_live_succ_launch.declaration_digest IS DISTINCT FROM atum.app_launch_declaration_digest(
              v_app_id, v_successor_id, v_exp_launch_path, v_exp_launch_routes
            )
         OR (
           v_exp_launch_profile = 'atum.app-launch/2' AND (
             v_live_succ_launch.approved_audience IS DISTINCT FROM v_exp_launch_audience
             OR v_live_succ_launch.embed_host IS DISTINCT FROM v_exp_launch_embed
           )
         )
         OR (
           v_exp_launch_profile = 'atum.app-launch/1' AND (
             v_live_succ_launch.approved_audience IS NOT NULL
             OR v_live_succ_launch.embed_host IS DISTINCT FROM false
           )
         ) THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor launch endpoint columns differ from expected';
      END IF;
    END IF;

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'origin', o.origin,
          'kinds', COALESCE((SELECT jsonb_agg(k ORDER BY k) FROM unnest(o.kinds) k), '[]'::jsonb)
        )
        ORDER BY o.origin
      ),
      '[]'::jsonb
    ) INTO v_live_succ_net
    FROM atum.app_version_network_origins o
    WHERE o.app_id = v_app_id AND o.app_version_id = v_successor_id;
    IF v_live_succ_net IS DISTINCT FROM v_exp_network_origins THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor network_origins differ from expected';
    END IF;

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'action_kind', c.action_kind,
          'action_domain', c.action_domain,
          'executor_kind', c.executor_kind,
          'policy_expires_at', to_char(c.policy_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        )
        ORDER BY c.action_kind
      ),
      '[]'::jsonb
    ) INTO v_live_succ_caps
    FROM atum.app_version_action_capabilities c
    WHERE c.app_id = v_app_id AND c.app_version_id = v_successor_id;
    IF v_live_succ_caps IS DISTINCT FROM v_exp_action_caps THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor action_capabilities differ from expected';
    END IF;

    SELECT count(*)::integer INTO v_live_succ_panel_count
      FROM atum.app_panels p
      WHERE p.app_id = v_app_id AND p.app_version_id = v_successor_id;
    IF v_exp_panel IS NULL THEN
      IF v_live_succ_panel_count <> 0 THEN
        RAISE EXCEPTION 'refused:successor_divergent: unexpected app_panel on successor';
      END IF;
    ELSE
      IF v_live_succ_panel_count <> 1 THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor app_panel missing';
      END IF;
      SELECT p.panel INTO v_live_succ_panel
        FROM atum.app_panels p
        WHERE p.app_id = v_app_id AND p.app_version_id = v_successor_id;
      IF v_live_succ_panel IS DISTINCT FROM v_exp_panel THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor app_panel differs from expected';
      END IF;
    END IF;
  END IF;

  -- Load live bot, device, roster, eligibility, cohort counts under lock
  SELECT * INTO v_bot_row FROM atum_private.app_bots WHERE app_id = v_app_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'refused:prerequisite_missing: bot row missing for app %', v_app_id;
  END IF;
  SELECT * INTO v_dev_row
  FROM atum_private.app_bot_devices
  WHERE app_id = v_app_id AND generation = v_bot_row.device_generation;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'refused:prerequisite_missing: bot device missing for generation %', v_bot_row.device_generation;
  END IF;

  v_live_acceptance := COALESCE(
    (SELECT jsonb_agg(ap ORDER BY ap) FROM unnest(v_bot_row.acceptance_principals) ap),
    '[]'::jsonb
  );
  v_live_catalog_eligible := (v_bot_row.matrix_user IS NOT NULL AND v_dev_row.app_id IS NOT NULL);
  SELECT CASE
    WHEN v_live_catalog_eligible THEN COALESCE(api.transport_mode, 'legacy_turn')
    ELSE 'none'
  END INTO v_live_catalog_transport
  FROM atum.apps a
  LEFT JOIN atum_private.bot_api_apps api ON api.app_id = a.id
  WHERE a.id = v_app_id;

  SELECT COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'audience', rp.audience,
          'roster_default', rp.roster_default,
          'roster_order', rp.roster_order,
          'roster_state', rp.roster_state
        )
        ORDER BY rp.audience
      )
      FROM atum_private.roster_policy rp
      WHERE rp.entry_kind = 'app' AND rp.entry_id = v_app_id::text
    ),
    '[]'::jsonb
  ) INTO v_live_roster;

  SELECT * INTO v_live_elig FROM atum.app_launch_eligible_apps WHERE app_id = v_app_id;
  v_live_elig_found := FOUND;
  SELECT count(*)::integer INTO v_live_cohort_count
  FROM atum.app_launch_cohort_members
  WHERE app_id = v_app_id;

  -- 5. Transition-specific pre-state checks & writes -------------------------
  IF v_transition IN ('first_activate', 'first_reactivate') THEN
    PERFORM 1 FROM atum.app_service_credentials WHERE app_id=v_app_id FOR UPDATE;
    -- Verify exact live credentials inventory
    FOR v_cred_item IN SELECT * FROM jsonb_array_elements(v_exp_creds)
    LOOP
      v_cred_id := (v_cred_item ->> 'id')::uuid;
      v_cred_dir := v_cred_item ->> 'direction';
      SELECT COALESCE(array_agg(s ORDER BY s), '{}'::text[])
        INTO v_cred_scopes
        FROM jsonb_array_elements_text(v_cred_item -> 'scopes') s;
      PERFORM 1
      FROM atum.app_service_credentials c
      WHERE c.id = v_cred_id
        AND c.app_id = v_app_id
        AND c.direction = v_cred_dir
        AND (SELECT COALESCE(array_agg(s ORDER BY s), '{}'::text[]) FROM unnest(c.scopes) s) = v_cred_scopes
        AND c.revoked_at IS NULL
        AND c.not_before <= clock_timestamp()
        AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp());
      IF NOT FOUND THEN
        RAISE EXCEPTION 'refused:prerequisite_missing: credential % (direction=%, scopes=%) missing or unusable',
          v_cred_id, v_cred_dir, v_cred_scopes;
      END IF;
    END LOOP;

    SELECT COALESCE(
      jsonb_agg(
        jsonb_build_object(
          'id', c.id,
          'direction', c.direction,
          'scopes', COALESCE((SELECT jsonb_agg(s ORDER BY s) FROM unnest(c.scopes) s), '[]'::jsonb)
        )
        ORDER BY c.id
      ),
      '[]'::jsonb
    ) INTO v_live_creds
    FROM atum.app_service_credentials c
    WHERE c.app_id = v_app_id
      AND c.revoked_at IS NULL
      AND c.not_before <= clock_timestamp()
      AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp());
    IF v_live_creds IS DISTINCT FROM v_exp_creds THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: live scoped credentials set differs from plan';
    END IF;

    IF v_exp_lifecycle IS NOT NULL THEN
      PERFORM 1
      FROM atum.app_service_credentials c
      WHERE c.id = (v_exp_lifecycle ->> 'credential_id')::uuid
        AND c.app_id = v_app_id
        AND c.direction = 'platform_to_app'
        AND c.scopes @> ARRAY['lifecycle.deliver']::text[]
        AND c.revoked_at IS NULL
        AND c.not_before <= clock_timestamp()
        AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp());
      IF NOT FOUND THEN
        RAISE EXCEPTION 'refused:prerequisite_missing: lifecycle credential % is missing or unusable',
          v_exp_lifecycle ->> 'credential_id';
      END IF;
    END IF;

    -- Verify bot & published unretired current device prerequisites
    IF v_bot_row.state IS DISTINCT FROM 'paused' THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: bot state is %, expected paused', v_bot_row.state;
    END IF;
    IF v_bot_row.slug IS DISTINCT FROM (v_exp_bot ->> 'slug')
       OR v_bot_row.guest_enabled IS DISTINCT FROM (v_exp_bot ->> 'guest_enabled')::boolean
       OR v_bot_row.direct_profile IS DISTINCT FROM (v_exp_bot ->> 'direct_profile')
       OR v_bot_row.groups_enabled IS DISTINCT FROM (v_exp_bot ->> 'groups_enabled')::boolean
       OR v_bot_row.retrieval_enabled IS DISTINCT FROM (v_exp_bot ->> 'retrieval_enabled')::boolean
       OR v_bot_row.issuer IS DISTINCT FROM (v_exp_bot ->> 'issuer')
       OR v_bot_row.mas_user IS NULL
       OR v_bot_row.matrix_user IS DISTINCT FROM (v_exp_bot ->> 'matrix_user')
       OR v_bot_row.open_route IS DISTINCT FROM (v_exp_bot ->> 'open_route')
       OR v_bot_row.purchase_route IS DISTINCT FROM (v_exp_bot ->> 'purchase_route')
       OR v_bot_row.disclosure_version IS DISTINCT FROM (v_exp_bot ->> 'disclosure_version')::integer
       OR v_live_acceptance IS DISTINCT FROM v_exp_acceptance THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: bot configuration or acceptance_principals differs from plan';
    END IF;
    IF v_dev_row.device_id IS DISTINCT FROM (v_exp_bot ->> 'device_id') THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: bot current device_id % differs from plan %',
        v_dev_row.device_id, v_exp_bot ->> 'device_id';
    END IF;
    IF v_dev_row.ed25519 IS NULL OR v_dev_row.curve25519 IS NULL OR v_dev_row.published_at IS NULL THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: bot device % is not published', v_dev_row.device_id;
    END IF;
    IF v_dev_row.retired_at IS NOT NULL THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: bot device % is retired', v_dev_row.device_id;
    END IF;

    -- Verify zero pre-existing eligibility and cohort rows
    -- A cohort always has a parent eligibility row, so report the more specific refusal first.
    IF v_live_cohort_count > 0 THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: % cohort member(s) already present in app_launch_cohort_members for app %',
        v_live_cohort_count, v_app_id;
    END IF;
    IF v_live_elig_found THEN
      RAISE EXCEPTION 'refused:prerequisite_missing: eligibility row already present in app_launch_eligible_apps for app %', v_app_id;
    END IF;

    -- Declaration / manage guards
    IF v_exp_launch_state <> 'absent' THEN
      IF v_exp_launch_profile NOT IN ('atum.app-launch/1', 'atum.app-launch/2') THEN
        RAISE EXCEPTION 'refused:invalid_plan: unsupported launch profile %', v_exp_launch_profile;
      END IF;
      IF v_exp_launch_profile = 'atum.app-launch/2' AND (v_exp_launch_audience IS NULL OR v_exp_launch_embed IS NULL) THEN
        RAISE EXCEPTION 'refused:invalid_plan: v2 launch requires non-null audience and boolean embed';
      END IF;
    END IF;

    IF jsonb_typeof(v_plan -> 'expected' -> 'manage') = 'object' THEN
      IF NOT v_live_catalog_eligible OR v_live_catalog_transport NOT IN ('bot_api', 'legacy_turn') THEN
        RAISE EXCEPTION 'refused:manage_transport_unavailable: expected.manage requires a catalog-eligible bound bot with matching device generation';
      END IF;
      IF v_exp_launch_state <> 'enabled' THEN
        RAISE EXCEPTION 'refused:manage_rule5_ineligible: expected.manage requires an enabled launch declaration';
      END IF;
      IF v_live_catalog_transport = 'bot_api' AND v_exp_launch_profile IS DISTINCT FROM 'atum.app-launch/2' THEN
        RAISE EXCEPTION 'refused:manage_rule5_ineligible: bot_api manage roles require an enabled atum.app-launch/2 declaration';
      END IF;
    END IF;

    IF v_transition = 'first_activate' THEN
      -- F-1: verify prior app state, prior roster, and source_draft
      IF v_app.status IS DISTINCT FROM 'disabled'
         OR v_app.active_version_id IS NOT NULL
         OR v_app.launch_policy IS DISTINCT FROM v_prior_policy
         OR v_app.verification_tier IS DISTINCT FROM v_prior_tier THEN
        RAISE EXCEPTION 'refused:context_drift: app row differs from prior pre-activation snapshot';
      END IF;
      IF v_live_roster IS DISTINCT FROM v_prior_roster THEN
        RAISE EXCEPTION 'refused:prerequisite_missing: prior roster policy differs from plan';
      END IF;

      SELECT * INTO v_draft
      FROM atum.app_versions
      WHERE id = v_draft_id AND app_id = v_app_id
      FOR SHARE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'refused:prerequisite_missing: source_draft version % not found for app %', v_draft_id, v_app_id;
      END IF;
      IF v_draft.version IS DISTINCT FROM (v_source_draft ->> 'version')
         OR v_draft.runtime_kind IS DISTINCT FROM 'remote'
         OR v_draft.runtime_base_url IS DISTINCT FROM (v_source_draft ->> 'runtime_base_url')
         OR v_draft.protocol_version IS DISTINCT FROM 0
         OR v_draft.manifest_digest IS DISTINCT FROM (v_source_draft ->> 'manifest_digest')
         OR v_draft.config_digest IS DISTINCT FROM (v_source_draft ->> 'config_digest')
         OR v_draft.status IS DISTINCT FROM 'draft'
         OR v_draft.conformance_status IS DISTINCT FROM 'untested'
         OR v_draft.conformance_evidence_digest IS NOT NULL
         OR v_draft.conformance_checked_at IS NOT NULL
         OR v_draft.approved_at IS NOT NULL
         OR v_draft.retired_at IS NOT NULL
         OR v_draft.first_activated_at IS NOT NULL THEN
        RAISE EXCEPTION 'refused:context_drift: source_draft % differs from reviewed draft specification', v_draft_id;
      END IF;

      -- Insert approved successor & register all 6 declarations before pin move
      INSERT INTO atum.app_versions (
        id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
        manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
      )
      VALUES (
        v_successor_id,
        v_app_id,
        v_exp_ver ->> 'version',
        v_exp_ver ->> 'runtime_kind',
        v_exp_ver ->> 'runtime_base_url',
        (v_exp_ver ->> 'protocol_version')::integer,
        v_exp_ver ->> 'manifest_digest',
        v_exp_ver ->> 'config_digest',
        'approved',
        'passed',
        v_exp_ver ->> 'conformance_evidence_digest'
      );

      -- Declaration 1: return URIs
      INSERT INTO atum.app_claim_return_uris (app_id, app_version_id, return_uri)
      SELECT v_app_id, v_successor_id, u
      FROM jsonb_array_elements_text(v_exp_return_uris) u;

      -- Declaration 2: lifecycle endpoint (disabled before activation)
      IF v_exp_lifecycle IS NOT NULL THEN
        INSERT INTO atum.app_lifecycle_endpoints (
          app_id, app_version_id, issuer, audience, delivery_url,
          credential_id, accepted_profiles, enabled
        )
        VALUES (
          v_app_id,
          v_successor_id,
          v_exp_lifecycle ->> 'issuer',
          v_exp_lifecycle ->> 'audience',
          v_exp_lifecycle ->> 'delivery_url',
          (v_exp_lifecycle ->> 'credential_id')::uuid,
          (SELECT COALESCE(array_agg(ap ORDER BY ap), '{}'::text[]) FROM jsonb_array_elements_text(v_exp_lifecycle -> 'accepted_profiles') ap),
          false
        );
      END IF;

      -- Declaration 3: launch endpoint (registered disabled via canonical registrar)
      IF v_exp_launch_state IN ('disabled', 'enabled') THEN
        IF v_exp_launch_profile = 'atum.app-launch/1' THEN
          PERFORM atum.register_app_launch_endpoint(
            v_app_id,
            v_successor_id,
            v_exp_launch_path,
            v_exp_launch_routes,
            atum.app_launch_declaration_digest(v_app_id, v_successor_id, v_exp_launch_path, v_exp_launch_routes)
          );
        ELSE
          PERFORM atum.register_bot_panel_launch(
            v_app_id,
            v_successor_id,
            v_exp_launch_path,
            v_exp_launch_routes,
            v_exp_launch_audience,
            v_exp_launch_embed
          );
        END IF;
      END IF;

      -- Declaration 4: network origins
      FOR v_rec IN
        SELECT
          item ->> 'origin' AS origin,
          (SELECT COALESCE(array_agg(k ORDER BY k), '{}'::text[]) FROM jsonb_array_elements_text(item -> 'kinds') k) AS kinds
        FROM jsonb_array_elements(v_exp_network_origins) item
      LOOP
        PERFORM atum.register_app_version_network_origin(v_app_id, v_successor_id, v_rec.origin, v_rec.kinds);
      END LOOP;

      -- Declaration 5: action capabilities
      INSERT INTO atum.app_version_action_capabilities (
        app_version_id, app_id, action_kind, action_domain, executor_kind, policy_expires_at
      )
      SELECT
        v_successor_id,
        v_app_id,
        item ->> 'action_kind',
        item ->> 'action_domain',
        item ->> 'executor_kind',
        (item ->> 'policy_expires_at')::timestamptz
      FROM jsonb_array_elements(v_exp_action_caps) item;

      -- Declaration 6: app panel (must run BEFORE first activation)
      IF v_exp_panel IS NOT NULL THEN
        PERFORM atum.register_app_panel(v_app_id, v_successor_id, v_exp_panel);
      END IF;

      -- Raw-row parity for all 6 declarations before moving the pin
      SELECT COALESCE(jsonb_agg(r.return_uri ORDER BY r.return_uri), '[]'::jsonb)
        INTO v_live_succ_uris
        FROM atum.app_claim_return_uris r
        WHERE r.app_id = v_app_id AND r.app_version_id = v_successor_id;
      IF v_live_succ_uris IS DISTINCT FROM v_exp_return_uris THEN
        RAISE EXCEPTION 'refused:parity_failed: inserted return_uris mismatch';
      END IF;

      SELECT count(*)::integer INTO v_live_succ_lc_count
        FROM atum.app_lifecycle_endpoints e
        WHERE e.app_id = v_app_id AND e.app_version_id = v_successor_id;
      IF v_exp_lifecycle IS NULL THEN
        IF v_live_succ_lc_count <> 0 THEN
          RAISE EXCEPTION 'refused:parity_failed: unexpected lifecycle endpoint inserted';
        END IF;
      ELSE
        IF v_live_succ_lc_count <> 1 THEN
          RAISE EXCEPTION 'refused:parity_failed: lifecycle endpoint count=%', v_live_succ_lc_count;
        END IF;
        SELECT
          jsonb_build_object(
            'issuer', e.issuer,
            'audience', e.audience,
            'delivery_url', e.delivery_url,
            'credential_id', e.credential_id,
            'accepted_profiles', COALESCE((SELECT jsonb_agg(ap ORDER BY ap) FROM unnest(e.accepted_profiles) ap), '[]'::jsonb)
          ),
          e.enabled
        INTO v_live_succ_lc, v_live_succ_lc_enabled
        FROM atum.app_lifecycle_endpoints e
        WHERE e.app_id = v_app_id AND e.app_version_id = v_successor_id;
        IF v_live_succ_lc IS DISTINCT FROM v_exp_lifecycle OR v_live_succ_lc_enabled IS DISTINCT FROM false THEN
          RAISE EXCEPTION 'refused:parity_failed: inserted lifecycle endpoint mismatch or prematurely enabled';
        END IF;
      END IF;

      SELECT count(*)::integer INTO v_live_succ_launch_count
        FROM atum.app_launch_endpoints l
        WHERE l.app_id = v_app_id AND l.app_version_id = v_successor_id;
      IF v_exp_launch_state = 'absent' THEN
        IF v_live_succ_launch_count <> 0 THEN
          RAISE EXCEPTION 'refused:parity_failed: unexpected launch endpoint inserted';
        END IF;
      ELSE
        IF v_live_succ_launch_count <> 1 THEN
          RAISE EXCEPTION 'refused:parity_failed: launch endpoint count=%', v_live_succ_launch_count;
        END IF;
        SELECT l.* INTO v_live_succ_launch
          FROM atum.app_launch_endpoints l
          WHERE l.app_id = v_app_id AND l.app_version_id = v_successor_id;
        IF v_live_succ_launch.enabled IS DISTINCT FROM false
           OR v_live_succ_launch.launch_profile IS DISTINCT FROM v_exp_launch_profile
           OR v_live_succ_launch.path IS DISTINCT FROM v_exp_launch_path
           OR v_live_succ_launch.session_route_ids IS DISTINCT FROM v_exp_launch_routes
           OR v_live_succ_launch.declaration_digest IS DISTINCT FROM atum.app_launch_declaration_digest(
                v_app_id, v_successor_id, v_exp_launch_path, v_exp_launch_routes
              )
           OR (
             v_exp_launch_profile = 'atum.app-launch/2' AND (
               v_live_succ_launch.approved_audience IS DISTINCT FROM v_exp_launch_audience
               OR v_live_succ_launch.embed_host IS DISTINCT FROM v_exp_launch_embed
             )
           )
           OR (
             v_exp_launch_profile = 'atum.app-launch/1' AND (
               v_live_succ_launch.approved_audience IS NOT NULL
               OR v_live_succ_launch.embed_host IS DISTINCT FROM false
             )
           ) THEN
          RAISE EXCEPTION 'refused:parity_failed: inserted launch endpoint raw columns mismatch';
        END IF;
      END IF;

      SELECT COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'origin', o.origin,
            'kinds', COALESCE((SELECT jsonb_agg(k ORDER BY k) FROM unnest(o.kinds) k), '[]'::jsonb)
          )
          ORDER BY o.origin
        ),
        '[]'::jsonb
      ) INTO v_live_succ_net
      FROM atum.app_version_network_origins o
      WHERE o.app_id = v_app_id AND o.app_version_id = v_successor_id;
      IF v_live_succ_net IS DISTINCT FROM v_exp_network_origins THEN
        RAISE EXCEPTION 'refused:parity_failed: inserted network_origins mismatch';
      END IF;

      SELECT COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'action_kind', c.action_kind,
            'action_domain', c.action_domain,
            'executor_kind', c.executor_kind,
            'policy_expires_at', to_char(c.policy_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
          )
          ORDER BY c.action_kind
        ),
        '[]'::jsonb
      ) INTO v_live_succ_caps
      FROM atum.app_version_action_capabilities c
      WHERE c.app_id = v_app_id AND c.app_version_id = v_successor_id;
      IF v_live_succ_caps IS DISTINCT FROM v_exp_action_caps THEN
        RAISE EXCEPTION 'refused:parity_failed: inserted action_capabilities mismatch';
      END IF;

      SELECT count(*)::integer INTO v_live_succ_panel_count
        FROM atum.app_panels p
        WHERE p.app_id = v_app_id AND p.app_version_id = v_successor_id;
      IF v_exp_panel IS NULL THEN
        IF v_live_succ_panel_count <> 0 THEN
          RAISE EXCEPTION 'refused:parity_failed: unexpected app_panel inserted';
        END IF;
      ELSE
        IF v_live_succ_panel_count <> 1 THEN
          RAISE EXCEPTION 'refused:parity_failed: app_panel missing after register_app_panel';
        END IF;
        SELECT p.panel INTO v_live_succ_panel
          FROM atum.app_panels p
          WHERE p.app_id = v_app_id AND p.app_version_id = v_successor_id;
        IF v_live_succ_panel IS DISTINCT FROM v_exp_panel THEN
          RAISE EXCEPTION 'refused:parity_failed: inserted app_panel differs from expected';
        END IF;
      END IF;

      -- Registry approval step (absent -> live): bind the signed statement after the successor
      -- and all six declarations exist and before the pin moves.
      -- A committed operation never runs a second act. The tool returns its recorded receipt
      -- before opening a transaction; reaching this point with one is a reused or conflicting id.
      IF v_reg_operation IS NOT NULL THEN
        v_reg_prior := atum.app_promotion_record_by_operation(v_reg_operation);
        IF v_reg_prior IS NOT NULL THEN
          IF v_reg_prior ->> 'plan_sha256' IS DISTINCT FROM v_reg_plan_sha THEN
            RAISE EXCEPTION 'refused:operation_conflict: operation % already recorded a result for a different plan', v_reg_operation;
          END IF;
          RAISE EXCEPTION 'refused:operation_reused: operation % already recorded its result; a new act needs a fresh operation id', v_reg_operation;
        END IF;
      END IF;
      v_reg_from := 'absent';
      v_reg_to := 'live';
      IF v_reg_operation IS NOT NULL AND v_reg_statement IS NOT NULL AND v_reg_signature IS NOT NULL THEN
        IF v_reg_statement::jsonb->>'origin' = 'submission' THEN
          v_reg_review := current_setting('app_promotion.reviewrecord', true);
          PERFORM atum_private.app_submission_lock_for_apply(v_reg_operation,
            (v_reg_review::jsonb->>'submission_id')::uuid, v_reg_review, v_reg_statement,
            current_setting('app_promotion.rechecks', true)::jsonb);
        END IF;
        v_reg_approval := atum.app_registry_approval_bind(v_reg_label, v_reg_operation, v_reg_statement, v_reg_signature);
        IF (v_reg_approval ->> 'app_version_id')::uuid IS DISTINCT FROM v_successor_id THEN
          RAISE EXCEPTION 'refused:approval_mismatch:app_version_id: the statement approves % and the plan inserts %',
            v_reg_approval ->> 'app_version_id', v_successor_id;
        END IF;
        v_reg_signed := true;
      END IF;
      IF NOT v_reg_signed THEN
        -- No approval was supplied: every other step still runs against the real rows, and
        -- the deferred 0651 trigger (unsigned_plan_cannot_commit) refuses to let this transaction be committed.
        PERFORM atum.app_promotion_record_append(
          v_reg_label, v_app_id, 'unsigned_rehearsal', v_reg_operation, v_reg_plan_sha,
          jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
            'successor_version_id', v_successor_id));
      END IF;

      -- Guarded activation CAS on app row
      UPDATE atum.apps
      SET active_version_id = v_successor_id,
          status = 'active',
          verification_tier = v_grants_tier
      WHERE id = v_app_id
        AND status = 'disabled'
        AND active_version_id IS NULL
        AND launch_policy = v_prior_policy
        AND verification_tier = v_prior_tier;
      GET DIAGNOSTICS v_row_count = ROW_COUNT;
      IF v_row_count <> 1 THEN
        RAISE EXCEPTION 'refused:activate_cas_failed: app activation CAS affected % rows', v_row_count;
      END IF;
    ELSE
      -- F-3 (first_reactivate): verify restored snapshot row-by-row; no insert, no registrar call
      IF v_app.status IS DISTINCT FROM 'disabled'
         OR v_app.active_version_id IS NOT NULL
         OR v_app.launch_policy IS DISTINCT FROM 'disabled'
         OR v_app.verification_tier IS DISTINCT FROM v_restored_tier THEN
        RAISE EXCEPTION 'refused:context_drift: app row does not match restored snapshot for first_reactivate';
      END IF;
      IF v_live_roster IS DISTINCT FROM v_restored_roster THEN
        RAISE EXCEPTION 'refused:context_drift: roster policy does not match restored snapshot for first_reactivate';
      END IF;
      IF v_exp_lifecycle IS NOT NULL AND v_live_succ_lc_enabled IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'refused:context_drift: successor lifecycle endpoint is not disabled in restored state';
      END IF;
      IF v_exp_launch_state <> 'absent' AND v_live_succ_launch_enabled IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'refused:context_drift: successor launch endpoint is not disabled in restored state';
      END IF;
      IF EXISTS (SELECT 1 FROM atum.app_launch_endpoints WHERE app_id = v_app_id AND enabled) THEN
        RAISE EXCEPTION 'refused:context_drift: unexpected enabled launch endpoint in restored state';
      END IF;

      -- Registry approval step (rolled_back -> live): a new act under a fresh operation id,
      -- against the version's current, unwithdrawn generation. Nothing is bound.
      -- A committed operation never runs a second act. The tool returns its recorded receipt
      -- before opening a transaction; reaching this point with one is a reused or conflicting id.
      IF v_reg_operation IS NOT NULL THEN
        v_reg_prior := atum.app_promotion_record_by_operation(v_reg_operation);
        IF v_reg_prior IS NOT NULL THEN
          IF v_reg_prior ->> 'plan_sha256' IS DISTINCT FROM v_reg_plan_sha THEN
            RAISE EXCEPTION 'refused:operation_conflict: operation % already recorded a result for a different plan', v_reg_operation;
          END IF;
          RAISE EXCEPTION 'refused:operation_reused: operation % already recorded its result; a new act needs a fresh operation id', v_reg_operation;
        END IF;
      END IF;
      v_reg_from := 'rolled_back';
      v_reg_to := 'live';
      IF v_reg_operation IS NOT NULL AND v_reg_current IS NOT NULL THEN
        v_reg_approval := atum.app_registry_approval_require_current(v_reg_operation, v_successor_id, v_reg_current);
        v_reg_statement := atum_private.app_registry_current_approval(v_app_id, v_successor_id)->>'statement';
        IF v_reg_statement::jsonb->>'origin' = 'submission' THEN
          v_reg_review := current_setting('app_promotion.reviewrecord', true);
          PERFORM atum_private.app_submission_lock_for_apply(v_reg_operation,
            (v_reg_review::jsonb->>'submission_id')::uuid, v_reg_review, v_reg_statement,
            current_setting('app_promotion.rechecks', true)::jsonb);
        END IF;
        v_reg_signed := true;
      END IF;
      IF NOT v_reg_signed THEN
        -- No approval was supplied: every other step still runs against the real rows, and
        -- the deferred 0651 trigger (unsigned_plan_cannot_commit) refuses to let this transaction be committed.
        PERFORM atum.app_promotion_record_append(
          v_reg_label, v_app_id, 'unsigned_rehearsal', v_reg_operation, v_reg_plan_sha,
          jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
            'successor_version_id', v_successor_id));
      END IF;

      -- Guarded reactivation CAS on app row
      UPDATE atum.apps
      SET active_version_id = v_successor_id,
          status = 'active',
          verification_tier = v_grants_tier
      WHERE id = v_app_id
        AND status = 'disabled'
        AND active_version_id IS NULL
        AND launch_policy = 'disabled'
        AND verification_tier = v_restored_tier;
      GET DIAGNOSTICS v_row_count = ROW_COUNT;
      IF v_row_count <> 1 THEN
        RAISE EXCEPTION 'refused:reactivate_cas_failed: app reactivation CAS affected % rows', v_row_count;
      END IF;
    END IF;

    IF v_api AND (v_stop->>'webhook_paused_by_rollback')::boolean THEN
      PERFORM atum.bot_api_operator_resume(v_app_id,'first_reactivate');
    END IF;

    -- Shared activation/reactivation grant writes (F-1 & F-3)
    IF v_grants_elig_enabled THEN
      v_elig_res := atum.configure_app_launch_eligibility(
        v_app_id, true, v_grants_elig_reason, v_grants_elig_cohort_gated
      );
      IF (v_elig_res ->> 'eligible') IS DISTINCT FROM 'true'
         OR (v_elig_res ->> 'cohort_gated') IS DISTINCT FROM v_grants_elig_cohort_gated::text THEN
        RAISE EXCEPTION 'refused:eligibility_failed: configure_app_launch_eligibility returned %', v_elig_res;
      END IF;
    END IF;

    IF NOT atum.configure_app_launch_policy(v_app_id, v_grants_policy) THEN
      RAISE EXCEPTION 'refused:launch_policy_failed: configure_app_launch_policy did not apply %', v_grants_policy;
    END IF;

    -- Explicitly enable lifecycle & set planned launch state
    IF v_exp_lifecycle IS NOT NULL THEN
      UPDATE atum.app_lifecycle_endpoints
      SET enabled = true
      WHERE app_id = v_app_id AND app_version_id = v_successor_id AND NOT enabled;
      IF NOT EXISTS (
        SELECT 1 FROM atum.app_lifecycle_endpoints
        WHERE app_id = v_app_id AND app_version_id = v_successor_id AND enabled
      ) THEN
        RAISE EXCEPTION 'refused:endpoint_enable_failed: successor lifecycle endpoint not enabled';
      END IF;
    END IF;

    IF v_exp_launch_state = 'enabled' THEN
      UPDATE atum.app_launch_endpoints
      SET enabled = true
      WHERE app_id = v_app_id AND app_version_id = v_successor_id AND NOT enabled;
      IF NOT EXISTS (
        SELECT 1 FROM atum.app_launch_endpoints
        WHERE app_id = v_app_id AND app_version_id = v_successor_id AND enabled
      ) THEN
        RAISE EXCEPTION 'refused:endpoint_enable_failed: successor launch endpoint not enabled';
      END IF;
    ELSIF v_exp_launch_state = 'disabled' THEN
      UPDATE atum.app_launch_endpoints
      SET enabled = false
      WHERE app_id = v_app_id AND app_version_id = v_successor_id AND enabled;
      IF NOT EXISTS (
        SELECT 1 FROM atum.app_launch_endpoints
        WHERE app_id = v_app_id AND app_version_id = v_successor_id AND NOT enabled
      ) THEN
        RAISE EXCEPTION 'refused:endpoint_enable_failed: successor launch endpoint not disabled';
      END IF;
    END IF;

    IF NOT atum.app_bot_set_state(v_grants_operator, v_slug, v_grants_bot_state) THEN
      RAISE EXCEPTION 'refused:bot_state_failed: app_bot_set_state did not set %', v_grants_bot_state;
    END IF;

    PERFORM atum.roster_policy_set(
      v_grants_operator,
      gen_random_uuid(),
      'app',
      v_app_id::text,
      v_grants_roster_audience,
      v_grants_roster_default,
      v_grants_roster_order,
      v_grants_roster_state,
      v_grants_roster_note
    );

    -- The receipt is this operation's durable result, written after the bind and the pin
    -- move and committed with them, so a lost acknowledgement is recovered by operation id.
    IF v_reg_signed THEN
      v_reg_receipt := atum.app_promotion_record_append(
        v_reg_label, v_app_id, 'receipt', v_reg_operation, v_reg_plan_sha,
        jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
          'from_state', v_reg_from, 'to_state', v_reg_to,
          'successor_version_id', v_successor_id, 'active_version_id', v_successor_id,
          'open', v_plan->'open', 'credentials', v_exp_creds, 'roster', v_plan#>'{grants,roster}',
          'approval_id', v_reg_approval ->> 'approval_id',
          'statement_sha256', v_reg_approval ->> 'statement_sha256'));
    END IF;

    v_written := true;

  ELSIF v_transition = 'first_rollback' THEN
    -- F-4: verify active pre-state context
    IF v_app.status IS DISTINCT FROM 'active'
       OR v_app.active_version_id IS DISTINCT FROM v_successor_id
       OR v_app.verification_tier IS DISTINCT FROM v_grants_tier
       OR v_app.launch_policy IS DISTINCT FROM v_grants_policy THEN
      RAISE EXCEPTION 'refused:context_drift: app row differs from activated state for first_rollback';
    END IF;
    IF v_bot_row.state NOT IN (v_grants_bot_state, 'paused') THEN
      RAISE EXCEPTION 'refused:context_drift: bot state % differs from activated/paused state for first_rollback', v_bot_row.state;
    END IF;
    IF v_live_roster IS DISTINCT FROM v_expected_active_roster THEN
      RAISE EXCEPTION 'refused:context_drift: roster policy differs from activated state for first_rollback';
    END IF;
    IF v_exp_lifecycle IS NOT NULL AND v_live_succ_lc_enabled IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'refused:successor_divergent: active successor lifecycle endpoint is not enabled before first_rollback';
    END IF;
    IF v_exp_launch_state = 'enabled' AND v_live_succ_launch_enabled IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'refused:successor_divergent: active successor launch endpoint is not enabled before first_rollback';
    END IF;
    IF v_exp_launch_state = 'disabled' AND v_live_succ_launch_enabled IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'refused:successor_divergent: active successor launch endpoint is enabled but plan requires disabled';
    END IF;

    -- Drain D1-D4 under lock
    SELECT count(*)::integer INTO v_cnt
      FROM atum.app_claims
      WHERE app_id = v_app_id AND status = 'pending' AND expires_at > clock_timestamp();
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d1: % unexpired pending claim(s) exist', v_cnt;
    END IF;

    SELECT count(*)::integer INTO v_cnt
      FROM atum.app_claim_lifecycle_outbox
      WHERE app_id = v_app_id AND delivered_at IS NULL AND dead_lettered_at IS NULL;
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d2: % undelivered live lifecycle callback(s) exist', v_cnt;
    END IF;

    SELECT
      (SELECT count(*)::integer FROM atum.addressed_turn_jobs WHERE app_id = v_app_id AND status IN ('pending', 'processing'))
      + (SELECT count(*)::integer FROM atum.specialist_turn_jobs WHERE app_id = v_app_id AND status IN ('pending', 'processing'))
      + (SELECT count(*)::integer FROM atum.private_advisory_turn_jobs WHERE app_id = v_app_id AND status IN ('pending', 'processing', 'queued', 'running'))
    INTO v_cnt;
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d3: % pending/processing turn job(s) exist', v_cnt;
    END IF;

    SELECT count(*)::integer INTO v_cnt
      FROM atum_private.app_bot_turns
      WHERE app_id = v_app_id
        AND (
          state IN ('dispatching', 'answered')
          OR (state = 'reconciling' AND reconciliation_resolution IS NULL)
        );
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d4: % unresolved app_bot_turns exist', v_cnt;
    END IF;

    -- Zero active links under lock (disabling app blocks future unlink signing/leasing)
    SELECT count(*)::integer INTO v_cnt
      FROM atum.app_account_links
      WHERE app_id = v_app_id AND authority_state = 'active';
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:first_rollback_active_links: % active account link(s) exist for app %; cannot disable app while active links remain',
        v_cnt, v_app_id;
    END IF;

    -- Zero requeueable lifecycle envelopes under lock (0058:579-592, 0055:578-598)
    SELECT count(*)::integer INTO v_cnt
      FROM atum.app_claim_lifecycle_outbox
      WHERE app_id = v_app_id
        AND delivered_at IS NULL
        AND dead_lettered_at IS NOT NULL
        AND last_error_code = 'payload_schema_invalid';
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:first_rollback_requeueable_lifecycle: % requeueable lifecycle envelope(s) exist for app %; cannot disable app before drain',
        v_cnt, v_app_id;
    END IF;

    IF v_api THEN
      IF v_live_elig_found IS DISTINCT FROM v_grants_elig_enabled OR (v_live_elig_found AND
        (v_live_elig.cohort_gated IS DISTINCT FROM v_grants_elig_cohort_gated
          OR v_live_elig.reason IS DISTINCT FROM v_grants_elig_reason)) THEN
        RAISE EXCEPTION 'refused:context_drift: launch eligibility changed';
      END IF;
      v_pause_webhook := NOT EXISTS (SELECT FROM atum_private.bot_api_webhooks
        WHERE app_id=v_app_id AND paused_at IS NOT NULL);
      IF v_pause_webhook THEN PERFORM atum.bot_api_operator_pause(v_app_id,'first_rollback'); END IF;
    END IF;
    -- Identify the submission from the original bind, even after key rotation
    -- or withdrawal. A caller cannot omit or substitute the rollback target.
    -- Only a live submission is marked. A later revision's apply already made this
    -- one superseded, which is terminal and must never block un-pinning its version.
    SELECT r.submission_id INTO v_reg_submission
      FROM atum_private.app_registration_approvals a JOIN atum_private.app_review_records r
        ON r.operation_id = a.operation_id AND r.review_digest = a.statement::jsonb->>'review_digest'
      JOIN atum_private.app_submissions s ON s.id = r.submission_id AND s.state = 'live'
      WHERE a.app_version_id = v_successor_id AND a.statement::jsonb->>'origin' = 'submission';
    IF FOUND THEN
      PERFORM atum.app_submission_mark(v_reg_label, v_reg_submission, 'rolled_back');
    END IF;
    -- F-4 writes: remove eligibility & cohort, normalize policy to disabled, disable launch endpoints,
    -- invalidate codes, disable lifecycle endpoint, pause bot, restore roster, disable app & clear pin.
    PERFORM atum.configure_app_launch_eligibility(v_app_id, false, v_rollback_reason);

    IF v_exp_lifecycle IS NOT NULL THEN
      UPDATE atum.app_lifecycle_endpoints
      SET enabled = false
      WHERE app_id = v_app_id AND app_version_id = v_successor_id AND enabled;
    END IF;

    IF NOT atum.app_bot_set_state(v_grants_operator, v_slug, v_restored_bot_state) THEN
      RAISE EXCEPTION 'refused:bot_state_failed: app_bot_set_state did not pause bot on first_rollback';
    END IF;

    -- Restore roster rows to restored.roster
    FOR v_rec IN
      SELECT
        r ->> 'audience' AS audience,
        (r ->> 'roster_default')::boolean AS roster_default,
        (r ->> 'roster_order')::integer AS roster_order,
        r ->> 'roster_state' AS roster_state
      FROM jsonb_array_elements(v_restored_roster) r
    LOOP
      PERFORM atum.roster_policy_set(
        v_grants_operator,
        gen_random_uuid(),
        'app',
        v_app_id::text,
        v_rec.audience,
        v_rec.roster_default,
        v_rec.roster_order,
        v_rec.roster_state,
        v_restored_roster_note
      );
    END LOOP;

    FOR v_rec IN
      SELECT rp.audience
      FROM atum_private.roster_policy rp
      WHERE rp.entry_kind = 'app'
        AND rp.entry_id = v_app_id::text
        AND NOT EXISTS (
          SELECT 1 FROM jsonb_array_elements(v_restored_roster) rr
          WHERE rr ->> 'audience' = rp.audience
        )
    LOOP
      PERFORM atum.roster_policy_clear(
        v_grants_operator,
        gen_random_uuid(),
        'app',
        v_app_id::text,
        v_rec.audience,
        v_restored_roster_note
      );
    END LOOP;

    -- Registry step (live -> rolled_back): a first-activation rollback clears the pin, so
    -- there is no target version whose approval could be required. It commits only as a
    -- journaled operation; without an operation id it is an unsigned rehearsal.
    -- A committed operation never runs a second act. The tool returns its recorded receipt
    -- before opening a transaction; reaching this point with one is a reused or conflicting id.
    IF v_reg_operation IS NOT NULL THEN
      v_reg_prior := atum.app_promotion_record_by_operation(v_reg_operation);
      IF v_reg_prior IS NOT NULL THEN
        IF v_reg_prior ->> 'plan_sha256' IS DISTINCT FROM v_reg_plan_sha THEN
          RAISE EXCEPTION 'refused:operation_conflict: operation % already recorded a result for a different plan', v_reg_operation;
        END IF;
        RAISE EXCEPTION 'refused:operation_reused: operation % already recorded its result; a new act needs a fresh operation id', v_reg_operation;
      END IF;
    END IF;
    v_reg_from := 'live';
    v_reg_to := 'rolled_back';
    v_reg_signed := v_reg_operation IS NOT NULL;
    IF NOT v_reg_signed THEN
      -- No approval was supplied: every other step still runs against the real rows, and
      -- the deferred 0651 trigger (unsigned_plan_cannot_commit) refuses to let this transaction be committed.
      PERFORM atum.app_promotion_record_append(
        v_reg_label, v_app_id, 'unsigned_rehearsal', v_reg_operation, v_reg_plan_sha,
        jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
          'successor_version_id', v_successor_id));
    END IF;

    -- Clear pin and disable app with prior verification tier (permitted by 0025:266-285)
    UPDATE atum.apps
    SET active_version_id = NULL,
        status = 'disabled',
        disabled_reason = v_rollback_reason,
        verification_tier = v_restored_tier
    WHERE id = v_app_id
      AND active_version_id = v_successor_id;
    GET DIAGNOSTICS v_row_count = ROW_COUNT;
    IF v_row_count <> 1 THEN
      RAISE EXCEPTION 'refused:pin_clear_failed: expected 1 row updated on first_rollback, got %', v_row_count;
    END IF;

    -- The receipt is this operation's durable result, written after the bind and the pin
    -- move and committed with them, so a lost acknowledgement is recovered by operation id.
    IF v_reg_signed THEN
      v_reg_receipt := atum.app_promotion_record_append(
        v_reg_label, v_app_id, CASE WHEN v_api THEN 'stop' ELSE 'receipt' END, v_reg_operation, v_reg_plan_sha,
        jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
          'from_state', v_reg_from, 'to_state', v_reg_to,
          'successor_version_id', v_successor_id, 'active_version_id', NULL::uuid,
          'prior_bot_state', v_bot_row.state, 'opened_before_rollback', v_open IS NOT NULL,
          'webhook_paused_by_rollback', v_pause_webhook,
          'approval_id', v_reg_approval ->> 'approval_id',
          'statement_sha256', v_reg_approval ->> 'statement_sha256'));
    END IF;

    v_written := true;
  END IF;

  -- 6. Postchecks (all 5 transitions: writes and verification-only) ----------
  SELECT * INTO STRICT v_app FROM atum.apps WHERE id = v_app_id;
  SELECT * INTO STRICT v_succ FROM atum.app_versions WHERE id = v_successor_id AND app_id = v_app_id;
  IF v_succ.first_activated_at IS NULL
     OR v_succ.status <> 'approved'
     OR v_succ.conformance_status <> 'passed'
     OR v_succ.manifest_digest IS DISTINCT FROM (v_exp_ver ->> 'manifest_digest')
     OR v_succ.config_digest IS DISTINCT FROM (v_exp_ver ->> 'config_digest')
     OR v_succ.conformance_evidence_digest IS DISTINCT FROM (v_exp_ver ->> 'conformance_evidence_digest') THEN
    RAISE EXCEPTION 'postcheck: successor version % lost activated/approved/passed history or immutable fields', v_successor_id;
  END IF;

  SELECT e.id, e.occurred_at
    INTO v_activation_event_id, v_activation_occurred_at
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.app_version_id = v_successor_id
      AND e.event_type = 'version_activated'
    ORDER BY e.occurred_at DESC, e.id DESC
    LIMIT 1;
  IF v_activation_event_id IS NULL THEN
    RAISE EXCEPTION 'postcheck: version_activated trust event missing for %', v_successor_id;
  END IF;
  SELECT count(*)::integer INTO v_activation_seq
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.event_type = 'version_activated';

  SELECT e.id INTO v_disabled_event_id
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.event_type = 'app_disabled'
    ORDER BY e.occurred_at DESC, e.id DESC
    LIMIT 1;
  SELECT count(*)::integer INTO v_disabled_seq
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.event_type = 'app_disabled';

  SELECT count(*)::integer INTO v_trust_event_seq
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.event_type IN ('version_activated', 'app_disabled');

  SELECT * INTO STRICT v_bot_row FROM atum_private.app_bots WHERE app_id = v_app_id;
  SELECT * INTO STRICT v_dev_row
  FROM atum_private.app_bot_devices
  WHERE app_id = v_app_id AND generation = v_bot_row.device_generation;
  SELECT * INTO v_live_elig FROM atum.app_launch_eligible_apps WHERE app_id = v_app_id;
  v_live_elig_found := FOUND;
  SELECT count(*)::integer INTO v_live_cohort_count
  FROM atum.app_launch_cohort_members
  WHERE app_id = v_app_id;
  SELECT COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'audience', rp.audience,
          'roster_default', rp.roster_default,
          'roster_order', rp.roster_order,
          'roster_state', rp.roster_state
        )
        ORDER BY rp.audience
      )
      FROM atum_private.roster_policy rp
      WHERE rp.entry_kind = 'app' AND rp.entry_id = v_app_id::text
    ),
    '[]'::jsonb
  ) INTO v_live_roster;

  SELECT e.enabled INTO v_post_lc_enabled
  FROM atum.app_lifecycle_endpoints e
  WHERE e.app_id = v_app_id AND e.app_version_id = v_successor_id
  LIMIT 1;
  SELECT l.enabled INTO v_post_launch_enabled
  FROM atum.app_launch_endpoints l
  WHERE l.app_id = v_app_id AND l.app_version_id = v_successor_id
  LIMIT 1;

  v_decl_launch := atum.app_launch_declaration(v_app_id);
  v_decl_network := atum.app_network_declaration(v_app_id);
  v_decl_panel := atum.app_panel_declaration(v_app_id);

  IF v_transition IN ('first_activate', 'already_first_activated', 'first_reactivate') THEN
    v_trust_event_id := v_activation_event_id;

    IF v_app.status IS DISTINCT FROM 'active'
       OR v_app.active_version_id IS DISTINCT FROM v_successor_id
       OR v_app.verification_tier IS DISTINCT FROM v_grants_tier
       OR v_app.launch_policy IS DISTINCT FROM v_grants_policy
       OR v_app.disabled_at IS NOT NULL
       OR v_app.disabled_reason IS NOT NULL THEN
      RAISE EXCEPTION 'postcheck: activated app row differs from planned grants';
    END IF;

    IF v_grants_elig_enabled THEN
      IF NOT v_live_elig_found
         OR v_live_elig.cohort_gated IS DISTINCT FROM v_grants_elig_cohort_gated
         OR v_live_elig.reason IS DISTINCT FROM v_grants_elig_reason THEN
        RAISE EXCEPTION 'postcheck: launch eligibility row differs from grants.eligibility';
      END IF;
      IF NOT v_grants_elig_cohort_gated AND v_live_cohort_count <> 0 THEN
        RAISE EXCEPTION 'postcheck: unexpected cohort members on non-cohort-gated app';
      END IF;
    ELSE
      IF v_live_elig_found OR v_live_cohort_count <> 0 THEN
        RAISE EXCEPTION 'postcheck: unexpected eligibility or cohort rows when grants.eligibility.enabled=false';
      END IF;
    END IF;

    IF v_bot_row.state IS DISTINCT FROM v_grants_bot_state
       OR v_dev_row.published_at IS NULL
       OR v_dev_row.retired_at IS NOT NULL THEN
      RAISE EXCEPTION 'postcheck: bot state or device publication differs from grants';
    END IF;

    IF v_live_roster IS DISTINCT FROM v_expected_active_roster THEN
      RAISE EXCEPTION 'postcheck: roster policy differs from planned grants';
    END IF;

    IF v_exp_lifecycle IS NOT NULL AND v_post_lc_enabled IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'postcheck: successor lifecycle endpoint is not enabled';
    END IF;
    IF v_exp_launch_state = 'enabled' AND v_post_launch_enabled IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'postcheck: successor launch endpoint is not enabled';
    END IF;
    IF v_exp_launch_state = 'disabled' AND v_post_launch_enabled IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'postcheck: successor launch endpoint is not disabled';
    END IF;
    IF v_exp_launch_state = 'absent' AND v_post_launch_enabled IS NOT NULL THEN
      RAISE EXCEPTION 'postcheck: unexpected launch endpoint when launch.state=absent';
    END IF;

    -- Active projections check
    IF v_exp_launch_state IN ('absent', 'disabled') THEN
      IF v_decl_launch IS NOT NULL THEN
        RAISE EXCEPTION 'postcheck: expected NULL app_launch_declaration for % state, got %', v_exp_launch_state, v_decl_launch;
      END IF;
    ELSE
      IF v_decl_launch IS NULL
         OR v_decl_launch ->> 'app_version_id' IS DISTINCT FROM v_successor_id::text
         OR v_decl_launch ->> 'profile' IS DISTINCT FROM v_exp_launch_profile
         OR v_decl_launch ->> 'path' IS DISTINCT FROM v_exp_launch_path
         OR v_decl_launch -> 'session_route_ids' IS DISTINCT FROM COALESCE(v_exp_launch -> 'session_route_ids', '[]'::jsonb)
         OR v_decl_launch -> 'embed' IS DISTINCT FROM (
           CASE WHEN COALESCE(v_exp_launch_embed, false) THEN jsonb_build_object('profile', 'atum.panel/1', 'chrome', 'host') ELSE 'null'::jsonb END
         ) THEN
        RAISE EXCEPTION 'postcheck: app_launch_declaration mismatch: %', v_decl_launch;
      END IF;
    END IF;

    IF v_decl_network IS NULL
       OR v_decl_network ->> 'app_version_id' IS DISTINCT FROM v_successor_id::text
       OR COALESCE(
         (
           SELECT jsonb_agg(
             jsonb_build_object(
               'origin', item ->> 'origin',
               'kinds', COALESCE((SELECT jsonb_agg(k ORDER BY k) FROM jsonb_array_elements_text(item -> 'kinds') k), '[]'::jsonb)
             )
             ORDER BY item ->> 'origin'
           )
           FROM jsonb_array_elements(COALESCE(v_decl_network -> 'network_origins', '[]'::jsonb)) item
         ),
         '[]'::jsonb
       ) IS DISTINCT FROM v_exp_network_origins THEN
      RAISE EXCEPTION 'postcheck: app_network_declaration mismatch: %', v_decl_network;
    END IF;

    IF v_exp_panel IS NULL THEN
      IF v_decl_panel IS NOT NULL THEN
        RAISE EXCEPTION 'postcheck: expected NULL app_panel_declaration, got %', v_decl_panel;
      END IF;
    ELSE
      IF v_decl_panel IS NULL
         OR v_decl_panel ->> 'app_version_id' IS DISTINCT FROM v_successor_id::text
         OR v_decl_panel -> 'panel' IS DISTINCT FROM v_exp_panel THEN
        RAISE EXCEPTION 'postcheck: app_panel_declaration mismatch: %', v_decl_panel;
      END IF;
    END IF;

  ELSE
    -- F-4 / F-5: verify restored snapshot row-by-row + retained activated history
    v_trust_event_id := v_disabled_event_id;
    IF v_disabled_event_id IS NULL THEN
      RAISE EXCEPTION 'postcheck: app_disabled trust event missing after first_rollback';
    END IF;

    IF v_app.status IS DISTINCT FROM 'disabled'
       OR v_app.active_version_id IS NOT NULL
       OR v_app.launch_policy IS DISTINCT FROM 'disabled'
       OR v_app.verification_tier IS DISTINCT FROM v_restored_tier
       OR v_app.disabled_at IS NULL
       OR v_app.disabled_reason IS NULL THEN
      RAISE EXCEPTION 'postcheck: restored app row differs from plan.restored';
    END IF;

    IF v_live_elig_found OR v_live_cohort_count <> 0 THEN
      RAISE EXCEPTION 'postcheck: eligibility or cohort rows remain in restored state';
    END IF;

    IF v_bot_row.state IS DISTINCT FROM v_restored_bot_state THEN
      RAISE EXCEPTION 'postcheck: bot state % differs from plan.restored.bot_state %', v_bot_row.state, v_restored_bot_state;
    END IF;

    IF v_live_roster IS DISTINCT FROM v_restored_roster THEN
      RAISE EXCEPTION 'postcheck: roster policy differs from plan.restored.roster';
    END IF;

    IF EXISTS (SELECT 1 FROM atum.app_launch_endpoints WHERE app_id = v_app_id AND enabled) THEN
      RAISE EXCEPTION 'postcheck: enabled launch endpoint remains in restored state';
    END IF;
    IF v_exp_launch_state <> 'absent' AND v_post_launch_enabled IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'postcheck: successor launch endpoint missing or still enabled in restored state';
    END IF;
    IF v_exp_lifecycle IS NOT NULL AND v_post_lc_enabled IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'postcheck: successor lifecycle endpoint missing or still enabled in restored state';
    END IF;

    IF v_decl_launch IS NOT NULL OR v_decl_network IS NOT NULL OR v_decl_panel IS NOT NULL THEN
      RAISE EXCEPTION 'postcheck: active projections must be NULL in restored disabled state';
    END IF;
  END IF;

  SELECT CASE
    WHEN p.app_version_id IS NOT NULL THEN 'ok'
    WHEN panels.prior_activated_panel_count > 0 THEN 'MISSING_APP_PANEL'
    WHEN panels.later_activated_panel_count > 0 THEN 'rolled_back_to_panelless_version'
    WHEN panels.staged_unactivated_panel_count > 0 THEN 'staged_only'
    ELSE 'none'
  END INTO v_panel_status
  FROM atum.apps a
  LEFT JOIN atum.app_versions v
    ON v.id = a.active_version_id AND v.app_id = a.id
  LEFT JOIN atum.app_panels p
    ON p.app_id = a.id AND p.app_version_id = a.active_version_id
  LEFT JOIN LATERAL (
    SELECT
      count(*) FILTER (
        WHERE pv.first_activated_at IS NOT NULL
          AND v.first_activated_at IS NOT NULL
          AND pv.first_activated_at < v.first_activated_at
      )::integer AS prior_activated_panel_count,
      count(*) FILTER (
        WHERE pv.first_activated_at IS NULL
      )::integer AS staged_unactivated_panel_count,
      count(*) FILTER (
        WHERE pv.first_activated_at IS NOT NULL
          AND v.first_activated_at IS NOT NULL
          AND pv.first_activated_at > v.first_activated_at
      )::integer AS later_activated_panel_count
    FROM atum.app_panels pp
    JOIN atum.app_versions pv
      ON pv.id = pp.app_version_id AND pv.app_id = pp.app_id
    WHERE pp.app_id = a.id
      AND pp.app_version_id IS DISTINCT FROM a.active_version_id
  ) panels ON true
  WHERE a.id = v_app_id;

  v_result := jsonb_build_object(
    'ok', true,
    'kind', 'first',
    'op', v_op,
    'transition', v_transition,
    'written', v_written,
    'app_id', v_app_id,
    'slug', v_slug,
    'active_version_id', v_app.active_version_id,
    'status', v_app.status,
    'verification_tier', v_app.verification_tier,
    'launch_policy', v_app.launch_policy,
    'bot_state', v_bot_row.state,
    'eligibility', jsonb_build_object(
      'exists', v_live_elig_found,
      'cohort_gated', CASE WHEN v_live_elig_found THEN v_live_elig.cohort_gated ELSE NULL END,
      'reason', CASE WHEN v_live_elig_found THEN v_live_elig.reason ELSE NULL END,
      'cohort_member_count', v_live_cohort_count
    ),
    'roster', v_live_roster,
    'lifecycle_enabled', v_post_lc_enabled,
    'launch_enabled', v_post_launch_enabled,
    'retained_successor', jsonb_build_object(
      'id', v_succ.id,
      'first_activated_at', to_char(v_succ.first_activated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'activation_event_count', v_activation_seq,
      'declarations_retained', true
    ),
    'activation_event_id', v_activation_event_id,
    'activation_occurred_at', to_char(v_activation_occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'activation_seq', v_activation_seq,
    'disabled_event_id', v_disabled_event_id,
    'disabled_seq', v_disabled_seq,
    'trust_event_id', v_trust_event_id,
    'trust_event_seq', v_trust_event_seq,
    'panel_status', v_panel_status,
    'launch_declaration', v_decl_launch,
    'panel_declaration', v_decl_panel,
    'network_declaration', v_decl_network,
    'registry', jsonb_build_object(
      'signed', v_reg_signed,
      'operation_id', v_reg_operation,
      'plan_sha256', v_reg_plan_sha,
      'from_state', v_reg_from,
      'to_state', v_reg_to,
      'approval_id', v_reg_approval ->> 'approval_id',
      'statement_sha256', v_reg_approval ->> 'statement_sha256',
      'receipt_id', v_reg_receipt ->> 'id',
      -- What the database holds for the successor, so the tool recomputes
      -- declarations_digest from rows and not from the plan it signed.
      'declarations', atum_private.app_registry_declarations(v_app_id, v_successor_id)
    )
  );

  PERFORM set_config('app_promotion.result', v_result::text, true);
END;
$app_promote_first$;
