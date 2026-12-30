# Team Space authority, Wave 2

Use the [Wave 1 native bearer boundary](README.md) with the Shell base URL and
`Atum-Company-Wire: 1.13`. These endpoints return `schemaVersion: 1`,
`Cache-Control: no-store` and a JSON envelope. Routes below are relative to
`/api/matrix/v1`. `C` denotes `/companies/{companyId}` and `H` denotes
`C/channels/{channelId}`.

## Capability negotiation

`GET /team-space/capabilities` returns four booleans. The corresponding
response headers are `1` when available and `0` otherwise.

| JSON field | Header |
| --- | --- |
| `messageSearch` | `Atum-Team-Space-Message-Search` |
| `fileSearch` | `Atum-Team-Space-File-Search` |
| `scheduledPosts` | `Atum-Team-Space-Scheduled-Posts` |
| `channelModeration` | `Atum-Team-Space-Channel-Moderation` |

An unsupported wire returns 404. A known wire with a disabled dependent
feature returns 503. The advertised capability describes the installed
server, and individual operations still apply the caller's authority.
Moderation also requires a completed schema 6 reconciliation by the current
room-manager assignment. A new assignment has to provide its own receipt.

## Discovery

| Request | Response |
| --- | --- |
| `POST C/search` with `{query, timeZone?, limit?, cursor?}` | `{schemaVersion, items, nextCursor, partial}`, with `{targetId, kind, displayName, roomId, eventId, sender, sentAtMs, body}` per message. `kind` is `channel`, `dm` or `group_dm`. |
| `GET C/files/search?q=…&limit=…&cursor=…` | `{schemaVersion, items, nextCursor}`, with `{file, viewerAdmissionEpoch, audienceGeneration}` for v2 or `{file, roomId, eventId}` for v1. |

Message search requires `X-Atum-Matrix-Authorization: Bearer <matrix-token>`
for the same user as the domain bearer. For a combined grant, pass the same
value in both headers. Shell checks native `whoami`, current company/channel
or conversation admission, and current Matrix join. Encrypted rooms are
excluded, including plaintext from before encryption was enabled. Joined
archived channels retain history. Search uses bounded pages over Synapse's
retained event metadata, native visibility filtering and latest applicable
edits. Each original message has one result at its original timestamp.
Redacted messages and superseded text are excluded. This path also handles
ordinary words because the stock text index can match a superseded original
or an edit's fallback text.

- `from:` accepts a member reference, a Matrix user ID, or a handle with an
  optional `@`. `in:` accepts a target UUID, Matrix room ID, a channel display
  name or its hyphenated form, or a direct-message peer handle. Quote display
  names with spaces. Use the target UUID for group DMs.
- `before:` excludes the named calendar day. `after:` starts on the following
  calendar day. `on:` covers the named day. Use `YYYY-MM-DD` and an optional
  IANA `timeZone` from the client's preferences. The default is UTC.
- Repeated positive sender and room filters are OR selections within their
  respective dimensions. Date constraints intersect. A leading hyphen
  excludes a sender, room, term or quoted phrase. A trailing `*` matches a
  word prefix. Exact quotes match the contiguous case-insensitive text.
- Default limit is 25, maximum 50. An empty message page can have a non-null
  continuation. Continue until `nextCursor` is null. Restart if an admission
  change invalidates the message cursor. A withdrawn admission is checked
  again before returning message hits. `partial: true` means the selected
  scope exceeded 100 rooms or included joined encrypted rooms. Narrow the
  scope with `in:` to search rooms beyond the cap. Synapse bounds the candidate
  query to 1.5 seconds and rate-limits requests per Matrix user. A 429 means
  the caller should slow down and try again.

File discovery covers published company Drive attachments. Filename matching
uses a case-insensitive substring. Body matching uses a text query with phrase
support over valid UTF-8 `text/plain`, `text/markdown`, `text/csv`,
`text/tab-separated-values`, `application/json`, `application/xml` and
`text/xml` up to 512 KiB. PDFs, Office documents and larger or binary uploads
are searchable by name. Published older text files are indexed by the existing
Drive provisioner. A body hit exposes the same protected reference as a
filename hit. The normal [v2 status, preview and grant
routes](../../company-drive-files/v1.2/README.md) or the legacy v1 channel file
grant remain the download path. Search returns no Drive storage locator,
content excerpt or bearer grant. A revocation or nonactive Drive space is
checked on every query, including old cursors. Only authorized matches can
appear in a cursor. Text and filename indexes select matches and audience
authority is evaluated once per target before limiting the page. The broker
indexes verified upload bytes after settlement. Physical deletion, invalidated
file versions, and company retirement erase the vector. The provisioner
prunes expired unpublished uploads and backfills published files.

