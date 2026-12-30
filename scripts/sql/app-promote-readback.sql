WITH params AS (
  SELECT
    NULLIF(current_setting('app_promotion.app_id', true), '')::uuid AS target_app_id,
    NULLIF(current_setting('app_promotion.slug', true), '') AS target_slug,
    NULLIF(current_setting('app_promotion.lifecycle_source_version_id', true), '')::uuid AS lifecycle_source_version_id,
    NULLIF(current_setting('app_promotion.successor_version_id', true), '')::uuid AS successor_version_id,
    NULLIF(current_setting('app_promotion.draft_version_id', true), '')::uuid AS draft_version_id,
    (NULLIF(current_setting('app_promotion.include_first_context', true), '') = 'true') AS include_first_context
),
app_row AS (
  SELECT a.*
  FROM atum.apps a
  CROSS JOIN params p
  WHERE (p.target_app_id IS NOT NULL AND a.id = p.target_app_id)
     OR (p.target_app_id IS NULL AND p.target_slug IS NOT NULL AND a.slug = p.target_slug)
  LIMIT 1
),
outgoing_ver AS (
  SELECT v.*
  FROM app_row a
  JOIN atum.app_versions v
    ON v.id = a.active_version_id
   AND v.app_id = a.id
),
outgoing_projection AS (
  SELECT
    CASE
      WHEN ov.id IS NULL THEN NULL
      ELSE jsonb_build_object(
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
      )
    END AS payload
  FROM app_row a
  LEFT JOIN outgoing_ver ov ON true
),
lifecycle_src_projection AS (
  SELECT
    CASE
      WHEN p.lifecycle_source_version_id IS NULL THEN NULL
      ELSE (
        SELECT jsonb_build_object(
          'version_id', e.app_version_id,
          'lifecycle', jsonb_build_object(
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
        )
        FROM atum.app_lifecycle_endpoints e
        WHERE e.app_id = a.id AND e.app_version_id = p.lifecycle_source_version_id
        LIMIT 1
      )
    END AS payload
  FROM app_row a
  CROSS JOIN params p
),
referenced_credentials AS (
  SELECT COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', c.id,
          'direction', c.direction,
          'scopes', COALESCE(
            (SELECT jsonb_agg(s ORDER BY s) FROM unnest(c.scopes) s),
            '[]'::jsonb
          ),
          'usable', (
            c.revoked_at IS NULL
            AND c.not_before <= clock_timestamp()
            AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp())
          )
        )
        ORDER BY c.id
      )
      FROM atum.app_service_credentials c
      WHERE c.app_id = a.id
        AND c.id IN (
          SELECT e.credential_id
          FROM atum.app_lifecycle_endpoints e
          CROSS JOIN params p
          WHERE e.app_id = a.id
            AND (
              e.app_version_id = a.active_version_id
              OR e.app_version_id = p.lifecycle_source_version_id
              OR e.enabled
            )
        )
    ),
    '[]'::jsonb
  ) AS payload
  FROM app_row a
),
bot_projection AS (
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
        WHERE rp.entry_kind = 'app' AND rp.entry_id = a.id::text
      ),
      '[]'::jsonb
    )
  ) AS payload
  FROM app_row a
  LEFT JOIN atum_private.app_bots b ON b.app_id = a.id
  LEFT JOIN atum_private.app_bot_devices d
    ON d.app_id = b.app_id AND d.generation = b.device_generation
  LEFT JOIN atum_private.bot_api_apps api ON api.app_id = a.id
  LEFT JOIN atum.app_launch_eligible_apps el ON el.app_id = a.id
),
other_apps_projection AS (
  SELECT COALESCE(
    (
      SELECT jsonb_agg(
        jsonb_build_object(
          'id', oa.id,
          'active_version_id', oa.active_version_id
        )
        ORDER BY oa.id
      )
      FROM atum.apps oa
      WHERE oa.id <> a.id
    ),
    '[]'::jsonb
  ) AS payload
  FROM app_row a
),
panel_check AS (
  SELECT
    jsonb_build_object(
      'status', CASE
        WHEN p.app_version_id IS NOT NULL THEN 'ok'
        WHEN panels.prior_activated_panel_count > 0 THEN 'MISSING_APP_PANEL'
        WHEN panels.later_activated_panel_count > 0 THEN 'rolled_back_to_panelless_version'
        WHEN panels.staged_unactivated_panel_count > 0 THEN 'staged_only'
        ELSE 'none'
      END,
      'active_has_panel', (p.app_version_id IS NOT NULL),
      'prior_activated_panel_count', panels.prior_activated_panel_count,
      'staged_unactivated_panel_count', panels.staged_unactivated_panel_count,
      'later_activated_panel_count', panels.later_activated_panel_count
    ) AS payload
  FROM app_row a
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
),
successor_check AS (
  SELECT
    CASE
      WHEN p.successor_version_id IS NULL THEN NULL
      ELSE jsonb_build_object(
        'version_id', p.successor_version_id,
        'row_state', CASE
          WHEN sv.id IS NULL THEN 'absent'
          WHEN sv.first_activated_at IS NULL THEN 'unactivated'
          ELSE 'activated'
        END,
        'has_activation_history', EXISTS (
          SELECT 1
          FROM atum.app_trust_events te
          WHERE te.app_id = a.id
            AND te.app_version_id = p.successor_version_id
            AND te.event_type = 'version_activated'
        )
      )
    END AS payload
  FROM app_row a
  CROSS JOIN params p
  LEFT JOIN atum.app_versions sv
    ON sv.id = p.successor_version_id AND sv.app_id = a.id
),
census_check AS (
  SELECT jsonb_build_object(
    'active_links_by_version', COALESCE(
      (
        SELECT jsonb_object_agg(ver_key, cnt ORDER BY ver_key)
        FROM (
          SELECT l.established_app_version_id::text AS ver_key, count(*)::integer AS cnt
          FROM atum.app_account_links l
          WHERE l.app_id = a.id AND l.authority_state = 'active'
          GROUP BY l.established_app_version_id
        ) sub
      ),
      '{}'::jsonb
    ),
    'requeueable_envelopes', COALESCE(
      (
        SELECT jsonb_agg(
          jsonb_build_object(
            'event_type', sub.event_type,
            'app_version_id', sub.app_version_id,
            'wire_profile', sub.wire_profile,
            'count', sub.cnt
          )
          ORDER BY sub.event_type, sub.app_version_id, sub.wire_profile
        )
        FROM (
          SELECT o.event_type, o.app_version_id, o.wire_profile, count(*)::integer AS cnt
          FROM atum.app_claim_lifecycle_outbox o
          WHERE o.app_id = a.id
            AND o.delivered_at IS NULL
            AND o.dead_lettered_at IS NOT NULL
            AND o.last_error_code = 'payload_schema_invalid'
          GROUP BY o.event_type, o.app_version_id, o.wire_profile
        ) sub
      ),
      '[]'::jsonb
    ),
    'unexpired_pending_claims', (
      SELECT count(*)::integer
      FROM atum.app_claims c
      WHERE c.app_id = a.id
        AND c.status = 'pending'
        AND c.expires_at > clock_timestamp()
    ),
    'live_callbacks', (
      SELECT count(*)::integer
      FROM atum.app_claim_lifecycle_outbox o
      WHERE o.app_id = a.id
        AND o.delivered_at IS NULL
        AND o.dead_lettered_at IS NULL
    ),
    'queued_addressed_turn_jobs', (
      SELECT count(*)::integer
      FROM atum.addressed_turn_jobs j
      WHERE j.app_id = a.id AND j.status IN ('pending', 'processing')
    ),
    'queued_specialist_turn_jobs', (
      SELECT count(*)::integer
      FROM atum.specialist_turn_jobs j
      WHERE j.app_id = a.id AND j.status IN ('pending', 'processing')
    ),
    'queued_private_advisory_turn_jobs', (
      SELECT count(*)::integer
      FROM atum.private_advisory_turn_jobs j
      WHERE j.app_id = a.id AND j.status IN ('pending', 'processing', 'queued', 'running')
    ),
    'unresolved_bot_turns', (
      SELECT count(*)::integer
      FROM atum_private.app_bot_turns t
      WHERE t.app_id = a.id
        AND (
          t.state IN ('dispatching', 'answered')
          OR (t.state = 'reconciling' AND t.reconciliation_resolution IS NULL)
        )
    ),
    'outstanding_launch_codes', (
      SELECT count(*)::integer
      FROM atum.app_launch_codes lc
      WHERE lc.app_id = a.id
        AND lc.state IN ('prepared', 'signed')
        AND lc.expires_at > clock_timestamp()
    )
  ) AS payload
  FROM app_row a
),
first_context_check AS (
  SELECT
    CASE
      WHEN p.include_first_context IS NOT TRUE THEN NULL
      ELSE jsonb_build_object(
        'draft', (
          SELECT jsonb_build_object(
            'id', dv.id,
            'version', dv.version,
            'runtime_kind', dv.runtime_kind,
            'runtime_base_url', dv.runtime_base_url,
            'protocol_version', dv.protocol_version,
            'manifest_digest', dv.manifest_digest,
            'config_digest', dv.config_digest,
            'status', dv.status,
            'conformance_status', dv.conformance_status,
            'conformance_evidence_digest', dv.conformance_evidence_digest,
            'conformance_checked_at_null', (dv.conformance_checked_at IS NULL),
            'approved_at_null', (dv.approved_at IS NULL),
            'retired_at_null', (dv.retired_at IS NULL),
            'first_activated_at_null', (dv.first_activated_at IS NULL)
          )
          FROM atum.app_versions dv
          WHERE dv.app_id = a.id
            AND dv.id = p.draft_version_id
          LIMIT 1
        ),
        'live_credentials', COALESCE(
          (
            SELECT jsonb_agg(
              jsonb_build_object(
                'id', c.id,
                'direction', c.direction,
                'scopes', COALESCE(
                  (SELECT jsonb_agg(s ORDER BY s) FROM unnest(c.scopes) s),
                  '[]'::jsonb
                )
              )
              ORDER BY c.id
            )
            FROM atum.app_service_credentials c
            WHERE c.app_id = a.id
              AND c.revoked_at IS NULL
              AND c.not_before <= clock_timestamp()
              AND (c.expires_at IS NULL OR c.expires_at > clock_timestamp())
          ),
          '[]'::jsonb
        ),
        'bot_detail', (
          SELECT jsonb_build_object(
            'exists', (b.app_id IS NOT NULL),
            'slug', b.slug,
            'state', b.state,
            'guest_enabled', b.guest_enabled,
            'direct_profile', b.direct_profile,
            'groups_enabled', b.groups_enabled,
            'retrieval_enabled', b.retrieval_enabled,
            'issuer', b.issuer,
            'mas_user_present', (b.mas_user IS NOT NULL),
            'matrix_user', b.matrix_user,
            'open_route', b.open_route,
            'purchase_route', b.purchase_route,
            'disclosure_version', b.disclosure_version,
            'acceptance_principals', CASE
              WHEN b.app_id IS NULL THEN '[]'::jsonb
              ELSE COALESCE(
                (SELECT jsonb_agg(ap ORDER BY ap) FROM unnest(b.acceptance_principals) ap),
                '[]'::jsonb
              )
            END,
            'device_generation', b.device_generation,
            'device_id', d.device_id,
            'device_published', (
              d.app_id IS NOT NULL
              AND d.ed25519 IS NOT NULL
              AND d.curve25519 IS NOT NULL
              AND d.published_at IS NOT NULL
            ),
            'device_retired', (d.retired_at IS NOT NULL),
            'catalog_eligible', (b.app_id IS NOT NULL AND b.matrix_user IS NOT NULL AND d.app_id IS NOT NULL),
            'catalog_transport_mode', CASE
              WHEN b.app_id IS NOT NULL AND b.matrix_user IS NOT NULL AND d.app_id IS NOT NULL
                THEN COALESCE(api.transport_mode, 'legacy_turn')
              ELSE 'none'
            END,
            'access_revoked', api.access_revoked_at IS NOT NULL,
            'raw_bot_api_transport_mode', COALESCE(api.transport_mode, 'none')
          )
          FROM app_row ar
          LEFT JOIN atum_private.app_bots b ON b.app_id = ar.id
          LEFT JOIN atum_private.app_bot_devices d
            ON d.app_id = b.app_id AND d.generation = b.device_generation
          LEFT JOIN atum_private.bot_api_apps api ON api.app_id = ar.id
        ),
        'eligibility', jsonb_build_object(
          'exists', (el.app_id IS NOT NULL),
          'cohort_gated', el.cohort_gated,
          'reason', el.reason,
          'cohort_member_count', (
            SELECT count(*)::integer
            FROM atum.app_launch_cohort_members cm
            WHERE cm.app_id = a.id
          )
        ),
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
            WHERE rp.entry_kind = 'app' AND rp.entry_id = a.id::text
          ),
          '[]'::jsonb
        ),
        'successor_endpoints', CASE
          WHEN p.successor_version_id IS NULL THEN NULL
          ELSE jsonb_build_object(
            'lifecycle_enabled', (
              SELECT e.enabled
              FROM atum.app_lifecycle_endpoints e
              WHERE e.app_id = a.id AND e.app_version_id = p.successor_version_id
              LIMIT 1
            ),
            'launch_enabled', (
              SELECT l.enabled
              FROM atum.app_launch_endpoints l
              WHERE l.app_id = a.id AND l.app_version_id = p.successor_version_id
              LIMIT 1
            ),
            'any_launch_enabled', EXISTS (
              SELECT 1
              FROM atum.app_launch_endpoints l
              WHERE l.app_id = a.id AND l.enabled
            )
          )
        END
      )
    END AS payload
  FROM app_row a
  CROSS JOIN params p
  LEFT JOIN atum.app_launch_eligible_apps el ON el.app_id = a.id
),
assembled AS (
  SELECT
    jsonb_build_object(
      'app', jsonb_build_object(
        'id', a.id,
        'slug', a.slug,
        'status', a.status,
        'launch_policy', a.launch_policy,
        'verification_tier', a.verification_tier,
        'active_version_id', a.active_version_id
      ),
      'outgoing', op.payload,
      'lifecycle_source', lsp.payload,
      'credentials', rc.payload,
      'bot', bp.payload,
      'other_apps', oap.payload
    ) AS observed,
    pc.payload AS panel_status,
    sc.payload AS successor_state,
    cc.payload AS census,
    fc.payload AS first_context,
    a.active_version_id AS active_version_id
  FROM app_row a
  CROSS JOIN outgoing_projection op
  CROSS JOIN lifecycle_src_projection lsp
  CROSS JOIN referenced_credentials rc
  CROSS JOIN bot_projection bp
  CROSS JOIN other_apps_projection oap
  CROSS JOIN panel_check pc
  CROSS JOIN successor_check sc
  CROSS JOIN census_check cc
  CROSS JOIN first_context_check fc
)
SELECT COALESCE(
  (
    SELECT (
      jsonb_build_object(
        'found', true,
        'observed', x.observed,
        'panel_status', x.panel_status,
        'successor_state', x.successor_state,
        'census', x.census,
        'fingerprint', jsonb_build_object(
          'active_version_id', x.active_version_id,
          'successor_row_state', CASE WHEN x.successor_state IS NULL THEN NULL ELSE x.successor_state ->> 'row_state' END,
          'has_activation_history', CASE WHEN x.successor_state IS NULL THEN NULL ELSE (x.successor_state -> 'has_activation_history') END,
          'projection_sha256', encode(
            sha256(
              convert_to(
                CASE
                  WHEN x.first_context IS NULL THEN jsonb_build_object(
                    'observed', x.observed,
                    'panel_status', x.panel_status,
                    'successor_state', x.successor_state,
                    'census', x.census
                  )::text
                  ELSE jsonb_build_object(
                    'observed', x.observed,
                    'panel_status', x.panel_status,
                    'successor_state', x.successor_state,
                    'census', x.census,
                    'first_context', x.first_context
                  )::text
                END,
                'UTF8'
              )
            ),
            'hex'
          )
        )
      )
      || CASE
        WHEN x.first_context IS NULL THEN '{}'::jsonb
        ELSE jsonb_build_object('first_context', x.first_context)
      END
    )
    FROM assembled x
  ),
  jsonb_build_object('found', false)
)::text AS readback_json;
