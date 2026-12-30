# Atum artifact v1 — the polymorphic deliverable descriptor

`atum.artifact/1` is the storage- and language-neutral contract for describing
**any** app deliverable, in **any** state, on **any** surface, with one shape.

It is not a new invention. It is
`moon2-app/lib/deliverable-resume.ts:8-22` — `DeliverableResumeCandidate`, a
polymorphic descriptor with a type, four states including `failed` and
`start_required`, and title/body/cta carried *with the object* — promoted from
a private web-only helper consumed by a single React banner into a public
contract. Moon invented the right abstraction and used it once. This pack
generalises it, removes its URL, and freezes it.

**This directory is the normative source.** It implements no store, no route,
no renderer.

- [`artifact.schema.json`](artifact.schema.json) — JSON Schema 2020-12.
- [`errors.md`](errors.md) — the stable rejection vocabulary.
- [`conformance/vectors.json`](conformance/vectors.json) — 5 canonical
  positives and 90 adversarial negatives.
- [`conformance/validate.py`](conformance/validate.py) — a non-TypeScript
  black-box validator.
- [`INTEGRATION.md`](INTEGRATION.md) — Moon's five artifact kinds and Andy's
  ladder mapped onto it.
- [`PINNED-SHA256`](PINNED-SHA256) — frozen digests, `shasum -c` order.

Run from the repository root:

```bash
python3 -m pip install -r spec/artifact/v1/conformance/requirements.txt
pnpm verify:artifact-v1
```

---

## 1. What this supersedes, explicitly

### 1.1 `ResourcePresentationIntent = { intent: "open" }`

