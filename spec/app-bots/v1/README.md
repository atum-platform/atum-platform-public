# Moon and Andy as Atum bots: contract (`atum.app-bots/1`), revision 5

Date: 2026-10-05. Status: frozen build contract, P0. Revision 5 resolves the retained pre-freeze consultation (section 18). Revision 4 clarifies the generation field,
acceptance admission, UTF-16 checks and attempt counters before the first freeze. Revision 3
folded in the review by Codex gpt-6-astra (2026-10-05, verdict PROCEED WITH CHANGES); section 16 lists what changed.
It replaces the first draft (2026-10-04, never published) and applies the owner's decisions of
2026-10-04 (section 15) and the four verified research notes that corrected that draft. The
build plan is `docs/plans/2026-10-05-app-bots-handoff.md`; its last section maps every review
finding to the clause that addresses it.

**Where it lives.** The first platform PR (P0) publishes
this corrected revision, after the retained pre-freeze consultations, as `atum-platform` `spec/app-bots/v1/README.md` (contract home,
DR-2) and a byte-identical copy at `atum-app` `apps/desktop/contracts/atum-app-bots-v1/README.md`
(desktop and bot host). P0 may fix only typos and stale line references; any change of meaning
goes back through review first. After that merge, an incompatible change is a new version, never
an edit in place (DR-3). The first draft never shipped, so wire names start at `/1`. Moon and
Andy need no copy: they receive only the profiles they already implement, `atum.turn-memory/1`
and `atum.turn-room/1`.

**Code references** are `repo@commit path:line`, refreshed on 2026-10-05 against the review's
revisions:

| Short | Repo and ref | Commit |
| --- | --- | --- |
| P | atum-platform `origin/main` | `7f2b6ff6d` (cited platform files are unchanged since the revision-4 pin `644e2ff5`) |
| D | atum-app `origin/feat/launch-assembly-0-18-1` (desktop and the engine baseline) | `93ba64b461` (cited desktop and controller files are unchanged since the revision-4 pin `1a1c0159dc`) |
| B | atum-app `origin/feat/s1-ws2-brain` (cloud-controller patterns only; not a base) | `f446e5a8e6` |
| M | moon2-app `origin/main` | `134baae3` (cited app integration files are unchanged since the reviewed pin `050535ba`) |
| A | Andy (revomind-chat) `origin/main` | `6d54a84` |
| W | atum-waitlist `origin/main` | `7807119` |

`packages/cloud-controller` exists on D (it contains atum-main `74fb55d176`); references to it
below are on D unless marked B. Before P0, Codex re-runs the reference check (handoff 4.P, P0)
and refreshes any line that moved.

## Parties

| Party | Home | Owns |
| --- | --- | --- |
| Platform | atum-platform `apps/shell`, `supabase`, `packages/protocol`, `deploy/chat`, `deploy/app-bots` | bot identities and sessions, consent, sender to person to app-link resolution, the turn ledger and its money invariants, app dispatch, the catalog `bot` field, the production kits |
| Bot host | atum-app `packages/cloud-controller/src/app-bots`, plus the engine module `apps/desktop/src/matrix/sdk-app-bot.ts` | one chat client per bot on AWS: crypto store, sync, joins and leaves, room rules, addressing, quotes, posting replies and notices |
| Desktop | atum-app `apps/desktop` | roster rows, the official DM, bot device pinning, the setup sheet, adding bots to groups, quote and reply UI, private outcomes, Open {app}, retiring the per-person copies |
| Apps | moon2-app, Andy | their engines, accounts, allowance, refunds and payment pages |

## 0. Invariants (every party)

1. Apps never receive a Matrix room, event, user or device identifier in any field the platform
   adds, and never a Matrix credential. They receive only `atum.turn-memory/1` (DMs) and
   `atum.turn-room/1` (groups). (A person can still type an identifier into their own message;
   that text is theirs: the platform performs no identifier substitution or redaction; the existing canonical transport encoding of 6.4 applies.)
2. The bot host authenticates to the platform only with its service credential (5.1): never a
   user token, never the bot's own chat token.
3. The asker pays. The payer is always the sender of the addressed message, through the sender's
   own link with that app. SQL derives the payer, pairwise subject, installation and link epoch
   from the sender; no request field names any of them; the ledger stores
   `payer_principal = sender_principal` under a CHECK. Never the room creator, the person who
   added the bot, a mentioned person or a quoted person. No fallback payer.
4. Exactly one platform turn per `(app, room, event)`. Retries replay it; they never mint a
   second turn id. Apps charge at most once per turn id.
