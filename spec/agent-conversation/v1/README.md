# Agent conversation v1

Data-only contract implementing approved Atum Plan 7, dated 2026-10-06, in
`atum-platform/atum-app:docs/plans/2026-10-06-codex-7-one-conversation-per-agent.md`.
One permanent private room per assistant. Earlier conversations remain readable
and searchable. No reset, divider, fresh marker, epoch, automatic session rotation,
group policy change, SQL migration or production operation.

**Joint acceptance recorded.** A-APP and the bounded early C-CT contract holder
accepted the cloud execution shape in separate written decisions on cloud
program board issue 424, linked below. The checker uses `status: frozen` for this
immutable v1 shape. Merge still requires exact-head verification. After merge,
amend by version, never in place.

## Authority proven before authoring

On 2026-10-07 the executor ran the actual product assistant-room builder against
an isolated local Synapse 1.161 / MAS 1.24 homeserver on the Mini's external
AtumProofMini volume. Current, legacy room-version 9, retired and customized
power-level fixtures each allowed the owner to write this state, refused the
assistant's write with `M_FORBIDDEN`, and allowed owner rollback to `{}`. These
were synthetic local rooms, not historical production accounts. The retired
fixture had the assistant leave; the customized fixture used owner 100, assistant
25, state default 75 and this event's required level 50. Arbitrary customized
rooms are not guaranteed writable: migration still preflights each real room.

Sanitized results: `evidence/authority.json`. Reproduction, source revision,
cleanup and the exact proof driver: `evidence/README.md`. Synthetic sessions and
users were revoked/deactivated; stack removed; previously stopped VM stopped.
No provider/model calls, credentials or private room content are in this pack.

## Room marker and sender

Owner SDK writes room state `io.atum.conversation`, empty state key, content:

```json
{"v":1,"role":"main","main":"!room:homeserver.example","at":1791342000000}
```

`role` is `main` or `earlier`; `main` is the main room ID; `at` is a nonnegative
safe integer in Unix milliseconds. A main marker must point to its own room.
`{}` means unmarked and is the rollback value. No text, name, title, prompt,
summary, credential or other personal content belongs in state. Both members
and the homeserver can read state. This uses the owner's recorded Plan 6 D3
amendment: no content in state; pointers and system markers allowed.

Readers accept only an owner-sent event at the correct type/key, with valid v1
fields. Derive owner identity from authorized assistant-room membership. Never
trust an owner claim in marker content. `parse.scenario` passes that trusted
identity as an input fact. Missing, cleared, malformed or nonowner events return
null. Unknown fields are ignored and never returned; no future field enables
threads or changes authority. A transport, membership or decryption failure is
not null: the adapter reports transient or unreachable facts explicitly.

## Pure resolver and sweep

`resolveConversationRoom` receives only an agent's private assistant rooms,
already validated by the existing owner/agent room policy. Group rooms are
excluded by adapters. Marker inputs are parsed, owner-checked fields; resolution
has optional `main`, sorted unique `earlier`, `stray`, `unreachable`, and source
`marked` or `legacy`. Sort Matrix IDs lexically; fixtures use ASCII IDs.

1. Definitively unreadable rooms (`M_FORBIDDEN`, not joined, undecryptable state)
   are unreachable, excluded from every candidate and write target.
2. Any transient read (network/timeout) preserves the previous whole result and
   schedules retry. Without a previous result throw
   `matrix_conversation_unavailable`; do not fabricate `legacy`. Preserving the
   previous result permits reads/display; while reads are transient, no marker
   write, sweep or migration runs. The turn boundary still revalidates the room.
3. Readable role `earlier` is Earlier, even if its pointer is stale or no main is
   currently readable. Explicit earlier never becomes a legacy turn candidate.
4. Readable role `main`: choose greatest `at`, then lowest room ID. Other mains
   are Earlier. Exactly one `main` may be returned.
5. Unmarked readable rooms with a main are `stray`: Earlier for turn admission.
   With no main, return `legacy`; each call site keeps its existing unmarked
   selection unchanged. Earlier/unreachable facts still apply.