## Scheduled posts

| Request | Response |
| --- | --- |
| `GET C/scheduled-posts` | Author's scheduled, sending and failed rows, ordered by send time |
| `POST C/scheduled-posts` | Create from `{requestId, targetKind, targetId, sendAt, body, formattedBody?, threadRootEventId?}` |
| `POST C/scheduled-posts/{postId}` | Edit or reschedule from `{requestId, expectedRevision, sendAt, body, formattedBody?, threadRootEventId?}` |
| `POST C/scheduled-posts/{postId}/cancel` | Cancel using `{requestId, expectedRevision}` |

`targetKind` is `channel` or `conversation`. Supply an ISO 8601 timestamp with
an explicit offset from now through 365 days ahead. Native formatting,
thread replies and ordinary text are supported in plaintext rooms. Current
scope excludes protected file attachments, priority and acknowledgements.
Send as the original author, even while offline. An interrupted send reuses
the same server-owned transaction and exact payload. The native Matrix event
and its persistent receipt commit together. There is no client session
credential in the scheduled row.

List returns `{schemaVersion, items}`. Mutations return
`{schemaVersion, item}`. Each item has `id`, `revision`, `targetKind`,
`targetId`, `sendAt`, `state`, `content`, `eventId` and `failure`. A mutation
also includes `replayed` in its item. A 409 means a stale revision, a request
ID reused with changed input, a row that has begun delivery, or the per-author
limit of 100 retained drafts. Failed drafts can be edited or cancelled.
After an archive, removal, invalid thread, loss of posting authority,
encryption, or delay exceeding 24 hours, the row fails in place. A prior
committed Matrix event takes precedence if the original response was lost.
Transient failures back off from two minutes up to fifteen minutes. The
publisher takes up to three batches of eight per sweep. A native Matrix 403
is recorded as `posting_denied`, including when the platform grant becomes
effective before the room's power levels converge.
Once a worker claims a due row, delivery can already be in flight. Cancelling
or editing that row returns 409. Refresh its current status.

## Moderation

`GET H/moderation` returns
`{schemaVersion, channelId, channelGeneration, announcement, canManage, canPost, replayed, postMemberRefs?}`.
`POST H/moderation` takes exactly
`{requestId, expectedChannelGeneration, announcement, postMemberRefs}` and
returns the same shape. An admitted company owner/admin or channel creator
sets the policy. Announcement channels allow those moderators and explicitly
granted, admitted humans to post. A grant expires with its admission
generation. Every supplied member reference must resolve to a current active
admission. An unchanged policy keeps its generation. `postMemberRefs` is an authoritative replacement set and must be
empty when disabling announcement mode. Only managers receive the list.
The policy governs new messages and edits. Ordinary reaction and own-message
redaction rules continue to use Matrix authority. Archived channels deny
additional posts. A private channel hidden to a caller returns 404.

The existing authenticated controller `…/cloud/controller/company-channel-rooms/plan`
and `…/reconciled` support room-plan schema **6**, corresponding to
`atum.company-channel-rooms/1.5`. The room manager's `assignment` advertises
`1.5` in `roomPlanVersions`. Schema 6 adds the fields `announcement` and
sorted `postingUserIds` to schema 5, and the controller echoes both in its
fenced reconciliation. The hosted room manager combines these human grants
with its authenticated service membership plans and writes native Matrix
power levels. Raise the `m.room.message` event floor to 50 in announcements,
assign human posters 50 and room-mention holders 75, and keep
`notifications.room=75`. Preserve existing state, reaction and redaction
rules. Give only admitted agents and managed system senders the required
message power. For archived channels, apply the established read-only
policy to humans while retaining any explicitly authorized service notice
path and the controller's existing authority. The service identities must
come from the controller's trusted bindings and must be removed when those
bindings are revoked. The controller verifies actual Matrix power state
before acknowledging the plan.

### Service membership plan

`GET /cloud/controller/company-ai/membership-plan?companyId=<uuid>&channelId=<uuid>`
accepts exactly those two query keys. Use the Company AI controller bearer
and `X-Atum-Controller`, plus the current channel room manager term in these
headers:

