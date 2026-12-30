SELECT
  atum.apps.slug,
  atum.apps.status AS app_status,
  atum.apps.active_version_id,
  v.version AS active_version,
  v.first_activated_at AS active_first_activated_at,
  l.launch_profile,
  l.enabled AS launch_enabled,
  l.embed_host,
  (p.app_version_id IS NOT NULL) AS active_has_panel,
  CASE
    WHEN p.panel IS NOT NULL THEN jsonb_array_length(p.panel -> 'pages')
  END AS active_panel_pages,
  panels.prior_activated_panel_count,
  panels.latest_prior_activated_panel_version_id,
  panels.latest_prior_activated_panel_at,
  panels.staged_unactivated_panel_count,
  panels.later_activated_panel_count,
  panels.latest_later_activated_panel_at,
  CASE
    WHEN p.app_version_id IS NOT NULL THEN 'ok'
    WHEN panels.prior_activated_panel_count > 0 THEN 'MISSING_APP_PANEL'
    WHEN panels.later_activated_panel_count > 0 THEN 'rolled_back_to_panelless_version'
    WHEN panels.staged_unactivated_panel_count > 0 THEN 'staged_only'
    ELSE 'none'
  END AS panel_status
FROM atum.apps
LEFT JOIN atum.app_versions v
  ON v.id = atum.apps.active_version_id
  AND v.app_id = atum.apps.id
LEFT JOIN atum.app_launch_endpoints l
  ON l.app_id = atum.apps.id
  AND l.app_version_id = atum.apps.active_version_id
LEFT JOIN atum.app_panels p
  ON p.app_id = atum.apps.id
  AND p.app_version_id = atum.apps.active_version_id
LEFT JOIN LATERAL (
  SELECT
    count(*) FILTER (
      WHERE pv.first_activated_at IS NOT NULL
        AND v.first_activated_at IS NOT NULL
        AND pv.first_activated_at < v.first_activated_at
    )::integer AS prior_activated_panel_count,
    (array_agg(pp.app_version_id ORDER BY pv.first_activated_at DESC, pp.app_version_id DESC) FILTER (
      WHERE pv.first_activated_at IS NOT NULL
        AND v.first_activated_at IS NOT NULL
        AND pv.first_activated_at < v.first_activated_at
    ))[1] AS latest_prior_activated_panel_version_id,
    max(pv.first_activated_at) FILTER (
      WHERE pv.first_activated_at IS NOT NULL
        AND v.first_activated_at IS NOT NULL
        AND pv.first_activated_at < v.first_activated_at
    ) AS latest_prior_activated_panel_at,
    count(*) FILTER (
      WHERE pv.first_activated_at IS NULL
    )::integer AS staged_unactivated_panel_count,
    count(*) FILTER (
      WHERE pv.first_activated_at IS NOT NULL
        AND v.first_activated_at IS NOT NULL
        AND pv.first_activated_at > v.first_activated_at
    )::integer AS later_activated_panel_count,
    max(pv.first_activated_at) FILTER (
      WHERE pv.first_activated_at IS NOT NULL
        AND v.first_activated_at IS NOT NULL
        AND pv.first_activated_at > v.first_activated_at
    ) AS latest_later_activated_panel_at
  FROM atum.app_panels pp
  JOIN atum.app_versions pv
    ON pv.id = pp.app_version_id
    AND pv.app_id = pp.app_id
  WHERE pp.app_id = atum.apps.id
    AND pp.app_version_id IS DISTINCT FROM atum.apps.active_version_id
) panels ON true
WHERE atum.apps.active_version_id IS NOT NULL
ORDER BY (p.app_version_id IS NULL AND panels.prior_activated_panel_count > 0) DESC, atum.apps.slug;