With a readable main, sweep may write only `earlier`, pointing to that main, to
readable Earlier/stray rooms whose current marker needs normalization. It never
writes main, never writes unreachable rooms, and does not run on transient or
legacy results. Skip an already matching earlier pointer; a different timestamp
alone does not warrant a rewrite. Two sweepers compute the same targets and
pointer; repeat sweeps make no additional writes. `sweep.scenario` is the pure
candidate list; the adapter compares current markers before sending writes.

## Turn admission and notices

Extend the existing `readAssistantRoom` command with optional `forTurn: boolean`
(absent/false means the current reader). Preserve `roomId`, `ownerId`, `agentId`
and `allowInvite`. Existing room/membership/verified-device policy remains in
force. With true, a private Earlier or stray room throws a distinct error code
`matrix_earlier_conversation`, with the offending room ID and optional resolved
main pointer. This is never the generic not-this-agent-room error. Main/group
reads are unaffected. Display, history, continuity display and search readers
do not set `forTurn` and can still read Earlier rooms.

Every turn-mode catcher handles this code: a turn offer posts the notice and
declines; a selection helper skips the room and keeps searching. Admission and
delivery (including cron) happen before a ledger claim, hold or model call.
Do not change continuity keys, resume/reseed rules, toolsets, past context or
the byte-stable system prompt.

The current lease holder may post one static localized `m.notice` per room per
UTC calendar day. Persist the day only after successful publish, suppress an
equal or earlier day if the clock moves backwards. A rare two-host duplicate
is accepted. Zero model calls, claims and holds. The notice points to the main
conversation, without inferring a name from an ID. Vietnamese copy:
“Cuộc trò chuyện này đã đóng. Hãy tiếp tục trong cuộc trò chuyện chính với {name}.”
English: “This conversation is closed. Continue in your main conversation with
{name}.” Main pointer may be absent; then guide the owner to the assistant's
card without fabricating a replacement room.

## Migration, replacement and proposal ranking

Before **any** marker write (single-room silent marking included):

- Cloud-capable agent requires per-agent `CLOUD_AGENT_CONVERSATION` on, after
  cloud refusal and notice joins J1/J2 landed.
- Every Mac that holds or may take the lease must report 0.19.0 or later. Missing
  report counts as old. Use Plan 6 offer mirror if available; otherwise the
  per-Mac fallback below. Do not enable this gate from a chat claim.
- No turn live. Preflight authoritative owner state-write permission per room.
  Definitively unreadable/unwritable rooms are listed and skipped, never hidden.
  The owner-chosen main itself must be readable and writable.

For multiple rooms propose recent owner activity, then owner confirms Keep or
Change. `rank.scenario` ranks all candidates: a last owner message in the
inclusive previous 30 days first (exclude future timestamps), newest first;
other candidates by last activity newest first; with neither, oldest creation
first. Missing creation sorts last, all ties lowest ID. An assistant with one
room may be marked main silently only after the same capability gates. The
owner chooses every move of main; no sweep makes that choice.

Write main on the chosen room first, then earlier on other preflight-writable
rooms in sorted ID order. If a write fails, clear every successfully written
room with `{}`, reverse write order. Return failure/retry visibly. If a rollback
clear itself fails, retain the unfinished list and retry clearing; never report
success or hide a partial state. A crash after main is coherent: unmarked rooms
are strays, turn refusal applies, sweep completes the normalization.
`migration.scenario` writes list contains successful writes and rollback writes;
`failAt` is the zero-based failed forward write, not a persisted room field.

Before confirming migration or make-main, show the scheduled-job count that
must move to main. After writes, restart Hermes once if the home room changed,
before the next turn, and repoint delivery. Keep existing history and archived
sessions searchable; do not merge old working contexts. Main cannot be deleted
or left from the app; Earlier rooms keep those actions.

Replace an unreadable main only by the owner's confirmed creation of a new room
and main marker on that new room. Never require writing the unreachable old
room. A best-effort old-room earlier write can fail without blocking replacement.

## Per-Mac app version fallback