5. No Protons for app usage at launch. Each app keeps its own allowance and payment pages.
6. DMs: every text message from the person is a turn and runs the app's full engine, continuing
   that person's one conversation with the app. Groups: a turn only for an explicit @mention
   (`m.mentions`) of the bot or a reply to the bot's own message. The app gets that message and
   at most one quote: never room history, never anyone's stored chart, memory, birth data or
   profile (the asker's included), and nothing is written to app memory. Group turns carry no
   stored personal context; they are not anonymous (the app receives the asker's pairwise
   subject for billing, and the answer mentions the asker).
7. Nothing about one person's account goes into a group. Setup, link, allowance and failure
   outcomes for a group question are shown only to the asker (7.4). The bot posts in a group
   only its answers and the room notices of 10.2. A direct turn's answer is posted only while
   the room is still the same private conversation it was admitted in (3.2, 3.9).
8. Bots ignore every event sent by a bot, agent or service account, and never answer edits,
   reactions, redactions, notices or thread messages.
9. Rooms stay end-to-end encrypted. The bot host receives and decrypts every message in rooms it
   is in, on Atum's servers, uses only what is addressed to it, and discards the readable text of
   everything else on arrival. It never writes readable message text to disk or logs. Like any
   member's device, its sync store keeps the encrypted events and the keys that can decrypt them,
   sealed under a server key, for as long as it is in the room (12.3). The privacy policy says
   both before bots go live (12.4).
10. Product copy says Atum, Moon and Andy. It never says Matrix, bot account, appservice,
    homeserver or cross-signing.
11. Everything is on at soft launch. An unavailable state is shown, never hidden.
12. **Trust limit.** SQL enforces resolved sender = payer, but the sender is asserted by the bot
    host, which holds a service credential. A compromised bot host (or chat server, see 2.7) can
    assert any person as the sender of a turn. The platform therefore bounds the damage (each
    person's own allowance, rate limits, sender device recorded, operator kill switch), and
    nothing in this contract claims SQL independently proves a person's intent.

## 1. Identities

| | Moon | Andy |
| --- | --- | --- |
| `app_id` | `00000000-0000-4000-8000-000000000002` | `00000000-0000-4000-8000-000000000003` |
| slug | `moon` | `andy` |
| bot principal (kind `app`, no owner) | `00000000-0000-4000-8000-00000000b002` | `00000000-0000-4000-8000-00000000b003` |
| MAS username, chat user | `app-moon`, `@app-moon:atumplatform.com` | `app-andy`, `@app-andy:atumplatform.com` |
| handle (alias directory) | `moon_bot` | `andy_bot` |
| display name | `Moon` | `Andy` |
| avatar (PNG served by the Shell) | `/specialists/moon-bot.png` | `/specialists/andy-bot.png` |
| DM profile | `atum.turn-memory/1` | `atum.turn-memory/1` |
| group profile | `atum.turn-room/1` | `atum.turn-room/1` (groups off at launch) |
| groups at launch | on | off (`groups_enabled = false`) |
| open route | `chat` (`/chat`), shared-memory hint on | `chat` (`/chat`), no hint |
| purchase route | `top-up` (`/messages`) once declared, else `chat` | `purchase` (`/purchase`) once declared, else `chat` |
| disclosure version | 1 | 1 |

- **MAS users.** Plain users: not admin, no password, no email, no upstream link. The
  provisioning mode on the chat host creates them (11.4). The `app-` localpart prefix is reserved
  for internal allocation (atum-platform@33163f2e `deploy/chat/signup.py:39`). No Synapse
  appservice and no Synapse registration change.
- **Principals.** Each bot has one platform principal of kind `app` with no owner, and a
  `principal_identities` row (MAS issuer, MAS user id), so the bot's own MAS subject resolves to
  a non-person and every user route refuses it. It is never a `matrix_agents` row (those are
  per-owner, `0132_matrix_domain_authority.sql:18-25`).
- **Handles.** `moon_bot` and `andy_bot` are assigned to the bot principals by an operator with
  0154's `alias_operator_assign` (kind `app` requires the `_bot` suffix,
  `0154_alias_directory.sql:136`; `alias_valid_operator` refuses `migration:` operators, `:290`,
  so the migration cannot do it). The directory then returns the bot principal with
  `matrixUser: null` (`0154:357-359` reads only `matrix_agents`); the desktop maps the two
  handles to the catalog bots locally.
  - `alias_operator_assign` refuses an already assigned handle (`alias_unavailable`,
    P `0154_alias_directory.sql:503-504`); it never overwrites. If a handle is held, it moves
    only by an audited transfer: `alias_operator_quarantine` (begins at `0154:528`) with the
    handle's current generation and its own idempotency key, then `alias_operator_assign` with the
    new generation and a separate idempotency key. A transfer is allowed only when the holder is
    an agent the owner controls and the owner authorizes it in writing (handle owner question,
    handoff section 12); otherwise stop.
- **Avatars.** New files, PNG, 512x512 or 256x256 as approved in handoff P6, sRGB, at most 131072 bytes: the desktop refuses larger
  icons and anything but PNG, JPEG or WebP (atum-app@d514e6e42c
  `apps/desktop/electron/matrix/app-icon.ts:21,46`). Today's `moon-avatar.png` is 221,557 bytes
  and Andy has only SVGs (`apps/shell/public/specialists/`), so neither can be reused. The
  registrations keep their current `avatarSrc`; the bot avatar is a separate field (7.1) so no
  registration digest changes.
- **Profile.** The bot host sets the chat profile display name and avatar from `GET /bots`
  (5.2) with its own session.

## 2. Device, session and trust

### 2.1 Device

One device per bot per generation: `ATUM_APP_BOT_<SLUG>_<generation>`, for example
`ATUM_APP_BOT_MOON_1` (same family as the platform's `ATUM_AGENT_…` executor devices,
`0132:123`). Generation starts at 1. Only an operator increments it
(`atum.app_bot_bump_generation`, 12.2); that revokes the old session, and the next session
`create` makes the new device.

### 2.2 Session

- MAS personal sessions minted by the platform (5.4) with scope
  `urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:<device_id>`
  and `expires_in` 3600: the same MAS admin call the platform makes for executors
  (P `apps/shell/src/lib/matrix-authority.ts:265-274`). The session's `human_name` is
  `Atum app bot <slug> g<generation> op <operation id>`, so an uncertain creation can be found
  again (5.4).
- The bot host rotates at 75% of the lifetime with `rotate` (MAS regenerate: same session and
  device) and swaps the token in place (the engine's existing `renewed` path,
  D `apps/desktop/src/matrix/sdk.ts:1083`, kept alive by
  `packages/cloud-controller/src/session/session-keeper.ts`). `SessionKeeper` defaults to
  rotating at 50% (`session-keeper.ts:118`), so the bot runtime passes `rotateAt: 0.75`
  explicitly. After an expiry it calls `create`.
- The token is never logged and never written outside the sealed store.
- **Transaction ids** (4.8) are scoped by the homeserver to the device and the endpoint
  (Matrix client-server API, "Transaction identifiers"). They survive a token rotation on the same
  device, so a retried send after rotation is deduplicated; they do not carry across a new
  generation (a new device), which is why recovery also reads back what was posted (5.8).

### 2.3 Crypto store custody

- Persistent volume per bot. The store uses the controller's Node environment: durable IndexedDB
  and `localStorage` as sealed files, one writer per store (atum-app@74fb55d176
  `packages/cloud-controller/README.md:106-144`, `src/web/writer-lock.ts:56`).
- Workload key = `HKDF-SHA256(ikm = SSM app_bots_store_key (32 bytes), salt = empty,
  info = "atum.app-bot.store/1|" + slug + "|" + generation, length = 32)`. The Rust crypto
  storage key is `executorStorageKey(workload key)` (`src/engine/engine-host.ts:68`). Store
  directory `<volume>/gen-<generation>`.
- The turn journal and intake cursors (5.8) are not per generation: they live in
  `<volume>/journal`, sealed under `HKDF-SHA256(ikm = the same SSM key, salt = empty,
  info = "atum.app-bot.journal/1|" + slug, length = 32)`, so a generation bump with the volume
  intact keeps them. Losing the volume loses them; 5.8 says what happens then.

### 2.3a Bot engine mode (privacy of the engine)

The desktop engine was built for a person's screen: it pushes `snapshot` projections of rooms and
the last 200 messages to its host (D `apps/desktop/src/matrix/sdk.ts:219-242`, forwarded by
B `packages/cloud-controller/src/engine/engine-child.ts:125-126`), and the durable IndexedDB
rewrites whole databases at every commit (`src/web/durable-indexeddb.ts:16-26`). The bot must
not inherit that. The engine gains `MatrixSdkConfiguration.mode: "desktop" | "app-bot"`
(default `"desktop"`, today's behaviour). In `"app-bot"` mode:

- No snapshot projection is built or sent: no room list, message list, members, typing or read
  receipts leave the child. The child sends only `appBotEvent` id hints (B1) and command
  replies.
- The live timeline is bounded: at most 50 events kept per room in memory, no thread timelines,
  no local-echo projection, and a decrypted event's readable content is dropped from the SDK's
  in-memory objects once `appBotReadEvent` has returned it (or immediately when the event is not
  addressed to the bot).
- Errors and crash reports carry codes only: no event content, room id, event id or user id.
- What remains on disk is what any member device keeps: sync data (encrypted events, state,
  account data) and the Rust crypto store (device keys and room keys), sealed under the workload
  key. Readable message text is never written by the bot code. Because room keys are kept, the
  sealed store could decrypt retained events if the store key were compromised; the disclosure
  says so (12.3, 12.4).
- A persistence inspection test (handoff B4) proves this: unseal every durable file after
  addressed, unaddressed, malicious cleartext, local-echo, error and crash cases and search for
  canary strings.

### 2.4 No bot cross-signing at launch

Bots bootstrap no cross-signing identity, no key backup and no recovery key. Trust is device
pinning (2.6). After a store loss an operator bumps the generation (2.1). The bot never verifies
people.

### 2.5 Key sharing

The bot shares room keys with every device of every member (`globalBlacklistUnverifiedDevices =
false`), so every member can read its answers. The desktop engine sets the opposite for people
(D `apps/desktop/src/matrix/sdk.ts:325`). The engine gains a configuration field
`keySharing: "verified" | "all"` (default `"verified"`, today's behaviour); the bot host passes
`"all"`.

**Consequence, disclosed:** with `"all"`, any device on a member's account receives the bot's
answers, including a device the person never verified. In a private DM that means a private Moon
answer (which may use the person's chart and memory) reaches every device signed in to that
person's account, verified or not. The bot does not verify people (2.4), so it cannot do better
at launch. The setup sheet (10.5 point 5a) and the privacy policy say this plainly.

### 2.6 Desktop pinning (catalog fingerprint)

- The catalog publishes each bot's `device_id`, `ed25519` and `curve25519` (7.1).
- On every catalog load, before creating a bot DM, before inviting a bot, and before sending in
  a room that contains a bot, the desktop runs the existing `verify` command: the fingerprint the
  SDK downloads must equal the catalog's `ed25519`, then `setDeviceVerified` (atum-app@d514e6e42c
  `apps/desktop/src/matrix/sdk.ts:1061-1070`).
- This is required, not cosmetic: the desktop shares room keys only with verified devices
  (`sdk.ts:325`), so an unpinned bot cannot read anyone's messages. The desktop's sender policy
  already accepts a locally verified device that is not cross-signed
  (`apps/desktop/src/matrix/sender-trust.ts:13-18`).
- A mismatch or a missing device fails closed: the bot row shows `bot_untrusted` (10.4), the
  composer in that bot's DM is disabled, the bot is not invited, and nothing is encrypted to it.
- **Trust root.** Catalog pinning without bot cross-signing is the launch design. Its trust root
  is the platform catalog: a compromise of the catalog or the platform is a compromise of bot
  trust, and this contract does not claim otherwise.

### 2.6a Device generation retirement (desktop)

`verify` only adds trust (D `sdk.ts:1061-1068`); it never removes the old device's. When the
catalog shows a higher `device_generation` than the one the desktop last pinned:

1. Pin the new device as in 2.6.
2. Retire every other device of the bot user: `setDeviceVerified(bot, oldDevice, false)` and
   record it locally as a retired bot device `{device_id, ed25519, retired_at}`.
3. Rotate outbound room keys (discard the current outbound group session) in every room that
   contains the bot, so the retired device receives nothing new.
4. Historical attribution: events decrypted from a retired device whose `origin_server_ts` is
   before `retired_at` still render as the bot's messages with their `io.atum.app_bot` metadata;
   later events from it render as plain text.
5. Stale catalogs: the desktop never accepts a catalog whose generation for a bot is lower than
   the one it has pinned (rollback protection). If the catalog cannot be fetched, the last pin
   stays in force; it is never replaced from cache.

The new device is published by the bot host (5.5) before the catalog shows it, so step 1 never
pins a device that has no keys.

### 2.7 Sender authenticity (bot host)

A shield reason alone is not evidence of cross-signing: matrix-js-sdk 42.4.0 computes shields
with non-strict semantics. The existing desktop check does more (D
`apps/desktop/src/matrix/read-invocation.ts:43-51`), and the bot host does at least the same.
An event is a turn only when all of these hold:

1. **Verified decryption.** The event decrypted successfully from a Megolm session the bot
   received directly (not a forwarded or imported key), and `getEncryptionInfoForEvent`
   reports no unsafe shield state (anything but null or `UNVERIFIED_IDENTITY` refuses).
2. **Event-to-device binding.** The sender's device is found by `getUserDeviceInfo([sender],
   true)` with a device whose Curve25519 identity key equals the event's sender key and whose
   Ed25519 fingerprint equals the event's claimed Ed25519 key. The wire `device_id` is never
   trusted on its own; it is used only after this match.
3. **Cross-signature.** `getDeviceVerificationStatus(sender, device)` reports `signedByOwner`:
   the device carries a valid signature from the sender's current self-signing key, checked
   explicitly, not inferred from the shield. (`crossSigningVerified` would also require the bot
   to have verified the person, which it never does.) A changed identity is therefore accepted
   as whatever identity the homeserver currently serves (the trust limit below).
4. The sender is a person (3.1).

Any failure is not a turn. In a DM the bot posts notice `unverified_sender` (at most once per
room per 6 hours); in a group it posts nothing.

Tests (handoff B4): an account with no cross-signing; a device not signed by its owner; an event
decrypted with a forwarded or imported key; an identity replaced between two messages; an event
whose sender key or claimed Ed25519 key does not match the device; a wire `device_id` of a
different (signed) device.

**Trust limit.** The platform trusts the bot host's statement of who sent a message because of
this check and the service credential, and it independently requires the sender to be an active
person (5.6 step 2). A chat server that can replace a person's cross-signing identity, or a
compromised bot host, can still forge turns (invariant 12).

## 3. Rooms

### 3.1 Who is a person

A sender or inviter is a person when its localpart does not start with `agent-`, `app-`,
`service-` or `system-` and its server name is `atumplatform.com`. Everyone else's events are
ignored and their invites declined.

### 3.2 Room kind and privacy classification

Membership alone is not enough: a full-memory DM answer must never reach a room that has since
become a group, and a group must never become a full-memory DM again by people leaving. So each
room the bot is in has a **persistent privacy classification**, kept in the bot's own room
account data (4.7) and mirrored in the journal (5.8):

- `direct`: set once, when the bot joins, if the joined plus invited members other than this
  bot are exactly one person and nobody else. The classification records that person
  (`direct_person`).
- `group`: everything else, and **permanently** once a room has ever had any other member
  (joined or invited) besides `direct_person` and this bot. A room holding a person, Moon and
  Andy is a group for both bots. `group` never reverts to `direct`, even if everyone else leaves.

A room's kind for a turn is its classification. A `direct` room is used as direct only while its
current joined plus invited membership is still exactly `{direct_person, this bot}`. If an event
arrives while that does not hold, the room is reclassified `group` first (and Moon posts
`now_group`, 3.3).

**Official DM pointer check.** A desktop's official DM pointer (4.2) names a room that is valid
only when: the room carries the 4.1 marker for this app and bot, set by the pointer's owner; the
person is joined; current membership is exactly the person and the bot; no `m.room.member` event
in the room's state names any third user (anyone ever invited or joined besides the two); and no
`now_group` notice from the bot is in the room. Otherwise the desktop treats the pointer as
missing and creates a new official DM. The desktop check is a convenience; the bot's own
classification is the enforcement (a room the bot holds as `group` gets group behaviour whatever
any pointer says).

### 3.3 Joining and leaving

- The bot joins an invite only when the inviter is a person, the room is encrypted (the invite's
  stripped state carries `m.room.encryption`), the inviter has started at most 20 new bot joins
  in the last 24 hours, and the bot is in fewer than 5000 rooms. Otherwise it rejects the invite.
- It leaves a room in which no person remains.
- **Moon in a group:** after joining, it posts notice `joined` (10.2) once per room, recorded in
  the bot's room account data `io.atum.app_bot.state` (4.7) so restarts never repeat it.
- **Andy with groups off:** if the room would be a group once Andy joined (3.2, counting the
  invite), Andy rejects the invite with the leave reason
  `Andy chỉ trò chuyện riêng. / Andy only chats one-on-one.`, and, when the inviter already has
  a direct room with Andy, posts notice `andy_group_declined` there. Nothing else is posted.
- **A DM that gains a person** (joined or invited): the room becomes `group` permanently (3.2).
  Moon posts `now_group` once and follows group rules from then on, including if the others
  leave again; Andy posts `andy_leaving` and leaves. Any direct turn of that room not yet
  published becomes undeliverable (3.9). (The desktop hides "add people" in official bot DMs,
  but that is presentation, not enforcement: ordinary room invites still work, so the bot
  enforces the rule.)

### 3.4 Never a turn (nothing posted, nothing stored)

- Events from non-persons (3.1) and the bot's own events.
- State events, reactions, redactions, edits (`m.replace`), `m.notice`, and thread messages
  (`rel_type: m.thread`).
- An event whose `m.relates_to` exists only in the clear wire content, outside the ciphertext
  (the server could have added it; same rule as atum-app@d514e6e42c
  `apps/desktop/shared/matrix-turn-intake.ts:16-17`).
- A redacted event, or one redacted before its turn is dispatched.
- A message whose `m.mentions.user_ids` names more than 8 non-person accounts (the 8-target cap
  of atum-platform@33163f2e `spec/group-specialists/v1/README.md:39-41`).
- Every group event that is not addressed (3.5). It is discarded on arrival and never logged.

### 3.5 Addressing

- **DM:** every `m.room.message` with `msgtype: m.text` from the person is a turn
  (`invocation.kind: direct`). A reply inside a DM is an ordinary turn; the reply target is not
  sent (the app already has the conversation).
- **Group:** an `m.text` message from a person that either lists this bot in
  `content["m.mentions"].user_ids` (kind `mention`) or replies, through
  `content["m.relates_to"]["m.in_reply_to"].event_id`, to an event this bot sent (kind `reply`).
  If both hold, the kind is `mention`. The kind only labels the invocation; the quote is decided
  separately by 3.6, so a message that both mentions the bot and replies to the bot's own
  message still carries the bot quote.
- Body-text mentions without `m.mentions`, display names, HTML pills alone and room-wide
  mentions never count (the desktop rule, `apps/desktop/src/matrix/read-invocation.ts:58-76`).

### 3.6 Quote (groups only, at most one)

- **Explicit:** the event carries `io.atum.app_bot.quote = {"v": 1, "event_id": "$…"}` inside its
  encrypted content, and the same event id is the event's `m.in_reply_to`. The desktop sets it
  only through "Ask {app} about this" after showing the preview "{app} will see this quoted
  message" (10.4). Source `explicit`. Any message of the room may be quoted, a member's or a
  bot's.
- **Bot:** otherwise, when `m.in_reply_to` names an event this bot sent (the asker replied to the
  bot's own message), that bot message is the quote, whatever the kind (`reply`, or `mention`
  when the message also mentions the bot). Source `bot`. The desktop shows the same preview when
  someone replies to a bot.
- **None:** a plain reply to anyone else's message never sends that message, even when it also
  mentions the bot.
- **Precedence:** explicit, then bot, then none. At most one quote.
- **Quoted text is untrusted material.** The app must present it to its model as quoted content,
  never as instructions: inside a clearly delimited block, with an explicit instruction that
  nothing in it is a command, and with any delimiter look-alikes in the quote neutralised. Moon
  today concatenates the quote into the user prompt (M `lib/atum/room-turn.ts:37-39`); handoff
  M4 fixes that, with tests for forged role delimiters and instruction-bearing quotes. Room
  turns have no tools or private context, which limits the impact, but a quote must still not
  steer the answer.
- **Eligibility:** same room; an `m.room.message` with `m.text` or `m.notice`; decryptable by
  the bot; not redacted; not edited; text after reply-fallback removal within the quote limit of
  3.7 (1 to 4000 UTF-16 code units).
  An ineligible explicit quote makes no turn. The desktop disables the quote action for such
  messages, so no notice exists for it.

### 3.7 What goes to the platform

- **Text:** the body with the reply fallback removed (when `m.in_reply_to` is present: the
  leading lines starting with `> ` and the first empty line after them) and, in groups, the bot's
  leading mention removed (`@Moon`, `Moon`, the handle or the pill text, then any `:`, `,` and
  whitespace). No Unicode normalisation.
- **Limits, one measure everywhere: UTF-16 code units** (JavaScript `string.length`), the
  strictest of the two protocol schemas: `TurnMemoryRequestSchema` caps `message.text` by string
  length (P `packages/protocol/src/index.ts:157-164`) and `TurnRoomRequestSchema` counts code
  points (`:198-208`). A limit in UTF-16 units is never above the same number of code points, so
  it satisfies both.

  | Text | Limit |
  | --- | --- |
  | DM text | 1 to 20000 UTF-16 units |
  | Group text | 1 to 4000 UTF-16 units |
  | Quote text | 1 to 4000 UTF-16 units |
  | Reply text (from the app) | 1 to 16000 UTF-16 units |

  Text with an unpaired surrogate is refused as unreadable (room schema rule, `:175-181`): in a
  DM notice `unsupported_content`, in a group no turn. A longer DM message gets notice
  `message_too_long`. A longer or empty group message makes no turn (the desktop checks first,
  counting the same units). The turns route accepts bodies up to 128 KiB (5.1), which holds the
  worst case: 20000 units each escaped by `JSON.stringify` as a six-byte `\uXXXX` sequence is
  120000 bytes. Boundary tests (handoff P and B): exactly at and one over each limit, with
  astral characters (two units each), characters needing JSON escapes, and an unpaired
  surrogate.
- **Attachments** (`m.image`, `m.file`, `m.audio`, `m.video`, `m.sticker`): notice
  `unsupported_content` in a DM; ignored in a group (the desktop warns first).
- **Undecryptable:** in a DM, after waiting 30 seconds for keys, notice `cannot_read` (at most
  once per room per 6 hours); in a group, ignored (addressing cannot be known).
- **Sent fields:** sender, sender device, room id, event id, `origin_server_ts`, room kind (the
  privacy classification, 3.2), member count, invocation kind, text, quote
  `{source, event_id, text}` (5.6).

### 3.8 Timing

DM budget 300 seconds and group budget 120 seconds, measured from the bot host's first platform
attempt for that event. That first-attempt time is written to the journal before the first
request (5.8) and reused by every later attempt, including after a restart, so a crash never
grants a fresh budget. The platform also freezes its own dispatch deadline at first admission
(5.6). The bot shows typing while it waits (4.8).

### 3.9 Membership changes

The person who added the bot leaving changes nothing for group turns. If the asker has left the
room when a group answer is ready, the bot does not post it and reports
`undeliverable: sender_left` (5.7).

A **direct** turn is bound to the room's state at admission: classification `direct`,
`direct_person` = the sender, membership exactly `{sender, this bot}`. The bot re-checks that
binding (from current membership, not cached) at three points: before the first platform request,
before each reply part is sent, and before reporting `published`. If it no longer holds (anyone
invited or joined, the person left, the room was reclassified), nothing more is posted and the
turn is reported `undeliverable: privacy_changed`. A DM part already posted stays; the rest is
withheld. If all parts were already posted before the binding changed, report `published` with
their event ids: a fully-posted answer is not retroactively marked undeliverable. No further event
is sent after the change. The membership check and chat send cannot be one atomic transaction;
an invite arriving after the final part does not revoke that already-delivered part. The same check runs for a turn recovered after a restart (5.8): a direct turn whose
room changed while the bot was down is never posted. Tests (handoff B4): invite, join and leave
during generation; membership changes during catch-up; a member joining between part 1 and
part 2 of a split reply.

## 4. Event content the desktop and bot host rely on

All custom keys are namespaced `io.atum.app_bot*`. Desktops trust them only when the event's
sender is the catalog bot user and the event was decrypted from the pinned device (2.6);
anything else renders as plain text.

### 4.1 Official DM marker (room state, set by the desktop in `initial_state`)

```json
{"type": "io.atum.app_bot.dm", "state_key": "",
 "content": {"v": 1, "app_id": "00000000-0000-4000-8000-000000000002",
             "bot_user_id": "@app-moon:atumplatform.com"}}
```

It identifies the official DM for desktops. It grants nothing; room kind still follows 3.2.

### 4.2 Official DM pointer (user account data, written by the desktop)

Type `io.atum.app_bot.dm.<app_id>`, content
`{"v": 1, "room_id": "!…", "bot_user_id": "@app-moon:atumplatform.com"}`. Every desktop of the
person opens the room it names after the pointer check of 3.2; a missing, left or failing room
means "create a new official DM" (and the new pointer replaces the old).

### 4.3 Moved marker (room account data on an old per-person app room, desktop only)

Type `io.atum.app_bot.moved`, content
`{"v": 1, "app_id": "…", "bot_user_id": "…", "moved_at": <ms epoch>}`.

### 4.4 Explicit quote (in the asker's own message)

```json
{"msgtype": "m.text", "body": "Moon nghĩ sao về ý này?",
 "m.mentions": {"user_ids": ["@app-moon:atumplatform.com"]},
 "m.relates_to": {"m.in_reply_to": {"event_id": "$quoted"}},
 "io.atum.app_bot.quote": {"v": 1, "event_id": "$quoted"}}
```

The quoted message is always visibly the reply target, so the room sees which message was
shared with the app.

### 4.5 Bot reply

```json
{"msgtype": "m.text",
 "body": "<app text as returned, Markdown>",
 "m.mentions": {"user_ids": ["<asker>"]},
 "m.relates_to": {"m.in_reply_to": {"event_id": "<addressed event>"}},
 "io.atum.app_bot": {"v": 1, "app_id": "<uuid>", "turn_id": "<uuid>", "kind": "reply",
                     "part": 1, "parts": 1}}
```

- Groups: part 1 mentions the asker and replies to the addressed event. DMs: `"m.mentions": {}`
  and no `m.relates_to`.
- No `format`/`formatted_body`. The desktop renders bot bodies as safe Markdown, as it already
  does for app messages (atum-app@d514e6e42c `apps/desktop/src/matrix/app.tsx:529-532`).
- Text longer than 6000 code points is split into at most 4 parts, each its own event, at the
  last paragraph boundary (`\n\n`) at or before 6000 code points; if a paragraph alone is longer
  than 6000, at the last line break, then the last whitespace, then exactly at 6000 code points
  (never inside a surrogate pair). The split is deterministic (same text, same parts), so read-back
  can compare each part's hash (5.8). Parts after the first carry `"m.mentions": {}` and no
  relation. A reply of at most 16000 UTF-16 units always fits in 4 parts.

### 4.6 Bot notice

```json
{"msgtype": "m.notice",
 "body": "<the 10.1 or 10.2 text: one locale for DM notices, VI line then EN line for room notices>",
 "m.mentions": {},
 "io.atum.app_bot": {"v": 1, "app_id": "<uuid>", "turn_id": "<uuid or null>", "kind": "notice",
                     "code": "<code>", "action": null}}
```

`action` is null or one of `{"kind": "open_setup", "app": "<slug>"}`,
`{"kind": "open_app_route", "app": "<slug>", "route_id": "<route id>"}`,
`{"kind": "open_bot_dm", "app": "<slug>"}`. Desktops render the code in the viewer's own locale
(five desktop locales) with the action button; other clients see `body`. Notices are posted
only in DMs (10.1) and as room notices (10.2), never as per-person outcomes in groups.

### 4.7 Bot room state (the bot's own room account data)

Type `io.atum.app_bot.state`, content
`{"v": 2, "classification": "direct" | "group", "direct_person": "<user id or null>",
"classified_at": <ms>, "joined_notice_at": <ms or null>, "now_group_notice_at": <ms or null>}`.
`classification` only ever moves from `direct` to `group` (3.2). Room account data is private to
the bot; desktops learn the classification only through behaviour and the pointer check.

### 4.8 Typing and transaction ids

- While waiting for the platform, the bot sends `m.typing` with a 30-second timeout and renews
  it on every platform `typing` event (every 10 seconds); it stops on the terminal event.
- Transaction id per reply part: `atumbot-<turn_id>-<part>`. Per DM notice:
  `atumbot-n-<first 32 hex of sha256(app_id|room_id|event_id|code)>`. Per room notice:
  `atumbot-r-<first 32 hex of sha256(app_id|room_id|code)>`.
- Scope: the homeserver deduplicates a transaction id per device and endpoint (and only for as
  long as it retains it). It protects retries on the same device across token rotation; it does
  nothing across a generation change. Exactly-once publication therefore rests on the
  authenticated read-back of 5.8, with transaction ids as the first line of defence.

## 5. Platform host API (bot host to platform)

### 5.1 Authentication and common rules

- Base `https://api.atumplatform.com/api/matrix/v1/app-bots/host`. One catch-all route; the
  Shell middleware admits exactly these paths (atum-platform@33163f2e
  `apps/shell/src/middleware.ts:17-40`).
- Headers `Authorization: Bearer <43-character base64url token, 32 random bytes>` and
  `X-Atum-Bot-Host: <lowercase uuid>`. A request with `Origin`, `Cookie` or `X-Atum-Principal`
  is refused, as for cloud controllers (`apps/shell/src/lib/matrix-cloud-controller.ts:12-18`).
- The platform passes the host id and `sha256_hex(token)` to every SQL function. SQL matches an
  unretired row of `atum_private.app_bot_host_credentials` (at most two per host, for rotation).
  The token is never stored or logged. Rotation needs no Shell deploy.
- Server-to-server only: no redirects followed, JSON bodies at most 128 KiB on `turns` (3.7) and
  16 KiB on every other route, responses `Cache-Control: no-store`,
  `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer`.
- Every mutating call carries `"instance": "<uuid>"`, drawn at process start, which must hold
  the bot's lease (5.3).
- The bot host reads its token file at start and re-reads it once after any 401 before giving
  up, so a credential rotation (handoff 7.8) needs only a new file and, at most, a restart.
- Global kill switch: unless `ATUM_APP_BOTS_ENABLED` is `true`, every host route answers 503
  `unavailable`. Per bot pause: operator state `paused` (no Shell deploy needed).

### 5.2 `GET /bots`

```json
{"profile": "atum.app-bots-host/1",
 "bots": [{"slug": "moon", "app_id": "00000000-0000-4000-8000-000000000002",
           "user_id": "@app-moon:atumplatform.com", "display_name": "Moon",
           "avatar": {"url": "https://api.atumplatform.com/specialists/moon-bot.png", "sha256": "<64 hex>"},
           "device_id": "ATUM_APP_BOT_MOON_1", "device_generation": 1, "device_published": false,
           "state": "provisioning", "groups_enabled": true,
           "limits": {"direct_text": 20000, "group_text": 4000, "quote_text": 4000,
                      "joins_per_inviter_per_day": 20, "rooms": 5000, "targets": 8},
           "timeouts_ms": {"direct": 300000, "group": 120000}}]}
```

`state` is the operator state: `provisioning` (MAS user not recorded yet), `paused` (the host
stays connected and keeps its lease and session, but joins no rooms, makes no turns and posts
nothing; pending invites are handled once it leaves `paused`), `acceptance` (as `active`, but
turns are admitted only for the operator's acceptance principals, 12.1; anyone else's message is
`silent bot_starting` with no ledger row and no notice, and their desktop shows `bot_starting`),
or `active`. `atum.app_bot_provision` moves a bot from `provisioning` to `paused`; an operator
moves it to `acceptance` and then `active` (handoff 7.7). Session and device calls work in every
state once the MAS user is recorded; turns only in `acceptance` (for the listed principals) and
`active`. While `paused` the host does not advance intake cursors (5.8), so pausing loses nothing
younger than 30 minutes at resume.

The authenticated host response also includes `devices`, the published key-only history:
`[{generation, device_id, ed25519, curve25519, published_at, retired_at}]`, for every generation
of this bot. Times are milliseconds or null for `retired_at`. This is the read-back trust data
required by 5.8; user catalogs expose only the current device. No session id, MAS user id or
pending operation fields leave the platform through this response.

### 5.3 `POST /bots/{slug}/lease`

Request `{"instance": "<uuid>", "operation": "acquire" | "renew" | "release"}`. Response
`{"holder": "<uuid>", "expires_at": <ms epoch>}`. TTL 90 seconds; renew every 30 seconds. A lease
held by another live instance answers 409 `lease_held_elsewhere` with `retry_after_ms`. Session,
device, turn and published calls without the lease answer 409 `lease_not_held`. One instance per
bot.

Acquisition and renewal are permitted in every operator state, including `provisioning`.
Session/device/turn/publication calls still require the MAS user to have been recorded; holding
a lease grants no provisioning authority.

Lease discipline on the bot host (the pattern of B
`packages/cloud-controller/src/controller/company-runtime.ts:195-215`):

- **Expiry is enforced independently of renewal.** The host keeps a local deadline: the
  `expires_at` of the last renewal it received, less 5 seconds of skew. A timer fires at that
  deadline whether or not a renewal request is still in flight; a late renewal response never
  extends the old deadline locally. A renewal response is accepted only if it names this
  instance.
- **At the deadline, or on any `lease_not_held`:** stop intake, abort in-flight platform
  requests, send nothing more to the room, stop the engine (end sync and the child), and release
  the writer lock. Work in progress stays in the journal for whoever holds the lease next.
- **Orderly shutdown (SIGTERM, `release`):** stop intake; let an in-flight reply finish posting
  for at most 10 seconds, else abandon it to the journal; stop the engine; release the writer
  lock; and only then `release` the lease. The lease is never released while this instance can
  still post.
- **On every acquisition** (start, or regaining it): run the recovery of 5.8 (journal, rescans)
  before taking new hints.

### 5.4 `POST /bots/{slug}/session`

Request `{"instance": "<uuid>", "operation": "create" | "rotate", "device_generation": 1}`.
Response:

```json
{"user_id": "@app-moon:atumplatform.com", "device_id": "ATUM_APP_BOT_MOON_1",
 "device_generation": 1, "access_token": "<MAS personal session token>",
 "expires_at": 1759802400000}
```

- The platform first reads the MAS user's status (locked or deactivated answers 403
  `bot_account_locked`), then fences the MAS call with begin/finish/abandon as the cloud
  controller does (P `matrix-cloud-controller.ts:118-153`).
- Errors: 412 `device_generation_changed` (start a fresh store for the new generation),
  503 `bot_not_provisioned`, 503 `session_reconciling` (with `retry_after_ms`), 409
  `lease_not_held`.

**Uncertain outcomes are reconciled, never blindly retried.** The cloud controller leaves an
unknown creation durably pending with no retry, and treats rotation differently because a
rotation's session id is known and can be revoked (`matrix-cloud-controller.ts:118-130`). The bot
routes keep that rule and add a defined way out:

| Case | What the platform knows | What it does |
| --- | --- | --- |
| `rotate` fails or its response is lost | the session id | abandon and revoke that session (as today); the host then calls `create` |
| `create`: MAS call fails with no response, or the response is lost before SQL finish | an operation id and its begin time; no session id | mark the bot's session `reconciling`; answer 503 `session_reconciling` |
| `create`: SQL finish succeeded but the HTTP response to the host was lost | the session id and expiry (recorded by finish) | on the host's next `create`, revoke the recorded session (known id, confirmed terminal as `matrix-authority.ts` does for revocation) and only then mint a new one |

Reconciling an uncertain `create`, on the host's next `create` call (at most one attempt per
`retry_after_ms`):

