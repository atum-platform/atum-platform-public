# `@atum/protocol`

`@atum/protocol` 0.12.0 re-exports specialist turn and event schemas from
[@atum-platform/specialist-protocol](../specialist-protocol/README.md) at the root and
re-exports its server helpers at `@atum/protocol/adapter`. Existing application
imports still work. This package remains UNLICENSED and includes platform
contracts and the conformance CLI. For new specialist integrations, use the
Apache-2.0 package directly.

The app-facing Bot API wire (method requests and responses, `Update`, the error
envelope, buttons, cards, chips, capabilities, the launch and link shapes and the
glyph vocabulary) lives in the Apache-2.0
[@atum-platform/app-protocol](../app-protocol/README.md). The `bot-api`,
`app-launch` and root entry points re-export those definitions as the same
objects, so existing imports are unchanged. Platform internals stay here.

`dist/` is generated and ignored. A workspace `pnpm install` runs this package's
`prepare` hook to build ESM, CJS, declarations and the conformance CLI before
consumers run. Installs with `--ignore-scripts` must explicitly run
`pnpm --filter @atum/protocol... build` first to build the specialist and app
protocol dependencies and this package in order. Import through `@atum/protocol` or its declared
subpath exports; never import repository `dist` paths. `prepack` rebuilds output
for release tarballs; consumers of those tarballs need no TypeScript compiler.

## Bot API 1.7 panel context (0.12.0)

Re-exports the public `AtumPanelContextSchema` message field and adds the private
`BotApiMatrixPanelContextSchema`, `BOT_API_MATRIX_PANEL_CONTEXT_KEY`, `PANEL_CONTEXT_PROFILE`
and `PANEL_CONTEXT_NEGOTIATION_HEADER`. The ingress and host drafts accept an optional strict
`panel_context` on text and photo messages, never on `start`. See `spec/bot-api/v1.7/README.md`
and `docs/operations/bot-api-panel-context.md`.

## Public handles: contacts batch (unreleased, version allocated by the coordinator)

Exports `PublicHandleContactsRequestSchema`, `PublicHandleContactsResponseSchema`,
`PublicHandleContactSchema` and `PUBLIC_HANDLE_CONTACTS_MAX` (50) for
`POST /api/matrix/v1/aliases/contacts`. Additive to `atum.public-handles/1`; see
`spec/public-handles/v1.1/README.md` for who can be answered and the budgets.

## Direct channel membership (0.7.80)

Exports `CompanyChannelCreate15RequestSchema`, `CompanyChannelAdd15RequestSchema`,
`CompanyChannelCommand15RequestSchema`, and `CompanyChannelCommand15ResponseSchema`.
The additive `Atum-Company-Channel-Command: 1.1` profile uses Team Space wire 1.4+
without changing frozen 1.4 invitation contracts. See
`spec/company-channel-command/v1.1/README.md` for endpoints and rollout.

## Bot API panel launch and independent panel look (0.7.79)

Protocol 0.7.79 exports `atum.app-launch/2`: a signed Bot API numeric subject,
owner-bound link-completion receipts, host embed declarations and cosmetic relay
messages. `redeemLaunch` accepts an optional `route_id`; omitting it preserves
all other redemption checks and lets the app resolve the verified signed route.
Legacy v1 launch messages remain supported. The additive optional look-pack
`panel.background` and panel-specific derived contrast values preserve existing
chat/composer tokens and omitted-panel digests.

Frozen fixtures: `spec/app-launch/v2` and `spec/look-pack/v1.1`. Generated ESM/CJS
output and declarations are rebuilt from this package's source; publishing,
downstream version pins and deployment remain coordinator-owned.

## CoS full-power contracts (S0, 0.8.2)

Owner ruling 2026-11-03 and plan at atum-app `610636a9a518` authorize full peer
native execution by default. These contracts are built-not-live; runtime and
release activation remain with the coordinator and implementation lanes.

- Native: `company-agent/1`, `company-ai/2`, `company-private-cos/2`,
  `company-funding/2.2`. Explicit /2 dispatch, peer funded slices/effects
  recovery, independent homes/leases/CAS, disclosure-only rotation and typed
  bridge receipts are exported from `src/company-agent.ts`.
- Domains: `company-agent/1.1`, `company-board/1.2`, `company-channels/1.1`,
  `company-ai/2.1`, `company-drive-files/1.3`, `company-project-brain/4.2`,
  `company-directory/1`. Authority, retained member disclosure, full board
  service commands, chats, catch-up batches, files/brain/people are exported
  from `src/company-agent-domains.ts`.
- Run `pnpm verify:cos-native-contracts`, `pnpm verify:cos-domain-contracts`,
  package typecheck/build/test. Both ESM and CJS package exports carry the new
  schemas. The package number is 0.8.2, following main #810 at 0.8.1;
  frozen predecessor constants/current capability bodies are unchanged.

See `spec/company-agent/PROFILE-ALLOWLIST-INVENTORY.md` and
`docs/session-logs/2026-11-03-cos-fp-s0.md`. These schemas do not activate a
runtime, grant, adapter, migration or paid call. Delta streaming, renewable
segments and gateway tool-policy validation are excluded.

## T5 private Chief of Staff contract (0.7.78)

Protocol 0.7.78 carries `atum.company-private-cos/1`: one company-owned,
member-private Chief of Staff per membership incarnation; lazy DM ensure and a
once-only greeting; an isolated encrypted home; a closed native Hermes
`company_private_cos` executor profile with no personal mounts, grants or
tools; and company-wallet attribution under the existing tariff and finite
caps. Membership loss denies access immediately, rejoin starts a fresh
incarnation without restoring the old home, private home and memory purge after
30 days, launch has no user export, and finance receipts remain separate.

The frozen pack and downstream P-T5/C-T5/A-T5 handoff are in
`spec/company-private-cos/v1`.

Protocol 0.7.78 also freezes additive `atum.company-private-cos/1.1` for the
HTTP 202 asynchronous ensure response. It carries schemaVersion 2 plus a stable
operation ID and never fabricates the fully bound v1 preparing response.

## Funded company leave refusal (0.7.76)

- Freeze additive `atum.company-workspace/1.11`, selected only for
  `POST /api/matrix/v1/companies/{companyId}/leave` with
  `Atum-Company-Wire: 1.11`.
- A funded last-member leave is HTTP 409
  `{error:"matrix_409",details:{reason:"company_wallet_not_empty"}}`.
  Successful leave bytes stay on the 1.1 `schemaVersion: 2` body.
- Frozen 1.1 clients and every non-leave route remain unchanged. A 1.1 client
  receives the predecessor's plain `matrix_409` for this refusal.

## Durable external Hermes scheduler (0.7.68)

- `ControllerJobsV2SnapshotSchema` carries the first nonzero execution
  generation, the `external` clock state and the current durable one-shot arm.
- `ControllerJobReconcileRequestSchema` activates/reconciles arms only under a
  current executor lease. `ControllerJobFireRequestSchema` and
  `ControllerJobFireResponseSchema` split fire claim from completion so a
  controller restart or lease handoff reuses the same arm and occurrence.
