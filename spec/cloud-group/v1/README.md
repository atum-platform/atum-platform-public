# `atum.cloud-group/1`: a cloud assistant in a group chat

- **Row:** Cloud assistants in group chats (owner decision 2026-10-24: Full while only you). Authored 2026-10-24 on the platform's `feat/cloud-groups-contract` branch.
- **Owner decision (2026-10-24, verbatim choice "Full while only you"):** a cloud assistant in a group has its
  usual memory, tools and Macs while the owner is the group's only human; as soon as another person is a member it
  answers reply-only (no private memory, files, Google, Macs or session search); adding a person shows a one-line
  warning that earlier replies stay visible. Still owner-only triggering, addressed-only (a mention or a reply),
  no agent-to-agent chains in the pilot, encrypted groups deferred.
- **Review:** round r1 (cross-family review, BLOCK) added the audience-epoch fence before every authority-bearing effect, monotonic taint, idempotent replay
  and billing, fail-closed overflow and one invocation per trigger event. Round r2 (targeted follow-up, BLOCK) added fence freshness
  (a stream-position comparison, `membership_lagging` / `membership_unknown`), delegated child work (§3.3) and atomic idempotency (§3.5).
  Round r3 (owner decision, 2026-10-24) made that freshness check **one rule on all three gates**: the claim and the publish gate take the same
  evidence as the fence (§3.2a); this is the contract as it will be frozen.
- **Status:** frozen when merged; never edited after. An amendment is a new version directory.
- **Boundary:** contract and synthetic fixtures only. No route, migration, controller or client code is in this
  pack. The platform lane places the three request/response pairs (claim, fence, publish) on the controller executor routes; the controller lane calls
  them; the desktop and phone lanes use the warning flag.
- **Checked by** `pnpm verify:cloud-group-contract` and `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*`
  checkers), authored by `spec/_tools/s1/author-packs.mjs`, mirrored by `@atum/protocol` 0.7.37
  (`src/cloud-group.ts`, `test/cloud-group.test.ts`).
- **Related, unchanged packs** (digests in `contract.json` `relates_to`): `atum.room-participation/1`,
  `atum.agent-turns/1.4`, `atum.agent-home/2.1`, `atum.agent-chats/1`.

## What it is

A **gate** with two checks, run by the platform and called by the controller. It adds no claim ledger: a decision rides
the existing canonical invocation claim (`invocationId`) and the authority-enforcing Matrix relay of
`atum.agent-home/2.1`. The controller states only *which* invocation, room, event and agent; the platform reads the
room itself and derives the owner, the sender, the audience and the profile. A request that names any of them is
refused (`forbidden_fields`).

| Message | Direction | When |
|---|---|---|
| `group.claim.request` / `.response` | controller to platform / back | before the invocation claim is taken |
| `group.fence.request` / `.response` | controller to platform / back | before **every** authority-bearing tool or effect of a `full` run |
| `group.publish.request` / `.response` | controller to platform / back | immediately before the relay sends the reply |
| `group.profile.scenario`, `group.claim.scenario`, `group.fence.scenario`, `group.publish.scenario`, `group.disclosure.scenario` | conformance | verified-reader facts and the decision they must produce |
| `group.replay.scenario` | conformance | an identical retry returns the stored decision |
| `group.turn.trace` | conformance | a turn's steps, each carrying the one invocation id |
| `group.billing.scenario` | conformance | what the owner is charged for a downgraded turn |

## 1. Admission: who may start a group turn

A group turn is admitted only when **the sender is the agent's owner and the message addresses the agent**. Everything
else is **ignored silently**: no model call, hold, Proton spend, typing, read receipt, memory write, ledger notice or room
message, and the controller maps it to no action. The response still carries a closed `reason` for logs and metrics only.

The first failing stage wins, in this order (the ladder is written into the schema, so the checkers enforce the order):

0. `event_already_invoked`: **one invocation per trigger event.** A claim for an event that already holds an invocation, under a
   different `invocationId`, is refused before anything else. The downgrade rerun (§3) reuses the original id, so it is never a second
   invocation. An identical retry of the same claim is not a new claim: it returns the stored decision (§3.5).