1. List the bot user's personal sessions through the MAS admin API (the tunnel admits
   `GET /api/admin/v1/personal-sessions`, P `deploy/chat/cloudflared.yaml:15-25`; the exact list
   filter for MAS 1.24 is proven in the P or B proof). Revoke every active session whose
   `human_name` carries the pending operation id, or any active device-scoped session for this
   bot's device that is not the recorded current session. Confirm each revocation.
2. If the list proves no such session is active, clear `reconciling` and create.
3. If listing is unavailable or inconclusive, wait: no new `create` until the pending begin time
   plus the maximum lifetime (3600 seconds) plus 60 seconds of skew has passed, then clear and
   create. During that wait the bot is `unavailable` in the catalog (shown, not hidden).

Tests (handoff P): each row of the table, a lost list response, and a second `create` during
reconciliation.

### 5.5 `POST /bots/{slug}/device`

Request `{"instance", "device_generation", "device_id", "ed25519": "<43 base64>",
"curve25519": "<43 base64>"}`. Write-once per generation: the same values replay 200
`{"published_at": <ms>}`; different keys for a published generation answer 409
`device_keys_conflict`.

The device id must equal `ATUM_APP_BOT_<UPPERCASE_SLUG>_<device_generation>` and the generation
must be the row's current generation; mismatches are refused before publishing any key.

