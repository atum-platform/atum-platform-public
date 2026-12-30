# Group addressing v1 implementation contract

This freezes G3/G4 after consultation c8f9823a-9b88-43c5-9a1b-0f9e5bb8e997
(Opus, route4c3a9bc8-7948-467a-8baf-8463a935d7f8). The accepted owner plan is
`atum-app/docs/plans/2026-09-05-group-conversations.md`. Contract and fixture
bytes are shared with desktop; Moon consumes the immutable protocol package.

## Verified disposition of the consultation

Accept its lock-order, room-specific enqueue, scoped revocation, reply-without-
span, explicit-quote, non-human reply provenance, specialist cron drain and
provider privacy corrections. Keep direct0088/0089 request semantics unchanged.
Reject a second specialist membership table:0086's room lock already filters
`participant_type='user'` at both auth pins (lines65/73), its owner constraint
already counts humans, and `group_admit_human` already filters the human cap.
The non-human rejection in `enforce_group_participant_shape` is a G1 rollout
gate, not a permanent invariant. Extend the existing N-ary participant table as
the accepted plan requires; retain immutable membership identity and human owners.
Also reject `owner_only` as a default policy for old S2 jobs: their executor is
already addressed-only. Every addressed job gets `context_policy='addressed_only'`;
room jobs additionally require non-null actor membership epoch. No private path.
Do not cascade quote/reply target deletion into job deletion: retain canonical
IDs/version, cancel the job and preserve its visible terminal state.

## Scope and compatibility

Human groups keep `x-atum-group-conversations: 1`. New clients additionally send
`x-atum-group-addressing: 1`. Session adds `group_addressing` only for this new
negotiation; old G2 session/detail/roster bytes and behavior are preserved. In
particular, an old G2 reply to a specialist never implicitly dispatches.
The existing v1 mention carrier stays exactly `{contract, targets}`. A separate
optional `quoted_message:{message_id,source_version}` carries explicit consent;
never accept text, author or room identity from that field. No attachments.

Add `addressing_enabled boolean not null default false` to the existing private
group runtime setting. Disabled creation and addressing stay disabled in source.
Rollback denies new room jobs and terminally resolves outstanding room work;
read/history, reporting, leave and removing an app remain available. Assistants
stay on-call and owned by the invoking member. Maximum8 distinct targets includes
an implicit specialist reply target; a repeated mention/reply deduplicates to one.

## Membership (migration0091, worker-owned)

Use existing `conversation_participants` specialist rows, role member,
`user_id=null`, `specialist=<app slug>`, existing epoch/left_at semantics. Permit
only active registered external apps (not troly) in the service RPC; unsupported
apps may be members and have explicit unavailable states. Cap4 active specialists
independent of32 humans. Only the owner can add/remove. Membership events reuse
member_added/member_removed with specialist non-null and human subject null.
Snapshot the app's public display_name/avatar; no private identity. Never leave
identity_snapshot empty: the historical event must remain readable after removal.

Extend existing `atum.apps` with `room_context_profile text null` constrained to
`atum.turn-room/1` and `room_avatar text not null default ''`; seed Moon's profile
and public glyph only. A profile is source capability, not rollout enablement;
addressing stays false pending assembled proof/deployment. Active apps without a
profile are `specialist_room_unsupported`. Resolve current actor link authority
via existing `atum_private.app_link_state`, without bypassing lifecycle acks.

Service-only RPCs (empty search_path):
- add_group_specialist(actor_user_id,target_conversation_id,target_specialist,client_operation_id)
- remove_group_specialist(same args): removal works with addressing disabled.
- create_group_with_specialists(actor_user_id,requested_title,member_user_ids,specialist_ids,client_operation_id): atomic create plus app admission; entire canonical request owns one outer replay identity. May call existing G1 creation/admission bodies with private random child operation IDs in the same transaction. A replay never creates child work again.
- desktop_group_addressing_capabilities(): contract, enabled, mention_cardinality,
  quote_limit, specialist_member_limit and specialist_catalog as in fixtures. The catalog is available before room creation.
- desktop_group_detail_v2(actor_user_id,target_conversation_id,before_created_at,before_event_id,requested_limit): preserve0090 detail by wrapping it; add group.specialists and top-level specialist_catalog. Signature uses the same cursor argument names/types as0090.
- report_group_specialist(actor_user_id,target_conversation_id,client_operation_id,target_specialist,requested_reason,requested_note): current-member access before evidence, replay safety as0090. Add nullable reported_specialist to existing reports; never implicitly block. Reports survive app departure once committed.

Every RPC actor is authenticated by the route. Keep G1 account/room/operation
ordering and NOWAIT pins. For app mutation, actor auth pin then operation replay
then room lock, current owner/retirement check, mutation+event+operation atomic.
Specialist catalog entries are `{specialist,display_name,avatar,room_supported}`.
Room specialist projection entries are `{specialist,display_name,avatar,
membership_epoch,availability}`; availability is per requesting human.

## Addressing lifecycle (migration0092, coordinator-owned)

Add to addressed_turn_jobs: context_policy fixed addressed_only, invocation_kind
mention|reply (default mention), actor_membership_epoch, specialist_membership_epoch,
reply_target_message_id/reply_target_version, quoted_message_id/quoted_source_version,
app_id, invocation_app_version_id, invocation_installation_id, invocation_link_epoch.
Legacy direct rows retain null new authority fields. Group validity requires
actor epoch; specialist validity requires its member epoch and exact current
installation/link epoch/app version. A relink cannot move an old invocation into
a new external account. No memory permission follows from a pairwise subject. The room provider subject carries link_epoch; the provider validates installation, pairwise subject and epoch atomically with billing. This closes the preflight-to-provider relink race.