1. `encrypted_room`: the room has `m.room.encryption`. **Encrypted groups are refused in the pilot**; the encryption state
   cannot be switched off once on, so a room that becomes encrypted mid-turn halts at the next fence and withholds at publish too.
   This matches `atum.agent-chats/1`, which is metadata-only for encrypted rooms. An owner-only end-to-end encrypted assistant room
   would need a **successor contract** (the platform cannot read an encrypted room to derive an audience or an epoch); it is not
   a gap in this pack.
2. `agent_not_member`: the answering agent's `m.room.member` is not `join`.
3. `owner_not_member`: the owner's membership is not `join`.
4. `sender_unverified`: the sender was not authenticated by the homeserver path the platform reads.
5. `agent_sender`: the sender is any agent (the owner's other agents, the answering agent's own echo, an app bot, or
   another person's agent). **An agent never answers an agent's message**; there are no chains. `chain_depth_max` is 0.
6. `sender_not_owner`: the sender is another person. Their mention or reply spends nothing and runs nothing.
7. `not_text`: only a top-level `m.text` starts a turn. Edits (`m.replace`), reactions, redactions, thread replies,
   files and `m.notice` do not.
8. `not_addressed`: see below.

**Addressed** is decided from Matrix primitives only, never from body text and never from `@room`:

- **mention**: `m.mentions.user_ids` contains the answering agent. A mention of the agent wins over everything.
- **reply**: no mention of the agent **and** no mention of another of the owner's agents **and** the event's
  `m.relates_to["m.in_reply_to"]` target was sent by the answering agent (`replyTarget: "self"`).
- A reply to another agent, to a person, to an app bot or to another of the owner's agents is **not addressed**; so is a
  message that mentions another of the owner's agents (the explicit mention takes precedence over a reply); so is
  `m.mentions.room`. Each of the owner's agents decides for itself.

The facts are produced by the platform's reader, never by the controller: `senderKind` is `owner` only when the sender is the
agent's enrolled owner; `owner_agent`, `app_bot` and `other_agent` come from the platform's agent and app-bot registries (never from a
display name, a user-id pattern or message content); everything else is `human`. An unclassifiable member is `human`.

## 2. The capability profile of a turn: `full` or `reply_only`

The **audience** is every room member other than the owner and the answering agent. A member counts as **another person** when
its membership is `join` or `invite` and its kind is `human` or `other_agent`. `owner_agent` and `app_bot` never count; `leave`,
`ban` and `knock` never count. (`invite` counts because a shared-history room shows the invitee everything the moment they
join, and another person's agent is treated as that person.)

| Another person present | Profile | room-participation roomMode | flags |
|---|---|---|---|
| no | `full` | `meeting` | all false |
| yes | `reply_only` | `shared` | `shared_room` and `reply_only` true |

- `full`: the agent's **usual** memory, tools and Macs. Each switch in `capabilities_full` is the agent's own usual policy; this
  pack never widens one (a Mac-less or Google-less agent stays so) and adds no approval change.
- `reply_only`: **every** switch in `capabilities_reply_only` is `false`: memoryRead, memoryWrite, files, terminal, code, web, browser, google, devices, sessionSearch, ownerChats, skills, cron, mcp, messaging, delegation. That is no memory read or write,
  no files, no Google, no devices (Macs), no session search, and **no access to the owner's other chats** (`ownerChats`, the
  `atum_chats` tool of `atum.agent-chats/1`), nor terminal, code, web, browser, skills, cron, MCP, messaging or delegation. The
  reply is built from the room's own timeline and the agent's persona only.
- The profile is **derived, never stored**: recomputed from live membership at claim and again at publish. It is not sticky
  across turns; when the person leaves, the **next** turn is `full` again. Within one invocation it only ever goes down (§3).
- **Overflow fails closed.** The reader reports at most 100 audience entries. More than that, a truncated or
  paginated page, a failed read or any unknown state is `audienceComplete: false`, and the profile is `reply_only` (result
  `audienceComplete: false`, `others` is only what was seen). A body with more than 100 entries is refused by the schema.
- A conversation never changes profile. `full` and `reply_only` turns use the two room-participation conversation keys and are
  never resumed across, so the cached prompt prefix of either is never rebuilt.

This supersedes, for a **cloud** assistant only, the 2026-10-05 rule that kept Mac files and terminal in shared groups. The Mac
executor's shared profile (room-participation) is unchanged until its own decision.

## 3. Re-validation: the audience fence, the publish gate, taint and replay

The owner decision is that a cloud assistant keeps its full powers **only while the owner is the sole human**. A person who joins in
the middle of a turn must therefore stop the run's powers, not merely its publish. Three guards close that, in order.

### 3.1 The audience epoch (the fence's source)

The platform keeps a **monotonic per-room `audienceEpoch`**, bumped on every `m.room.member` **join or invite** event of any member
other than the owner and the answering agent. The source is the Synapse membership event itself; **the reader's 5000 ms
cache is not**, so a join the cache has not yet seen still advances the epoch. The joiner's classification is not consulted: a join of the
owner's own agent also advances it (fail closed; the next turn is `full` again).

At claim the platform **reads the epoch first, then the audience**, and records the epoch on the invocation as `claimEpoch`
(returned in the admitted claim response). A join landing between the two reads therefore always shows up as an advance.

### 3.2 The fence: before EVERY authority-bearing effect

Before any authority-bearing tool or effect of a `full` run the controller calls `group.fence` with the `effect` it is about to exercise.
Every capability in `capabilities_full` is fenced: files, terminal, the Mac or cloud computer (`devices`), browser, connectors
(`google`, `mcp`), messaging or sending outside the room, delegation, memory writes, scheduling (`cron`), and also reads of private
context (`memoryRead`, `sessionSearch`, `ownerChats`, `skills`, `code`, `web`), so a turn that is about to become `reply_only` pulls
no more private context in. The platform decides from its own state, never from a controller claim:

| Condition (first match wins) | verdict |
|---|---|
| the room is encrypted, or the agent or owner is no longer joined | `halt`, reason `encrypted_room` / `agent_not_member` / `owner_not_member`, `rerun: none` |
| the invocation is already `reply_only` (claimed so, or moved by an earlier halt) | `halt`, reason `profile_reply_only`, `rerun: none` (a reply_only turn has no effect to run) |
| `audienceEpoch` is greater than `claimEpoch` | `halt`, reason `audience_changed`, `rerun: reply_only` |
| the facts are not proven fresh (§3.2a), known and behind the room's stream position when the fence was called | `halt`, reason `membership_lagging`, `rerun: reply_only` |
| the same, with a position unknown (lag it cannot measure, a failed read) | `halt`, reason `membership_unknown`, `rerun: reply_only` |
| otherwise | `proceed` |

On any halt that reruns (`audience_changed`, `membership_lagging`, `membership_unknown`) the platform **moves the invocation to `reply_only` atomically with that answer** and the controller, at that boundary,
**runs nothing more at full power**: it discards the full run's output and context and reruns `reply_only` (§3.5). A platform may also
**push** a downgrade signal to the controller as an optimisation; the push never replaces the check, and a missed push is caught by the next
fence call.

**What is in scope.** Effects that **completed before the join** were made while the owner was alone, which is exactly the case the owner
decision allows; the fence decides only what comes next. A join **between** tool calls refuses the next tool. A join **during a long tool call**
lets that call finish and refuses the **following** effect and the publish. (Fixtures: `fence.scenario.join-between-tool-calls-refuses-next-tool`,
`fence.scenario.join-during-long-tool-call-refuses-following-tool`, `publish.scenario.join-during-long-tool-call-withholds-publish`.)

### 3.2a Freshness: one rule on the claim, the publish gate and the fence

The epoch and the audience are fed by a projector from the Synapse membership stream, and a projector can lag. Deciding on projected facts alone would
let a claim say `full`, a publish say `publish` and a fence say `proceed` on facts that predate a join that has already happened. So every gate proves the
freshness of the facts it decides on with **one** check, a monotonic position comparison, no new authority. The platform implements it once.

- When a gate (`group.claim`, `group.publish`, `group.fence`) is called, the platform reads the room's current stream position (the Synapse room
  current-state / stream token): `observedStreamPosition`. The membership facts it decides on carry the position they reflect: `factsStreamPosition`
  (`null` = not known). The evidence is the `freshness` object, on the facts and on every response of the three gates; the controller never supplies it
  (forbidden fields `freshness`, `authoritativeRead`, `observedStreamPosition`, `factsStreamPosition`).