- The v1 projection-only feed and exact definition resolver remain supported.
  The existing occurrence authority still owns uniqueness, catch-up admission
  and dispatch-time budget holds.

## Managed Hermes job projection (0.7.67)

- `HermesCronJobDefinitionSchema` mirrors the definition-bearing fields of the
  adopted Hermes v0.22.5 `cron/jobs.py` record. Mutable platform scheduling
  state is separate so a claimed revision remains resolvable after an edit.
- `ControllerJobsSnapshotSchema` is the projection-only controller feed. Its
  execution generation is zero and its clock state is fixed to
  `projection_only`; this release cannot arm or fire a second scheduler.
- `ControllerJobResolveRequestSchema` and
  `ControllerJobDefinitionResponseSchema` resolve immutable definition bytes by
  job ID, revision and digest for the claimed-native-run slice.
## Team Space verified-email invitations (0.7.61)

- Freeze additive `atum.company-workspace/1.9`: generic email-invitation
  acknowledgement, no-email claim, server-only verified MAS facts, explicit
  privacy-hidden versus authoritative-absence states, fail-closed verification
  capability, and refusal of legacy bearer redemption for email-bound links.
- The 1–1.8 packs and message bytes remain unchanged. P1 may persist a private
  unsent outbox; SES delivery and feedback remain outside this package.

## Team Space bounded collections and recovery (0.7.60)

Protocol 0.7.60 exports the additive `atum.company-workspace/1.8` contract for
bounded opaque-keyset collection pages and exact-attempt lost begin-create
recovery. Frozen 1.1–1.7 messages remain byte-identical; only the new page and
recovery messages use schema 9. The frozen successor pack is
`spec/company-workspace/v1.8`, whose `base` lineage pins the unchanged 1.7 pack.

## One occurrence outcome contract (0.7.59)

- Freeze `atum.occurrence-outcome/1`, the content-free typed receipt shared by
  scheduled and follow-up sweep occurrences: stage, closed code, retryability,
  disposition, and an optional paired native job/execution identity.
- Add negotiated `atum.agent-home/1.9` occurrence commits and
  `atum.agent-sweep/2.1` settlements. Frozen `/1.8` and `/2` bytes remain valid.
- Export the compatibility decoder: new receipts win; terminal legacy records
  are conservatively projected from outcome, delivery disposition, and skip
  reason; live legacy rows decode to `null`.

Normative packs: `spec/occurrence-outcome/v1`, `spec/agent-home/v1.9`, and
`spec/agent-sweep/v2.1`.

## Awareness recall authority and assembled additions (0.7.58)

- Add the capability-negotiated `atum.awareness/2` recall authority contract.
  It keeps v1 envelopes and citations byte-identical while adding the complete
  On/Off/Forgotten control snapshot, owner/agent/audience/session run binding,
  monotonic invalidation, honest purge receipts, explicit keyword versus
  metered-embedding policy, and non-collapsible personal/company evidence
  lineage. Frozen pack: `spec/awareness/v2`.

- Add the rolling-compatible `atum.bot-api/1.1` webhook claim amendment with
  bounded `allowed_hosts` and the closed `bot_api_webhook_url_denied` error.
  This is included in the assembled 0.7.58 protocol release.
- Export the additive `atum.company-channel-rooms/1.4` contract for role-gated
  Team Space Matrix room mentions. This is included in the assembled 0.7.58
  protocol release.
- The source mirror and pinned `spec/company-board/v1.1` pack now define the
  coherent negotiated board extension: fixed priority, bounded ordered
  checklists, protected Company Drive attachments, bounded cursor search, paged
  cited activity with precise compensating Undo, and one-recipient assignment,
  mention and material-change attention work on the existing reminder/outbox
  delivery seam. The earlier claim-bound due/overdue reminder shapes remain in
  the same profile. `atum.company-board/1` is byte-frozen and unchanged.
  This is included in the assembled 0.7.58 protocol release.

## Agent source gate synchronization (0.7.57)

Protocol 0.7.57 freezes `atum.agent-source-gates/1`, the private owner/platform
sync contract for the six existing source opt-outs. A complete revisioned
snapshot defaults ON when absent; writes carry an idempotent request ID and
exact expected revision. Unknown or missing gate keys fail closed, and a stale
revision returns the frozen conflict body with the current snapshot. The pack
is `spec/agent-source-gates/v1`.

The existing `atum.agent-sources/1` and `atum.agent-sweep/2` messages and pins
are unchanged. Gate revision remains private platform authority and is not added
to either frozen runtime wire.

## Agent source registry and sweep v2 (0.7.56)

Protocol 0.7.56 freezes the private `atum.agent-sources/1` descriptor,
live-access, bounded read, cursor-binding and tagged-evidence contract. Source
IDs and kinds are open data: a trusted integration can register another source
on an existing authority/operation adapter without adding a product enum or a
per-source enable switch. Existing live grants make descriptors available by
default, existing opt-outs still win, and credentials never enter the wire.

The separately negotiated `atum.agent-sweep/2` profile retains `/1.1` normal,
warm-up, cloud/native, settlement and release behavior while carrying the
occurrence's admitted descriptor/binding snapshot and an open cursor map.
Cursor deltas settle only for admitted successful or partial reads under the
exact current binding. `atum.followup-sweep-evidence/2` carries open source IDs
and inherited provenance/policy tags; `atum.followup-sweep-result/1` remains
unchanged.

The frozen `/1` and `/1.1` packs and pins are unchanged. Their compatibility
projection still emits exactly five watermark keys and omits Drive and unknown
sources. The normative packs are `spec/agent-sources/v1` and
`spec/agent-sweep/v2`. No source weights or rotation state are introduced.

## Signed app-catalog transport authority (0.7.55)

Protocol 0.7.55 adds the backward-compatible `bot.transport_mode` field to
`atum.app-catalog/1` and `atum.app-workspace/1`. The closed values are
`legacy_turn` and `bot_api`; an older catalog with the field absent parses as
`legacy_turn`, while older clients ignore the additive field. Authenticated
desktop and phone clients read this signed field before the first Bot API reply
so a direct Bot API room uses ordinary Matrix messaging without a Start,
consent, or Connect gate. The frozen JSON contract and fixtures are in
`spec/app-catalog/v1.1`.

## Agent Team awareness / proactive Company AI (0.7.54)

Protocol 0.7.54 adds `atum.agent-chats/1.1`: current Team Space channel and
company-conversation entries carry a server-derived company label, personal
rooms retain their v1 bytes, and the bounded `sinceMs` window grows from 60 to
365 days without widening page, item, byte or rate limits. It also adds
`atum.company-ai/1.1`, the first proactive Studio Assistant mode: one
lease-fenced 20-event/8,000-character company-channel scan, 12 checks and at
most two deduped offers per company-local day, 21:00–08:00 quiet hours, and a
default-on independent company setting. A candidate is authoritatively
re-fetched as an unmentioned event, then enters the existing Company AI
queue/wallet/context/outbox/publication path. Human DMs are not scanned.

The normative packs are `spec/agent-chats/v1.1` and `spec/company-ai/v1.1`;
the frozen `/1` pins remain unchanged.

## Company controller facts v4.1 / board v1.1 (0.7.53)