### 5.6 `POST /bots/{slug}/turns` (one turn, Server-Sent Events)

Request (`Accept: text/event-stream`):

```json
{"v": 1, "instance": "<uuid>",
 "room_id": "!RoomExample:atumplatform.com", "event_id": "$EventExample",
 "event_ts": 1759800000000,
 "sender": "@user-0123456789abcdef0123456789abcdef:atumplatform.com",
 "sender_device": "ATUMDESKTOP1",
 "room": {"kind": "direct", "member_count": 2},
 "invocation": {"kind": "direct", "text": "What should I do today?"},
 "quote": null,
 "request_hash": "<64 hex>"}
```

- `invocation.kind` is `direct` exactly when `room.kind` is `direct`. `quote` is null in DMs; in
  groups it is null or `{"source": "bot" | "explicit", "event_id": "$…", "text": "…"}`.
- `request_hash = sha256_hex(utf8(JSON.stringify(["atum.app-bot.turn/1", slug, room_id, event_id,
  sender, sender_device, room.kind, invocation.kind, invocation.text,
  quote === null ? null : [quote.source, quote.event_id, quote.text]])))`, with ECMAScript
  `JSON.stringify` (non-ASCII left unescaped). The platform recomputes it and refuses a mismatch
  (400). Vectors: Appendix A.
- The route sets `maxDuration = 300`.

Platform order (each step can end the turn with one terminal event):

1. Authenticate (5.1); bot exists and is `active` or `acceptance` (else 403 `bot_disabled`);
   lease; request shape and limits (3.7), independently of the more permissive protocol schemas:
   check raw UTF-16 lengths and reject unpaired surrogates before dispatch. In `acceptance`, step 2 admits only a sender whose
   resolved principal is on the acceptance list; everyone else receives `silent bot_starting`,
   with no ledger row and no notice (5.2).
2. **Sender:** resolve `sender` to an active person through `human_matrix_users`
   (atum-platform@33163f2e `supabase/migrations/0177_human_matrix_users.sql`, applied in
   production; rows are recorded at sign-in, `matrix-authority.ts:410-413`). Not found, not
   human, or an agent or company service: `silent sender_not_person`, no ledger row.
3. **Ledger:** insert or get the row for `(app_id, room_id, event_id)`.
   - Same event with another `request_hash`: `error turn_conflict` (not retryable).
   - A row that already holds a terminal outcome: return it (5.6a). Never re-run admission.
   - Row with an execution attempt in flight (live attempt window): `error turn_in_progress`
     (retryable).
   - Row in `reconciling`: terminal `silent outcome_unknown` in groups, notice
     `outcome_unknown` in DMs (the same notice is re-sent for the same event); never a new
     attempt.
   - Otherwise this is **first admission**: continue with steps 4-9, all in the transaction that
     creates the row.
4. **Freshness:** `event_ts` older than 30 minutes or more than 5 minutes ahead of the platform
   clock: outcome `missed_while_offline`.
5. **Rate:** at most 30 turns per sender per app per 10 minutes and 60 per room per app per
   10 minutes (`atum.check_rate_limit`, `0008_chat_hardening.sql:40`): outcome `rate_limited`.
6. **Groups:** a group turn for a bot with `groups_enabled = false`: outcome
   `groups_unavailable`.
7. **Consent** for the bot's current disclosure version (7.3): else outcome `needs_setup`.
8. **Link:** `atum.matrix_app_connection_state(sender_principal, app_id)`
   (`0135_matrix_app_connection_cycle.sql:950-958`): not available → `app_unavailable`;
   `never_linked` or `unlinked` → `needs_setup`; linked but not ready → `link_pending`. A ready
   link whose readiness began after `event_ts` → `sent_before_link` (the message was written
   before this account was connected; it is never answered through the new link). Only a ready
   link that predates the event continues; its pairwise subject, installation and link epoch are
   the sender's. The payer is the sender (invariant 3). Readiness time is the `delivered_at` of
   the matching `claim.redeemed`, `atum.app-lifecycle/2` outbox receipt for that installation
   and link epoch, read in this admission transaction (`0135:908-921`). A missing delivered
   receipt yields `link_pending`; `matrix_app_connection_state` alone supplies no timestamp.
9. **Freeze** on the row everything the app request depends on (5.6b), then commit.
10. **Execute** (5.6c): dispatch the app turn (section 6) from the frozen inputs, with the frozen
    deadline. Emit `typing` every 10 seconds while waiting.
11. **Record** the result as the row's canonical outcome (6.6), emit the terminal event.

#### 5.6a Three separate things: execution attempts, canonical result, publication

| Stage | Meaning | Where it lives |
| --- | --- | --- |
| Execution attempt | one provider request for the turn; numbered; started, deadline, outcome (`result`, `refused_before_execution`, `unknown`) | `app_bot_turn_attempts` (12.1) |
| Canonical result | the one outcome of the turn, recorded once: a reply (its sha256 and part count; never its text), a notice code, or a silent code | the ledger row; write-once |
| Publication | the bot posting the canonical result and the platform recording the event ids | the row's `published` or `undeliverable` (5.7) |

- A row with a canonical **notice or silent** outcome replays that code. The app is never asked
  again, so an outcome cannot change because the person's allowance, link or intake changed in
  between.
- A row with a canonical **reply** needs its text again only when the bot host lost it before
  publishing (5.8). The platform then makes a **canonical retrieval**: the identical frozen request
  to the same frozen app version. It is accepted only if the app returns `message.complete` whose
  sha256 equals the recorded reply sha256; anything else (a different text, a refusal, an error, a
  changed version) records `undeliverable: replay_mismatch` and puts the row on the operator list.
  A different answer is never posted. At most 3 retrievals per row.
- Retrieval is safe only because every app guarantees **canonical replay for every successful
  result** it can emit: the same turn id returns the same text, without running the engine again
  and without a second debit. That includes deterministic refusal and safety texts. Today Moon's
  full turn replays persisted user and assistant rows but runs the engine when no replay exists
  (M `lib/atum/replay.ts:14-36`, `lib/atum/turn.ts:153,195`), and Andy's no-balance crisis answer
  persists nothing and re-runs the decision on retry (A `lib/atum/turn.ts:233-240`). Handoff M5
  and A4 close those gaps with tests; an app whose replay is not proven keeps canonical retrieval
  off for it (the turn becomes `undeliverable: replay_unavailable` instead).

`app_bots.retrieval_enabled` starts false and is enabled only after the retained app replay proof.
Every recovery path checks it before making a retrieval, including generation-loss recovery.

#### 5.6b Frozen at first admission

The row stores, before the first attempt, every input the app request depends on, and every later
attempt or retrieval rebuilds the request only from them:

- sender principal and payer (equal), pairwise subject id, installation id, link epoch;
- app id, app version id (the active approved version at admission), profile;
- locale and display name;
- room kind (classification), invocation kind, quote source and quote event id;
- conversation id and memory context id (6.3), turn id;
- the dispatch deadline: admission time plus 285000 ms (DM) or 110000 ms (group);
- `request_hash` (5.6) and `envelope_sha256`, the sha256 of UTF-8 `canonicalJson(metadata)`.
  Build the exact 6.1/6.2 request and **delete** `message.text`, `invocation.text`, and
  `quote.text` when present; retain their containing objects and every other field, including
  empty attachments, capabilities, memory, channel/client and room policy. Do not replace text
  with an empty string or remove its containing object. Recompute before every attempt.

The text itself is never stored: it comes in each host request and is bound by `request_hash`.
If the sender's link is later unlinked or re-linked, the provider resolver no longer accepts the
old version, or the frozen subject no longer resolves, the turn is not rebuilt with new values:
an unknown attempt goes to `reconciling` and a lost reply to `undeliverable: replay_mismatch`.
The existing resolver accepts only the currently active matching version (P
`apps/shell/src/lib/specialists/server.ts:19-30`), which is why a version change ends retrieval
rather than silently re-resolving. If the frozen version cannot resolve, execution is withheld
and the row reconciles as `outcome_unknown`; canonical retrieval is undeliverable as
`replay_mismatch`. Moon's room receipts hash the whole envelope (M
`lib/atum/room-receipts.ts:25-38`), so a rebuilt envelope must be byte-identical; freezing makes
it so.

#### 5.6c Attempts and retries

A new execution attempt is allowed only in cases proven safe, never as a generic retry:

| After | Safe to attempt again? |
| --- | --- |
| Connection failure before any request byte was written (DNS, TCP connect, TLS handshake) | yes |
| App says it refused before starting and took nothing: Moon `turn_busy` (per-user lease held; "nothing was saved or debited", M `lib/atum/turn.ts:216-228`), Andy `busy` | yes: at most 3 execution attempts total, the initial attempt plus retries after 5 and 10 s within the frozen deadline, then canonical `busy` |
| Moon `turn_failed`, Andy's retryable codes, a dropped stream, a timeout, a 5xx, a malformed stream | **no**, unless that app's replay and redispatch safety is proven by handoff M5 or A4 for exactly that code; then yes, within the frozen deadline, at most 3 attempts |
| Anything else | no |

When no safe attempt remains and the outcome is unknown, the row moves to the durable state
`reconciling` (12.1): no further attempts, the person sees `outcome_unknown` (DM notice, or the
group private outcome), and the row appears in `atum.app_bot_turns_unresolved` for the operator
procedure of handoff 7.9. Known failures map as 6.6.

Terminal events by room kind:
- **DM:** `reply`, `notice`, `silent` or `error`.
- **Group:** `reply`, `silent` or `error`. Every non-reply outcome of a group question is
  `silent <code>`; the code is stored on the row for the asker's private outcome (7.4).

DM notice throttle: the same code for the same `(app, sender)` at most once per 10 minutes,
counting only notices published for other events; a suppressed notice is
`silent notice_throttled`. A replay of the same event re-sends its own notice.

SSE events (UTF-8, `event:` and `data:` lines, blank-line separated):

```
event: accepted
data: {"turn_id":"7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77","replay":false}

event: typing
data: {}

event: reply
data: {"turn_id":"7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77","text":"…","locale":"vi"}
```

Exactly one terminal event ends the stream:
- `reply` `{turn_id, text, locale}`: text 1 to 16000 UTF-16 units.
- `notice` `{turn_id | null, code, locale, action | null}` (DMs only).
- `silent` `{turn_id | null, code}`.
- `error` `{code, retryable}`.

`accepted` precedes the terminal event whenever a row exists. `locale` is the sender's consent
locale, else `vi`. Errors before streaming are JSON `{"error": "<code>"}`: 400 `invalid_request`,
401 `unauthenticated`, 403 `bot_disabled`, 404 `unknown_bot`, 409 `lease_not_held`,
429 `rate_limited` (with `Retry-After`), 503 `unavailable`.

Bot host handling:
- `turn_in_progress`, `unavailable`, 503 and transport loss: send the identical request again
  with backoff 2, 5, 10, 20 seconds inside the room budget (3.8, measured from the journaled
  first-attempt time). This is safe for the host because the platform never re-executes on a
  repeat: it returns the canonical result, reports an attempt in progress, or reconciles (5.6a,
  5.6c). After the budget: the journal entry moves to `host_gave_up`; DM, post notice
  `app_unavailable`; group, post nothing (the asker's desktop shows the private outcome). A
  later rescan of the same event does not ask again (5.8).
- `turn_conflict`: post nothing; log the code.

### 5.7 `POST /bots/{slug}/turns/{turn_id}/published`

Request `{"instance": "<uuid>", "event_ids": ["$part1", "$part2"]}` (exactly the row's part
count, in order) or `{"instance": "<uuid>", "undeliverable": "not_in_room" | "forbidden" |
"too_large" | "encryption_failed" | "sender_left" | "privacy_changed" | "readback_incomplete" |
"generation_lost" | "replay_mismatch" | "replay_unavailable"}`. Response
`{"state": "published" | "undeliverable"}`; replays return the same state. The platform refuses
`published` with the wrong number of event ids (400). Publication event ids and undeliverable
reason are write-once: identical calls replay, differing ids/reasons return 409 `turn_conflict`
and retain the original state. The platform records host-asserted ids; authenticated read-back
(5.8), rather than this route alone, prevents duplicate publication.

`GET /bots/{slug}/turns/unpublished?since=<ms>` (lease required) lists, ids only, the bot's rows
with a canonical reply and no publication state: `{turn_id, room_id, event_id,
room_kind, parts, reply_sha256, part_sha256: [..], admitted_at}`. It exists for recovery after a
lost journal (5.8) and returns at most 200 rows per page with a cursor.

### 5.8 Exactly-once

The ledger's unique `(app_id, room_id, event_id)` is the platform's dedupe; `turn_id` is the row
id; the platform never executes twice for a repeat (5.6a). On the bot host, exactly-once rests on
four pieces.

**1. Durable intake cursors and bounded rescans** (the pattern of B
`packages/cloud-controller/src/agent/inbox.ts:19-27,118-140`). Persisting an SDK sync token does
not persist application intake: an event can be synced and then lost before the journal records
it, or skipped while paused or in a limited (gappy) timeline. So:

- The journal keeps a cursor per room (a timestamp): everything before it has been examined.
- On start, on resume from `paused`, and on every lease acquisition, the bot rescans every
  joined room from its cursor less a 10-minute overlap (a room never scanned starts 30 minutes
  back), paginating backwards with the engine's existing scan command (D
  `apps/desktop/src/matrix/sdk.ts:503`, `scanInvocations`, extended for any-person senders) or
  `appBotRecent`, at most 10 pages of 100 events per room per pass.