`packages/protocol/src/device-shared.ts:9` defines the entire panel-presentation
language as `z.object({ intent: z.literal("open") }).strict()` — a **single
literal**, i.e. one bit that can only ever be set. It is consumed at
`apps/shell/src/lib/specialists/workspace-presentation.ts:8-15` ("last
open-intent resource wins"), with a **Moon-specific natural-language regex
fallback** at `apps/shell/src/lib/specialists/panel-intent.ts:1-11` for
everything the bit cannot say. A regex over an app's own prose is the clearest
possible evidence that the type is too small.

`Panel` replaces it:

```
panel = { intent: "none" | "open" | "open_focused", view: <closed view kind> | null }
```

`none` is the value the old type could not express at all — and it is the value
most artifacts need most of the time. `open_focused` distinguishes "this is
available in the panel" from "put this in front of the user now", which is the
difference the regex fallback was trying to guess. When this pack is adopted,
`panel-intent.ts` deletes: **no client code needs to know Moon's Vietnamese
phrasing for "open the chart".**

### 1.2 `ArtifactStatusSchema = ["generating", "ready"]`

`packages/protocol/src/index.ts:198`. Two states. Moon has four, and its own
library UI renders all four (`/thu-vien` status pill,
`app/(app)/thu-vien/page.tsx:88-94`: `completed`→"Sẵn sàng",
`generating`→"Đang tạo", `failed`→"Lỗi", `paid_unstarted`→"Cần thêm dữ kiện").

The two missing states are the two that matter to a user:

- **`failed`.** Today it has nowhere to go on the wire, so a failed deliverable
  is a card that says "Đang tạo" forever. The user is told a lie by omission.
- **`start_required`.** Moon's paid-but-unstarted Birth Time Explorer purchase
  — a row in `purchases` with no artifact row yet
  (`thu-vien/page.tsx:179`). The user has paid and the object does not exist.
  Without this state the platform must either invent a fake artifact or drop
  the obligation.

`state` is therefore `start_required | generating | ready | failed`, and the
validator asserts that set is exactly those four.

## 2. Document shape

```
ArtifactSet
├─ profile      const "atum.artifact/1"
└─ artifacts    1..100 × Artifact
```

100 matches the existing `ArtifactListingResponseSchema` cap
(`packages/protocol/src/index.ts:581`). `Artifact` has an **exact** key set:

| Field | Type | Author | Notes |
|---|---|---|---|
| `artifact_id` | `^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$` | app | stable across states; the same id in `start_required` and later in `ready` is the same object |
| `kind` | namespaced id, 3..100 | app | same pattern as migration `0029` and `ActionClassSchema` |
| `state` | `start_required \| generating \| ready \| failed` | app | §1.2 |
| `reference` | `{resource_id, revision}` or `null` | app | **URL-free** — §3 |
| `presentation` | `{title, body, cta}`, locale maps, `vi` REQUIRED | **app** | the DR-5 field — §4 |
| `panel` | `{intent, view}` | app | §1.1 |
| `failure` | `{reason, retryable}` or `null` | app declares the **code**; platform authors the sentence — §5 |
| `requirement` | `{affordance_id, gate_key}` or `null` | app | §6 |

Document byte bound **65536**; canonical form
`utf8_nfc_sorted_keys_no_bom_no_duplicate_keys_safe_integers_only`, identical to
`spec/workspace/v1`.

## 3. The reference is URL-free, by construction

```
reference = { resource_id: <opaque token>, revision: <opaque token> | null } | null
```

This continues the existing `ResourceRefSchema` discipline
(`packages/protocol/src/index.ts:591-599`), whose own comment states the rule:
public and signed URLs "are minted only by the authenticated resource routes
when the workspace needs to render a resource." `url`, `href`, `link`,
`image_url`, `path`, `filesystem_path`, `embed`, and `share_token` are all
forbidden keys, scanned recursively, and `resource_id` carrying a URL is a
mandatory negative vector.

`revision` is new and is the field `DeliverableResumeCandidate` lacked. Moon's
own artifact doctrine is that "the psyche changes; every artifact is dated and
versioned" (Andy's `ARTIFACTS.md` design principle 1), and Moon re-issues
readings. Without a revision token a client cannot tell a refreshed artifact
from a cached one.

`resource_id` is opaque: it is not an app-local primary key in the clear. The
platform already maps a resource ref back to a pairwise subject token via
`resolve_action_resource_authority` (`0029:607-630`), and
`apps/shell/src/lib/actions/resource-authority.ts:30-43` validates the subject
against `^ps_[A-Za-z0-9_-]{43}$` so the artifact proxy never sees
`auth.users.id`. Nothing here weakens that.

## 4. Presentation intent — app-published, shape-validated

```
presentation = { title: LocaleMap(≤80), body: LocaleMap(≤240) | null, cta: LocaleMap(≤24) | null }
```

`vi` is REQUIRED in every map. The text rules are **byte-identical to
`spec/affordance/v1` §4** — L1 required `vi`, L2 code-point length, L3 NFC,
L4 whitespace hygiene, L5 no invisible/bidi/blank-homoglyph characters, L6 no
markup or entities, L7 no URLs, L8 no interpolation/currency/percentage
metacharacters, L9 no platform copy-key impersonation, F1 forbidden keys — and
are stated once there rather than restated here, so the two packs cannot drift.

Lengths differ because the surfaces differ: a card title (80) is not a menu row
label (40); a card body (240) is a short paragraph; a CTA (24) is a button.

**80 narrows the existing `ResourceRefSchema.title` bound of 500.** That is
deliberate: 500 characters is not a title, it is a paragraph that will be
truncated by every renderer that receives it, at a point the app cannot
predict. An app migrating to this profile must shorten titles over 80 code
points. No frozen contract changes; the narrower bound applies only to
documents declared under `atum.artifact/1`.

## 5. Failure is a code, never a sentence

```
failure = { reason: provider_error | timed_out | policy_denied | input_incomplete
                  | entitlement_required | cancelled | unsupported,
            retryable: boolean } | null
```

This is DR-5's dividing line at its sharpest. "Your reading could not be
created" is a sentence about a failure the user paid for; it carries risk, so
the **platform** authors it, from the code plus the action's declared risk
facts. The app supplies the fact. `failure_reason_is_a_sentence` is a mandatory
negative vector.

The seven codes are the union of what an app can honestly distinguish. Note
what is **absent**: there is no `uncertain`. Uncertainty is a property of an
*execution*, not of an artifact —
`docs/GENERIC-ACTIONS-AND-RECEIPTS.md:163`, "a timeout is `unknown`, not
`failed`" — and `action_executions` already carries it as a first-class state
(`0029:112-115`). An artifact whose execution is uncertain is `generating`.

## 6. `requirement` — the owed-but-not-startable state

```
requirement = { affordance_id: <affordance id>, gate_key: <opaque key> | null } | null
```

Present exactly when `state = start_required`. `affordance_id` points into the
`id` space of [`spec/affordance/v1`](../../affordance/v1/README.md), so the
client renders a generic "resume" control that re-enters the same declared
affordance — with no app-specific knowledge, and no second mechanism for
starting work.

## 7. State invariants (normative, enforced by the validator)

| # | Rule |
|---|---|
| **P1** | `panel.intent = "none"` ⟺ `panel.view = null`. An opening intent must name the closed view kind (`interactive_view \| document \| image \| file`, byte-identical to `ResourceViewKindSchema`, `index.ts:199`) the host will render. |
| **S1** | `ready` ⇒ `reference ≠ null`, `failure = null`, `requirement = null`. |
| **S2** | `generating` ⇒ `reference ≠ null`, `failure = null`, `requirement = null`. The resource id is stable before the bytes are written. |
| **S3** | `failed` ⇒ `failure ≠ null`, `requirement = null`, `panel.intent = "none"`. A failed artifact must not offer to open something that does not exist. |
| **S4** | `start_required` ⇒ `requirement ≠ null`, `reference = null`, `failure = null`, `panel.intent = "none"`. |
| **U1** | `artifact_id` is unique within the document. |
| **U2** | `(kind, reference.resource_id)` is unique among artifacts that have a reference. |
| **F1** | No key at any depth may be one of the 36 forbidden keys — authority and identity (`app_id`, `app_version_id`, `user_id`, `subject_id`, `installation_id`, `conversation_id`, `turn_id`), risk copy (`copy_key`, `consent_text`, `cost_text`, `risk_text`, `reversibility_text`, `confirmation_tier`), commerce (`price`, `amount`, `currency`, `discount`, `product_code`), chrome (`html`, `markdown`, `svg`, `script`, `onclick`, `style`, `css`, `color`, `accent`, `image_url`), and location (`url`, `href`, `link`, `path`, `filesystem_path`, `embed`, `share_token`). |

## 8. Known v1 gaps, named rather than hidden

- **No progress fraction.** `generating` is a state, not a percentage. Moon's
  Bát Tự Luận Mệnh v2 runs as three self-POSTing batches and could report
  1/3; `panel.progress` is declared by Moon but is absent from
  `SHELL_CAPABILITIES`, so there is nothing to feed today. v2 work.
- **No timestamps.** `created_at` / `completed_at` are deliberately omitted:
  the platform holds authoritative clocks, and an app-asserted completion time
  is exactly the field that gets used to fake freshness.
- **No sharing.** `share_token` is a forbidden key. Sharing is a separate
  authority decision, not a presentation fact.
- **No session-shaped artifacts.** Moon's daily Tarot pull and paid Tarot
  session are session-shaped, not document-shaped; `INTEGRATION.md` §1 records
  why they are out of scope for v1.

## 9. Compatibility status and relationship to frozen contracts

Additive. No byte of `spec/match`, `spec/claims`, `spec/workspace`, or
`spec/audience-one` changes. Once merged, do not edit v1 bytes; mint v2.

Where a future v2 of an existing contract would reference this one:

- **`packages/protocol` v1** — `ArtifactEventPayloadSchema`, `ResourceRefSchema`,
  `ArtifactStatusSchema`, and `ResourcePresentationIntentSchema` are the four
  types this descriptor generalises. A `protocol_version: 1` wire would carry an
  `atum.artifact/1` document where v0 carries the `artifact` SSE payload, and
  `ResourceRefSchema` would gain `state` (four values, not two) and `panel`
  (an object, not a single literal). Until then, the two coexist: a v0 `artifact`
  event maps onto this descriptor with `state ∈ {generating, ready}` and
  `panel.intent ∈ {none, open}` — a lossless narrowing in one direction only.
- **`spec/workspace/v2`** — `resource_kinds` (`local_file`, `app_artifact`,
  `tool_document`, `download`) and this pack's `panel.view` are two vocabularies
  describing one thing from two sides; a v2 should reconcile them, and the
  `presentation.open_resource` intent should carry `panel.intent` rather than
  a boolean `focus`.
- **`spec/affordance/v1`** — `requirement.affordance_id` points into that pack's
  `id` space. The two are designed to be adopted together and validate
  independently.
- **`0052_desktop_message_metadata_projection`** — the desktop metadata
  allowlist is migration-gated by design. Carrying an artifact descriptor to the
  desktop client requires a deliberate migration; that is platform work, and the
  gate is correct.
