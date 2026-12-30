# atum.work-route/1.3 — session-handoff relay

Built locally, not live. Additive over the pinned v1.2 pack. Every inherited type,
message, parameter and fixture is untouched. `packages/protocol/src/work-relay.ts`
exports the strict executable `WorkRelay*Schema` readers; import from `@atum/protocol`.
The original `Work*` readers remain 1.2. Negotiate `contract: "1.3"` only on account
sync; do not give a 1.2 reader a 1.3 response. Same HTTPS route, assertion and grant.
No new transport, credential, table, ledger, outbox, billing debit or scheduler.

## Wire pin for G1 / H1

`send` arguments are exactly `{request_id, event_id, room_id, selection_rev}`.
Snake case follows plan §3.3. Request IDs retain the 22–64 base64url rule;
selection revision is a positive safe integer. No text, history, plan, model,
mode or target may come from this caller. Owner DM only, unencrypted, text only.
Same request ID with changed envelope → `refused`, reason `changed`.
`status` arguments are `{room_id}` and returns
`{gateId, selection, reset, openOperation, limits, consent, connected, localSwitch}`.
`selection` and `openOperation` are explicitly null when absent, never omitted.
Selection: `{provider:"atum-work", plan, model, revision}`. Plans: `codex`,
`claude`, `antigravity`; Claude maps to the built-in T3 instance
`claudeAgent`. Connecting a plan permits owner DM relay turns for all entitled
assistants on that Mac. The Mac's switch turns relay off for all plans there.
Scheduled turns still require a revisioned standing grant for the plan and
assistant. A stale connected fact keeps a model selectable while the Mac is offline.
Limit: `{plan,state:"available"|"exhausted"|"unknown",observedAt,resetsAt?,usedPercent?}`.
Unknown is neither exhausted nor unlimited. Freshness/connection is checked at
preflight within 5 seconds; offline does not grey a consented connected plan.

`close`: `{request_id}`. H2 calls close only after publication is durably reconciled.
The gate releases the binding atomically with a `closed` receipt. Repeat close
returns the same receipt. Unknown or other-agent request is refused; it cannot
create a row or release another binding. Close while running or held is refused;
stopped/cut operations require Mac stop confirmation before close. Before close the binding remains open,
including after a completed answer, and later sends stay held. This is gate-only
state; no SQL change or second ledger.

## Reset tool

`reset` arguments are `{room_id,request_id,floor_event_id?}`. `floor_event_id`, when supplied, is the owner's Matrix `/reset` event ID. The gate verifies its owner, assistant and room before freezing it as the history floor. Retries must preserve the same floor; a changed floor is refused (`changed`). If omitted, the gate freezes the verified room boundary. The request ID uses the
same 22–64 base64url format as `send`; no caller epoch, floor or binding override.
The gate refuses a foreign room or another agent's request. It durably binds the
request ID to this room and reset before acting; changing the room on replay is
refused (`changed`). A reset cuts publication immediately, stops any open
operation (including descendants), and obtains Mac stop confirmation FIRST.
Only then does it atomically advance the reset epoch, move the history floor
forward in room ordering and release/rotate the binding. With no open operation,
confirmation requires that no active native work remains.

The receipt is `{gateId,requestId,class:"reset",receipt:"reset",epoch,stopConfirmed}`.
`epoch` is a positive safe integer naming the reserved new reset epoch. While
`stopConfirmed:false`, the epoch, floor and binding have NOT moved: the cloud
holds and retries the SAME `request_id`; it must not send, close, rerun or fall
back. Confirmation completes the same reserved reset. Replay after completion
returns the identical receipt and never increments the epoch twice. The pending
receipt may become confirmed, but its reserved epoch never changes. This extends
the existing gate ledger and stop obligation, with no new platform store.

`request` and `read`: `{request_id}`. `wait`: `{request_id,timeoutMs?}` (1–50 s).
These are additional 1.3 overloads: inherited 1.2 threadId-based read/wait
and requestId/action request messages remain accepted unchanged.
`WorkRelayToolsCallRequestSchema` accepts both legacy and relay calls.
All relay forms reconcile the request's receipt, never dispatch, and never select the latest
thread answer. Gate wait always sets native `untilDelegatedWorkSettled:true`.
`interrupt` uses existing 1.2 `{threadId}` after resolving the receipt's binding;
a successful interrupt request alone does not prove termination.

Receipts have `{gateId,requestId,class,receipt,...}`:

| class | receipt | Additional fields / meaning |
|---|---|---|
| reset | reset | `epoch,stopConfirmed`; hold/retry same request until stopped; never fallback |
| closed | closed | Publication reconciled; binding released, replay is idempotent |
| none | none | Missing row, not evidence of non-dispatch |
| pending | admitted | `operation` |
| accepted | sent | `operation`, durable native run identity |
| refused | refused / rejected / void | `forwarded:false,reason`; proves non-dispatch |
| ambiguous | admitted | `forwarded,reason`; hold, never fallback |
| revoked | revoked | `stopConfirmed`; silence, hold until confirmed |
| completed | answered | `answer`, frozen once |
| terminal | empty / failed / stopped / cut | `finishedAt,stopConfirmed,reason?`; no synthetic reply or rerun |