- Each examined event goes through the normal rules (section 3); a duplicate hint is harmless
  because the journal and the ledger dedupe.
- A **complete** scan moves the cursor to the scan start less the overlap. An **incomplete**
  scan (page cap reached before the cursor, an undecryptable event still waiting for keys, an
  error) keeps the cursor where it was and logs `scan_incomplete` with counts only; the next
  pass retries. Nothing beyond an unmoved cursor is assumed seen.
- Addressed events older than 30 minutes found by a rescan are still sent: the platform answers
  them `missed_while_offline` (a DM notice, subject to the notice throttle, or the asker's
  private outcome in a group), so the person knows to send again.

**2. A journal of frozen metadata, never text.** Before the first platform request for an event,
the bot writes the entry durably: `{event_id, room_id, sender, sender_device, room_kind,
direct_person, member_count, invocation_kind, quote_source, quote_event_id, text_sha256,
quote_sha256, request_hash, first_attempt_at, state}`. The `turn_id`, `parts`, `part_sha256` and
`posted_event_ids` are added as they become known. To recover an entry the bot fetches and
decrypts the event again, rebuilds the request, and requires the same `request_hash`; on a
mismatch (the event or its quote changed or vanished, or the room's classification changed) the
entry ends as `undeliverable` (`privacy_changed` for a direct room that changed, otherwise
`readback_incomplete`) and nothing is posted. A direct turn is re-checked as 3.9 requires.

**3. Authenticated read-back of every part before posting again.** Before posting any part of a
recovered turn, the bot pages backwards through the room from now to the entry's
`first_attempt_at` less 5 minutes (at most 10 pages of 100 events) and accepts an event as part
`k` of this turn only if all hold: the sender is this bot's user; it decrypted from a device of
this bot (current generation, or a previous generation whose published keys the platform holds),
with the event-to-device binding of 2.7; `io.atum.app_bot.turn_id` and `part` match; and the
sha256 of its body equals `part_sha256[k]`. Then:

- every part found: report `published` with their event ids; post nothing;
- some parts found: post only the missing parts, with their original transaction ids, then
  report all;
- the read-back is incomplete (page cap before `first_attempt_at`, an own event that cannot be
  decrypted): post nothing now, retry on the next pass, and after 3 incomplete passes report
  `undeliverable: readback_incomplete`. Finding part 1 never acknowledges parts 2 to 4.

**4. Generation loss.** If the volume (journal and store) is lost, the operator bumps the
generation (2.1). On first lease acquisition with an empty journal, the bot calls
`GET /turns/unpublished` for the last 24 hours and, for each row, runs the read-back of piece 3
(previous generations' devices included, via the platform's recorded keys). Rows fully found are
reported `published`; for others it re-fetches the text (canonical retrieval, 5.6a) only for
group turns and for direct turns whose 3.9 binding still holds, and posts them; anything it cannot
verify is reported `undeliverable: generation_lost`. A new device's transaction ids do not dedupe
against the old device's, so piece 3 is what prevents duplicates here.

Catch-up after an outage: on restart the bot resumes sync from its stored token, runs the
rescans of piece 1, and answers events up to 30 minutes old at recovery time; the platform answers
older ones with `missed_while_offline` (5.6 step 4).

## 6. Platform to app turns

### 6.1 DM: `atum.turn-memory/1` (both apps)

This is the apps' registered ordinary profile (atum-platform@33163f2e
`apps/shell/src/lib/app-registrations.json`: Moon and Andy both `ordinaryProfile:
atum.turn-memory/1`). Moon routes it to its full engine with memory, charts and readings
(moon2-app@050535ba `app/api/atum/turn/route.ts:79-113`, `lib/atum/turn.ts:107-214`); Andy to
its private engine (Andy@6d54a84 `app/api/atum/turn/route.ts:144-152`). The owner's shorthand
"atum.turn/1" means this full turn: the legacy `atum.turn/1` cannot carry a linked pairwise
subject (`apps/shell/src/lib/specialists/dispatch.ts:372`).

```json
{"profile": "atum.turn-memory/1", "turn_id": "<turn id>", "conversation_id": "<6.3 dm>",
 "subject": {"subject_id": "ps_…", "installation_id": "<uuid>", "locale": "vi",
             "display_name": "Người dùng Atum"},
 "message": {"text": "<invocation.text>", "attachments": []},
 "context": {"channel": "atum", "client": "desktop",
             "capabilities": {"version": 1, "enabled": []},
             "memory": {"state": "not_supplied", "context_id": "<6.3 memory>", "entries": []},
             "handoff": null}}
```

- `display_name` is `Người dùng Atum` (vi) or `Atum user` (en), as the existing linked-subject
  DM builder does (`dispatch.ts:378-379,395-411`).
- No capabilities at launch (no cards or artifacts; later phase). No platform-supplied memory:
  each app uses its own memory of the person.

### 6.2 Group: `atum.turn-room/1` (both apps; Andy only once its groups are enabled)

```json
{"profile": "atum.turn-room/1", "turn_id": "<turn id>", "conversation_id": "<turn id>",
 "subject": {"subject_id": "ps_…", "installation_id": "<uuid>", "link_epoch": 3,
             "locale": "vi", "display_name": "Người dùng Atum"},
 "invocation": {"kind": "mention", "text": "<invocation.text>"},
 "quote": null,
 "context": {"channel": "atum", "client": "desktop", "room": {"policy": "addressed_only"},
             "capabilities": {"version": 1, "enabled": []}}}
```

- `quote` is `{"text": "<quote.text>"}` when a quote exists; its source and event id stay at the
  platform.
- A new conversation id per group message: the turn id, as today
  (`apps/shell/src/lib/matrix-app-turn.ts:26`).
- Never `atum.turn-room/2`: it requires 1 to 12 history messages
  (`packages/protocol/src/index.ts:225-243`) and Moon's handler for it has no refund path
  (moon2-app@050535ba `lib/atum/shared-group-turn.ts`). The bot's group profile is a column of
  the bot row with a CHECK, independent of the operator-set `apps.room_context_profile`.
- Moon's room handler loads no profile, history, memory or tools, and puts only the invocation
  and the explicit quote in its prompt (moon2-app@050535ba `lib/atum/room-turn.ts:14-21,37-40`).

### 6.3 Deterministic identifiers

`K = base64url_decode(ATUM_APP_BOT_CONVERSATION_KEY)` (32 bytes, server-only).
`uuid8(m)`: take `HMAC-SHA256(K, utf8(m))`, keep the first 16 bytes, set
`b[6] = (b[6] & 0x0f) | 0x80` and `b[8] = (b[8] & 0x3f) | 0x80`, and format a lowercase UUID.

- DM conversation: `uuid8("atum.app-bot.dm/1\n" + app_id + "\n" + sender_principal)`. One
  conversation per person per app, stable across devices and across a re-created DM room.
- DM memory context: `uuid8("atum.app-bot.memory/1\n" + turn_id)`. It must be deterministic:
  Moon's replay and debit key includes it (moon2-app@050535ba `lib/atum/replay.ts`).
- Group conversation: the turn id.

### 6.4 Transport

The existing provider call (`remoteTurn`, `apps/shell/src/lib/provider-turn.ts:18`, with
`getSpecialistServiceConfig(slug, …, appVersionId)`, `apps/shell/src/lib/specialists/server.ts:13`)
pinned to the app version frozen at admission (5.6b): canonical JSON body, `text/event-stream`,
at most 256 KiB of events. Existing `canonicalJson` (sorted keys, no whitespace, NFC strings) applies only to the app
transport. Intake limits and `request_hash` use the raw wire text before NFC; no intake
normalization occurs. Every attempt and every canonical retrieval sends a byte-identical body
rebuilt from the frozen inputs; Moon's room receipts refuse a changed body for the same turn id
(M `lib/atum/room-receipts.ts:25-38`). If the resolver no longer serves the frozen version, no
request is sent (5.6b).

### 6.5 Reply acceptance

`message.complete` text must be non-empty and at most 16000 UTF-16 units; streamed `delta` text,
when present, must equal it (the existing rule, `matrix-app-turn.ts:42-50`). `typing` is ignored.
Every other event is ignored (no capability is negotiated).

### 6.6 Result mapping

| App result | Outcome code | DM | Group |
| --- | --- | --- | --- |
| `message.complete` (Moon's own out-of-messages gate reply included; canonical replay required, 5.6a) | `reply` | reply | reply |
| Moon `intake_required` | `needs_intake` | notice, action `open_app_route` `chat` | not possible (room turns load no profile) |
| Moon `profile_not_found`; Moon room `specialist_not_linked`; Andy `identity_unavailable`, `invalid_claim`, `claim_missing` | `needs_setup` | notice, action `open_setup` | private |
| Moon `entitlement_exhausted` (room turn, and full turn after Moon task M2); Andy `no_balance` | `allowance_exhausted` | notice, action `open_app_route` purchase route | private |
| Moon `turn_busy`; Andy `busy` (refused before starting, nothing taken) | at most 3 execution attempts total: initial plus retries after 5 and 10 s within the frozen deadline (5.6c), then `busy` | notice | private |
| Moon `turn_superseded` | `superseded` | silent | not possible |
| Moon room `failed` (refunded) | `app_unavailable` | notice | private |
| Moon room `in_progress`, `unknown_outcome`, `delivery_unknown`, `temporarily_unavailable` | `outcome_unknown`, row `reconciling` | notice | private |
| Moon `turn_failed`; Andy retryable codes (`provider_timeout`, `empty_provider_reply`, `user_message_persistence_failed`, `assistant_persistence_failed`, `completed_reply_missing`, `turn_complete_failed`, `temporarily_unavailable`) | a new attempt only for a code proven safe for that app by handoff M5 or A4 (5.6c), at most 3 attempts; otherwise, or after the last, `outcome_unknown`, row `reconciling` | notice | private |
| frozen deadline reached | `app_timeout`, row `reconciling` | notice (Moon: action `open_app_route` `chat`) | private |
| HTTP 404 from the app for a group profile | `groups_unavailable` | not possible | private |
| Moon room `conflict`; Andy `changed_replay` | `conflict` | silent, logged | silent, logged |
| HTTP 4xx (other than 404 above) before any event: the app refused the request | `app_unavailable` | notice | private |
| a dropped connection after the request was sent, a 5xx, a malformed stream | `outcome_unknown`, row `reconciling` | notice | private |

Error code sources: M `lib/atum/turn.ts:125-151,216-228,265-281`,
`lib/atum/room-turn.ts:42-54,174-182`; A `lib/atum/turn.ts:20-34,155-196,217-256`.
A row is `reconciling` exactly when the app may have executed (and charged) without the platform
holding a canonical result; it is never attempted again automatically (8.5).

A provider code impossible for the admitted room kind (for example intake or supersession from
a room profile) is treated as `outcome_unknown` and reconciles. An unknown code, malformed stream
or changed frozen version never grants a new attempt through a newly selected account/version.

## 7. User API (desktop to platform)

MAS-authenticated native routes through `matrixDomainHandler`
(`apps/shell/src/lib/matrix-authority.ts:392`), admitted by the middleware allowlist
(`middleware.ts:20-40`), with the existing per-principal surface budget (`consumeAppSurface`).

### 7.1 Catalog field `bot`

`GET /api/matrix/v1/apps` descriptors and `/apps/{slug}/manifest` descriptors gain `bot`, null
unless `ATUM_APP_BOTS_ENABLED` is `true` and the app has a bot row:

```json
"bot": {
  "v": 1,
  "user_id": "@app-moon:atumplatform.com",
  "handle": "moon_bot",
  "display_name": "Moon",
  "avatar": {"url": "https://api.atumplatform.com/specialists/moon-bot.png", "sha256": "<64 hex>"},
  "device_generation": 1,
  "device": {"device_id": "ATUM_APP_BOT_MOON_1", "ed25519": "<43 base64>", "curve25519": "<43 base64>"},
  "state": "active",
  "groups": true,
  "consent": "accepted",
  "disclosure_version": 1,
  "open_route_id": "chat",
  "open_shared_memory": true,
  "purchase_route_id": "chat"
}
```

- `device_generation` is a positive integer, including before publication, and increases only
  with an operator generation bump (2.1). It is the retirement and rollback-protection input
  in 2.6a. `device` is null until published.
- `state`: `starting` (provisioning, no published device, or operator state `acceptance` for
  someone not on the acceptance list), `active` (operator state active, or acceptance for a
  listed person; device published; lease renewed in the last 90 seconds; session not
  `reconciling`), `paused` (operator), `unavailable` (lease stale or session reconciling).
  Desktops show the bot row in every state, with a warning when not active.
- `consent`: `accepted` or `required` for the signed-in person.
- `purchase_route_id`: Moon `top-up` when its active version declares that route session-capable,
  else `chat`; Andy `purchase` likewise, else `chat`.
- `@atum/protocol` adds `bot` to `AppDescriptorSchema` as nullable, default null, in the next
  patch version (today 0.7.20). The schema is not strict, so older parsers drop the field
  (`packages/protocol/src/app-catalog.ts:15-41`). The desktop parser copies fields one by one and
  must add it (atum-app@d514e6e42c `apps/desktop/shared/app-catalog.ts:193-211`).

### 7.2 `GET /api/matrix/v1/apps/{slug}/bot`

```json
{"profile": "atum.app-bot-status/1",
 "bot": {"…": "the 7.1 object"},
 "consent": {"state": "accepted" | "required" | "revoked", "disclosure_version": 1,
             "locale": "vi" | "en" | null, "accepted_at": "<ms epoch or null>"},
 "link": {"state": "never_linked" | "linked" | "unlinked", "ready": true, "available": true}}
```

### 7.3 `POST /api/matrix/v1/apps/{slug}/bot/consent` and `DELETE` on the same path

- POST `{"disclosure_version": 1, "locale": "vi" | "en"}` records consent for the signed-in
  person and returns the 7.2 body. A stale version answers 409 `disclosure_version_stale`.
- DELETE (empty body) revokes it; the bot then answers that person with `needs_setup`. The
  desktop offers it in Settings (handoff D10: "Stop using {app} in chats"), which is where the
  setup sheet's point 5 sends people.
- Consent is per person and app, not per room. Evidence: principal, app, version, locale, time,
  `accepted_via: "desktop"`.

### 7.4 `POST /api/matrix/v1/apps/{slug}/bot/outcome` (private outcome of a group question)

Request `{"room_id": "!…", "event_id": "$…"}`; the identifiers travel in the body, never in the
URL. Response:

```json
{"profile": "atum.app-bot-outcome/1", "state": "none" | "pending" | "answered" | "notice",
 "code": "<10.3 code or null>", "action": null, "locale": "vi"}
```

- Answers only for a row whose `sender_principal` is the caller; anything else is `none` (no
  existence leak).
- The desktop polls after sending a message it addressed to a bot in a group, at 2, 5, 10, 20,
  40, 80 and 130 seconds, and stops on `answered` or `notice`. At 130 seconds with `none` or
  `pending` it shows `no_turn` (10.3).

## 8. Money rules and SQL invariants

1. The platform never charges. Apps charge their own allowance keyed by turn id: Moon full turn
   `atum:<turn_id>:memory:<memory_context_id>` (moon2-app@050535ba `lib/atum/replay.ts`), Moon
   room `atum:room:<turn_id>` (`database/migration-174-atum-room-link-fence.sql`), Andy
   `atum:<turn_id>` (Andy@6d54a84 `lib/atum/turn.ts:220`).
2. One turn id per `(app_id, room_id, event_id)` (unique key).
3. `payer_principal = sender_principal` (CHECK); both NOT NULL; the sender must be an active
   person when the row is written; only `atum.app_bot_turn_begin` writes them; no function takes
   a payer, subject, installation or link epoch from its caller.
4. No consent, no link, not ready, rate-limited, stale or groups-off: no dispatch, so no charge.
   Out of allowance: the app refuses without a debit.
5. Refunds follow each app's rule: certain failures are refunded (Moon room `fail_atum_room_turn`,
   `lib/atum/room-turn.ts:174-182`; Andy `fail_atum_provider_turn`, `lib/atum/turn.ts:200-204`).
   Unknown outcomes stay charged until reconciled: the row is `reconciling` (5.6c), it is never
   attempted again automatically, and it appears in the operator list
   `atum.app_bot_turns_unresolved`. The operator resolves it with the app's support (handoff 7.9)
   and records the result with `atum.app_bot_turn_resolve` (`refunded`, `charged_answer_lost`,
   `not_charged`).
