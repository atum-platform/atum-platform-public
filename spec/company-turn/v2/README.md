# atum.company-turn/2

The frozen fixtures for the company-turn contract of `REQ-TEAMSPACE-UNIFIED-S2-RUNTIME-01`
(plan Rev 4, sections 4.4 to 4.6, 6.2, 6.3 and 6.6). This is wave U0, item 9: the bytes exist
before either side is built, so the U1 lanes (SQL, Gateway, Shell) and the U2a lanes (host,
guest plugin) each test against the same files.

Nothing in the product reads this pack yet. It is authored by `spec/company-turn/author-pack.mjs`
and checked by the two independent pack checkers:

```bash
pnpm verify:company-turn-contract
```

which runs `node spec/company-turn/author-pack.mjs --check`, `python3 spec/_tools/contract_pack.py
spec/company-turn/v2` and `node spec/_tools/contract_pack.mjs spec/company-turn/v2`.

There is no `v1` directory. Version 1 is the pilot wire (`atum.s2_company_turn`, migration 0533),
which was never written down as a pack and is not changed by this one.

## What is frozen

| Group | Messages | What it pins |
|---|---|---|
| Turn requests | `turn.reserve.request`, `turn.check.request`, `turn.settle.request` | The body the guest plugin sends for each phase. The guest names a room, an event and its own capability digest; it never names a company, agent, sender, audience, thread or notice kind. |
| Turn receipts | `turn.reserve.receipt`, `turn.check.receipt`, `turn.settle.receipt` | The one closed set of states per phase. |
| Turn row | `turn.row`, machines `spending` and `publication` | The two separate facts on a row, which combinations exist, and every legal transition. |
| Projections | `projection.account.*`, `projection.matrix_session.*` | The company-only keys the platform adds for a cohort `company` or `member` binding. |
| Gateway class | `gateway.request_headers`, `gateway.failure_classification` | The header class of a paid model request, and the failure decision table with the provider-refusal list. |
| Reference vectors | `vector.capability_digest`, `vector.payload_digest`, `vector.notice_line` | Worked digests, and the ten notice lines. |

Every phase, state, disposition, notice kind and audience has an accepted fixture; the author
script refuses to write a pack that lacks one.

## The closed sets

- Phases: `reserve`, `check`, `settle`.
- Spending: `open`, `closing`, `settled`. A refused event has no spending state (`spending` is null).
- Publication disposition: `pending`, `reply`, `notice`, `cancelled`, `complete`. Legal transitions:
  `pending → reply`, `pending → notice`, `pending → cancelled`, `reply → cancelled`,
  `reply → complete`, `notice → cancelled`, `notice → complete`. A refused event's row is created
  directly as `notice`. Nothing leaves `cancelled` or `complete`.
- Notice kinds: `busy`, `insufficient_funds`, `daily_limit`, `unavailable`, `interrupted`.
- Audiences: `company` (role `company-cos`, the default channel, replies in the proved thread)
  and `member` (role `member-pair`, the pair room, no thread).
- `reserve` states: `reserved`, `duplicate`, `busy`, `insufficient_funds`, `daily_limit`,
  `policy_refused`, `payer_stopped`.
- `check` states: `checked`, `closed`.
- `settle` states: `settled` (with `publication`: `reply`, `notice` or `none`), `closed`.
- Every other outcome is the denial `matrix_denied`, with no row. Its transport is the existing
  boundary error and is not restated here.

Timing and names are in `parameters`: a 600 second turn deadline, a 600 second call grace, a 120
second reply window, a 60 second notice window, 180 seconds of event freshness, the header
`x-atum-company-turn`, the placeholder bearer `atum-company-turn-unbillable`, the flag
`ATUM_COMPANY_TURN_ENABLED`, and the one priced pair: alias `nguyet-thuc` for provider model
`openai/gpt-6-luna`.

## Decisions made while freezing

The plan fixes the rules; these are the points where it left a wire detail open. Each is a
decision of this pack, and a lane that needs a different answer amends the pack instead of
diverging from it.

1. **Request envelope.** `{room, event, phase, request}`: the pilot's three keys plus one `request`
   object holding the phase's own fields, matching the sixth argument of `atum.company_turn`.