Operation: `{requestId,eventId,roomId,resetEpoch,phase,forwarded,threadId,runId?,hold?,stopOwed}`.
Phase: admitted/running/held/answered/stopped/failed/empty/cut. Holds:
waiting_for_mac/approval/question/plan_limit/stop_pending. Timeout never closes
an operation. Stop stays owed until a read confirms no active run or descendants.
Answer: `{runId,resultRunId,itemId,text,sha256,finishedAt}`; runId is the admitted
run, resultRunId is native wait's resolved result run (possibly a child). Read
only the final assistant item belonging to that result, never commentary,
owner input, a tool row, or an unrelated later run. Empty success has no answer.
Freeze exact text bytes and SHA-256 before exposing success; all later reads
return identical bytes. A final answer is untrusted text with no cloud tool calls.

## Admission and immutable local row

Gate derives owner/account/audience from assertion+grant; agent from the grant;
text and DM authority from Matrix; plan/model from the synced selection revision;
thread from its own binding. Enforce fresh consent, local switch, counters,
compiled provider allowlist, owner-only unused recent event and no open operation.
Reject encrypted rooms. At zero Protons a plan turn is allowed; no plan debit.

Acquire history first through the existing owner's Matrix SDK. Freeze the event
claim, admitted receipt, full native call and snapshot in ONE ledger transaction
before marking forwarded and invoking T3. Snapshot includes selection/provider,
persona revision, target, chosen event IDs, lower cursor, floor, upper owner-event
cutoff and omissions. No caller-history substitute. Current message stays intact.
Use T3 handoffBudget/selectHistory (16k token / 64k byte history ceilings), whole
role-attributed messages and native historical-context disclaimer. Native send
has no queue mode: one open relay operation per binding. Mode ceiling is supplied
by the existing gate session/header, never caller arguments or full-access.

A replay compares only the frozen envelope then current revocation fences; it
NEVER rebuilds from changed selection, history, cursor, persona, redaction or
backfill. Unique event claim excludes a second request. A crash during history
acquisition has no admission. Mark forwarded before invoking T3; uncertain
forwarding must never be retried as a fresh launch. Gate ledger is the authority,
not native MCP-session request dedupe. Keep 1.2 launch receipts separate.

Binding key: account + assistant + room + Mac + generation + reset epoch.
Binding also stores native session/thread, provider, pinned selection/persona,
accepted/delivered cursors and open request. Routine Hermes rotation is not reset.
Reset `{epoch,historyFloor}` starts at `{0,null}`. Increment only after open work
is stopped and the Mac confirms; floor only advances in room ordering (event IDs
are opaque, never lexically ordered). All later seeds/deltas exclude floor and
older events. Old Work threads remain history. Direct Work input is not copied
to chat, but may affect later answers; disclose shared context on the thread.

## Cloud reconciliation and fallback

Before send write a current native checkpoint pending and retained operation row.
No valid ticket/current pending → no send. Exact primary request identity and
ordinal fence belongs to H1/H2, not the gate. After send begins, an ordinary
exception must never trigger Atum fallback. Only a durable refused/rejected/void
receipt proving forwarded=false permits it. `none`, timeout, ambiguous, failed,
revoked or a terminal provider failure never does. One checkpoint reclaim may
retry the SAME request; afterwards only status/wait/read/stop.

Retain frozen answer in SessionDB metadata BEFORE consume. Reconcile
open → answered → obligated → delivered → closed via the existing gateway
admission epoch, metadata CAS and delivery-obligation ledger. Compute obligation
from session/source event/frozen content; recreate a missing obligation without
inference, preserve stable chunk transaction IDs and reply to source event.
Publication checks cutoff before obligation and before platform send. Later
messages stay in the native FIFO until terminal AND publication reconciled.
A sleeping Mac holds indefinitely. No second Mac, Atum rerun or offline release.
Late answers publish once with finished-time chrome. Revocation/reset cuts
publication immediately but does not release the executor before stop confirmation.

## Platform migration and sync

0536 adds nullable `work_selection` to existing `matrix_model_choices`; old rows
stay NULL. Its existing revision is the selection revision; ordinary picker
writes clear relay choice. `device_service_work_selection_set(owner,input)` takes
`{operation:"work_selection_set",agentPrincipal,expectedRevision,selection}`;
selection excludes revision (server owns it). Codex only. Scope requires an
eligible owned agent and a connected consented Mac; it never checks Mac liveness.
Selection takes effect at next turn, never while an operation is open.
`device_service_work_sync_pull_13` wraps 1.2 and adds
`selections:[{agentPrincipal,selection}]`, filtered to this Mac's entitlements.
The inherited `consent` snapshot is Codex in R1. The 1.2 ack remains sufficient.
`agent_runtime_work_selection(credential)` returns `{selection:null|record}` to
that live agent only. Shell exposes this through the existing authenticated host
backend pattern at `/api/matrix/v1/cloud/host/work-selection` (POST with the same
identity-only body as work-subscriptions), reauthenticating before release. Existing 1.2 consent/fact RPCs remain unchanged.
These service-role SQL seams are dispatched by the Shell owner operation and
explicit 1.3 account sync. No deployed reader claims or installation are implied.