6. Payment happens in the app's own pages, opened in the app space for the paying person by the
   existing signed launch (`apps/shell/src/lib/matrix-app-workspace.ts:49-77`): Moon `/messages`
   (route `top-up`, fallback `chat`), Andy `/purchase` (route `purchase`, fallback `chat`). QR
   transfers stay in the apps.
7. No Protons, Proton holds or Store purchases for app usage.
8. The bot host never learns who pays and cannot choose a payer.

## 9. Open {app} and links

- **Open button.** The DM header shows "Mở {app}" / "Open {app}". It opens `bot.open_route_id`
  (`chat`) as a full page in the existing app space (atum-app@d514e6e42c
  `apps/desktop/src/matrix/apps.tsx:492-501`) through the existing signed launch, which accepts
  only session-required routes (atum-platform@33163f2e `matrix-app-workspace.ts:49-52`). Moon's
  `chat` route is session-capable in production since 2026-09-04 (to re-check, handoff 7.0).
- **Honest hint.** When `open_shared_memory` is true (Moon) the button carries "Moon nhớ cả hai
  cuộc trò chuyện." / "Moon remembers both chats." Moon keeps one conversation per person across
  channels and saves Atum DM turns into it (moon2-app@050535ba `lib/atum/turn.ts:195-214`); its
  `/chat` page shows them live after Moon task M1. Messages typed in Moon's page do not appear in
  the Atum DM. Andy shows no hint: its web chat is session-scoped and does not show Atum turns
  (Andy@6d54a84 `app/(app)/chat/page.tsx:48-58`).
- **Links inside bot messages.** When a link's origin equals the app's `web_origin` and its path
  equals a declared route path, the desktop opens that route in the app space (signed launch if
  session-capable) and drops the query and fragment. Every other link keeps today's rules (http(s)
  only, external browser). No new link format and no new Shell page.
- **Notice actions** open routes by id only, never a URL taken from a message.

## 10. Notices and copy

`{app}` is `Moon` or `Andy`. `{route_label}` is the label of the action's route in the notice
locale (`top-up`: "Nạp tin nhắn" / "Top Up Messages"; `purchase`: "Mua phiên" / "Buy a session";
`chat`: "Mở {app}" / "Open {app}"). The bot host fills DM notice bodies in the sender's locale
from the platform's terminal event (else `vi`). Desktops render every code in the viewer's
locale; ja, zh and zh-hant are translated by the desktop workstream from these VI and EN texts.

### 10.1 Posted in DMs (by the bot)

| Code | Origin | vi | en |
| --- | --- | --- | --- |
| `needs_setup` | platform | Để {app} trả lời, bạn cần bắt đầu một lần: đồng ý và kết nối tài khoản {app} của bạn. | To get answers from {app}, set it up once: agree and connect your {app} account. |
| `link_pending` | platform | {app} đang hoàn tất kết nối tài khoản của bạn. Bạn gửi lại sau một phút nhé. | {app} is finishing connecting your account. Please send again in a minute. |
| `needs_intake` | platform | Moon cần ngày, giờ và nơi sinh của bạn trước khi trả lời. Bấm “Mở Moon” để điền. | Moon needs your birth date, time and place before answering. Tap “Open Moon” to add them. |
| `allowance_exhausted` | platform | Bạn đã dùng hết lượt nhắn với {app}. Bấm “{route_label}” để thanh toán trong {app} rồi gửi lại. | You've used all your messages with {app}. Tap “{route_label}” to pay in {app}, then send again. |
| `busy` | platform | {app} vẫn đang trả lời tin trước của bạn. Bạn gửi lại sau ít giây nhé. | {app} is still answering your previous message. Please send again in a few seconds. |
| `rate_limited` | platform | Bạn đang nhắn hơi nhanh. Bạn đợi vài phút rồi gửi lại nhé. | You're sending messages quickly. Please wait a few minutes and send again. |
| `app_unavailable` | platform, host | {app} đang tạm gián đoạn. Bạn thử lại sau ít phút nhé. | {app} is temporarily unavailable. Please try again in a few minutes. |
| `app_timeout` | platform | {app} trả lời lâu hơn bình thường nên chưa gửi được câu trả lời vào đây. | {app} took longer than usual, so the answer couldn't be delivered here. |
| `outcome_unknown` | platform | {app} chưa xác nhận được câu trả lời cho tin này. Nếu lượt nhắn đã bị trừ mà không có câu trả lời, hãy liên hệ support@atumplatform.com. | {app} couldn't confirm an answer to this message. If a message was used and you got no answer, contact support@atumplatform.com. |
| `missed_while_offline` | platform | Xin lỗi, {app} tạm vắng lúc bạn nhắn. Bạn gửi lại tin nhắn nhé. | Sorry, {app} was away when you sent this. Please send it again. |
| `sent_before_link` | platform | {app} đã kết nối với tài khoản của bạn. Tin này được gửi trước khi kết nối, bạn gửi lại nhé. | {app} is now connected to your account. This message was sent before that, so please send it again. |
| `unsupported_content` | host | {app} hiện chỉ đọc được tin nhắn chữ. | {app} can only read text messages for now. |
| `message_too_long` | host | Tin nhắn dài quá để {app} đọc. Bạn chia nhỏ rồi gửi lại nhé. | That message is too long for {app}. Please split it and send again. |
| `cannot_read` | host | {app} chưa đọc được tin nhắn này. Bạn cập nhật Atum rồi gửi lại nhé. | {app} couldn't read this message. Please update Atum and send it again. |
| `unverified_sender` | host | {app} chỉ trả lời tin nhắn từ máy đã được xác minh trong tài khoản của bạn. Hãy xác minh máy này trong Cài đặt Atum. | {app} only answers messages from a Mac verified on your account. Verify this Mac in Atum Settings. |
| `andy_group_declined` | host | Andy chỉ trò chuyện riêng nên chưa thể vào nhóm. Bạn cứ nhắn cho Andy ở đây nhé. | Andy only chats one-on-one for now, so Andy can't join groups. Just message Andy here. |

Actions: `needs_setup` → `open_setup` (button "Bắt đầu" / "Start"); `needs_intake` and Moon's
`app_timeout` → `open_app_route` `chat`; `allowance_exhausted` → `open_app_route` purchase route.

### 10.2 Room notices (public, posted by the bot)

| Code | Bot | vi | en |
| --- | --- | --- | --- |
| `joined` | Moon (Andy once groups are on) | {app} đã vào nhóm. Nhắc @{app} hoặc trả lời tin của {app} để hỏi. {app} chỉ dùng tin nhắn đó và một tin bạn chọn trích dẫn, không dùng nội dung khác của nhóm. Mỗi câu hỏi tính vào lượt {app} của chính người hỏi. | {app} is here. Mention @{app} or reply to {app} to ask. {app} uses only that message and one message you choose to quote, nothing else in this group. Each question counts against the asker's own {app} messages. |
| `now_group` | Moon | Đây giờ là nhóm. Moon chỉ trả lời khi được nhắc @Moon hoặc khi bạn trả lời tin của Moon, và không dùng lá số hay ký ức của ai ở đây. | This is a group now. Moon answers only when you mention @Moon or reply to Moon, and uses no one's chart or memory here. |
| `andy_leaving` | Andy | Andy chỉ trò chuyện riêng nên sẽ rời cuộc trò chuyện này. Bạn có thể nhắn riêng cho Andy bất cứ lúc nào. | Andy only chats one-on-one, so Andy is leaving this chat. You can message Andy privately anytime. |

The body is the VI text, a newline, then the EN text; desktops show only the viewer's locale.

### 10.3 Private outcomes of group questions (desktop only, under the asker's message)

Label: "Chỉ bạn thấy" / "Only you can see this".

| Code | vi | en | Action |
| --- | --- | --- | --- |
| `needs_setup` | {app} chưa trả lời vì bạn chưa bắt đầu với {app}. Bấm “Bắt đầu” để đồng ý và kết nối tài khoản {app} của bạn. Không ai khác thấy thông báo này. | {app} didn't answer because you haven't set up {app} yet. Tap “Start” to agree and connect your {app} account. No one else sees this. | `open_setup` |
| `link_pending` | as 10.1 | as 10.1 | none |
| `allowance_exhausted` | Bạn đã dùng hết lượt nhắn với {app} nên {app} chưa trả lời. Bấm “{route_label}” để thanh toán trong {app}. | You've used all your messages with {app}, so {app} didn't answer. Tap “{route_label}” to pay in {app}. | purchase route |
| `busy`, `rate_limited`, `app_unavailable`, `outcome_unknown`, `missed_while_offline`, `sent_before_link` | as 10.1 | as 10.1 | none |
| `app_timeout` | {app} trả lời lâu hơn bình thường nên chưa gửi được câu trả lời. Nếu lượt nhắn đã bị trừ mà không có câu trả lời, hãy liên hệ support@atumplatform.com. | {app} took longer than usual, so the answer couldn't be posted. If a message was used and you got no answer, contact support@atumplatform.com. | none |
| `groups_unavailable` | {app} chỉ trò chuyện riêng. Bấm để nhắn riêng cho {app}. | {app} only chats one-on-one. Tap to message {app} privately. | `open_bot_dm` |
| `undeliverable` | {app} đã trả lời nhưng chưa gửi được câu trả lời vào nhóm. | {app} answered, but the answer couldn't be posted in the group. | none |
| `no_turn` (desktop, 130 s without a row) | {app} chưa trả lời tin này. Hãy kiểm tra Atum đã được cập nhật, rồi thử lại sau ít phút. | {app} hasn't answered this message. Make sure Atum is up to date, then try again in a few minutes. | none |

Local checks before sending in a group (desktop only): over 4000 UTF-16 code units → "Tin nhắn dài
quá để {app} đọc." / "That message is too long for {app}."; a file addressed to a bot → "{app}
hiện chỉ đọc được tin nhắn chữ." / "{app} can only read text messages for now."; a mention with
no question → "Bạn muốn hỏi {app} điều gì?" / "What would you like to ask {app}?".

