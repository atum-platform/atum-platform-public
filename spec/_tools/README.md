# Contract pack checker

`contract_pack.py` and `contract_pack.mjs` check a **data-only contract pack**: a
directory such as `spec/cloud-execution/v1` holding `README.md`, `contract.json`,
the fixtures or documents it declares, and `PINNED-SHA256`. The two checkers are
written independently in the standard libraries of Python and Node; a pack is valid
only when both pass. The packs of the G8 contracts slice (2026-09-29) use them:
`cloud-execution/v1`, `cloud-first-use/v1`, `drive-identity/v1` (and its `v2`, 2026-10-05), `awareness/v1` and
`launch-p0/v1`. So do the iPhone provider contracts (2026-10-05): `mobile-native-api/v1`,
`mobile-push/v1`, `agent-turns/v1`, `mobile-purchases/v1`, `apple-identity/v1` and
`account-deletion/v1`. `mobile-native-api/v1.4` (2026-11-11) is a text amendment on
`v1.3`: the phone launches every declared app page except commerce pages; its test also re-derives the base pin.

`work-route/v1` (2026-11-21, self-work slice A lane P0) is authored by `spec/work-route/author-pack.mjs` (README prose in
`readme-1.md`) and checked by `pnpm verify:work-route-contract`: both checkers, the focused relation test
`work_route_contract.test.mjs` (reference decision rules the vectors pin) and the `@atum/protocol` mirror `work-route.ts`.

`work-route/v1.1` (settlement reports) and `v1.2` (2026-11-22, self-work slice B: the Codex plan fact, the default-off consent record and its delivery inside the account sync) are additive minors authored by
`author-pack-1.1.mjs` and `author-pack-1.2.mjs` and checked by `pnpm verify:work-route-1.1-contract` and `pnpm verify:work-route-1.2-contract`.

`apple-device/v1` (2026-12-10, `REQ-APPLE-INTEGRATIONS-01` Wave 3: the iPhone Calendar, Reminders and Contacts
to-device wire) is authored by `spec/apple-device/author-pack.mjs` (README prose in `readme-1.md`) and checked by
`pnpm verify:apple-device-contract`: the author script's `--check` (no drift, and every decision vector agrees with
its reference function) and both checkers. Its `vector.*` messages are decision tables written as `anyOf` variants,
so both checkers refuse a vector that states the wrong outcome for its facts.

`apple-mac/v1` (2026-12-21, always-on native macOS Apple Calendar, Reminders, Contacts via `EventKit`/`CNContactStore`
and Notes/Mail via parameterized pinned JXA over the enrolled-Mac bridge) is authored by
`spec/apple-mac/author-pack.mjs` (README prose in `readme-1.md`) and checked by `pnpm verify:apple-mac-contract`:
the author script's `--check`, both independent checkers, and `spec/_tools/apple_mac_contract.test.mjs`.

```bash
pnpm verify:g8-p0-contracts                                  # both checkers, every pack, and their test
python3 spec/_tools/contract_pack.py spec/awareness/v1       # one pack
node spec/_tools/contract_pack.mjs --print-digest spec/awareness/v1   # when authoring a new version
```

## What a pack declares

`contract.json` is an object with:

- `contract_id`, `version` and `status` (`frozen`: a merged pack is never edited; an
  amendment is a new version directory).
- `pack_files`: every file the pin covers, sorted and unique, relative to the pack.
  `PINNED-SHA256` is outside the list. Ambient files (editor metadata, caches) are
  not pinned and cannot change the pin, except that every `fixtures/**/*.json` file
  must be declared.
- `types`: named schemas, referenced as `{"ref": "name"}`.
- `directions`: who sends a message to whom, each with `forbidden_fields`: keys that
  the receiver derives itself, so a sender in that direction must never send them,
  at any depth. This is how "the client never names its owner, payer or audience" is
  written down.
- `messages`: each with a `direction` and a `schema`.
- `invariants`: relations between fields of one message (below).
- `state_machines`: `states`, `initial`, `terminal` and `transitions`
  (`[from, to, event]`).