- `freshness` is one of two shapes. **`{ source: "projected", observedStreamPosition, factsStreamPosition }`** is fresh only if both are known and
  `factsStreamPosition >= observedStreamPosition` (the projector has caught up); it is **lagging** when both are known and the facts are behind, and
  **unknown** when either is `null` (a lag it cannot measure, a failed read). **`{ source: "authoritative" }`** is a direct current-state read taken at or
  after the call, flagged as such; it carries no positions and is fresh by itself. The reference is `groupFreshness` (`fresh` / `lagging` / `unknown`).
- **Fails closed, the same way everywhere.** Freshness not proven (lagging or unknown) means the audience is not known, exactly like an incomplete audience:
  - **claim:** an otherwise admitted claim is `reply_only` (every switch off; the `claimEpoch` is still recorded). A full claim response must carry fresh evidence.
  - **publish:** a `full` run is withheld, `profile_downgraded`, `rerun: reply_only`, `profileAtPublish: reply_only`. A `reply_only` run still publishes (it
    holds no private context). A publish response that states `profileAtPublish: full` must carry fresh evidence.
  - **fence:** `halt`, `membership_lagging` (known and behind) or `membership_unknown` (a position unknown), `rerun: reply_only`; the invocation moves to
    `reply_only` like any other downgrade. `proceed` must carry fresh evidence.