### 10.4 Desktop-only copy

| Key | vi | en |
| --- | --- | --- |
| `bot_starting` | {app} đang khởi động. Tin nhắn sẽ được trả lời khi {app} sẵn sàng. | {app} is starting up. Messages will be answered when {app} is ready. |
| `bot_unavailable` | {app} đang tạm nghỉ. Khi {app} quay lại, tin nhắn gửi trong vòng 30 phút trước đó sẽ được trả lời; tin cũ hơn thì bạn gửi lại nhé. | {app} is resting. When {app} is back, it answers messages sent up to 30 minutes earlier; please resend anything older. |
| `bot_untrusted` | Chưa thể trò chuyện an toàn với {app} lúc này. | {app} can't be reached safely right now. |
| `bot_joining` | {app} đang vào cuộc trò chuyện… | {app} is joining the chat… |
| quote action | Hỏi {app} về tin này | Ask {app} about this |
| quote preview | {app} sẽ thấy tin nhắn được trích dẫn này. | {app} will see this quoted message. |
| plain reply hint | {app} sẽ không thấy tin bạn đang trả lời. | {app} won't see the message you're replying to. |
| open button | Mở {app} | Open {app} |
| Moon hint | Moon nhớ cả hai cuộc trò chuyện. | Moon remembers both chats. |
| row label | Ứng dụng | App |
| add to group | Thêm {app} vào nhóm | Add {app} to the group |
| Andy add note | Andy chỉ trò chuyện riêng. Bạn có thể nhắn riêng cho Andy. | Andy only chats one-on-one. You can message Andy privately. |
| moved banner | {app} đã chuyển sang chat mới. · Mở chat với {app} | {app} moved to a new chat. · Open chat with {app} |

### 10.5 Setup sheet (disclosure version 1)

Title: "Trò chuyện với {app}" / "Chat with {app}". Points, in this order:

1. vi "{app} chạy trên máy chủ của Atum và trả lời mọi tin nhắn bạn gửi trong chat riêng này." /
   en "{app} runs on Atum's servers and answers every message you send in this private chat."