Owner account data type `io.atum.app_version.<deviceServiceId>` contains
`{v:1,version:"0.19.0",at:<ms>}`; one distinct record per Mac, so two Macs cannot
overwrite each other. Each Mac writes only its own record at startup. This is
only a migration readiness source when the Plan 6 offer mirror is not merged.
Version comparison is numeric semver, not lexical. No global singleton record,
no owner content, no secret. Missing/invalid reports fail the readiness gate.

## Cloud execution — freeze accepted

App source inspected at `dc67b05bb0af113483af7ad39ac3c375dca62f59`:
`packages/cloud-controller/src/engine/engine-host.ts` sends Matrix host commands
over IPC; `engine-protocol.ts` carries `MatrixSdkHostCommand`; `engine-child.ts`
imports and runs `apps/desktop/src/matrix/sdk-host-serve.ts:serveMatrixSdk`, which
uses the actual SDK. This confirms the existing command bridge is the shared
refusal boundary, not a parallel controller-only resolver implementation.

The following shape has written **A-APP and C-CT** acceptance on
[cloud program board](https://github.com/atum-platform/atum-app/issues/424):

- **(a)** Existing `readAssistantRoom` plus additive `forTurn` performs refusal
  through the actual SDK bridge. Cloud room-set, turn admission, schedule and
  delivery callers must set it and explicitly handle the typed refusal.
- **(b)** New `readConversationMarker` command takes the already-authorized
  `roomId/ownerId/agentId`; returns owner-sender-checked `{role,main,at}` or null.
  Network/read failures reject rather than returning null. J3 runs the same
  dependency-free shared resolver over these facts. No sealed room state.
- **(c)** J4 `compression.protect_first_n: 0` lands in cloud config **before the
  first real cloud conversation**. Config digest changes invalidate links; one
  reseed of existing H2 test-account links is accepted and shown to the owner.
  No production-account reseed is silently authorized here.

Claims and proof:
[initial freeze request](https://github.com/atum-platform/atum-app/issues/424#issuecomment-6029863578),
[successful proof / draft ownership](https://github.com/atum-platform/atum-app/issues/424#issuecomment-6030046727).
Acceptance of candidate `7774877e059712bd7f68ccc9f92a78fa5e39e629`, pin
`d798915ff76d89ee0c404387ad72c6ffbeccd3d13ebff9d0d6e67060351cc54b`:
[A-APP acceptance](https://github.com/atum-platform/atum-app/issues/424#issuecomment-6031162104),
[separate C-CT acceptance](https://github.com/atum-platform/atum-app/issues/424#issuecomment-6032479180).
Cloud37bb claimed the bounded early C-CT holder role before assessing this pack;
this signoff does not depend on the rest of Phase C. The final freeze record
changes README and its pin only; contract shapes, fixtures and proof bytes are
unchanged from the accepted candidate.

C-CT retains one concrete adapter obligation: add the typed refusal to the
closed SDK error vocabulary and prove it survives `sdk-error-code` and engine
IPC. That entry is absent on current app main; contract acceptance does not
claim the adapter or cloud configuration has already landed.

This pack edits no controller source. A-APP owns J1–J4. Its joins and per-agent
flag must land before migration of cloud-capable agents. Plan 7 read/UI slices
also wait for A-2 and A-0b; 0.19.0 release/deploy needs separate owner go.

## Conformance and versioning

`contract.json` declares wire shapes, invariant, migration state machine and
88 worked fixtures. Accepted refusal/error scenarios are valid protocol results,
not permission to take a turn. Generic Python/Node checkers validate pack
self-consistency and the pin; they do not execute resolver, ranking or migration
algorithms. App P7-2 vendors exact fixtures and pin in `VENDORED.json` and runs
real pure functions against them; adapters must separately prove real callers,
write failure/rollback and notice persistence.

Run `pnpm verify:agent-conversation-contract`. All files in `pack_files` are pinned
with the existing framed SHA-256 algorithm. Threads remain refused under the
unchanged agent-turns packs; awareness temporary-room behavior remains dormant,
not deleted. Future threads/link changes require an additive v1.1 or v2 pack.