- `fixtures`: each names a `file`, a `message` or `machine`, and `expect`: `accept`,
  or `reject` with the `violation` category the checker must find. Every message and
  machine has at least one accepted fixture, so every shape has a worked example.

## Amendments: a new version directory

A merged pack is never edited. An amendment is a new directory beside it, and its
`contract.json` names the pack it amends in `base` (`contract`, `path`, and the base's
`sha256`, which the authoring harness re-derives from the base's own files):

- **Additive minor version** (`v1.1`): a superset of the base. The new version only adds:
  new types, directions, messages, invariants, state machines and fixtures; new optional object
  keys; new enum values; new `anyOf` variants after the base's; or moves a schema's minimum down
  or maximum up. Named scalar parameters whose meaning is itself a maximum may opt into the same
  monotonic rule; all other parameter changes are rejected. The harness enforces it: every
  base schema must be kept or widened in exactly those ways, every base direction, invariant,
  machine, route, signer and parameter kept, and every base fixture carried byte for byte. A
  consumer vendors the minor version in place of the base. `spec/device-service/v1.1` and
  `spec/agent-home/v1.1` (2026-10-05); `spec/agent-turns/v1.1` (2026-10-06, presentation
  signals), whose base is a hand-written pack the harness reads from disk and re-pins;
  `spec/agent-home/v1.2` (2026-10-11), which widens the answer, outbox-byte and schedule maxima.
  `spec/agent-home/v1.6` (2026-10-20) additively widens R3's cloud requeue attempt
  response/resume envelope while replacing the effect-none count policy with 30-minute chat and
  5-minute occurrence age windows; effectful runs retain the count of two.
- **Text amendment** (`v1.1` with no shapes): `contract.json` declares no types, messages
  or fixtures and lists its `amendments`; the base's wire is the version's wire,
  unchanged. It records which rules of the base are superseded or left dormant.
  `spec/cloud-execution/v1.1` (2026-10-05); `spec/cloud-answering/v1.1`,
  `spec/agent-conversation/v1.1` and `spec/cloud-execution/v1.2` (2026-10-10, 0.20
  plain agent rooms; `v1.2` amends `v1.1` and says which trust reports the platform
  accepts per enrollment kind, which the request body cannot carry; its A5 and A6 add the
  controller's agent definition read and instructions write, with their bodies in text);
  `spec/cloud-execution/v1.3` (2026-10-11) amends `v1.2` and records migration 0209 in text:
  a lease `acquire`'s `readiness` may carry `agentConversation: true`, and the owner's
  enrollment carries the derived `conversationReady`; `spec/cloud-execution/v1.4`
  (2026-10-11, migration 0215) amends `v1.3`: the admission's task bound counts per
  agent, and a refusal caused only by the owner's other running work is `busy`, a wait that is
  never stored, given in text.
- **Restating amendment** (`spec/company-workspace/v1.1`, 2026-10-20): the base is a README-only pack with no
  `contract.json` to extend, so the new version restates the base's wire as `v1.*` messages (fixtures show what
  the shipped parsers accept and refuse) and adds the new wire beside it, selected by a request header. It is
  authored by its own `spec/company-workspace/author-pack.mjs` (README prose in `readme-1.1.md`) and checked by
  `pnpm verify:company-workspace-contract`, which also feeds the `v1.*` fixtures to the real Shell handler.
- **Focused amendment** (`spec/company-workspace/v1.2`, 2026-10-21): an additive minor pack over the 1.1 pack that
  does not restate it. It adds the admin-created invite-link messages (create, list, preview, redeem, revoke), the
  link lifecycle and its tracing fixtures, selected by `Atum-Company-Wire: 1.2`; every 1.1 answer stays
  byte-identical. Authored by `spec/company-workspace/author-pack-1.2.mjs` (README prose in `readme-1.2.md`) and
  checked by `pnpm verify:company-invite-link-contract`.
- A change to a shape or a fixture that is not additive is a new major version (`v2`).
- A minor version's `version` is the string `"1.1"` (a major version's is an integer), so a
  tool that reads `version` must accept both.

