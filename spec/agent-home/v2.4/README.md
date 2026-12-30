# `atum.agent-home/2.4`

This re-frozen additive minor defines the complete platform seam for an owner to move one agent home among cloud and named Macs, then use the authoritative home's model default.

Owner requests are signed by the authenticated phone or desktop channel. The phone does not supply featureInventoryRevision; the platform computes it. Preflight, move and cancel use exact replay keys. Owner CAS compares homeEpoch plus activeMove.moveId, never placementRevision because checkpoints advance that revision. Move is shown only when the snapshot advertises profile 2.4 capability.

Preflight returns a sorted set of only actual feature losses, a feature-inventory revision and a platform expiry. The platform recomputes losses at request and commit. New losses refuse with feature_losses_changed. Mac-to-cloud disclosures include Atum billing/model-source change and unavailable local tools, files and browser sessions. Legacy room model overrides are disclosed and cleared on commit.

A manual move from an unreachable Mac may be forced only after the preflight names changes_since_last_checkpoint_lost with the last checkpoint time and the request sets acceptCheckpointLoss=true. Without it, finishing_current_work ends source_unreachable and the old home stays resumable. D1 automatic takeover is unchanged.

Progress has a monotonic sequence and maps to the base move machine. effect_unknown is non-terminal reconciling. After commit, waiting_for_destination precedes ready. Ready means the destination is authoritative and serving; model application is separate and may be pending_next_turn. Failed reports the current authoritative home and whether the old home resumed.

Mac catalogs are Mac-signed ingests with platform-assigned revisions, exact replay and closed provider labels. Revision increments only for connection/model content changes; a same-content null-to-move republish retains it. Mac times are clamped to platform skew/freshness bounds. connectionRef is opaque and never account-derived. A stale catalog may display but cannot preflight. For every pending or unavailable Mac model projection, turns are held and billing never switches to Atum.

Signed owner.home.model-choice.write changes the current-home default without moving and takes precedence over frozen model-choice/1.3 when connectionRef is present. Cloud uses conn_atummanaged000001 and existing managed-catalog served offers. Application reports are Mac-only, compare homeEpoch plus activeMoveId, and match stored choice, choiceRevision and catalogRevision. A Mac reports only applied or unavailable; waiting_for_home, turn_in_progress and catalog_refresh_required are platform projections. Application remains next-turn-boundary only.

Cloud export, trusted conversion and target import have signed receipts. Their complete lineage, moveId, archive/manifests, target and selected generation are equal across the cloud-to-Mac pipeline. Mac-to-cloud has its own ordered import/receipt/commit pipeline. Cloud conversion accepts cloud lineage only, and a cloud import is resealed to cloud_home_store_controller_workload. No workload key or credential crosses the boundary.

Every 2.3 fixture remains byte-identical.