Protocol 0.7.53 adds the additive `atum.company-project-brain/4.1` controller
facts frozen in `spec/company-project-brain/v4.1`: a project snapshot over the
same board vector and `cardRevisionDigest` that the v4 summary commit checks, a
trusted numeric source checkpoint with at most five-minute validity, and the
exact v2 file-grant response (protected ref, Drive origin, short-lived grant,
millisecond expiry). It also adds `atum.company-board/1.1` for claim-bound
reminder work with recipient Matrix user ids, the card time zone and explicitly
labelled company-default DND/mute facts. The frozen `/4` and `/1` packs and
every unnegotiated HTTP path remain byte-identical.

## Pet chat v1 (0.7.53)

Protocol 0.7.53 mirrors `atum.pet-chat/1`, the owner-only companion chat for a house or hatched
pet. A pet is not an assistant and has no principal, room, tools or owner-data access: the wire
carries a closed pet reference, a message id that doubles as the managed request identity, the
owner's text and a locale; it returns a short reply, one optional sprite action from the fixed
allowlist, the rolling eight-turn memory and the quiet daily count. The platform owns the persona,
the `pet` managed alias (Gemini 2.5 Flash on `google-vertex/global`), the memory row and the nap at
the 200-message-per-pet daily cap. The normative contract and fixtures are in `spec/pet-chat/v1`.

## Agent sweep warm-up v1.1 (0.7.52)

Protocol 0.7.52 adds the backward-compatible `atum.agent-sweep/1.1` runtime
profile frozen in `spec/agent-sweep/v1.1`. It carries server-derived occurrence
kind and effective due time, identifies warm-up nudges 1–4, exposes the effective
first-48-hour interval/caps and the two-release retry policy, and authorizes the
existing 1,800-second funded turn slice only for a nudge. The 1.1 pack describes
every shape the server emits or accepts for a 1.1 client: owner-event activity,
defer decisions, normal and warm-up dispatch with managed/Google/native
authorization, multi-source settlement with every outcome, and the `release`
operation that returns an unusable nudge claim before its retry bound records a
terminal `none`. The frozen `/1` profile remains accepted and receives its
unchanged response shape; it can execute normal sweeps but cannot claim a nudge.

## Company board and board-derived project brain (0.7.51)

Protocol 0.7.51 freezes `atum.company-board/1`: exactly one permission-filtered
master board per company with fixed Suggested, To do, In progress, Blocked and
Done columns. Cards retain field-level provenance and exact citations. Human and
Chief-of-Staff origins are distinct; Accept makes a suggestion binding; Undo is
an append-only compensating mutation; only an assignee or admitted owner/admin
human signal can mark Done. Due and one overdue reminder reuse the source thread
and make no model call. Projects remain filter tags, not boards or grants.

The same package unholds and freezes `atum.company-project-brain/4` as a small
generated summary over board card revisions plus cited decisions, open questions,
goal evidence and file notes. It contains no parallel commitment ledger.
Suggested cards remain proposals and never enter accepted/overdue totals; stale
or unauthorized summaries omit prose, task names and hidden counts.

The normative packs and independent Node/Python vectors are in
`spec/company-board/v1` and `spec/company-project-brain/v4`. Protocol 0.7.51 is
the next free patch after Release B's 0.7.50 Company AI/funding contracts; those
two pack pins remain byte-identical.

## Company AI Release B contracts (0.7.50)

Protocol 0.7.50 freezes `atum.company-ai/1` and `atum.company-funding/2` for
Release B's shared, visible Chief of Staff and company-paid execution. The
Company AI owner is an explicit organization branch, never a CEO or personal
assistant identity; membership work carries the combined project-reader/CoS
service roster; intake names only the canonical Matrix event; scoped evidence,
Stop and the sealed outbox retain the exact channel/thread publication fence.
The answer profile has `tools:[]`. Company-only agent/invocation envelopes and
`company_ai_publish_check` are frozen explicitly; Personal's agent-home/1.8
silent-occurrence commit cannot parse on that route.

Company funding adds owner-only PayOS top-up, a default-on revisioned policy,
and one company-ledger hold for the existing model-cost ceiling. Its gateway
grant has a closed `grantProfile: "atum.company-ai/1"` branch that cannot parse
as a personal grant. One Proton remains exactly 1,000,000 micro-Protons.
Amendment A1 assigns wallet/top-up only to 0322; 0323 owns the task-backed
company-wallet admission and reserve/check/settle branch. Compute duration is
an unpriced operational bound, not a new tariff.