The S1-family packs and their amendments are authored by `spec/_tools/s1/author-packs.mjs`
and checked by `pnpm verify:s1-contracts`.

## Schemas

A schema is one of:

| Form | Meaning |
|---|---|
| `{"type": "string", "min", "max", "pattern", "normalization", "notValues"}` | Length in Unicode code points. `pattern` must match the whole string; patterns use only explicit character classes, so Python and JavaScript read them alike (no `.`, `\d`, `\w` or `\s`). Optional `normalization` requires the exact Unicode normalization form (currently `NFC`). `notValues` rejects a small explicit list of otherwise valid reserved strings. |
| `{"type": "integer", "min", "max"}` | A JSON integer. Every number in a pack is an integer written without fraction or exponent, within ±2^53−1 |
| `{"type": "boolean"}`, `{"type": "null"}` | |
| `{"type": "object", "required", "optional", "additional", "minProperties", "maxProperties", "maxEncodedBytes"}` | `required` and `optional` map keys to schemas. Unknown keys are rejected unless `additional` is true. The optional property-count bounds and compact canonical JSON byte ceiling are enforced before child checks. |
| `{"type": "array", "items", "min", "max", "unique", "maxEncodedBytes"}` | The optional byte ceiling uses the same compact canonical JSON encoding as objects. |
| `{"enum": [...]}` | One of the listed strings |
| `{"const": value}` | Exactly this JSON value |
| `{"anyOf": [...]}` | At least one option matches with no violation |
| `{"ref": "name"}` | A named type |

For typed dictionaries, `additional` can be a schema instead of `true`; every
unlisted value must match it. Optional `additionalKeys` validates each dictionary
key (for example, agent-principal UUID keys). Boolean `additional` keeps its
existing meaning. The model-choice pack uses these for per-agent choice maps.

`forbidden_fields` retains exact, case-sensitive matching for literal names.
A name containing `*` matches zero or more characters case-insensitively, at every
depth, including inside arrays. The model-choice boundary uses `*token*` to reject
both `accessToken` and `refresh_token`. These rules name fields, not string values.

Apple Mac uses three optional schema bounds. String `maxEncodedBytes` counts the compact JSON string
contents in UTF-8 including escapes, excluding the two delimiter quotes.
Object `utf8ByteCount: [field, count]` requires the decoded UTF-8 byte count in a sibling integer.
Object `instantSpanMs: {start, end, min, max}` checks the named offset-bearing ISO timestamps
for valid dates and applies inclusive elapsed millisecond bounds when both are present.
Each violation is a `bound`. The `same` invariant with `matchPresence: true` also rejects
one-sided omission of optional fields.

## Invariants

`{"id", "message", "op", "left", "right", "offset", "when", "required"}` (plus
the operation-specific `output`, `prefix`, `parts`, and `separator` fields), with dotted
key paths. A path may also be an array of literal key segments, e.g.
`["io.atum.progress", "threadRootEventId"]`, for Matrix keys containing dots.
Existing dotted-string paths keep their meaning:

- `le` / `eq`: the integer at `left` is at most / exactly the sum of the integers at
  the `right` paths plus `offset`.
- `same`: the values at `left` and `right` are equal.
- `not_same`: both paths are present and their values differ.
- `prefixed_same`: the string at `left` equals `prefix` concatenated with the string at `right`.
- `difference_bounds`: `left` and `right` are safe integers whose difference `left - right` satisfies the configured `min`/`minExclusive`/`max`/`maxExclusive` bounds.
- `erase_location_coverage`: the requested, covered and per-location erase arrays are unique;
  every requested location has exactly one `erased` or `pending_offline` record; covered locations
  equal the erased records, and a complete receipt covers the full requested set.
- `sha256_b64u_join`: `output` equals unpadded base64url SHA-256 of `prefix`
  followed by the string/integer values at `parts`, joined by `separator`.