- Freshness decides only the profile. It never reaches the ignore stages or the room checks (encrypted, agent or owner not joined), which keep their order,
  and an advanced epoch is conclusive even from stale facts (the epoch only grows), so it is reported first, as `audience_changed`. `membership_lagging` and
  `membership_unknown` are only ever reported with an unchanged epoch (a checker invariant).
- The claim and the publish gate keep the 5000 ms `membershipReadAt` bound (§3.5) **in addition**: a decision must be both within the bound
  of its read and proven fresh against the stream position.
- The checkers enforce what the numbers allow: `claim-response-full-fresh`, `claim-scenario-full-fresh`, `publish-response-full-audience-fresh`,
  `publish-scenario-full-audience-fresh` and the fence's `proceed` / `membership_lagging` invariants tie a `full` decision, a stated-full audience and a
  `proceed` to `observedStreamPosition <= factsStreamPosition`; a null position or a lagging pair fails them, an authoritative read has no positions to compare.

(Fixtures: `claim.scenario.lagging-facts-reply-only`, `lagging-facts-admitted-full` (reject), `unknown-*-reply-only`, `authoritative-read-full`;
`publish.scenario.lagging-facts-withholds`, `lagging-facts-published` (reject), `lagging-facts-reply-only-run-publishes`, `authoritative-read-publishes`;
`fence.scenario.lagging-projector-halts-*`, `unknown-*-halts`, `authoritative-read-proceeds`, `facts-level-with-fence-proceeds`, `lagging-after-join-reports-changed`;
responses `claim.response.full-lagging`, `publish.response.publish-full-lagging`, `fence.response.proceed-authoritative`.)

### 3.3 Delegated child work asks the same fence

A child or delegated run (a sub-agent, a `delegation` effect, any worker the run starts) is **the same invocation**:

- It **inherits** the parent's `invocationId`, profile and `claimEpoch`. It **never claims**: a claim for the trigger event is `event_already_invoked`.
- It **MUST** call `group.fence` with the parent's `invocationId` and its own `childRunId` (a request-id-shaped marker, optional on the request) before
  **each** of its own authority-bearing effects, exactly as the invocation's own run does, and again for its own children.