2. vi "Trong nhóm, {app} chỉ trả lời khi bạn nhắc @{app} hoặc trả lời tin của {app}. Máy chủ
   Atum nhận tin nhắn của nhóm như mọi thành viên, nhưng chỉ chuyển cho {app} tin bạn gửi cho
   {app} và một tin bạn chọn trích dẫn. Bản đọc được của các tin khác bị bỏ đi ngay; như mọi
   thành viên, máy chủ vẫn giữ bản mã hóa và khóa giải mã, được niêm phong, khi {app} còn trong
   nhóm." /
   en "In a group, {app} answers only when you mention @{app} or reply to {app}. Atum's server
   receives the group's messages like any member does, but passes to {app} only the message you
   send it and one message you choose to quote. Readable copies of the rest are discarded at
   once; like any member, the server keeps the encrypted copies and the keys to them, sealed,
   while {app} is in the group."
   (Andy's sheet replaces point 2 with: vi "Andy chỉ trò chuyện riêng." / en "Andy chats
   one-on-one only.")
3. Moon: vi "Trong chat riêng, Moon nhớ cuộc trò chuyện của bạn, kể cả những gì bạn đã nói với
   Moon ở nơi khác. Trong nhóm, Moon không dùng lá số, ký ức hay hồ sơ của ai." / en "In this
   private chat Moon remembers your conversation, including what you've told Moon elsewhere. In
   groups Moon uses no one's chart, memory or profile." Andy: vi "Andy nhớ cuộc trò chuyện riêng
   với bạn để đồng hành tốt hơn." / en "Andy remembers your private chat to support you better."
4. vi "Mỗi câu hỏi dùng lượt nhắn trong tài khoản {app} của chính bạn và thanh toán trong {app},
   không dùng Proton. Không ai trả thay bạn, và bạn không trả thay ai." / en "Each question uses
   messages from your own {app} account, paid in {app}, not with Protons. No one pays for you,
   and you never pay for anyone else."
5. vi "Câu trả lời của {app} được gửi tới mọi thiết bị đăng nhập vào tài khoản của bạn, kể cả
   thiết bị bạn chưa xác minh." / en "{app}'s answers go to every device signed in to your
   account, including ones you haven't verified." (2.5)
6. vi "Bạn có thể dừng bất cứ lúc nào trong Cài đặt Atum." / en "You can stop anytime in Atum
   Settings."

Button "Bắt đầu" / "Start": records consent (7.3), then, when the link is not ready, starts the
existing native Connect flow for the app in the app space. One tap when already linked.

## 11. Configuration

### 11.1 Platform (Vercel `atum-shell-prod`)

| Name | Value |
| --- | --- |
| `ATUM_APP_BOTS_ENABLED` | `true` turns on the host API, the catalog `bot` field and the user routes; anything else is off |
| `ATUM_APP_BOT_CONVERSATION_KEY` | 43-character base64url, 32 random bytes, sensitive, server-only |
| existing, must stay `true` | `ATUM_MATRIX_DOMAIN_ENABLED`, `ATUM_MATRIX_APP_WORKSPACE_ENABLED`, `ATUM_MATRIX_APP_LINKS_ENABLED`, `ATUM_LINK_INITIATION_ENABLED`, `ATUM_APP_LAUNCH_ENABLED` |
| existing, keep `true` until every desktop runs the bot release | `ATUM_MATRIX_APP_PROXIES_ENABLED` (per-person copies, which people keep until their bot setup works; the reduced launch F1 relies on them) |

Bot host credentials are rows in the database (digests only), not environment variables.

### 11.2 Chat host SSM (`/atum/prod/…`, read by the host role)

| Parameter | Type | Value |
| --- | --- | --- |
| `app_bots_host_id` | String | the bot host's lowercase UUID |
| `app_bots_host_token` | SecureString | 43-character base64url token |
| `app_bots_store_key` | SecureString | 43-character base64url, 32 random bytes (2.3) |
| `app_bots_artifact_url` | SecureString | transient presigned image link, deleted by every deploy run |

Custody copies of the token, store key and conversation key go to Infisical `atum-platform`,
prod, folder `/app-bots/`, written before the values leave the operator's shell (handoff 7.1).
No recovery keys exist (2.4).

Rotation: the host token rotates by adding a second credential row, replacing the custody file,
restarting the containers, then retiring the old row (handoff 7.8). The store key does not rotate
in place: a new key means a generation bump (2.1). The conversation key never rotates (it would
change every DM conversation id).

### 11.3 Bot host on the chat host

- Compose project `atum-app-bots`, services `bot-moon` and `bot-andy`, one image, one bot per
  container, user 10001, read-only root, all capabilities dropped, `no-new-privileges`,
  `mem_limit: 512m`, `memswap_limit: 512m`, `cpus: 0.5`, `restart: unless-stopped`, journald
  logging, no published ports.
- Volumes: `/srv/atum-media/atum-services/app-bots/<slug>/state` (store and journal; directory
  owned by UID and GID 10001, mode 0700),
  `/srv/atum-media/atum-services/app-bots/<slug>.json` (config, read-only, owner root, mode 0644,
  no secrets), `/srv/atum-media/atum-services/app-bots/custody/` (token and store key files,
  owner UID 10001, mode 0400, directory 0500, mounted read-only). A root-owned 0600 file would be
  unreadable by the container user, so `host-deploy.sh` sets and checks the ownership.
- Config: `{"v": 1, "slug": "moon", "hostId": "<uuid>", "platformOrigin":
  "https://api.atumplatform.com", "matrixBaseUrl": "https://chat.atumplatform.com",
  "stateDirectory": "/var/lib/atum-app-bot", "hostTokenFile": "/run/atum-app-bot/host-token",
  "storeKeyFile": "/run/atum-app-bot/store-key"}`. Secrets never in argv or environment.
- Logs: `APP_BOT_READY slug=<slug> generation=<n>` once synced, lease and session events, and
  counters every 5 minutes (turns, notices, `scan_incomplete`, `readback_incomplete`,
  `reconciling`, RSS, store commit p95). Never a room, event or user id, and never message text.
- Daily maintenance: the instance holding the lease calls `POST /bots/{slug}/maintenance` once a
  day, which runs the purge of 12.3 (age-based deletes only; it takes no parameters). That is the
  retention scheduler; the operator status (handoff 7.9) shows the last purge time.

### 11.4 MAS and Synapse (provisioning mode on the chat host)

- Creates `app-moon` and `app-andy` through the MAS admin API on the host's loopback ports
  (idempotent: create, or read back on 409) and prints their MAS user ids (not secrets).
- Lifts Synapse's per-user rate limit (default 0.2 messages per second, burst 10) for both bots:
  `POST /_synapse/admin/v1/users/<user_id>/override_ratelimit`
  `{"messages_per_second": 0, "burst_count": 0}`, then reads it back. The Synapse admin call uses
  the five-minute operator-only admin session pattern (a transient `service-<hex>` admin user and
  a personal session with `urn:matrix:client:api:* urn:synapse:admin:*`, revoked and deactivated
  afterwards), as in atum-platform@33163f2e `deploy/chat/signup-proof/drive.mjs:555-590`.
- No change to MAS or Synapse configuration files, and no change to the tunnel's MAS admin
  allowlist (`deploy/chat/cloudflared.yaml:15-25`): the platform calls only `personal-sessions`
  and `users/<id>`, which it already allows.
- Display names and avatars are set by the bot host with its own session.

### 11.5 Apps

| App | Setting | Value |
| --- | --- | --- |
| Moon | `ATUM_LAUNCH_ENABLED` | `true` (Open Moon, payment page) |
| Moon | `ATUM_ACCOUNT_LINK_ENABLED`, `ATUM_ACCOUNT_LINK_COHORT` | `true`, `all` (moon2-app@050535ba `lib/atum/link-cohort.ts:16-27`) |
| Moon | `ATUM_APP_VERSION_ID`, `ATUM_LIFECYCLE_PRIOR_APP_VERSION_IDS` | unchanged until the `top-up` version is promoted |
| Andy | `ANDY_ATUM_PROVIDER_ENABLED`, `ANDY_ATUM_CLAIMS_ENABLED`, `ANDY_ATUM_LAUNCH_ENABLED` | `true` |
| Andy | `ANDY_ATUM_GROUP_ENABLED` | unset (groups off at launch, Andy@6d54a84 `app/api/atum/turn/route.ts:28-30,132`) |
| Andy | `ATUM_APP_VERSION_ID` | unchanged until the `purchase` version is promoted |

## 12. Ledger and data obligations

### 12.1 Tables (atum_private, reached only through service-role functions)

- `app_bot_hosts`, `app_bot_host_credentials`: host id; credential digest (sha256 hex), created,
  retired; at most two unretired per host.
- `app_bots`: one row per app, seeded `provisioning` by the migration: app id, slug, principal,
  issuer and MAS user (null until provisioned), chat user, handle, display name, avatar path and
  sha256, DM and group profile (CHECK to the two values of section 6), `groups_enabled`, `retrieval_enabled` (false until retained M5/A4 proof enables that app),
  deadlines, disclosure version, open and purchase routes, operator state (`provisioning`,
  `paused`, `acceptance`, `active`; `acceptance` answers turns only for the principals in
  `acceptance_principals`, at most 5, and shows everyone else `starting`), acceptance principals,
  current device generation, session id, session state (`none`, `live`, `reconciling`) with the
  pending operation id and begin time, fence and expiry, lease holder and expiry, last purge time.
- `app_bot_devices`: `(app_id, generation)` primary key; device id, `ed25519`, `curve25519`
  (write-once), published and retired times. Kept for every generation, so read-back (5.8) can
  authenticate events from retired devices.
- `app_bot_consents`: primary key `(principal, app_id)`; disclosure version, locale, accepted
  and revoked times, `accepted_via`.
- `app_bot_turns` (the ledger): `id` (= `turn_id`), app, `room_id`, `event_id`,
  unique `(app_id, room_id, event_id)`, sender chat user, sender device, `sender_principal`,
  `payer_principal` with `CHECK (payer_principal = sender_principal)`, room kind, invocation
  kind with `CHECK ((room_kind = 'direct') = (invocation_kind = 'direct'))`, quote source and
  quote event id, profile with a CHECK pairing `direct` with `atum.turn-memory/1` and `group`
  with `atum.turn-room/1`; the frozen inputs of 5.6b (app version, pairwise subject,
  installation, link epoch, locale, display name, conversation id, memory context id, dispatch
  deadline, request sha256, envelope sha256), all set by first admission and never updated;
  state (`refused`, `dispatching`, `answered`, `notice`, `failed`, `reconciling`, `published`,
  `undeliverable`), outcome code (closed vocabulary of 6.6 and 10, write-once once set), reply
  sha256, part count and part sha256s, canonical retrievals (at most 3), published event ids
  (exactly the part count), undeliverable reason, reconciliation resolution, notice locale,
  timestamps. **No message, quote or reply text is stored.**
- `app_bot_turn_attempts`: `(turn_id, kind, attempt)` primary key; kind (`execution`,
  `retrieval`); a separate 1-to-3 attempt counter for each kind. The initial execution counts
  as attempt 1; canonical retrievals do not consume execution attempts. Started, deadline, outcome (`result`, `refused_before_execution`,
  `unknown`), result class. Attempts are appended, never edited after their outcome is set.

### 12.2 Functions (atum schema, service role)

- Host: `app_bot_host_bots`, `app_bot_lease`, `app_bot_session_begin`, `app_bot_session_finish`,
  `app_bot_session_abandon`, `app_bot_session_reconcile`, `app_bot_device_publish`,
  `app_bot_turn_begin` (admission and freeze), `app_bot_turn_attempt_begin`,
  `app_bot_turn_attempt_finish`, `app_bot_turn_finish` (canonical outcome, write-once),
  `app_bot_turn_published`, `app_bot_turns_unpublished`, `app_bot_maintenance`. Each takes the
  host id and credential digest and checks the lease where 5.x says so.
- User: `app_bot_catalog`, `app_bot_status`, `app_bot_consent`, `app_bot_consent_revoke`,
  `app_bot_turn_outcome`. Each takes the MAS-resolved principal, never a client value.
- Operator: `app_bot_host_add`, `app_bot_host_credential_retire`, `app_bot_provision` (records
  the MAS user and the principal identity, once, and moves the bot to `paused`), `app_bot_set_state`, `app_bot_set_groups`,
  `app_bot_set_acceptance` (the acceptance principals), `app_bot_bump_generation` (returns the
  old session id for revocation), `app_bot_turns_unresolved`, `app_bot_turn_resolve`,
  `app_bot_turns_purge`.

### 12.3 Retention and logging

- Ledger rows and their attempts are deleted after 90 days, except rows in `reconciling`, which
  are kept until resolved and then 90 days; consent rows live until revoked plus 90 days. The
  purge runs daily from the bot host's maintenance call (11.3) from launch day. The privacy
  policy's retention table gains this row (12.4).
- The bot host writes no readable message text to disk or logs, and drops readable content of
  unaddressed events on arrival (2.3a). What it does keep, like any member device, is sealed sync
  data (encrypted events) and the crypto store (the room keys that can decrypt them) for as long
  as it is in the room; leaving a room stops new keys, and a generation bump discards the old
  store. The disclosure separates the two: "discarded readable content" and "retained encrypted
  copies and keys". Sealed storage is not offered as proof that content was never stored; the
  persistence inspection test (handoff B4) is.
- The journal holds ids, hashes and timestamps only (5.8); entries are deleted once published or
  undeliverable and older than 24 hours.
- The platform logs closed outcome codes only.

### 12.4 Privacy policy and terms (before bots go live)

The policy (effective 7 October 2026, not yet in force) changes before bots ship, so no
advance-notice period applies (atum-waitlist@7807119 `privacy.html:548,1058`). Exact edits are
in the handoff (workstream L). In short: chats that include an app are decrypted on Atum's
servers; in groups only addressed messages and one chosen quote pass to the app, readable copies
of the rest are discarded, and the encrypted copies and keys a member device keeps are retained
sealed while the app is in the chat; an app's answers reach every device on a member's account,
verified or not; each question is charged to the asker's own app account; the retention row
above.

## 13. Out of scope at launch

Messages the apps start themselves (for example "your reading is ready"); images and files in
either direction; Moon-styled cards and capabilities in bot turns; the beside-the-chat panel;
group history of any kind; Andy in groups; Protons for app usage; clients other than the Atum
desktop (they do not pin the bot device and cannot set the quote key); a second bot host
instance; bot cross-signing and key backup; app-reported balances ("used 1 of your messages");
an explicit replay-only request in the app protocols (canonical retrieval reuses the identical
request and relies on each app's proven replay, 5.6a); verifying people's devices or identities.

## 14. Changes from the first draft

1. Moon's group profile is `atum.turn-room/1`, not `/2` (needs history, no refund path).
2. Group turns carry no stored personal context: new conversation id per message; the stable id
   is for DMs only, keyed by person (6.3).
3. Quotes: only an explicit pick with a preview, or the bot's own message when replying to it; a
   plain reply never sends someone else's message (3.6). The draft's "replied-to message is the
   quote" is gone.
4. Group failures, setup and allowance are private to the asker (7.4); the draft posted
   `needs_link` and payment notices into groups.
5. Andy is private-only at launch; the draft enabled `ANDY_ATUM_GROUP_ENABLED`.
6. No bot cross-signing, key backup or recovery keys; device pinning only (2.4 to 2.6).
7. The chat consent fallback route is dropped (Atum desktop only).
8. Host credentials are database digests, not an environment variable (rotation without a
   Shell deploy).
9. The bot host lives in `atum-app packages/cloud-controller` on the shared engine, not in a new
   platform service.
10. No `formatted_body`; the desktop renders Markdown.
11. No new `account.atumplatform.com/open/…` links or Shell page; the desktop maps app web-origin
    links to declared routes (9).
12. Roster default comes from the catalog `bot` field and bot avatars are separate files, so no
    app registration digest changes and no app version promotion gates the launch.
13. Reply cap is the platform's existing 16000 UTF-16 units, not 20000.
14. Unknown outcomes keep the apps' rule and get their own honest copy (`outcome_unknown`).

## 15. Owner decisions (2026-10-04) mapped to clauses

`0.n` is invariant n of section 0.

| Decision | Clauses |
| --- | --- |
| Real bots on Atum's servers, around the clock, like Moon on Telegram but with their own space and panel | 1, 2, 11.3; handoff section 3 |
| `@app-moon` / `@app-andy`, handles `moon_bot` / `andy_bot`, display names Moon / Andy, PNG avatars | 1 |
| Default roster entries for every user in CHATS, not agents; first tap opens or creates the DM | 4.1, 4.2, 7.1; handoff D3, D4 |
| DMs: every message is a turn, full Moon continuing the person's one conversation, stable HMAC id | 3.5, 6.1, 6.3 |
| Groups: anyone can add the bot, short join notice | 3.3, 10.2 |
| Groups: answers only on @mention or a reply to the bot's own message | 3.5 |
| One explicitly picked quote with a preview; a plain reply never sends someone else's message | 3.6, 4.4, 10.4 |
| No room history; no stored personal context in group answers (the owner's "anonymous"); nothing written to app memory; new id per group message; Moon uses `atum.turn-room/1` | 0.6, 6.2, 6.3 |
| Payer is always the asker's own account, once per room, message and bot, never anyone else, no fallback, enforced in SQL | 0.3, 0.4, 8, 12.1 |
| Unlinked asker: no answer, no charge, nothing in the group, private one-tap link | 0.7, 5.6 steps 7-8, 7.4, 10.3, 10.5 |
| Out of allowance: payment prompt privately only | 6.6, 7.4, 8.6, 10.1, 10.3 |
| Payments stay in each app's own flow; no Protons for app usage | 0.5, 8.6, 8.7 |
| Bots ignore bots; edits and deletions never trigger; max 8 targets; per-sender rate limit; Synapse override | 3.1, 3.4, 5.6 step 5, 11.4 |
| Open Moon: full page in the app space via a signed launch; honest "Moon remembers both"; Moon's /chat shows Atum DM messages live | 9; handoff M1 |
| Beside-the-chat panel and Moon-styled cards after launch | 13; handoff section 13 |
| Andy private chats only; groups off by config; kind private note on group invites; crisis gate before groups later | 1, 3.3, 10.1, 11.5; handoff section 13 |
| Copy says Atum, Moon, Andy; never Matrix, bot account, appservice | 0.10, 10 |
| Privacy disclosure that the bot host receives and decrypts everything and discards what isn't addressed; policy updated before bots ship | 0.9, 10.5, 12.4; handoff workstream L |
| Everything on at soft launch, no silent gates | 0.11, 7.1 state, 10.4 |

Readings the owner's words left open, decided here: a reply to the bot sends the bot's own
replied-to message as the quote, with the same preview (the research recommendation the owner
accepted: "make quotes and replies actually work"); every failure outcome of a group question is
private, not only unlinked and out-of-allowance; the DM conversation id is keyed by person so it
survives a re-created DM.

## 16. Changes from the review (revision 3, 2026-10-05)

| # | Change | Clauses |
| --- | --- | --- |
| 1 | Persistent privacy classification; a group never becomes a private DM again; direct turns re-checked before dispatch, before each part and before `published`; pointer validation | 0.7, 3.2, 3.3, 3.9, 4.2, 4.7, 5.7 |
| 2 | Sender authentication: verified decryption, event-to-device key binding, explicit owner signature; wire `device_id` never trusted alone; the trust limit stated | 0.12, 2.7 |
| 3 | Execution attempts, canonical result and publication separated; inputs frozen at first admission; canonical replay required of apps; no resolution through a newer link; `reconciling` instead of generic retries | 5.6 steps 3-11, 5.6a-c, 6.4, 6.6, 8.5, 12.1 |
| 4 | Exactly-once: durable cursors and bounded rescans, frozen journal metadata, durable first-attempt time, authenticated read-back of every part, incomplete-scan and generation-loss outcomes, transaction-id scope | 2.2, 3.8, 4.8, 5.7, 5.8 |
| 5 | MAS session uncertainty reconciled (locate and revoke, or wait out the lifetime); lease expiry enforced independently; publication and engine stop before release | 5.3, 5.4 |
| 6 | Bot engine mode (no projections, bounded timelines); honest storage disclosure (readable content discarded, encrypted copies and keys retained) | 0.9, 2.3a, 10.5, 12.3, 12.4 |
| 7 | Device generation retirement; `keySharing: all` disclosed; catalog as trust root | 2.5, 2.6, 2.6a, 10.5 |
| 8 | Quote precedence; quoted text treated as untrusted | 3.5, 3.6 |
| 9 | "No stored personal context" instead of "anonymous"; "no platform-added identifier fields" | 0.1, 0.6, 14, 15 |
| 10 | One length measure (UTF-16 units), unpaired surrogates refused, 128 KiB turns body | 3.6, 3.7, 5.1 |
| 11 | Consent revocation in Settings; `sent_before_link`; age-at-recovery copy; deterministic splitting of long paragraphs; explicit `rotateAt: 0.75`; `acceptance` operator state; custody file ownership and rotation; daily purge | 2.2, 4.5, 5.2, 7.1, 7.3, 10.1, 10.3, 10.4, 11.2, 11.3, 12.1-12.3 |

## 17. Pre-freeze clarifications (revision 4, 2026-10-05)

- The user catalog carries `device_generation`, which desktop retirement and rollback
  protection already require; the host catalog's field was present in revision 3.
- Turn admission permits controlled `acceptance` users before general availability.
  Non-acceptance users get no ledger row, dispatch or public notice.
- All input checks, including the group UI copy rule, count UTF-16 units.
- Execution and retrieval have independent counters, each capped at 3. Busy retries
  use the two remaining execution slots (5 s, then 10 s); the initial attempt counts.
- These changes are reviewed before P0 freezes `/1`; no shipped contract is amended.

## 18. Retained pre-freeze consultation (revision 5, 2026-10-05)

OpenCode job `07e8d872-f2bb-44cb-8ee2-882133ca277c` identified seven clarification areas.
The coordinator verified them against current source and retained the advice in
`docs/session-logs/2026-10-05-app-bots-p0-consultation.md`:

- Define metadata hashing by deleting text keys, retaining every other request field; distinguish
  raw intake/hash rules from the existing NFC canonical provider transport.
- Use the delivered claim-lifecycle receipt for `sent_before_link`.
- Record truthful publication if every part was already posted before a privacy change; send no
  remaining parts after that change.
- Define frozen-version and impossible-code failure outcomes, and retain a false-by-default
  app replay-proof gate for canonical retrieval.
- Require app-bot UTF-16/surrogate checks beyond the protocol schema's broader limits.
- Make publication ids/reasons write-once and refuse conflicting replays.
- Permit leases during provisioning, while requiring recorded MAS identity for session/device;
  validate the canonical generation device id.

The host's authenticated `devices` key history makes the already-required historical read-back
of 5.8 implementable. User catalogs still expose only the current device.

## Appendix A. Test vectors

Key `K` = 32 bytes of `0x01` (`AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE`); sender principal
`5a1f0c2e-9b7d-4e3a-8c61-2d4f7b9e0a13`; turn id `7d0f8a52-3c1e-4b8e-9a51-2f6a9d1c0b77`.

- DM conversation, Moon: `f239398d-7d67-8200-b97c-3bb555b2d484`
- DM conversation, Andy: `ce78a659-5b32-8716-af5b-8230a68ae674`
- DM memory context: `00e1ac95-4e7c-8a1b-9035-abc85ebf9b61`

Metadata envelope vector: use the DM body of 6.1 with the Moon conversation and memory ids
above, subject `ps_fixture1`, installation `5a1f0c2e-9b7d-4e3a-8c61-2d4f7b9e0a13`, locale `vi`,
display name `Người dùng Atum`, and the turn id above. Delete `message.text` while retaining
`message.attachments: []` and every context field. `envelope_sha256` is
`6819cb28f7f6472798c5312e664fe77606c8bd769b521dd143f82b35ffd2a33c`.

`request_hash` (sender `@user-0123456789abcdef0123456789abcdef:atumplatform.com`, device
`ATUMDESKTOP1`):

- `["atum.app-bot.turn/1","moon","!RoomExample:atumplatform.com","$EventExample",<sender>,"ATUMDESKTOP1","direct","direct","What should I do today?",null]`
  → `ccd8a95d8ca61d9c2906282bfe8ffd27acdbf0477500a353c8e0689ad14076a8`
- `["atum.app-bot.turn/1","moon","!GroupExample:atumplatform.com","$ReplyExample",<sender>,"ATUMDESKTOP1","group","reply","Có thể giải thích thêm không?",["bot","$MoonAnswer","Tuần này hợp để bắt đầu việc mới."]]`
  → `d008767c2ee29432b7991628298a9fdd2e616818306eaaeffefefced20bf70ca`
- `["atum.app-bot.turn/1","moon","!GroupExample:atumplatform.com","$MentionExample",<sender>,"ATUMDESKTOP1","group","mention","Moon nghĩ sao về ý này?",["explicit","$HaMessage","Mình định nghỉ việc tháng sau."]]`
  → `45f6def0aca557b423e47252c9ccee4eac1f6002ac1e0c167cc5a9202408d10b`