- `array_length`: the array at `left` satisfies `exact`, or the inclusive
  `min`/`max` bounds. It can be conditional with `when`.

An array schema may use `prefixItems` instead of `items` for an exact positional
tuple; its `min` and `max` must carry the tuple length. Packs may set
`require_reject_per_invariant` and `require_illegal_transition_per_machine` to
require mutation evidence for every invariant and state machine respectively.
- `sorted_unique`: every object in the array at `left` has a string at
  `element`, and those strings are unique and strictly ascending by UTF-8 bytes.
- `count_match`: exactly `count` array objects match every dotted field/value in
  `match`; Team Space uses this for the one-active-owner invariant.
- `participant_digest`: recomputes the Team Space participant digest from the
  configured company/kind/participant/output paths and canonical prefix.
- `all_same`: every element of the array at `left` has, at its `element` path, the
  value at `right`.
- `agent_sweep_v2_claim_bindings`: every projected cursor has exactly one binding
  and an admitted source with byte-identical connection, scope, descriptor and
  authority revisions.
- `agent_sweep_v2_settlement_admission`: a settlement cites the admitted snapshot
  digest, every source outcome retains its admitted binding, and cursor deltas are
  admitted successful or partial outcomes only.
- `legacy_five_key_projection`: the configured open-cursor-to-legacy mapping emits
  exactly the five named legacy keys, using `null` for an absent open-map key.
- `count_priority`: `left` is the first state in the declared `priority` list
  whose count in `right` is positive. Counts have exactly those keys and the one
  `ignored` key, all nonnegative safe integers. When only ignored sources remain,
  the state is `ignored`; when all counts are zero, it is `empty`. Priority is
  nonempty/unique, excludes `ignored`, and contains `empty`. The rule is data in
  the canonical pack, not a renderer-specific summary policy.
- `when: {"path", "equals"}` applies the rule only when that field has that value.
  A rule whose paths are absent is skipped unless `required` is true.

`fixture_relations` can apply `projected_subset` across two declared fixtures.
It projects `source.element` from every object at `source.path` and requires
each projected value to appear in the array at `target.path`. A failure is an
`invariant` violation on the target fixture. Room contracts use this to make a
missing possible-grant witness mechanically rejected by both reference tools.

## Violation categories

`type`, `missing`, `unknown_field`, `enum`, `const`, `bound`, `pattern`, `normalization`, `unique`,
`variant`, `forbidden_field`, `invariant`, `transition`.

## The pin

The digest is SHA-256 over each declared file in order: the path's UTF-8 length as 4
big-endian bytes, the path, the body's length as 8 big-endian bytes, then the body.
This is the rule the frozen `cloud-data/v1` pack already uses.

## Consumers

A provider or consumer proves conformance in its own tests by loading the pack's
fixtures: every `accept` fixture must be produced or accepted, and every `reject`
fixture must be refused with the error the pack's README names. The checkers here
prove only that the pack is self-consistent; they are not a harness for any service.

Team Space relations that exceed the data checker live in the focused
`company_workspace_1_2_contract.test.mjs` and
`company_workspace_1_3_contract.test.mjs` suites. C2 adds focused
`company_workspace_1_4_contract.test.mjs` and
`company_channel_rooms_1_1_contract.test.mjs` relation suites.
The C3 freeze adds `company_workspace_1_5_contract.test.mjs`,
`company_channel_rooms_1_2_contract.test.mjs`, and
`company_drive_files_1_2_contract.test.mjs`.

`peer_funded_slice` (company-agent native contracts) checks the existing peer
controllerTurnSlice formula on the object at `left`: safe time arithmetic,
compute 1–86,400 seconds, expiry bounded by reserved compute, and hard deadline
min(slice expiry, start + two hours) minus the positive settlement margin,
strictly after start. Default margin is 5,000ms. See atum-app
`agent/turn-runner.ts:399`; short compute, early server expiry and long funded
compute are distinct vectors. It never renews a reservation.