| Header | Value |
| --- | --- |
| `X-Atum-Room-Manager-Holder` | Lease holder UUID |
| `X-Atum-Room-Manager-Lease` | Current lease token |
| `X-Atum-Room-Manager-Epoch` | Assignment epoch as a positive decimal integer |

The no-store response is the existing `CompanyAIMembershipPlan` object
directly, with `schemaVersion: 1`, `companyId`, `channelId`, `roomId`,
`companyGeneration`, `channelGeneration`, `managerAssignmentEpoch`,
`combinedScopeDigest`, `desiredServiceUsers`, `excludedServiceUsers`, and
`needsReconcile`. Its service identities come from current bindings. A
prior observed join does not confer desired membership. In an archived
room the CoS is excluded and admitted project readers retain read-only
access. The read supports active, archived and provisioning bound rooms.
Invalid query selectors return 400, a missing or invalid term returns 403,
a company/channel mismatch returns 404, and an unbound room returns 503.

Read this plan before applying Matrix state, including when a moderation
grant has advanced the channel generation and the human receipt is stale.
Compare the IDs, room, generations and assignment epoch with the human
and lifecycle plans before applying. After verifying and acknowledging
the Matrix human policy, fetch the current service plan again before the
existing service reconciliation ack. The `channel-members` endpoint still
returns observed state. Existing membership work and acknowledgement
contracts and the project reader ready-room gate retain their behavior.

The platform posting policy represents the desired state. Direct Matrix
posting is authorized by the installed power levels, so changes take effect
when the controller applies them. Regular sends do not have a Shell or
Supabase dependency. Disabling the moderation capability leaves the current
power levels in force.

## Server composition and activation

- Assemble board migration 0579 after Wave 1's 0578 and before platform
  migrations 0582–0585. Start the file provisioner with
  `ATUM_TEAM_SPACE_FILE_SEARCH=true` for extraction, backfill and pruning, and
  use the same flag on Shell to advertise file search. Continue pruning while
  unpublished derivatives remain.
- Install `atum_team_space_wave2.py` beside Synapse's configuration and
  register `atum_team_space_wave2.AtumTeamSpaceWave2` with an empty config.
  The Wave 1 history module has its own independent activation flag.
  Configure `ATUM_TEAM_SPACE_SHELL_ORIGIN` as the exact HTTPS Shell origin.
  Generate a dedicated random `ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN` and keep
  it in the Shell and Synapse server secret stores. Pause scheduled dispatch while rotating both ends together. Keep it out of client configuration, runtime YAML, logs, and
  source control. Existing stacks need the module files copied independently
  of initial bootstrap.
- Enable `ATUM_TEAM_SPACE_MESSAGE_SEARCH` and
  `ATUM_TEAM_SPACE_SCHEDULED_POSTS` independently on Shell. Enable
  `ATUM_TEAM_SPACE_MODERATION` and
  `ATUM_TEAM_SPACE_CONTROLLER_SCHEMA_6_READY` only after the hosted room
  manager supports schema 6. The assigned manager must then complete a
  schema 6 channel reconciliation for Shell to advertise moderation. The
  service plan route uses the existing Company AI controller enablement.
- The existing once-a-minute `/api/cron/agent-home-publications` endpoint
  sweeps scheduled posts. Turning off the scheduled flag pauses dispatch.
  The Synapse database owner initializes the durable receipt table and trigger
  on first delivery. Include them in backup and restore. Native MSC4140 in
  Synapse 1.161.0 can schedule delays, but the worker deletes processed rows
  after send failures and lacks the application's durable receipt. The
  scheduled bridge uses the platform journal and native Matrix event auth.
- Before rolling back, stop the worker and reconcile announcement rooms
  back to the desired Matrix policy. Apply rollback files in reverse order,
  0585 then 0584 then 0583 then 0582. This drops scheduled drafts and rebuildable
  document vectors. Keep the separate Synapse receipt ledger for any
  preserved or restored platform rows.

[Synapse delayed-event delivery](https://github.com/element-hq/synapse/blob/v1.161.0/synapse/handlers/delayed_events.py#L583)
· [Mattermost scheduling](https://github.com/mattermost/docs/blob/bd09d959514c34e72a33c24663b5946682b656ec/source/end-user-guide/collaborate/schedule-messages.rst).