Preserve direct addressed_conversation_allowed from0089; add addressed_room_allowed.
Add desktop_room_mention_targets(actor_user_id,target_conversation_id) and
 desktop_enqueue_room_addressed_message(actor_user_id,target_conversation_id,
 target_message_id,target_content,target_locale,target_mentions,
 target_reply_to_message_id,target_quoted_message).
Keep existing direct enqueue callable only for direct rooms. Closed request shapes,
server-verified code-point spans, canonical name/revision, content and own-assistant
checks apply. Reply jobs create no message_mentions span; validate same-room,
non-recalled specialist sender and target version. Reply carries no quoted text.
Quote is one same-room, non-recalled message at the exact submitted version, at
most4000 Unicode code points. No truncation or recursive expansion. Quote need not
be the reply target. No quote without a non-human target. Source text remains
limited to20000 code points. One atomic enqueue uses S2's stable fingerprint;
replay never recreates revoked work, reparses changed names or charges again.

Membership/unknown-target/stale-span failures reject the request. A valid member
app that is unsupported or unlinked gets its own dead_lettered job and visible
reason, so other targets can complete. No model spend for these failures.
Target list includes eligible own assistants plus current specialist members;
availability is available|specialist_not_linked|specialist_room_unsupported.

One group lock: lock_group_conversation → source message → job. The old
addressed-conversation advisory key is never taken for a group. Claims try the
room without waiting before locking messages. Preflight/fail/persist discover
room ID unlocked, then acquire room first. Source edit/recall already takes the
G1 room lock; audit every trigger/cascade path. Revoke only the departed actor's
jobs, removed specialist's jobs, or retired room's jobs. Blocks skip groups.
Quote/reply-target edits, recalls and deletes revoke dependent source jobs with
stable error codes; cancellation is terminal through rejoin/retry.

Non-human group inserts require a live processing job with an unexpired lease,
matching room/sender target and valid live authority; human path retains G1
writable/media checks. Completion uses sender_type assistant/assistant UUID or
specialist/app slug with immutable public identity snapshots, never another human.
Non-human output is inert. Old 0013 queue still gets zero group jobs.

Direct preflight stays `{content}`. Room preflight returns only `content`,
`quoted_content` (nullable), `invocation_kind`, target_type/specialist_id/app_id,
context_policy, and the invoking member's authenticated subject (locale and public
name included). No history, profiles, private memories, handoff, tools or artifacts.
New specialist cron claim drains only group specialist jobs; owned assistants
continue using the invoking account's bearer and monetary reservation authority.
Cron must not gain assistant spending authority. Target states remain independent.
Metadata projection exposes canonical `quoted_message` IDs/version and public
`specialist_identity`; it does not leak quoted text into unrelated projections.

## Provider and desktop

Protocol package version0.7.16 adds strict TurnRoomRequestSchema/parseTurnRoomRequest
and type for atum.turn-room/1, with existing SSE response envelope. Every object is
closed. Context capabilities are exactly empty. Provider receives only invocation,
explicit quote text and invoking subject. It must branch before normal Atum turn
normalization, never call normal chat/context loaders or write account chat/memory.
Moon entitlement key is `atum:room:<job_id>`, source atum, messageId null;
idempotent debit across retries. Moon uses a service-only room debit RPC that locks the existing installation-state row before resolving its active link and calling the existing entitlement debit in the same transaction. Atum owns publication uniqueness. A lost provider
response can regenerate on retry without a second debit; no result cache is needed.
Capture actual generateText options and prove forbidden loaders/tools/writers are
uncalled. No live user content is used for tests. No provider deployment by workers.

Desktop uses optional GroupCapabilities.addressing and optional GroupRoom.specialists
for old backend compatibility. New member/report/create controls keep the original
idempotency identity through retries. Composer offers current specialist members
and owned assistants only when addressing is enabled. Reply to a specialist clearly
states that it calls that app without sharing its previous text. Explicit Quote
for apps is a separate action and preview, removable, and never automatically set
by Reply. Any local quote reference clears on room/account/epoch changes and is
fenced with queued sends. App panel entries reuse the existing per-app hook/view.
All five locales and loading/removed/retired/unlinked/unsupported/stale states.

## Parallel MECE ownership and verification

A owns0091 membership SQL/tests only. B owns desktop DM/group renderer components
and tests only, consuming shared types. C (root) owns0092 lifecycle SQL, platform
HTTP/dispatch/protocol integration, Electron+shared client contracts, and fixtures.
A and B start after these frozen bytes. A supplies behavior, C tests assembly.
A separate protocol worker may own only the new schema/export/test/package version;
Moon worker starts only after that immutable artifact exists. No worker commits,
pushes, opens PRs, reviews, triggers CI or deploys. Root assembles once and obtains
one primary review plus at most one targeted correction review.

Acceptance: real DB authorization+all legacy suites; two-way admission/removal and
claim/persist races; quote/reply revocation; inert app output; same bytes parsed by
client and compared to authenticated HTTP; A/B distinct pairwise subjects and
mixed-target success/failure; captured provider/model input with private sentinels;
local outbox restart/removal/rejoin; rendered states; full-lineage upgrade and
exact-head hosted checks. Rollout and installation occur only after that evidence.