Versions 0.7.48 (company avatar, PR #704) and 0.7.49 (look pack, PR #701) were
already reserved when this contract was allocated, so Release B takes the next
free patch. The normative packs and exact TypeScript/Python vectors are in
`spec/company-ai/v1` and `spec/company-funding/v2`.

`atum.company-project-brain/4` is intentionally not part of 0.7.50. Its T3
repair/board allocation remains reserved pending the master company task-board
design; frozen project-brain v1–v3 bytes are unchanged.

## Look Pack v1 (0.7.49)

Protocol 0.7.49 freezes `atum.look-pack/1`, `atum.look-gallery/1` and the
personal Matrix room account-data record `io.atum.chat.look`. It exports strict
submission/published schemas, the closed refusal vocabulary, canonical digest,
shared SVG re-serialising allowlist, contrast/derived-ink math, producer
validation and the component-scoped consumer decoder. Catalog v2's
`presentation.background_pattern` is deprecated; look artwork is pinned data,
never a client-built app-name special case.

## Company avatar mutation (0.7.48)

Protocol 0.7.48 adds the closed `atum.company-workspace/1.7` `set_avatar`
mutation. An authenticated company owner or admin submits an already-uploaded
Matrix `mxc://` URI with an idempotency request ID; the platform persists and
audits the company identity revision for manager reconciliation. Protocol
0.7.46 is allocated to Bot API and 0.7.47 to the agent-sweep branch, so the
coordinator assigned company avatar 0.7.48.

## Built-in follow-up sweeps (0.7.47)

Protocol 0.7.47 freezes `atum.agent-sweep/1`, the platform-owned background
follow-up occurrence. The platform owns due state, admission, funding, dedupe
and final publication authority; a current cloud or Mac home only wakes and
executes admitted work. The owner setting (`atum.agent-sweep-setting/1`)
defaults on for active personal assistants, and rollout truth stays separate as
`activeForOwner`, true only for policy `all` or an unexpired `owner_canary`
naming the owner. The sweep is not an agent routine, a Hermes cron job, a model
tool, or a new chat session, and it does not alter the frozen
`atum.agent-home/1.8` or `atum.controller-routines/1` wire.

Migration 0316 backfills campaign state over the existing cloud/home
publication and occurrence seams. The normative contract and fixtures are in
`spec/agent-sweep/v1`.

## Atum Bot API v1.1 (0.7.46)

Protocol 0.7.46 mirrors the assembled Telegram-compatible `atum.bot-api/1.1` contract. Import its
strict public and internal Zod schemas from `@atum/protocol/bot-api` (or the package root). The
contract covers DM text/photo Updates, the eight supported methods, pairwise numeric ids,
credentials, database-backed read authority, webhook and outbound lease/fence operations, SQL-owned
media ids, and opaque Matrix URL-button metadata. Callbacks, polling, cutover RPCs, native keyboards,
groups and signed app binding are deliberately outside v1.1. The accompanying vectors assert that
Matrix identifiers, Atum memory, context summaries and room history never enter public payloads.

The normative contract and placement ADR are in `spec/bot-api/v1`. V1 keeps client login plus
`/sync`; Application Service ingress is a later internal upgrade and does not change the public API.

## Agent hiring price correction (0.7.45)

Protocol 0.7.45 corrects the fixed third-and-later agent hire price to 60,000
Protons in the ledger's micro-Proton unit: 60,000,000,000 micro-Protons. The
whole-Proton and micro-Proton constants are derived from the same unit relation.

## Agent-home 2.5 clarified seams (0.7.42)

Protocol 0.7.42 mirrors the clarified `atum.agent-home/2.5`. The authenticated MAS bearer
authorizes preflight, move, cancel and current-home model-choice writes for its
owner and derived phone or desktop surface. Phone uses the minimal unsigned
metadata `{requestId, surface, authenticatedChannel}`. A logical retry reuses
both `requestId` and the operation idempotency key. Authentication metadata is
excluded from effect identity; changed effect fields still conflict.

Desktop keeps the complete `owner_client` signature. When present, that
signature is mandatory to verify against an active enrolled device-service
identity key belonging to the same bearer owner; unknown, revoked, foreign,
bad and expired signatures are refused. A future owner-key binding for
bearer-only phone writes is recorded as a deferred safeguard rather than a new
registration lifecycle in this slice.

Cloud placement starts `selectedGeneration` at the exact committed HomeStore
generation. A drain checkpoint names that value as its parent, and its committed
generation is both portable lineage and move-commit selection. Catalogs bind to
`N/null` outside a move; only the target publishes `N+1/moveId` during the move.
Freshness is checked at admission, not again as a long-move timeout. The
participant clears the preflight-disclosed conversation override count before
commit, but sends no non-contract `clearConversationOverrides` commit field.

## Agent placement and Mac connection application (0.7.40)

Protocol 0.7.40 mirrors `atum.agent-home/2.4`. Phone and desktop read the
same narrow owner-bound placement, capability, current-home reachability,
eligible named devices, signed preflight/request/cancel envelopes and monotonic
progress. Manual forced moves from an unreachable Mac require the disclosed
checkpoint-loss code and explicit acceptance; D1 automatic takeover is
unchanged.

Cloud archive export/conversion/import and their signed receipts preserve
checkpoint-selected placement lineage across the trusted controller boundary
without exposing workload keys. The exact-Mac catalog is Mac-signed and
contains only opaque connection references, closed provider labels, models,
efforts, freshness and platform-assigned revisions.

The persisted preference remains the existing `atum.model-choice/1.3`
destination record for older clients, but 2.4's signed
`owner.home.model-choice.write` takes precedence for the current-home default
and carries the opaque connection reference. Cloud uses
`conn_atummanaged000001` and the existing managed-catalog served offers. For
a Mac home, every pending or unavailable projection
holds turns and forbids a paid-Atum billing-source change. Application is
next-turn-boundary only and is fenced by current home/move, exact stored choice,
choice revision and catalog revision. A committed move clears legacy room model
overrides so the home default governs.

The phone does not supply a feature-inventory revision; the platform computes
and rechecks it. Catalog revisions advance only on connection/model content
changes, not on a null→move binding republish, and Mac timestamps are clamped
to platform time. Archive conformance compares complete lineage and signed
import receipts for cloud→Mac and Mac→cloud.

## Agent-home unledgered publication (0.7.39)

Protocol 0.7.39 adds the `atum.agent-home/2.3` mirror. The current home may
enqueue one signed, fenced Matrix event without an invocation or occurrence ID
for the closed notice, routine-result, group-notice, task-event and task-file
kinds. The home/kind/client-key scope supplies exact replay identity; payloads
remain bounded to 128 KiB decoded JSON and flow through the existing outbox.
Only an older-epoch refused/no-event row releases that identity for a new
outbox; published and every other state retain it permanently. Replay-admission
refusal persists no row.

## Team Space A1/A2 reads (0.7.38)

Protocol 0.7.38 adds the `atum.company-workspace/1.6` mirror. Its schema-7
public browse summary carries `channelGeneration`, and its caller-scoped company
invitation directory carries only invitation ID, company ID/display name, role,
and expiry. The 1.1–1.5 schemas remain unchanged.

Private Atum platform schemas, specialist protocol re-exports, and the
`atum-conformance` black-box CLI. The package supports ESM imports and
CommonJS `require()` on Node 20.9+.

## Build and consume

`npm` git dependencies install the repository root package and do not support
selecting `packages/protocol` from a workspace repository. Therefore a direct
dependency such as `git+https://github.com/example-owner/atum.git#...` cannot safely
name this subpackage. The supported git-source flow is to pack the subpackage
at the desired Atum revision, then install that tarball in the Next.js repo:

```bash
# In an Atum checkout at the desired commit/ref:
corepack pnpm install --frozen-lockfile
corepack pnpm --filter @atum-platform/specialist-protocol pack --pack-destination /tmp
corepack pnpm --filter @atum-platform/app-protocol pack --pack-destination /tmp
corepack pnpm --filter @atum/protocol pack --pack-destination /tmp

# In a private npm consumer, install all three archives from that revision together.
npm install /tmp/atum-platform-specialist-protocol-0.1.0.tgz /tmp/atum-platform-app-protocol-0.5.0.tgz /tmp/atum-protocol-0.12.0.tgz
```

Use `pnpm pack` so both workspace dependencies resolve to exact versions.
Use the filenames printed by the pack commands if the versions change.
Once the registry serves both matching public packages, private consumers can
install the private archive alone. Keep the private archive in the team's
private distribution channel.

Moon and Andy must pin the WS-1A tarball by the SHA-256 recorded in its handoff;
they must not resolve an undeclared registry tag. The tarball includes
`conformance/action-canonicalization.json`. Provider implementations must match
its canonical bytes and digests before consuming action proposals or producing
receipts; `python3 conformance/verify.py` is the independent reference check.

## Adapter kit

Import server-only route helpers from `@atum/protocol/adapter`. The package root
stays browser-safe for schemas and SSE parsing used by the Atum shell:

```ts
import {
  AtumSseWriter,
  ATUM_SSE_HEADERS,
  hasAtumProtocolVersion,
  isAuthorizedAtumRequest,
  parseTurnRequest,
  turnRequestErrorResponse,
} from "@atum/protocol/adapter";

export async function POST(request: Request) {
  if (!isAuthorizedAtumRequest(request, process.env.ATUM_PLATFORM_TOKEN)) {
    return Response.json({ error: "unauthorized" }, { status: 401 });
  }
  if (!hasAtumProtocolVersion(request)) {
    return Response.json({ error: "unsupported_protocol_version" }, { status: 426 });
  }
  const parsed = await parseTurnRequest(request);
  if (!parsed.success) return turnRequestErrorResponse(parsed.error);

  const stream = new ReadableStream<Uint8Array>({
    async start(controller) {
      const sse = new AtumSseWriter(controller);
      sse.typing();
      sse.delta({ text: "Xin chào" });
      sse.messageComplete({ message_id: parsed.data.turn_id, text: "Xin chào" });
      controller.close();
    },
  });
  return new Response(stream, { headers: ATUM_SSE_HEADERS });
}
```

Bearer comparison hashes both inputs to fixed length before Node's
`timingSafeEqual`. The kit also exports protocol-version/HTTP-error helpers,
typed SSE methods for all implemented adapter events, and intake
status/submission schemas.

## Conformance

After installing the tarball or local package:

```bash
ATUM_CONFORMANCE_BASE_URL=http://localhost:3002 \
  ATUM_CONFORMANCE_TOKEN="$MOON_PLATFORM_TO_APP_TOKEN" \
  ATUM_CONFORMANCE_USER_ID=<platform-user-uuid> \
  ATUM_CONFORMANCE_INTAKE_FIELDS='["preferred_name","dob","birth_time","birth_city","gender"]' \
  npx atum-conformance --safe
```

Use the app-specific platform-to-app token. Safe mode is the default and never
sends a valid Turn. It proves auth/version checks precede body parsing, validates
malformed JSON and field errors, requires private versioned JSON responses, and
can compare cold-start intake fields with the shell manifest. `--full` adds one
valid Turn plus an identical replay. It validates SSE terminal ordering,
canonical delta text, and a stable terminal response for the repeated
`turn_id`. Any failed check produces exit code 1; invalid CLI configuration
produces exit code 2.

Providers that implement only the direct-chat `atum.turn-memory/2` profile do
not expose specialist-v1 intake or artifact routes. Probe that profile without
calling non-applicable endpoints:

```bash
ATUM_CONFORMANCE_BASE_URL=http://localhost:3002 \
  ATUM_CONFORMANCE_TOKEN="$TURN_MEMORY_PLATFORM_TO_APP_TOKEN" \
  npx atum-conformance --safe --profile turn-memory/2
```

The safe profile checks wrong-token rejection, missing and wrong transport
versions, structured field errors and malformed JSON only on `/api/atum/turn`.
Its `--full` mode adds one valid guest-authority SSE turn and does not replay it.

The normative integration requirements live in
[`docs/SPECIALIST_INTEGRATION_CONTRACT.md`](../../docs/SPECIALIST_INTEGRATION_CONTRACT.md).

## Capability negotiation

Protocol 0.3 adds an optional, independently versioned capability envelope to
the Turn context. The platform derives it from the deployed shell surface and
intersects that set with the specialist declaration; browsers do not submit
capability claims. Unknown well-formed names are preserved for additive
evolution, while side events such as `artifact`, `progress`, and
`action.request` are accepted only when their mapped capability was negotiated.

## Consent-scoped context

Protocol 0.4 adds `context.shared_memory` and `context.handoff` to the Turn
envelope. Atum composes these server-side from active, versioned grants while
holding the durable dispatch lease. Entries are capped, provenance-attributed,
and sensitivity-filtered; specialists consume them as ephemeral Turn context
and must not persist copies. An accepted introduction supplies only the
specialist-authored handoff summary—never a raw transcript.

## Constrained artifact embedding

Protocol 0.5 adds the `panel.embed` capability and an optional artifact
descriptor containing a specialist-hosted `url`, `kind`, and `expires_at`.
It does not grant specialists a browser. The platform validates the URL against
the configured specialist origin and dedicated embed route, then renders it in
a sandboxed host-owned panel. Specialists should issue short-lived, user-bound
URLs and always retain the ordinary artifact `url` as a fallback.

New adapters use generic embed kinds: `interactive_view`, `document`, `image`,
or `file`. During protocol-v0 rollout the parser still accepts Moon's legacy
`chart` and `reading` wire values and normalizes them to `interactive_view`;
consumers never need domain-specific rendering branches.

Protocol 0.5 also exports strict `ArtifactListingResponseSchema` (bounded to
100 items), `ArtifactResponseSchema` for exact by-ID reads, and URL-free
`ResourceRefSchema` / `ResourceRefsSchema` (bounded to 16 per canonical reply).
The host stores references rather than signed URLs and resolves the exact ID
through an authenticated user-scoped route when Viewer needs fresh metadata.
An artifact event and its persisted reference may include the strict optional
`presentation: { "intent": "open" }` field. It is a URL-free advisory request
for the exact foreground Turn. The enclosing `ResourceRef` is the complete,
typed target: no URL, route, app id, or separate target selector is accepted.
For a stable target tab, `open` also means focus the already-open tab instead of
creating a duplicate. Atum retains foreground, focus, navigation, replay, and
account-scope authority. Additional `focus`, `update`, `close`, and `navigate`
verbs remain unrepresentable until an implemented transport and host consumer
can enforce them; providers must not encode them as extra fields or URLs.
While legacy text inference remains as a compatibility fallback, it must never
override an absent typed intent for a negated request, including Vietnamese
forms such as `không cần mở`. Typed provider intent is authoritative whenever
present; the fallback can only preserve behavior for older providers.
All artifact, embed, and Turn-attachment URLs are limited to HTTP(S), reject
embedded username/password credentials, and are bounded to 4096 characters.

Protocol package 0.6 adds the typed presentation field and generic embed-kind
normalization. It keeps transport header version `0` and accepts protocol-0.5
Moon wire payloads; the package bump prevents a changed generated contract from
being distributed under the existing `0.5.0` artifact version.

Protocol package 0.7 publishes the conversation-provider creation contract
without enabling a production route. It adds strict, URL-free schemas for an
authenticated app event that requests one Atum-owned anonymous conversation
between exactly two mapped Atum users. The request carries an app-scoped
idempotency key, stable external reference, versioned platform policy, and a
minimal event-time metadata envelope; it cannot carry app-local identities,
display copy, matching scores, dossiers, URLs, or initial messages. Response,
stable error, and server-produced audit schemas make replay and conflict
behavior testable before Nhân Duyên implementation begins. The pure
`serializeConversationCreationFingerprintInput` helper pins the semantic bytes
used for SHA-256 replay detection across implementations. Transport header
version remains `0`.

Protocol package 0.7.1 publishes the dormant generic action-provider contract.
It adds bounded, plain-text action proposals; pinned-version execution requests;
task-scoped approval envelopes; stable errors; exact-resource receipts; audit
evidence; and deterministic semantic fingerprint serialization. The existing
`action.request` event remains rollout-compatible, while new providers validate
its data with `ActionProposalSchema`. Machine `params` are never presentation
data. Transport header version remains `0`, and production capability negotiation
stays disabled until the host renderer, routes, and allocated durable schema land.

Protocol package 0.7.2 is strictly additive. It retains every 0.7.1 provider
schema and conformance vector and adds the `atum.audience-one/1` pairing,
heartbeat, fenced claim/renew/progress/settle, and owner-revocation DTOs. These
schemas deliberately exclude owner, installation, proposal, app, and receipt
authority from request JSON wherever the authenticated session, bearer, path,
or lease supplies it. Device resource references remain URL-free.

Protocol package 0.7.3 adds the stable, non-retryable
`participant_not_authorized` conversation-provider error. Atum returns it when
the authenticated app lacks independently established standing with either
requested participant; the error deliberately does not identify a user or
distinguish a nonexistent UUID from a real-but-unrelated UUID.

Protocol package 0.7.4 adds the S1a host/local-filesystem seam without changing
transport header version `0`. Native code and the web shell exchange only
strict `host.fs.*` messages with native-issued opaque handles; local paths are
not representable on that wire. The package exports separate app/host workspace
tool categories and derives `local_files` only from the host pairing snapshot,
discarding app attempts to claim it. `AppIframeBridgeMessageSchema` is a closed
union of exact per-type payloads with no filesystem-derived free text, making
paths and host handles unrepresentable. Host-FS and iframe frames use one
canonical encoding: NFC Unicode, sorted keys, no whitespace, and safe integers
in fixed decimal form. Parsers reject BOMs, duplicate keys, and every alternate
byte representation. The tri-language fixture pack and byte-exact seam live in
`spec/audience-one/v3`.

Protocol package 0.7.5 adds the S1b agent-session and approval-surface seams. Version 0.7.6 adds the
additive `atum.turn-memory/1` S1c seam: pairwise subject/installation identity, a privacy-equivalent
provider memory envelope, and separate host-only decision truth. Protocol-v0 callers remain valid.
It freezes strict propose/report/settle envelopes, signed grant canonical bytes
and domain separation, report-specific refusal accounting, and the canonical
local approval request/response contract. Bounded human text counts Unicode
scalar values consistently with Postgres `char_length`; commands and canonical
payloads remain UTF-8-byte bounded. Receipt effects stay open JSON objects but
are rejected above depth 32 or 8,192 canonical bytes. Approved-but-unsigned
grants remain observable lifecycle state only: execution consumers require the
signature triple, and signed payload objects must match their canonical string.
Existing exports remain additive.

Protocol package 0.7.7 adds the S1d session-attach seam without changing the
frozen v4/v5 agent-session/approval bytes or the v6 turn-memory pack. It defines strict claim polling,
heartbeat, owner-request delivery, attach-profile refusal, and raised-error
schemas. Pending requests carry complete bounded owner-authored UTF-8 text;
recalled requests are text-free tombstones. Request sequences are unique,
ascending PostgreSQL integers and delivery arrays are capped at 20. A claim key
is a fresh random opaque value per companion process and may be reused only by
retries in that process. The v7 pack pins v6 as its predecessor, separately
cross-pins the reused v4 grant/state/error vocabulary, and carries real
Vietnamese bytes through TypeScript, Python, and Swift.

Protocol package 0.7.8 adds the S1e exact-byte grant-delivery seam. Executable
authority now travels under 'atum.agent-grant-delivery/1' as unpadded base64url
of the exact PostgreSQL-authored UTF-8 bytes signed under the unchanged
'atum.agent-grant.v1\0' domain. Consumers verify those bytes before strict JSON
scanning, preserve non-NFC command/path text, reject ambiguous JSON, and bind
the parsed grant ID to the outer envelope. Proposal replay responses may report
any durable grant state; ordinary session acknowledgements remain lifecycle
metadata rather than executable authority.

Protocol package 0.7.9 adds the S1f memory-origin seam. Owner-memory provenance now accepts either
the legacy three-field shape or a complete server-derived app-origin triple. Frozen
`atum.approval-surface/1` remains unchanged; successor `atum.approval-surface/2` context sources may
carry the live registry display name while preserving a distinct unknown-app state when the name is
absent. Names reject control/format characters and whitespace-only text, and app IDs reject nil UUIDs.
The v9 pack pins v8, cross-pins the reused device and approval contracts, freezes
the four Vietnamese/English origin treatments, and validates canonical real bytes in TypeScript,
Python, and Swift. These fields disclose context available to the turn; they do not attribute the
displayed command to an app.

Protocol package 0.7.10 adds the S1g exact current-host status seam. The strict
`atum.host-status/1` page-world profile contains only an empty query, a correlated response, and a
pushed change. Pairing and availability describe the native companion serving that exact main-frame
bridge; they never come from an account-scoped device roster or filesystem probe. The revision is a
v3-shaped opaque token and is never ordered. Frames are capped at 1 KiB and reject paths, handles,
display names, installation UUIDs, timestamps, free text, extra keys, invalid pairing/availability,
and all app-iframe crossings. The v10 pack pins v9 as predecessor and cross-pins v3's reused wire
rules; its TypeScript, Python, and Swift validators and seams carry the same four canonical frames,
including paired+online. The transport freezes `atum.host-status.request:` and
`atum.host-status.response:` while retaining trusted-main-frame, same-origin,
dedicated-content-world, and per-launch-nonce fences. Native implementations read only
companion-owned pairing state, without user-data enumeration or TCC-gated access.

Protocol package 0.7.11 freezes `atum.app-lifecycle/1`, the verify-before-parse
Ed25519 envelope for Atum-to-app lifecycle delivery. The signed bytes bind the
issuer, audience, operation, app/version, key, time window, and complete
`claim.redeemed` event; the outer wire is routing metadata only. The first
consumer uses the exact `ps_` pairwise subject contract from `atum.claims/1`.

Protocol package 0.7.12 adds `atum.app-lifecycle/2` alongside the immutable v1
profile. The distinct v2 signing domain carries a closed discriminated union of
`claim.redeemed` and `link.unlinked`; both events require a monotonic
`link_epoch` so delayed delivery cannot undo a newer relink. Unlink preserves
the pairwise subject, installation, and app-owned data, fixes
`data_disposition` to `app_retains`, and never exposes the per-epoch database
`link_id`. Claim revocation remains a separate pending-invitation operation.

Protocol package 0.7.13 adds `atum.app-launch/1`, the desktop-mediated app
session bootstrap, and `atum.remote-app-manifest/1`, the server-authored app
manifest the desktop consumes. Launch is an Ed25519 envelope on the same
verify-before-parse wire as lifecycle, under its own signing domain and key
ring. Only an opaque single-use code ever enters a URL; the app redeems it
server-to-server and receives the envelope, which binds issuer, audience,
app/version, a manifest `route_id`, the pairwise subject and installation, a
`linked` link epoch or a `shadow` just-in-time subject, and a 60-second window.
The manifest declares `launch.path` and per-route `session` and carries no
origin. Contract pack: `spec/app-launch/v1`.

Protocol package 0.7.15 adds the strict `atum.turn-room/1` provider envelope
for addressed group turns. It contains only the authenticated invoking subject,
the invocation, an explicit nullable quote, and an addressed-only room context
with an exactly empty capability set; history, attachments, memory, and handoff
data are unrepresentable.

Protocol 0.7.16 requires the current link epoch in the room-only subject. Providers must fence the installation, pairwise subject, and epoch atomically with any debit; an old invocation cannot move into a newly linked app account.

Protocol 0.7.17 adds the strict, separately negotiated `atum.turn-advisory/1`
envelope. It carries the owner-linked subject and epoch, one durable round slot,
the current audience revision and advisor target, and at most 80 attributed
meeting messages with a matching watermark. It includes explicit revisions and
recall/supersession invalidations. It contains no private-memory, profile,
attachment, or shared-memory blob: each provider loads only its own authorized
private context. Capabilities use the existing negotiated panel/action
vocabulary; their presence does not bypass existing action-owner approval.


## Shared groups (`atum.turn-room/2`)

Version 0.7.18 adds `TurnSharedGroupRequestSchema`. Its strict envelope keeps the
existing authenticated installation, link epoch, invocation and explicit quote.
`context.room.policy` is `shared_group`; `history` contains at most 12 attributed
messages, a watermark naming the last message, and a truncation flag. The complete
serialized history is limited to 6,000 Unicode code points. Message identities
must be distinct and versions positive. The provider sees group-specific speaker
pseudonyms and display names, not other members' account identifiers.

The capability list is exactly empty. Private memory, files, tools and actions
are not permitted by this profile. Providers must choose their real core's shared
context preset before any private context loader runs. Authenticate and parse the
profile before invoking the existing lifecycle/debit path.

Room v1 remains closed and addressed-only. Advertise v2 in the existing app
registry only after deploying a compatible provider and validating its shared
path. Shipping this schema does not change registry capabilities or enable group
execution. Atum keeps canonical history, addressing, publication and billing in
the existing room and invocation infrastructure.

## Managed-model authority (`atum.model-choice/1.1`)

Protocol 0.7.26 adds the H-M provider schemas beside immutable
`atum.model-choice/1`: the server-owned per-agent offer/choice snapshot, CAS and
request-replay write, managed grant, closed errors, and the policy-map schemas.
The policy digest covers the complete curated map rather than the selected alias,
so an idle turn-boundary model switch can retain one conversation identity while
the selected row supplies its input and output budgets. Token/secret-shaped field
names, arbitrary endpoints and cloud subscription credentials remain forbidden.

## Guest and linked direct authority (`atum.turn-memory/2`)

Protocol 0.7.30 assembles the default-dark `atum.turn-memory/2` direct profile. It
preserves every v1 byte and adds a discriminated `subject.authority`: `guest`
for a guest subject with no link epoch, or `linked` with `link_epoch >= 1`.
Registration/catalog typing advertises `guest_enabled` only with the v2 direct
profile; omitted legacy fields remain linked-only v1. Platform-only guest
consent timestamps and revalidation state never enter provider request bytes.

## Primary assistant placeholder

Protocol 0.7.29 advances the assistant-name rule data to v6. `Atum Bot` (and forms with the same
`assistantNameKey`, such as `Atum-Bot`) joins `Atum` as a primary-only name. The `atum` prefix remains
reserved for every non-primary assistant and for longer first-party-looking names. Platform migration
0261 applies the server rule and uses `Atum Bot` only when it creates a new primary; it never renames an
existing assistant.

## App onboarding (`atum.claims/2.1`, `atum.app-bots/1.2`)

Protocol 0.7.28 adds the durable first-value request, Matrix event metadata and
bot-send receipt schemas for the Moon/Andy onboarding seam. A client recognizes
the event only from `com.atum.app_onboarding`, in the canonical room, from the
published app-bot user. The provider receives its pairwise subject and returns content only. The leased
Atum app-bot host owns publication and its durable receipt; no fabricated person
message crosses the boundary.

Protocol 0.7.27 adds the contract-only Moon/Andy onboarding seam. It preserves
the desktop IPv4 loopback return and adds the exact iOS associated-domain return,
strict legacy and guarded-auto confirm bodies, the five consent locales, and the
closed onboarding transition table. Callback arrival and status polling have no
transition to a grant; guarded auto-confirm carries chat-disclosure and provider
exact-pair provenance, which the platform must re-read as server-owned evidence.
The app-launch schemas and wire are unchanged.

## Cloud-controlled roster presentation (0.7.31)

`atum.app-catalog/1` descriptors gain an optional closed `roster_state`
(`available | coming_soon`) and `atum.official-accounts/1` account rows gain
optional `roster_default`, `roster_order` and `roster_state`. They are
presentation only: `roster_default`/`roster_order` are effective owner-scoped
placement values, `availability` remains executable availability, and a
`coming_soon` row grants no bot, room, launch route, scope, consent or link
operation. Older producers omit the fields and older parsers strip them; absent
`roster_state` is the legacy/available presentation. Identity, verification,
tier, role, handle, link and launch bytes are unchanged. A person's Matrix
account-data hide/show and `m.favourite` pin remain authoritative over server
defaults.

## Silent routine delivery (`atum.agent-home/1.8`, 0.7.32)

Routine occurrences may commit a useful answered run without posting a Matrix
event by using the strict occurrence-only commit variant with
`delivery: "silent"` and no `outbox`. The delivered commit variants are
unchanged and still require an outbox. Silent completion remains an `answered`
outcome for accounting, advances the durable home pointer in the same atomic
transaction, finishes the queue item, and leaves no recoverable outbox row.
Controllers must negotiate the exact `atum.agent-home/1.8` profile before
sending the new variant; older controllers continue using their existing
delivered request unchanged.

## Team Space contracts (`atum.company-workspace/1.2`–`1.5`, 0.7.33)

Adds the company-workspace 1.2–1.5 schemas and reference decisions:
- invitations and invite links;
- admin and owner transfer;
- public and private channels with admission epochs;
- company conversations;
- the `Atum-Company-Wire` header.

Also adds the successor contracts `atum.company-channel-rooms/1.1`–`1.2` and
`atum.company-drive-files/1.2`. All additions are additive: older wires and
parsers are unchanged.

## Persistent cloud computer contracts (0.7.34)

Protocol 0.7.34 mirrors the Phase 1 contract chain: `atum.device-service/3`,
`atum.cloud-execution/2`, and `atum.agent-home/2`. Device-service advances to 3
because the historical public-cloud migration tranche already reserved v2.
The new schemas cover Linux/cloud workload-identity enrollment, capability and
browser negotiation, exact presence and durable-job states, signed command IDs,
attachment/runtime epochs, read-only watch, revisioned exclusive takeover,
long-lived sandboxed computers, idle stop/wake, Debian-main staged installation,
tmpfs-only secret placement, the encrypted retained-browser-session exception,
mounted working homes, immutable sealed generations selected by the one placement
record and its placement revision, rollback floors, import-once migration,
deletion erasure, and restore without retained browser sessions.

The reference decision helpers validate replay/owner/computer binding, watch
versus control authority, and import-once outcomes. An ambiguous effect remains
`uncertain`; no helper turns it into success or authorizes a blind replay.

## Portable agent-home placement (0.7.35)

Protocol 0.7.35 adds the `atum.agent-home/2.1` mirror without changing the
frozen v2 schemas. It defines the one platform-owned placement record, cloud or
exact-Mac locations, short executor leases, manual/automatic/sleep moves,
portable checkpoint manifests and consistency gates, authenticated readiness,
durable pending-work facts, per-agent policy, effect fencing, the serialized
Matrix relay/outbox, returning-home quarantine, reviewed conflict import and
erase tombstones for offline homes.

Reference decisions cover authority admission, move arbitration, slow failover,
checkpoint commit, durable pending work and restore-after-erase. Platform time
decides failover eligibility; local clock values and visible reply state do not.

## Browser import and retained-session restore (0.7.36)

Protocol 0.7.36 mirrors `atum.cloud-execution/2.1` and
`atum.agent-home/2.2`. HPKE base mode provides confidentiality with info
`atum.browser-import/v1`; AAD is RFC 8785 JCS UTF-8 for `authenticatedData`.
The owner device's presence-gated device-service/3 approval key signs that AAD
plus the canonical admission and ciphertext digests. The owner's Mac reads the
recipient key through owner authentication, verifies the controller signature
against its device-service enrollment pins and recomputes
`base64url(sha256(raw hpkePublicKey))`. Admission refuses
invalid, unknown or revoked signers, record mismatch, replay, removal,
revocation, stale epochs and timestamps more than 30 seconds in the future.

The encrypted payload contains at most 20,000 cookies with opaque values no
larger than 4,096 UTF-8 bytes and an empty `origins` array; ciphertext is capped
at 128 MiB. Chrome domains may have a leading dot, while localhost and IP
literals are rejected. Sites are PSL registrable domains using exact pin
`tldts@7.4.19` (MIT); public suffixes reject. `sitesDigest` is base64url SHA-256
of RFC 8785 JCS sorted `{site,decision}` rows. The controller recomputes it plus
site/skipped counts after decryption before deriving the only cookie-filter
input. The bundle and encrypted site-list plaintext are JCS JSON in UTF-8. The
default recipient is exactly the primary agent.

Erase commits its tombstone before sweeping, and pending-offline erase refuses
both import and restore. Signed acknowledgements bind exact erasure/removal
identity, epoch/digest, verified device/key identity and per-device sequence
floors; a removal completes only after all pending devices acknowledge. Removal
uses server admission time and the load path rechecks `{site,removedAt}`;
fresh signed consent admitted after removal re-allows that site. The transfer
machine can revoke while loading. Signed acknowledgements clear only pending scopes, and
`browser.erase` is required before storage erase completes. Restore filters
durable removed-site tombstones, preserves the idle clock, and emits browser
state only as `browser.restore.record`; the inherited v2 `restore.record`
fixture is compatibility-only. Portable home checkpoints still exclude browser
profiles and use the separate retained-session store.

The controller is trusted because it runs the computer. “Ciphertext only” is a
claim about relays and the database, not the controller that decrypts and loads
the browser state.

## Cloud assistants in group chats (0.7.37)

Protocol 0.7.37 adds the `atum.cloud-group/1` mirror (`src/cloud-group.ts`) without
changing any frozen schema. It defines the platform gate's three request/response pairs
(`group.claim.*`, `group.fence.*`, `group.publish.*`), the `full` / `reply_only` capability
profile of a group turn, the add-person warning flag and the `group_turn` state machine.

Reference decisions: `deriveGroupProfile` (profile from live membership),
`decideGroupClaim` (silent admission: owner sender, mention or reply, no agent sender,
no encrypted room, one invocation per trigger event), `decideGroupFence` (asked before every
authority-bearing effect of a full run, by a delegated child as well as the run itself; a join
since claim advances the platform's monotonic audience epoch and halts the turn at that
boundary, and a fence that cannot prove its membership facts are at or after the room's stream
position when it was called halts `membership_lagging` / `membership_unknown` and reruns
reply_only; the claim and the publish gate apply the same `groupFreshness` rule to the
`freshness` evidence they decide on, so unproven freshness is a `reply_only` claim and a
withheld full run), `invocationProfileAfterFence` (a rerun halt moves the invocation, so a downgrade
halts the parent and every child), `startGroupChildRun` / `guardGroupEffect` (a child inherits
the parent's invocation and has no shortcut around the fence), `decideGroupPublish` (a full run is
withheld and the invocation moved to reply_only when the invocation is tainted by any join or
invite, even one that already left, or the audience is not known to be complete),
`replayGroupDecision` over a `GroupDecisionStore` (an identical retry returns the same
stored decision; every stored decision is an atomic insert-if-absent keyed by the request, the
first writer wins and a concurrent loser returns the winner's: a unique key with `ON CONFLICT
DO NOTHING` plus a read),
`settleGroupTurn` (the owner pays for what was consumed, once per request id) and
`evaluateGroupDisclosure` (the one-line warning). The test runs every pack fixture and sweeps
of the whole fact space through them. An encrypted room stays refused; an owner-only
end-to-end encrypted assistant room would need a successor contract.

## Generic app Start chat (0.7.38)

Protocol 0.7.38 adds the `atum.canonical-room/1.1` Start-chat mirror
(`src/canonical-room.ts`) without changing the frozen v1 owner-read schemas.
Native clients post strict `{requestId, appVersion?, roomId?}` to the app-slug
route. The response is exactly `ready` with the canonical room and bot user,
`create` with the bot user, or `unavailable` with one of three closed reasons.
On a no-candidate call, `ready` is an unproven canonical lookup rather than a
fresh room proof.

The request cannot carry an owner, app id, bot identity, installation, subject,
disclosure, link, credential, or turn authority. A room proof is point-in-time
current Synapse state: owner-created and joined, invite/knock join rule,
plaintext, non-space, untombstoned, and exactly owner plus bot as joined or
invited members. The proof does not interpret room-v12 `additional_creators` or
power levels and guarantees no state after that read. Insert-if-absent
arbitration selects one winner across devices.
For a different candidate, a verified live canonical room wins without checking
the candidate; an invalid canonical plus verified candidate is replaced by an
exact compare-and-swap and old-to-new record. A client that finds the stored
room dead must propose a new plain DM candidate; a no-candidate call cannot
repair it. Commit rechecks current
app/version/bot availability. Request/replacement replay evidence expires after
30 days. Opening a chat accepts no disclosure, links no account, and authorizes
no turn.

Company policy's additive `Atum-Company-Policy: 1.1` profile over company wire
1.3 exposes `publicChannelMembership` and `privateChannelMembership` on the
existing administration read and policy-update endpoints. Each is `members`
(default) or `admins`. Contract and fixtures live in
`spec/company-policy/v1.1/`. Direct channel-command 1.1 request bytes are unchanged.

Company direct add (`atum.company-workspace/1.12`, SQL 0409): `CompanyMemberAdd112RequestSchema` and
`CompanyMemberAdd112ResponseSchema` (outcome `added`, `already_member`, `invited`, `not_allowed`, `roster_full`,
`unknown_user`), `CompanyMemberAddReadiness112ResponseSchema`, the install-level `CompanyInviteCapabilities3Schema`
(`Atum-Company-Invites: 3`) and the `directMemberAdd` setting in `CompanyPolicy3Schema` (`Atum-Company-Policy: 1.3`).
Fixtures: `spec/company-direct-add/v1/`, `spec/company-invites/v3/`, `spec/company-policy/v1.3/`. Earlier profiles are unchanged.

## Company Store contracts (0.8.3)

Exports `atum.company-store/1` for company catalog, purchases, entitlements,
receipts and agent hiring. This release follows S0 0.8.2; those S0 packs retain
their 0.8.2 release metadata. Migration 0420 remains Store's payer authority.
Built-not-live; runtime activation and rollout remain coordinator-owned.
Release metadata/pins: `node spec/company-store/author-release.mjs --check`.