## R1s scheduled admission / R2 reservations

`WorkRelayStandingPermitSchema` is
`{agentPrincipal,deviceServiceId,plan,consentRevision,alsoWhenScheduled:true}`.
It is a projection of existing scoped consent, not a bearer or new store.
`WorkRelayScheduledArgumentsSchema` is a DIFFERENT enabled envelope:
`{request_id,job_id,occurrence_id,scheduled_at,job_name,selection_rev,permit,prompt}`. The send reader accepts either this shape or the IDs-only owner envelope, never a mixture.
R1s requires a primary ticket, current consent revision and scoped agent/device/plan check, unique
occurrence claim and frozen agent-authored prompt. Thread key uses job instead
of room; same-job busy/unavailable before dispatch falls back without sending.
Hermes cron and its delivery ledger remain authoritative; no T3 schedule copy.
Claude/Antigravity are schema-reserved, never authorized by this migration.

Acceptance remains installed real-route work owned by coordinator. Lab part 2
supersedes the old sandbox blocker: trusted-agent risk was accepted, not isolated.

Scheduled status accepts `{job_id}` instead of `{room_id}` and returns `agentPrincipal` plus `scheduledUsage` (runs, windowStart and optional resetsAt). The Mac derives isolated job/occurrence ledger identities. A permit is not authority by itself: current scoped consent, freshness, local switch and route fences remain required. Usage is informational, never an admission budget. The same-job open operation refuses before dispatch; DM bindings remain independent; other scheduled jobs use Atum while the per-agent scheduled slot is occupied.

R1s bounds: `scheduled_at` is the native ledger occurrence instant in Unix milliseconds; `job_name` is its display name. First admission refuses instants older than 15 minutes or more than 60 seconds in the future. Exact retries reuse the frozen envelope. Each agent may have at most one open scheduled operation; other jobs fall back to Atum before dispatch. Disabling scheduled consent cuts off unfinished scheduled operations.

R1s review repair (local verification): protocol route/relay tests pass 140/140; ESM/CJS outputs regenerated and the generated 1.3 pack check passes. This checkpoint changes no deployed service. Native scheduled delivery remains owned by Hermes. Sealed native jobs and jobs with a tool allowlist or model/provider pin remain on their native path.

### R3 question continuation

The optional `question` tool takes `{request_id, action: "read"}` to inspect the admitted owner-DM run. Chat supports one pending native user-input request with exactly one question. Simultaneous requests, multi-question requests, approvals and scheduled requests stay in Work.

The pending receipt includes `questionId`, the single native item in `questions`, and `questionText`. The Mac trims the question's outer whitespace and appends each ordered option on its own line as `<1-based index>. <trimmed label>`, using LF separators. The UTF-8 rendering is limited to 18,000 bytes. Cloud posts `questionText` verbatim as a plain reply to the original owner event and retains its Matrix event ID. Cloud claims only explicit owner replies to the current open question event. The claim and the answer event are saved atomically.

A response uses `{request_id, action: "respond", question_id, question_event_id, event_id}`. The Mac independently verifies both Matrix events in the same plain DM. The anchor must be the assistant's reply to the original owner event and its body must exactly equal the rendering for that pending native request. Both events must be newer than the Mac's first eligible read of that request, and the reply must be at least as recent as the anchor. The Mac derives the native response from the owner's reply. Options match trimmed case-insensitive labels or values, or the displayed number. A multi-select also accepts one choice per line, or comma-separated choices when each segment matches a choice. An exact option match takes precedence so a comma in its label is literal.

A definitive native rejection with the same request still pending returns `invalid_answer`, discards the reply attempt and exposes the `question_invalid` hold until another answer succeeds or the request changes. Cloud clears the answer slot for another owner reply while retaining the rejected event's claim. A transport failure leaves the attempt held for reconciliation. The response call carries event IDs only and has no approval authority.


## Per-plan account sync and catalog

Set `planConsent: true` on the 1.3 pull to receive `planConsents`, exactly one
snapshot for each supported plan. Each snapshot names current entitled assistants
and includes a separate `scheduledAgents` list. The existing Codex consent
snapshot and acknowledgement remain available to older readers. Plan fact reports
can carry the connected provider's model IDs. An owner read with a `provider`
returns only that plan and its model IDs. A report or read contains no login data.

## R2 account connection reconciliation (0540)

C3 migration 0539 owns plan facts and the account registry. Reports use
`AccountPlanFactReportSchema` and `AccountPlanFactReportReplySchema`; relay
report exports are compatibility aliases. Models are `{id,displayName}`
objects, with the same 16-entry, unique-ID validation as account connections.
0540 does not redefine the report function or add its models column again.
Relay selection and opt-in `planConsents` cover Codex, Claude and Antigravity.
Connecting consents every eligible assistant, including scheduled work; the
per-Mac assistant switch revokes that Mac's authority. The connection fact's
observed time is its consent revision. Legacy 1.2 scoped consent remains on
its existing wire path; it does not gate R2 connection-based scheduled work.