- The decision is the invocation's, so it is the same for parent and child: a child effect after a join is refused (`audience_changed`), a lagging or
  unknown position is refused, and a child of a `reply_only` (or already tainted) invocation is refused. A child of a `reply_only` invocation is
  `reply_only`.
- **A downgrade halts the parent and every child.** The invocation moved to `reply_only`, so every later fence of any run of it answers
  `profile_reply_only` even once the projector has caught up, and the controller stops the runs it holds; a child started after is `reply_only` from the
  start. A child's request is keyed separately from the parent's (`childRunId` is part of the request), so its answer is stored under its own request.

(Fixtures: `fence.scenario.child-effect-after-join-refused-*`, `child-of-reply-only-refused*`, `child-effect-lagging-projector-refused`,
`claim.scenario.child-run-claims-the-event-again`, `replay.scenario.child-fence-halt-*`, `fence.request.child*`. The reference `guardGroupEffect` has no child shortcut.)

### 3.4 Taint is monotonic

Any join or invite observed during the invocation (`audienceEpoch > claimEpoch`) **permanently** downgrades it, even if the person left
before the publish. Publish responses carry `tainted` (exactly `audienceEpoch > claimEpoch`, enforced by the checkers) and both epochs.
A tainted invocation never publishes a `full` run, never upgrades, and the taint is never cleared. A turn that joined-and-left inside one
turn is therefore **withheld and rerun reply_only**, not published (fixture `publish.scenario.joined-and-left-mid-turn-publishes` is a reject).

### 3.5 The publish gate, rerun and idempotency

The controller declares `profileUsed`; the platform holds the claimed profile (`profileClaimed`), the epochs and the live audience.

| profileUsed | state at publish | verdict |
|---|---|---|
| `full` | untainted and the live audience is `full` and complete | `publish` |
| `full` | tainted, or the live audience is `reply_only`, or not known to be complete, or the membership facts are not proven fresh (§3.2a) | `withhold`, reason `profile_downgraded`, `rerun: reply_only` |
| `reply_only` | any | `publish` (a turn never upgrades) |
| `full`, but `profileClaimed` is `reply_only` | any | `withhold`, reason `profile_exceeds_claim`, `rerun: none` |
| any | the room is encrypted, the agent or the owner is no longer joined | `withhold`, reason `encrypted_room` / `agent_not_member` / `owner_not_member`, `rerun: none` |

Membership is read live; a publish response carries `membershipReadAt`, `decidedAt` (platform clock) and the `freshness` evidence (§3.2a), and the read may be at most
5000 ms old.

A run under `full` is **private-context for the rest of its life**: its prompt carries memory, so no self-report of "no tools used" can make its
output safe. Nothing the `full` run produced is edited, filtered or published.

- **The rerun uses the SAME `invocationId`.** The controller starts a fresh `reply_only` run in the `reply_only` conversation under the
  invocation id it already holds and asks the publish gate again with `profileUsed: reply_only`. A **second invocation for the same trigger
  event is refused** (§1 stage 0). The state-machine trace (`group.turn.trace`) carries the invocation id on every step so conformance can
  see a second one; `rerun-with-new-invocation` and `second-invocation-for-the-event` are rejects.