2. **Digests are lowercase hex SHA-256** (64 characters), the encoding Company Work already uses
   for its run grant (`services/gateway/atum_gateway/company_work.py:60-61`). A digest can
   therefore never pass for a capability, which is 43 base64url characters; the fixtures
   `reserve.request.token-as-digest` and `request-headers.digest-as-capability` pin both directions.
   - `capabilityDigest` is SHA-256 over the 43 ASCII characters of the capability.
   - For replies, `payloadDigest` hashes the UTF-8 of the Matrix message type, one U+0000 and
     the chunk body. For notices, it hashes only the exact locked UTF-8 NFC line. The send hook
     must independently require `m.text` and the exact frozen body for that notice kind.
3. **A refusal receipt names its notice kind.** `policy_refused` and `payer_stopped` both answer
   `noticeKind: "unavailable"`; the other three name themselves. The server decides which line a
   refused event may publish; the plugin holds no mapping.
4. **`settle` carries `answered`.** `true` asks for `reply`; `false` reports that the execution
   ended without an answer and asks for `notice` with kind `interrupted`. There is no operation id.
5. **`reserved` and `checked` carry `thread` for the company audience only.** A pair receipt has
   no `thread` key at all.
6. **A notice is one chunk.** `chunkIndex` 0 of `chunkCount` 1, and its `payloadDigest` is the
   digest of one of the ten frozen lines.
7. **The account projection restates only the company-only keys.** The existing account answer's
   own keys are allowed beside them. `definitionRevision`, `persona` and `identityRevision` are
   forbidden: the company seed refuses the first, and the other two belong to the personal path.
   `homeIdentity` is `{company, agent, role, audienceKind, audienceId, room}` plus
   `membershipIncarnation` for a pair, and its `room` equals `ownerRoom`.
8. **The Matrix device id** is `ATUM_HERMES_` followed by the agent id with its hyphens removed
   (32 lowercase hex characters), the form migration 0544 builds and Shell's equality check
   requires. The session projection carries no token: Shell mints the session.

## The provider-refusal list

`gateway.failure_classification` is a decision table: both checkers refuse a vector that states
the wrong outcome for its facts. It encodes plan section 6.2 with the list as U0-11 confirmed it
against the upstream's published error contract (no paid call was made).

| Outcome | Evidence | Record | Allocation |
|---|---|---|---|
| `proved_non_dispatch` | the call never left the Gateway | zero | released |
| `definitive_no_charge` | dispatched, and a **complete error response whose HTTP status line** is in the list | zero | released |
| `known_charge` | the success callback with usage, or a final generation record with a positive cost | that amount | resolved |
| `ambiguous` | dispatched and anything else | nothing | stays unresolved |

- **Status alone is enough for** `401`, `402`, `404`, `413`, `422`, `429`.
- **`400` and `403` need the typed error as well.** The upstream documents `400 max_tokens_exceeded`
  as generation that stopped at the output limit, and `403 content_policy_violation` and
  `403 refusal` as a filter or a model declining input **or output**. Those three are ambiguous.
  A complete response with another explicit `error_type` is a refusal. Both a missing type
  (`absent`) and an unreadable body (`unreadable`) are ambiguous. A Gateway
  that cannot read the typed error uses `provider_refusal_strict_fallback_statuses`, which drops
  both.
- **The evidence is the HTTP status line, never an error code inside a `200` body and never a
  status an SDK invented.** The upstream reports every failure after a provider accepted the
  request inside a `200` response, with `error.code` set to a status-like number; the pinned
  LiteLLM turns such a chunk into an exception carrying that number as `status_code`, and turns
  an unparsable chunk into a synthetic `400`. Both are `ambiguous` here (`statusSource`
  `body_error_code` and `sdk_synthetic`).
- **A failed call surfaces no generation id before a provider accepts it.** After acceptance the
  upstream's `200` error body carries one, but the pinned LiteLLM drops it and the Gateway's
  failure hook has none today. A generation lookup that returns zero or nothing is never proof.

Sources, hashes and the reasoning are in `docs/session-logs/2026-12-15-unified-s2-u0-preflight.md`.

## Locked notice lines

Each of the five notice kinds has an English and a Vietnamese `m.text` line. The digest in
each `vector.notice_line` and the corresponding notice `check` request is the SHA-256 of the
exact line in `spec/company-turn/notice-copy.json`, encoded as UTF-8 NFC without a trailing
newline. The company fixtures exercise Vietnamese and the member fixtures exercise English.
Either audience may use either language. Future copy changes require a new pack version.

## Identities

Every id, room, event and capability in the fixtures is synthetic (`example.invalid`, UUIDs
beginning `0a000000`). The capability `U0FixtureCapabilityNotASecret…` is a fixture string, not a
secret. No production value appears in this pack.
