SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $app_promote$
DECLARE
  v_reg_review text;
  v_reg_submission uuid;
  v_plan jsonb;
  v_expect text;
  v_op text;
  v_app_id uuid;
  v_slug text;
  v_outgoing_id uuid;
  v_successor_id uuid;
  v_app atum.apps%rowtype;
  v_active uuid;
  v_succ atum.app_versions%rowtype;
  v_succ_found boolean;
  v_succ_state text;
  v_has_history boolean;
  v_transition text;
  v_withdraw jsonb := NULLIF(current_setting('app_promotion.withdrawal',true),'')::jsonb;
  v_written boolean := false;

  v_live_app jsonb;
  v_expected_app jsonb;
  v_live_bot jsonb;
  v_expected_bot jsonb;
  v_window_bot_state text;
  v_live_other_apps jsonb;
  v_live_outgoing jsonb;
  v_lifecycle_src_id uuid;
  v_live_lifecycle_src jsonb;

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

  v_live_succ_ver jsonb;
  v_live_succ_uris jsonb;
  v_live_succ_lc_count integer;
  v_live_succ_lc jsonb;
  v_live_succ_lc_enabled boolean;
  v_live_succ_launch_count integer;
  v_live_succ_launch record;
  v_live_succ_net jsonb;
  v_live_succ_caps jsonb;
  v_live_succ_panel_count integer;
  v_live_succ_panel jsonb;

  v_dir text;
  v_dir_cfg jsonb;
  v_dir_current uuid;
  v_dir_prior uuid[];
  v_prior_max integer;
  v_uncovered text;
  v_cnt integer;
  v_row_count integer;
  v_rec record;

  v_target_id uuid;
  v_target_ver atum.app_versions%rowtype;
  v_target_launch_state text;
  v_target_launch_profile text;
  v_target_launch_path text;
  v_target_launch_routes jsonb;
  v_target_launch_embed boolean;
  v_target_network_origins jsonb;
  v_target_panel jsonb;
  v_decl_launch jsonb;
  v_decl_panel jsonb;
  v_decl_network jsonb;
  v_panel_status text;
  v_activation_event_id uuid;
  v_activation_occurred_at timestamptz;
  v_activation_seq integer;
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
     OR v_plan ->> 'kind' IS DISTINCT FROM 'successor' THEN
    RAISE EXCEPTION 'refused:invalid_plan: unsupported profile or kind';
  END IF;

  IF v_expect IN ('promote_insert', 'already_promoted', 'promote_repin') THEN
    v_op := 'promote';
  ELSIF v_expect IN ('rollback_repin', 'already_rolled_back', 'not_applied') THEN
    v_op := 'rollback';
  ELSE
    RAISE EXCEPTION 'refused:invalid_expect: unknown expected transition %', v_expect;
  END IF;

  v_app_id := (v_plan -> 'app' ->> 'id')::uuid;
  v_slug := v_plan -> 'app' ->> 'slug';
  v_outgoing_id := (v_plan -> 'outgoing' ->> 'version_id')::uuid;
  v_successor_id := (v_plan -> 'successor' ->> 'version_id')::uuid;

  IF v_app_id IS NULL OR v_slug IS NULL OR v_outgoing_id IS NULL OR v_successor_id IS NULL
     OR v_outgoing_id = v_successor_id THEN
    RAISE EXCEPTION 'refused:invalid_plan: missing or colliding app/version identifiers';
  END IF;

  v_exp_ver := v_plan -> 'expected' -> 'version';
  IF v_exp_ver IS NULL OR jsonb_typeof(v_exp_ver) <> 'object' THEN
    RAISE EXCEPTION 'refused:invalid_plan: expected.version object is required';
  END IF;
  IF (v_plan -> 'successor' ->> 'manifest_digest') IS NULL
     OR (v_exp_ver ->> 'manifest_digest') IS NULL
     OR (v_plan -> 'successor' ->> 'manifest_digest') IS DISTINCT FROM (v_exp_ver ->> 'manifest_digest') THEN
    RAISE EXCEPTION 'refused:plan_digest_mismatch: successor.manifest_digest (%) disagrees with expected.version.manifest_digest (%)',
      v_plan -> 'successor' ->> 'manifest_digest', v_exp_ver ->> 'manifest_digest';
  END IF;
  IF (v_plan -> 'outgoing' ->> 'manifest_digest') IS NULL
     OR (v_plan -> 'observed' -> 'outgoing' -> 'version' ->> 'manifest_digest') IS NULL
     OR (v_plan -> 'outgoing' ->> 'manifest_digest') IS DISTINCT FROM (v_plan -> 'observed' -> 'outgoing' -> 'version' ->> 'manifest_digest') THEN
    RAISE EXCEPTION 'refused:plan_digest_mismatch: outgoing.manifest_digest disagrees with observed.outgoing.version.manifest_digest';
  END IF;
  IF (v_exp_ver ->> 'id')::uuid IS DISTINCT FROM v_successor_id
     OR (v_exp_ver ->> 'version') IS DISTINCT FROM (v_plan -> 'successor' ->> 'label') THEN
    RAISE EXCEPTION 'refused:invalid_plan: expected.version id/version disagrees with successor header';
  END IF;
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

  v_active := v_app.active_version_id;
  IF v_active IS DISTINCT FROM v_outgoing_id AND v_active IS DISTINCT FROM v_successor_id THEN
    RAISE EXCEPTION 'refused:third_pin: active_version_id=% is neither outgoing=% nor successor=%',
      v_active, v_outgoing_id, v_successor_id;
  END IF;

  -- Inspect successor row under lock
  SELECT * INTO v_succ FROM atum.app_versions WHERE id = v_successor_id AND app_id = v_app_id;
  v_succ_found := FOUND;
  IF NOT v_succ_found THEN
    IF EXISTS (SELECT 1 FROM atum.app_versions WHERE id = v_successor_id)
       OR EXISTS (SELECT 1 FROM atum.app_versions WHERE app_id = v_app_id AND version = (v_exp_ver ->> 'version')) THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor id or version label already occupied';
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

  -- 3. Context parity (app minus pin, bot with window_bot_state, lifecycle_source, other_apps)
  v_live_app := jsonb_build_object(
    'id', v_app.id,
    'slug', v_app.slug,
    'status', v_app.status,
    'launch_policy', v_app.launch_policy,
    'verification_tier', v_app.verification_tier
  );
  v_expected_app := (v_plan -> 'observed' -> 'app') - 'active_version_id';
  IF v_live_app IS DISTINCT FROM v_expected_app THEN
    RAISE EXCEPTION 'refused:context_drift: app row differs from observed snapshot';
  END IF;

  SELECT jsonb_build_object(
    'exists', (b.app_id IS NOT NULL),
    'slug', b.slug,
    'state', b.state,
    'open_route', b.open_route,
    'purchase_route', b.purchase_route,
    'disclosure_version', b.disclosure_version,
    'matrix_bound', (b.app_id IS NOT NULL AND b.matrix_user IS NOT NULL),
    'device_generation_present', (d.app_id IS NOT NULL),
    'catalog_eligible', (b.app_id IS NOT NULL AND b.matrix_user IS NOT NULL AND d.app_id IS NOT NULL),
    'catalog_transport_mode', CASE
      WHEN b.app_id IS NOT NULL AND b.matrix_user IS NOT NULL AND d.app_id IS NOT NULL
        THEN COALESCE(api.transport_mode, 'legacy_turn')
      ELSE 'none'
    END,
    'transport_mode', CASE
      WHEN b.app_id IS NOT NULL AND b.matrix_user IS NOT NULL AND d.app_id IS NOT NULL
        THEN COALESCE(api.transport_mode, 'legacy_turn')
      ELSE 'none'
    END,
    'raw_bot_api_transport_mode', COALESCE(api.transport_mode, 'none'),
    'access_revoked', CASE WHEN api.app_id IS NULL THEN NULL ELSE (api.access_revoked_at IS NOT NULL) END,
    'launch_eligible', (el.app_id IS NOT NULL),
    'cohort_gated', el.cohort_gated,
    'roster', COALESCE(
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
    )
  ) INTO v_live_bot
  FROM atum.apps a
  LEFT JOIN atum_private.app_bots b ON b.app_id = a.id
  LEFT JOIN atum_private.app_bot_devices d
    ON d.app_id = b.app_id AND d.generation = b.device_generation
  LEFT JOIN atum_private.bot_api_apps api ON api.app_id = a.id
  LEFT JOIN atum.app_launch_eligible_apps el ON el.app_id = a.id
  WHERE a.id = v_app_id;

  v_expected_bot := (v_plan -> 'observed' -> 'bot') - 'window_bot_state';
  v_window_bot_state := v_plan -> 'observed' -> 'bot' ->> 'window_bot_state';
  IF v_window_bot_state IS NOT NULL THEN
    v_expected_bot := jsonb_set(v_expected_bot, '{state}', to_jsonb(v_window_bot_state));
  END IF;
  IF v_live_bot IS DISTINCT FROM v_expected_bot THEN
    RAISE EXCEPTION 'refused:context_drift: bot/eligibility/roster context differs from observed snapshot';
  END IF;

  IF jsonb_typeof(v_plan -> 'observed' -> 'lifecycle_source') = 'object' THEN
    v_lifecycle_src_id := (v_plan -> 'observed' -> 'lifecycle_source' ->> 'version_id')::uuid;
    SELECT jsonb_build_object(
      'issuer', e.issuer,
      'audience', e.audience,
      'delivery_url', e.delivery_url,
      'credential_id', e.credential_id,
      'accepted_profiles', COALESCE(
        (SELECT jsonb_agg(ap ORDER BY ap) FROM unnest(e.accepted_profiles) ap),
        '[]'::jsonb
      ),
      'enabled', e.enabled
    ) INTO v_live_lifecycle_src
    FROM atum.app_lifecycle_endpoints e
    WHERE e.app_id = v_app_id AND e.app_version_id = v_lifecycle_src_id
    LIMIT 1;
    IF v_live_lifecycle_src IS DISTINCT FROM (v_plan -> 'observed' -> 'lifecycle_source' -> 'lifecycle') THEN
      RAISE EXCEPTION 'refused:context_drift: alternate lifecycle_source version % differs from observed snapshot', v_lifecycle_src_id;
    END IF;
  END IF;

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

  -- Outgoing parity
  SELECT jsonb_build_object(
    'version', jsonb_build_object(
      'id', ov.id,
      'version', ov.version,
      'runtime_kind', ov.runtime_kind,
      'runtime_base_url', ov.runtime_base_url,
      'protocol_version', ov.protocol_version,
      'manifest_digest', ov.manifest_digest,
      'config_digest', ov.config_digest,
      'status', ov.status,
      'conformance_status', ov.conformance_status,
      'conformance_evidence_digest', ov.conformance_evidence_digest,
      'activated', (ov.first_activated_at IS NOT NULL)
    ),
    'return_uris', COALESCE(
      (
        SELECT jsonb_agg(r.return_uri ORDER BY r.return_uri)
        FROM atum.app_claim_return_uris r
        WHERE r.app_id = ov.app_id AND r.app_version_id = ov.id
      ),
      '[]'::jsonb
    ),
    'lifecycle', (
      SELECT jsonb_build_object(
        'issuer', e.issuer,
        'audience', e.audience,
        'delivery_url', e.delivery_url,
        'credential_id', e.credential_id,
        'accepted_profiles', COALESCE(
          (SELECT jsonb_agg(ap ORDER BY ap) FROM unnest(e.accepted_profiles) ap),
          '[]'::jsonb
        ),
        'enabled', e.enabled
      )
      FROM atum.app_lifecycle_endpoints e
      WHERE e.app_id = ov.app_id AND e.app_version_id = ov.id
      LIMIT 1
    ),
    'launch', (
      SELECT jsonb_build_object(
        'profile', l.launch_profile,
        'path', l.path,
        'session_route_ids', to_jsonb(l.session_route_ids),
        'approved_audience', l.approved_audience,
        'embed_host', l.embed_host,
        'enabled', l.enabled,
        'declaration_digest', l.declaration_digest
      )
      FROM atum.app_launch_endpoints l
      WHERE l.app_id = ov.app_id AND l.app_version_id = ov.id
      LIMIT 1
    ),
    'network_origins', COALESCE(
      (
        SELECT jsonb_agg(
          jsonb_build_object(
            'origin', o.origin,
            'kinds', COALESCE(
              (SELECT jsonb_agg(k ORDER BY k) FROM unnest(o.kinds) k),
              '[]'::jsonb
            )
          )
          ORDER BY o.origin
        )
        FROM atum.app_version_network_origins o
        WHERE o.app_id = ov.app_id AND o.app_version_id = ov.id
      ),
      '[]'::jsonb
    ),
    'action_capabilities', COALESCE(
      (
        SELECT jsonb_agg(
          jsonb_build_object(
            'action_kind', c.action_kind,
            'action_domain', c.action_domain,
            'executor_kind', c.executor_kind,
            'policy_expires_at', to_char(c.policy_expires_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
          )
          ORDER BY c.action_kind
        )
        FROM atum.app_version_action_capabilities c
        WHERE c.app_id = ov.app_id AND c.app_version_id = ov.id
      ),
      '[]'::jsonb
    ),
    'panel', (
      SELECT p.panel
      FROM atum.app_panels p
      WHERE p.app_id = ov.app_id AND p.app_version_id = ov.id
      LIMIT 1
    )
  ) INTO v_live_outgoing
  FROM atum.app_versions ov
  WHERE ov.id = v_outgoing_id AND ov.app_id = v_app_id;

  IF v_live_outgoing IS NULL OR v_live_outgoing IS DISTINCT FROM (v_plan -> 'observed' -> 'outgoing') THEN
    RAISE EXCEPTION 'refused:outgoing_drift: outgoing version % or its declarations differ from observed snapshot', v_outgoing_id;
  END IF;

  -- Successor parity whenever successor is activated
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
    ELSE
      IF v_live_succ_launch_count <> 1 THEN
        RAISE EXCEPTION 'refused:successor_divergent: successor launch endpoint count=% expected 1', v_live_succ_launch_count;
      END IF;
      SELECT l.* INTO v_live_succ_launch
        FROM atum.app_launch_endpoints l
        WHERE l.app_id = v_app_id AND l.app_version_id = v_successor_id;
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

  -- 4. Classify transition under lock and verify agreement with expect -------
  IF v_op = 'promote' THEN
    IF v_active = v_outgoing_id AND v_succ_state = 'absent' THEN
      v_transition := 'promote_insert';
    ELSIF v_active = v_successor_id AND v_succ_state = 'activated' THEN
      v_transition := 'already_promoted';
    ELSIF v_active = v_outgoing_id AND v_succ_state = 'activated' THEN
      v_transition := 'promote_repin';
    ELSE
      RAISE EXCEPTION 'refused:third_pin: unreachable promote state active=% succ=%', v_active, v_succ_state;
    END IF;
  ELSE
    IF v_active = v_successor_id AND v_succ_state = 'activated' THEN
      v_transition := 'rollback_repin';
    ELSIF v_active = v_outgoing_id AND v_succ_state = 'activated' THEN
      v_transition := 'already_rolled_back';
    ELSIF v_active = v_outgoing_id AND v_succ_state = 'absent' THEN
      v_transition := 'not_applied';
    ELSE
      RAISE EXCEPTION 'refused:third_pin: unreachable rollback state active=% succ=%', v_active, v_succ_state;
    END IF;
  END IF;

  IF v_transition IS DISTINCT FROM v_expect THEN
    RAISE EXCEPTION 'refused:transition_changed: locked=% expected=%', v_transition, v_expect;
  END IF;

  -- For already_promoted (P-2), verify endpoint states are promoted states
  IF v_transition = 'already_promoted' THEN
    IF v_exp_lifecycle IS NOT NULL AND v_live_succ_lc_enabled IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'refused:successor_divergent: already_promoted successor lifecycle endpoint is not enabled';
    END IF;
    -- An absent launch declaration has no endpoint row: v_live_succ_launch was never
    -- assigned, and reading a field of it raises before the comparison can be false.
    IF v_exp_launch_state <> 'absent' THEN
      IF v_exp_launch_state = 'enabled' AND v_live_succ_launch.enabled IS DISTINCT FROM true THEN
        RAISE EXCEPTION 'refused:successor_divergent: already_promoted successor launch endpoint is not enabled';
      END IF;
      IF v_exp_launch_state = 'disabled' AND v_live_succ_launch.enabled IS DISTINCT FROM false THEN
        RAISE EXCEPTION 'refused:successor_divergent: already_promoted successor launch endpoint is enabled but plan requires disabled';
      END IF;
    END IF;
  END IF;

  -- For rollback_repin (R-1) and already_rolled_back (R-2), verify C4 retention
  IF v_transition IN ('rollback_repin', 'already_rolled_back') THEN
    IF v_exp_lifecycle IS NOT NULL AND v_live_succ_lc_enabled IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'refused:successor_divergent: successor lifecycle endpoint must remain enabled for rollback drain';
    END IF;
  END IF;

  -- 5. Write transitions only: C1-C5, D1-D4, declaration guards, writes ------
  IF v_transition IN ('promote_insert', 'promote_repin', 'rollback_repin') THEN
    v_dir := CASE WHEN v_op = 'promote' THEN 'forward' ELSE 'rollback' END;
    v_prior_max := (v_plan -> 'provider' ->> 'prior_unlink_max')::integer;
    IF v_prior_max IS NULL OR v_prior_max < 0 THEN
      RAISE EXCEPTION 'refused:coverage_c5: provider.prior_unlink_max must be a non-negative integer';
    END IF;

    -- C5: validate both direction shapes
    IF (v_plan -> 'provider' -> 'forward' ->> 'current_version_id')::uuid IS DISTINCT FROM v_successor_id
       OR (v_plan -> 'provider' -> 'rollback' ->> 'current_version_id')::uuid IS DISTINCT FROM v_outgoing_id THEN
      RAISE EXCEPTION 'refused:coverage_c5: forward.current must equal successor and rollback.current must equal outgoing';
    END IF;

    v_dir_cfg := v_plan -> 'provider' -> v_dir;
    v_dir_current := (v_dir_cfg ->> 'current_version_id')::uuid;
    SELECT COALESCE(array_agg(u::uuid ORDER BY ord), '{}'::uuid[])
      INTO v_dir_prior
      FROM jsonb_array_elements_text(COALESCE(v_dir_cfg -> 'prior_unlink_version_ids', '[]'::jsonb)) WITH ORDINALITY AS t(u, ord);

    IF v_dir_current = ANY(v_dir_prior) THEN
      RAISE EXCEPTION 'refused:coverage_c5: % current_version_id % must not appear in its own prior_unlink_version_ids',
        v_dir, v_dir_current;
    END IF;
    IF cardinality(v_dir_prior) > v_prior_max THEN
      RAISE EXCEPTION 'refused:coverage_c5: % prior_unlink_version_ids length % exceeds prior_unlink_max %',
        v_dir, cardinality(v_dir_prior), v_prior_max;
    END IF;
    IF cardinality(v_dir_prior) <> (SELECT count(DISTINCT x) FROM unnest(v_dir_prior) x) THEN
      RAISE EXCEPTION 'refused:coverage_c5: % prior_unlink_version_ids contains duplicates', v_dir;
    END IF;

    -- C1: requeueable non-unlink envelopes (including claim.redeemed) must be under T.current
    SELECT string_agg(DISTINCT o.event_type || '@' || o.app_version_id::text, ', ' ORDER BY o.event_type || '@' || o.app_version_id::text)
      INTO v_uncovered
      FROM atum.app_claim_lifecycle_outbox o
      WHERE o.app_id = v_app_id
        AND o.delivered_at IS NULL
        AND o.dead_lettered_at IS NOT NULL
        AND o.last_error_code = 'payload_schema_invalid'
        AND o.event_type <> 'link.unlinked'
        AND o.app_version_id <> v_dir_current;
    IF v_uncovered IS NOT NULL THEN
      RAISE EXCEPTION 'refused:coverage_c1: requeueable non-unlink envelopes not under % current %: %',
        v_dir, v_dir_current, v_uncovered;
    END IF;

    -- C2: every active link's established_app_version_id must be T.current or in T.prior_unlink
    SELECT string_agg(DISTINCT l.established_app_version_id::text, ', ' ORDER BY l.established_app_version_id::text)
      INTO v_uncovered
      FROM atum.app_account_links l
      WHERE l.app_id = v_app_id
        AND l.authority_state = 'active'
        AND l.established_app_version_id <> v_dir_current
        AND NOT (l.established_app_version_id = ANY(v_dir_prior));
    IF v_uncovered IS NOT NULL THEN
      RAISE EXCEPTION 'refused:coverage_c2: active links established under uncovered versions for %: %',
        v_dir, v_uncovered;
    END IF;

    -- C3: every requeueable link.unlinked envelope must be T.current or in T.prior_unlink
    SELECT string_agg(DISTINCT o.app_version_id::text, ', ' ORDER BY o.app_version_id::text)
      INTO v_uncovered
      FROM atum.app_claim_lifecycle_outbox o
      WHERE o.app_id = v_app_id
        AND o.delivered_at IS NULL
        AND o.dead_lettered_at IS NOT NULL
        AND o.last_error_code = 'payload_schema_invalid'
        AND o.event_type = 'link.unlinked'
        AND o.app_version_id <> v_dir_current
        AND NOT (o.app_version_id = ANY(v_dir_prior));
    IF v_uncovered IS NOT NULL THEN
      RAISE EXCEPTION 'refused:coverage_c3: requeueable link.unlinked envelopes under uncovered versions for %: %',
        v_dir, v_uncovered;
    END IF;

    -- C4: every version counted under C1/C2/C3 must have exactly one enabled lifecycle endpoint
    --     with a usable platform_to_app lifecycle.deliver credential AND accepted_profiles covering
    --     the required wire profile (v2 for active links' future unlinks, wire_profile for outbox rows).
    FOR v_rec IN
      SELECT DISTINCT req.version_id, req.required_profile
      FROM (
        SELECT l.established_app_version_id AS version_id, 'atum.app-lifecycle/2'::text AS required_profile
        FROM atum.app_account_links l
        WHERE l.app_id = v_app_id AND l.authority_state = 'active'
        UNION
        SELECT o.app_version_id AS version_id, o.wire_profile AS required_profile
        FROM atum.app_claim_lifecycle_outbox o
        WHERE o.app_id = v_app_id
          AND o.delivered_at IS NULL
          AND o.dead_lettered_at IS NOT NULL
          AND o.last_error_code = 'payload_schema_invalid'
      ) req
      ORDER BY req.version_id, req.required_profile
    LOOP
      SELECT count(*)::integer INTO v_cnt
      FROM atum.app_lifecycle_endpoints e
      JOIN atum.app_service_credentials c
        ON c.id = e.credential_id AND c.app_id = e.app_id
      WHERE e.app_id = v_app_id
        AND e.app_version_id = v_rec.version_id
        AND e.enabled
        AND v_rec.required_profile = ANY(e.accepted_profiles)
        AND c.direction = 'platform_to_app'
        AND c.scopes @> ARRAY['lifecycle.deliver']::text[]
        AND c.revoked_at IS NULL
        AND c.not_before <= clock_timestamp()
        AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp());
      IF v_cnt <> 1 THEN
        RAISE EXCEPTION 'refused:coverage_c4: version % lacks an enabled lifecycle endpoint with usable credential accepting % (matched=%)',
          v_rec.version_id, v_rec.required_profile, v_cnt;
      END IF;
    END LOOP;

    -- On promote, also require expected.lifecycle credential usability if lifecycle is declared
    IF v_op = 'promote' AND v_exp_lifecycle IS NOT NULL THEN
      PERFORM 1 FROM atum.app_service_credentials c
      WHERE c.id = (v_exp_lifecycle ->> 'credential_id')::uuid
        AND c.app_id = v_app_id
        AND c.direction = 'platform_to_app'
        AND c.scopes @> ARRAY['lifecycle.deliver']::text[]
        AND c.revoked_at IS NULL
        AND c.not_before <= clock_timestamp()
        AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp());
      IF NOT FOUND THEN
        RAISE EXCEPTION 'refused:coverage_c4: expected successor lifecycle credential % is not usable',
          v_exp_lifecycle ->> 'credential_id';
      END IF;
    END IF;

    -- Drain D1-D4 (scoped to app_id)
    SELECT count(*)::integer INTO v_cnt
      FROM atum.app_claims
      WHERE app_id = v_app_id AND status = 'pending' AND expires_at > clock_timestamp();
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d1: % unexpired pending claim(s) exist; pause claim issuance and wait for expiry/redemption', v_cnt;
    END IF;

    SELECT count(*)::integer INTO v_cnt
      FROM atum.app_claim_lifecycle_outbox
      WHERE app_id = v_app_id AND delivered_at IS NULL AND dead_lettered_at IS NULL;
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d2: % undelivered live lifecycle callback(s) exist; wait for delivery before cutover', v_cnt;
    END IF;

    SELECT
      (SELECT count(*)::integer FROM atum.addressed_turn_jobs WHERE app_id = v_app_id AND status IN ('pending', 'processing'))
      + (SELECT count(*)::integer FROM atum.specialist_turn_jobs WHERE app_id = v_app_id AND status IN ('pending', 'processing'))
      + (SELECT count(*)::integer FROM atum.private_advisory_turn_jobs WHERE app_id = v_app_id AND status IN ('pending', 'processing', 'queued', 'running'))
    INTO v_cnt;
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d3: % pending/processing turn job(s) exist; drain turn queues before cutover', v_cnt;
    END IF;

    SELECT count(*)::integer INTO v_cnt
      FROM atum_private.app_bot_turns
      WHERE app_id = v_app_id
        AND (
          state IN ('dispatching', 'answered')
          OR (state = 'reconciling' AND reconciliation_resolution IS NULL)
        );
    IF v_cnt > 0 THEN
      RAISE EXCEPTION 'refused:drain_d4: % unresolved app_bot_turns exist (dispatching/answered/unresolved reconciling); drain or resolve before cutover', v_cnt;
    END IF;

    -- Plan-level declaration guards in SQL (promote transitions)
    IF v_op = 'promote' THEN
      IF v_exp_panel IS NULL AND EXISTS (
        SELECT 1
        FROM atum.app_panels pp
        JOIN atum.app_versions pv ON pv.id = pp.app_version_id AND pv.app_id = pp.app_id
        WHERE pp.app_id = v_app_id AND pv.first_activated_at IS NOT NULL
      ) THEN
        RAISE EXCEPTION 'refused:panel_loss: app has an activated panel-bearing version; successor cannot omit app_panel';
      END IF;

      IF v_exp_launch_state <> 'absent' THEN
        IF v_exp_launch_profile NOT IN ('atum.app-launch/1', 'atum.app-launch/2') THEN
          RAISE EXCEPTION 'refused:invalid_plan: unsupported launch profile %', v_exp_launch_profile;
        END IF;
        IF v_exp_launch_profile = 'atum.app-launch/2' AND (v_exp_launch_audience IS NULL OR v_exp_launch_embed IS NULL) THEN
          RAISE EXCEPTION 'refused:invalid_plan: v2 launch requires non-null audience and boolean embed';
        END IF;
      END IF;

      IF jsonb_typeof(v_plan -> 'expected' -> 'manage') = 'object' THEN
        IF COALESCE((v_live_bot ->> 'catalog_eligible')::boolean, false) IS DISTINCT FROM true
           OR COALESCE(v_live_bot ->> 'catalog_transport_mode', 'none') NOT IN ('bot_api', 'legacy_turn') THEN
          RAISE EXCEPTION 'refused:manage_transport_unavailable: expected.manage requires a catalog-eligible bound bot with matching device generation (catalog_eligible=%, catalog_transport_mode=%)',
            v_live_bot ->> 'catalog_eligible', v_live_bot ->> 'catalog_transport_mode';
        END IF;
        IF v_exp_launch_state <> 'enabled' THEN
          RAISE EXCEPTION 'refused:manage_rule5_ineligible: expected.manage requires an enabled launch declaration';
        END IF;
        IF (v_live_bot ->> 'catalog_transport_mode') = 'bot_api'
           AND v_exp_launch_profile IS DISTINCT FROM 'atum.app-launch/2' THEN
          RAISE EXCEPTION 'refused:manage_rule5_ineligible: bot_api manage roles require an enabled atum.app-launch/2 declaration';
        END IF;
      END IF;

      IF v_transition = 'promote_insert' AND COALESCE((v_plan -> 'successor' -> 'provider_build' ->> 'changed')::boolean, false) THEN
        IF (v_exp_ver ->> 'config_digest') = (v_plan -> 'observed' -> 'outgoing' -> 'version' ->> 'config_digest')
           OR (v_exp_ver ->> 'conformance_evidence_digest') = (v_plan -> 'observed' -> 'outgoing' -> 'version' ->> 'conformance_evidence_digest') THEN
          RAISE EXCEPTION 'refused:invalid_plan: provider_build.changed requires fresh config_digest and conformance_evidence_digest differing from outgoing';
        END IF;
      END IF;
    END IF;

    -- 6. promote_insert: insert successor + all 6 declarations before pin move
    IF v_transition = 'promote_insert' THEN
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

      -- Declaration 2: lifecycle endpoint (inserted disabled before pin move)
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

      -- Raw-row parity for all 6 declarations BEFORE moving the pin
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
    END IF;

    -- 6b. Registry approval step: after the successor and all six declarations exist and
    -- before the pin moves. promote_insert binds the signed statement (absent -> live);
    -- promote_repin and rollback_repin require the target version's current, unwithdrawn
    -- generation (rolled_back -> live, live -> rolled_back) and insert nothing.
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
    IF v_transition = 'promote_insert' THEN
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
    ELSIF v_transition = 'promote_repin' THEN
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
    ELSE
      v_reg_from := 'live';
      v_reg_to := 'rolled_back';
      IF v_reg_operation IS NOT NULL AND v_reg_current IS NOT NULL THEN
        v_reg_approval := atum.app_registry_approval_require_current(v_reg_operation, v_outgoing_id, v_reg_current);
        v_reg_signed := true;
      END IF;
    END IF;
    IF NOT v_reg_signed THEN
      -- No approval was supplied: every other step still runs against the real rows, and
      -- the deferred 0651 trigger (unsigned_plan_cannot_commit) refuses to let this transaction be committed.
      PERFORM atum.app_promotion_record_append(
        v_reg_label, v_app_id, 'unsigned_rehearsal', v_reg_operation, v_reg_plan_sha,
        jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
          'successor_version_id', v_successor_id));
    END IF;

    IF v_transition = 'rollback_repin' THEN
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
    END IF;
    -- 7. Compare-and-set pin move & endpoint states --------------------------
    IF v_transition IN ('promote_insert', 'promote_repin') THEN
      UPDATE atum.apps
      SET active_version_id = v_successor_id
      WHERE id = v_app_id AND active_version_id = v_outgoing_id;
      GET DIAGNOSTICS v_row_count = ROW_COUNT;
      IF v_row_count <> 1 THEN
        RAISE EXCEPTION 'refused:pin_move_failed: expected 1 row updated, got %', v_row_count;
      END IF;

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
    ELSIF v_transition = 'rollback_repin' THEN
      UPDATE atum.apps
      SET active_version_id = v_outgoing_id
      WHERE id = v_app_id AND active_version_id = v_successor_id;
      GET DIAGNOSTICS v_row_count = ROW_COUNT;
      IF v_row_count <> 1 THEN
        RAISE EXCEPTION 'refused:pin_move_failed: rollback expected 1 row updated, got %', v_row_count;
      END IF;

      PERFORM atum_private.app_check_webhook_host(v_app_id);
      IF v_withdraw IS NOT NULL THEN
        IF NOT v_reg_signed OR (v_withdraw->>'approval_id')::uuid IS DISTINCT FROM (
            SELECT approval_id FROM atum_private.app_registration_approvals
            WHERE app_id=v_app_id AND app_version_id=v_successor_id ORDER BY generation DESC LIMIT 1) THEN
          RAISE EXCEPTION 'refused:approval_not_current';
        END IF;
        PERFORM atum.app_registry_approval_withdraw(v_reg_label,v_reg_operation,
          (v_withdraw->>'approval_id')::uuid,v_withdraw->>'reason');
      END IF;

      -- Ensure outgoing endpoints match observed states (normally untouched)
      IF jsonb_typeof(v_plan -> 'observed' -> 'outgoing' -> 'lifecycle') = 'object' THEN
        UPDATE atum.app_lifecycle_endpoints
        SET enabled = (v_plan -> 'observed' -> 'outgoing' -> 'lifecycle' ->> 'enabled')::boolean
        WHERE app_id = v_app_id
          AND app_version_id = v_outgoing_id
          AND enabled IS DISTINCT FROM (v_plan -> 'observed' -> 'outgoing' -> 'lifecycle' ->> 'enabled')::boolean;
      END IF;
      IF jsonb_typeof(v_plan -> 'observed' -> 'outgoing' -> 'launch') = 'object' THEN
        UPDATE atum.app_launch_endpoints
        SET enabled = (v_plan -> 'observed' -> 'outgoing' -> 'launch' ->> 'enabled')::boolean
        WHERE app_id = v_app_id
          AND app_version_id = v_outgoing_id
          AND enabled IS DISTINCT FROM (v_plan -> 'observed' -> 'outgoing' -> 'launch' ->> 'enabled')::boolean;
      END IF;
    END IF;

    -- The receipt is this operation's durable result, written after the bind and the pin
    -- move and committed with them, so a lost acknowledgement is recovered by operation id.
    IF v_reg_signed THEN
      v_reg_receipt := atum.app_promotion_record_append(
        v_reg_label, v_app_id, CASE WHEN v_withdraw IS NULL THEN 'receipt' ELSE 'stop' END, v_reg_operation, v_reg_plan_sha,
        jsonb_build_object('plan_sha256', v_reg_plan_sha, 'transition', v_transition,
          'from_state', v_reg_from, 'to_state', v_reg_to, 'withdrawal', v_withdraw,
          'successor_version_id', v_successor_id, 'active_version_id', CASE WHEN v_reg_to = 'live' THEN v_successor_id ELSE v_outgoing_id END,
          'approval_id', v_reg_approval ->> 'approval_id',
          'statement_sha256', v_reg_approval ->> 'statement_sha256'));
    END IF;

    v_written := true;
  END IF;

  -- 8. Postchecks (all 6 transitions: writes and verification-only) ----------
  IF v_transition IN ('promote_insert', 'already_promoted', 'promote_repin') THEN
    v_target_id := v_successor_id;
    v_target_launch_state := v_exp_launch_state;
    v_target_launch_profile := v_exp_launch_profile;
    v_target_launch_path := v_exp_launch_path;
    v_target_launch_routes := COALESCE(v_exp_launch -> 'session_route_ids', '[]'::jsonb);
    v_target_launch_embed := COALESCE(v_exp_launch_embed, false);
    v_target_network_origins := v_exp_network_origins;
    v_target_panel := v_exp_panel;
  ELSE
    v_target_id := v_outgoing_id;
    IF jsonb_typeof(v_plan -> 'observed' -> 'outgoing' -> 'launch') = 'object' THEN
      v_target_launch_state := CASE
        WHEN (v_plan -> 'observed' -> 'outgoing' -> 'launch' ->> 'enabled')::boolean THEN 'enabled'
        ELSE 'disabled'
      END;
      v_target_launch_profile := v_plan -> 'observed' -> 'outgoing' -> 'launch' ->> 'profile';
      v_target_launch_path := v_plan -> 'observed' -> 'outgoing' -> 'launch' ->> 'path';
      v_target_launch_routes := v_plan -> 'observed' -> 'outgoing' -> 'launch' -> 'session_route_ids';
      v_target_launch_embed := COALESCE((v_plan -> 'observed' -> 'outgoing' -> 'launch' ->> 'embed_host')::boolean, false);
    ELSE
      v_target_launch_state := 'absent';
    END IF;
    v_target_network_origins := COALESCE(v_plan -> 'observed' -> 'outgoing' -> 'network_origins', '[]'::jsonb);
    IF jsonb_typeof(v_plan -> 'observed' -> 'outgoing' -> 'panel') = 'object' THEN
      v_target_panel := v_plan -> 'observed' -> 'outgoing' -> 'panel';
    ELSE
      v_target_panel := NULL;
    END IF;
  END IF;

  SELECT active_version_id INTO v_active FROM atum.apps WHERE id = v_app_id;
  IF v_active IS DISTINCT FROM v_target_id THEN
    RAISE EXCEPTION 'postcheck: active_version_id=% expected %', v_active, v_target_id;
  END IF;

  SELECT * INTO STRICT v_target_ver FROM atum.app_versions WHERE id = v_target_id AND app_id = v_app_id;
  IF v_target_ver.first_activated_at IS NULL
     OR v_target_ver.status <> 'approved'
     OR v_target_ver.conformance_status <> 'passed' THEN
    RAISE EXCEPTION 'postcheck: target version % is not activated/approved/passed', v_target_id;
  END IF;

  SELECT e.id, e.occurred_at
    INTO v_activation_event_id, v_activation_occurred_at
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.app_version_id = v_target_id
      AND e.event_type = 'version_activated'
    ORDER BY e.occurred_at DESC, e.id DESC
    LIMIT 1;
  IF v_activation_event_id IS NULL THEN
    RAISE EXCEPTION 'postcheck: version_activated trust event missing for %', v_target_id;
  END IF;
  SELECT count(*)::integer
    INTO v_activation_seq
    FROM atum.app_trust_events e
    WHERE e.app_id = v_app_id
      AND e.event_type = 'version_activated';

  -- Active launch projection check
  v_decl_launch := atum.app_launch_declaration(v_app_id);
  IF v_target_launch_state IN ('absent', 'disabled') THEN
    IF v_decl_launch IS NOT NULL THEN
      RAISE EXCEPTION 'postcheck: expected NULL app_launch_declaration for % state, got %', v_target_launch_state, v_decl_launch;
    END IF;
  ELSE
    IF v_decl_launch IS NULL
       OR v_decl_launch ->> 'app_version_id' IS DISTINCT FROM v_target_id::text
       OR v_decl_launch ->> 'profile' IS DISTINCT FROM v_target_launch_profile
       OR v_decl_launch ->> 'path' IS DISTINCT FROM v_target_launch_path
       OR v_decl_launch -> 'session_route_ids' IS DISTINCT FROM v_target_launch_routes
       OR v_decl_launch -> 'embed' IS DISTINCT FROM (
         CASE WHEN v_target_launch_embed THEN jsonb_build_object('profile', 'atum.panel/1', 'chrome', 'host') ELSE 'null'::jsonb END
       ) THEN
      RAISE EXCEPTION 'postcheck: app_launch_declaration mismatch: %', v_decl_launch;
    END IF;
  END IF;

  -- Active network projection check
  v_decl_network := atum.app_network_declaration(v_app_id);
  IF v_decl_network IS NULL
     OR v_decl_network ->> 'app_version_id' IS DISTINCT FROM v_target_id::text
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
     ) IS DISTINCT FROM v_target_network_origins THEN
    RAISE EXCEPTION 'postcheck: app_network_declaration mismatch: %', v_decl_network;
  END IF;

  -- Active panel projection check
  v_decl_panel := atum.app_panel_declaration(v_app_id);
  IF v_target_panel IS NULL THEN
    IF v_decl_panel IS NOT NULL THEN
      RAISE EXCEPTION 'postcheck: expected NULL app_panel_declaration, got %', v_decl_panel;
    END IF;
  ELSE
    IF v_decl_panel IS NULL
       OR v_decl_panel ->> 'app_version_id' IS DISTINCT FROM v_target_id::text
       OR v_decl_panel -> 'panel' IS DISTINCT FROM v_target_panel THEN
      RAISE EXCEPTION 'postcheck: app_panel_declaration mismatch: %', v_decl_panel;
    END IF;
  END IF;

  -- C4 retention check on rollback
  IF v_transition IN ('rollback_repin', 'already_rolled_back') AND v_exp_lifecycle IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM atum.app_lifecycle_endpoints
      WHERE app_id = v_app_id AND app_version_id = v_successor_id AND enabled
    ) THEN
      RAISE EXCEPTION 'postcheck: successor lifecycle endpoint disabled after rollback (violates C4 retention)';
    END IF;
  END IF;

  -- Panel status continuity check (mirrors check-active-app-panels.sql)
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

  IF v_op = 'promote' AND v_panel_status = 'MISSING_APP_PANEL' THEN
    RAISE EXCEPTION 'postcheck: panel_status=MISSING_APP_PANEL after promote';
  END IF;

  v_result := jsonb_build_object(
    'ok', true,
    'op', v_op,
    'transition', v_transition,
    'written', v_written,
    'app_id', v_app_id,
    'slug', v_slug,
    'active_version_id', v_active,
    'activation_event_id', v_activation_event_id,
    'activation_occurred_at', to_char(v_activation_occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
    'activation_seq', v_activation_seq,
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
$app_promote$;