- **Idempotent.** An identical retry of a claim, publish or fence request returns the **SAME stored decision**: a downgrade keeps its
  `rerun: reply_only` and its original epochs and `decidedAt`; it is never a different answer (`group.replay.scenario`). Only a fence
  `proceed` is not stored: each effect is a new question and is always asked afresh. A request with a different `profileUsed` or `effect` is a
  different request (a child's fence request carries `childRunId`). A replay of the first full publish request after the move is `profile_exceeds_claim`.
- **Atomic.** Every stored decision (claim, fence halt, publish, downgrade) is an **atomic insert-if-absent keyed by the request**: the first writer wins and a
  concurrent loser returns the winner's stored decision. Two requests can both miss the lookup and compute different decisions because the room changed in
  between (an epoch change); the second insert must not overwrite the first. The platform implements it as a **unique key on the request id with
  `INSERT ... ON CONFLICT DO NOTHING` followed by a read of the row**, never a lookup followed by a write. The reference (`replayGroupDecision` over a
  `GroupDecisionStore` with `get` and an atomic `getOrCreate`) models it; `group.replay.scenario` with `loserComputed` is the concurrent-miss fixture
  (`concurrent-*-loser-gets-winner` accept, `concurrent-*-loser-keeps-own` reject).

### 3.6 Billing

The owner pays for the model usage **actually consumed**: the aborted full attempt, up to the moment the fence or publish gate halted it,
plus the `reply_only` rerun. This is the same rule as Stop (owner decision 2026-10-17, "charge for what's used before stop"). A model
request id is charged **once**, however often a request or a downgrade is retried (`group.billing.scenario`: `chargedMicroProtons` equals
the aborted attempt's `usedMicroProtons` plus the rerun's; `identicalRetries` add nothing; the two attempts are two request ids). A downgrade
is not an undelivered turn and is not refunded; it also is not charged twice.

Residual race, accepted: Matrix has no send-if-membership atomic. A person who joins after the last fence and publish check and before the event
lands sees the reply as they would any earlier reply; that is exactly what the add-person warning (§4) tells the owner.

## 4. The add-person warning

When the owner adds a person to a room that holds the owner's assistant, the owner's client shows **one line** saying earlier replies
stay visible. The flag is `group.disclosure.scenario` `expected.warn`; the copy key is `cloudGroup.addPersonWarning`. The pure rule, from Matrix
state the client already holds (`m.room.member`, `m.room.history_visibility`, `m.room.encryption`): **warn** when the added member is
another person (`human` or `other_agent`) with membership `invite` or `join`, an owner assistant is joined, the room is not encrypted,
and `m.room.history_visibility` is `shared` or `world_readable` (a new member reads earlier events). Adding the owner's own agent
or an app bot never warns; history visibility `joined` or `invited` does not warn. It warns on every person added, not only the first.

The line lives in the client copy files, not here. Suggested (non-normative): "Earlier replies from your assistant stay visible to people
you add." / "Người được thêm sẽ xem được các câu trả lời trước đó của trợ lý." There is no room message and no platform event: it is the
owner's own UI. The existing room-participation shared-audience notice (`groupJoined`, posted by the agent once before its first shared
answer) is unchanged and independent.

## 5. The turn's state machine

`group_turn`: `offered` to `ignored` (`gate_refused`); to `claimed_full` or `claimed_reply_only`; `claimed_full` to `published_full`, to
`claimed_reply_only` (`downgrade_rerun` from the publish gate, `fence_downgrade` from any fence halt that reruns: an advanced epoch or a lagging or unknown position), or to `withheld`; `claimed_reply_only` to `published_reply_only` or `withheld`. No turn upgrades,
no terminal state leaves, a `full` run never publishes as `reply_only`, and a claim cannot be skipped.

## 6. What the generic checkers do and do not prove

The ladders for admission, fence, publish and disclosure are schema variants, so the Python and Node checkers both refuse a decision that
disagrees with the facts at any stage, and epoch invariants (`le` / `eq` with a `when` on `tainted` or the verdict) tie every `tainted`, `proceed` and
`audience_changed` to the epochs. They cannot count audience members: the `group.profile.scenario` expected value is tied to the
member list by the `@atum/protocol` reference functions (`deriveGroupProfile`, `decideGroupClaim`, `decideGroupFence`, `decideGroupPublish`,
`invocationProfileAfterFence`, `guardGroupEffect`, `createGroupDecisionStore`, `replayGroupDecision`, `settleGroupTurn`, `evaluateGroupDisclosure`), which the protocol test runs over every accept and reject fixture here. A consumer runs the same fixtures
through its own gate. Fixtures are synthetic.

## Not in this pack

Routes and storage (platform lane), the controller call sites (controller lane), the member picker, mention UI and the warning line
(desktop and phone lanes), encrypted groups, agent-to-agent chains, anyone other than the owner triggering an assistant, and any change to
the local Mac executor's shared profile.
