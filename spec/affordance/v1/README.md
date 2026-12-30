# Atum app affordance v1 — the declarable entry point

`atum.affordance/1` is the storage- and language-neutral contract by which an
integrated app declares its own entry points — the "+" menu and its equivalents
— as data, so that Atum can HOUSE apps generically instead of integrating them
one at a time.

**This directory is the normative source.** It is a contract artifact. It is
not an implementation of the composer, the action control plane, the
certification pipeline, or any client.

- [`affordance.schema.json`](affordance.schema.json) — JSON Schema 2020-12,
  the structural gate.
- [`errors.md`](errors.md) — the stable rejection vocabulary.
- [`conformance/vectors.json`](conformance/vectors.json) — 5 canonical
  positives and 80 adversarial negatives.
- [`conformance/validate.py`](conformance/validate.py) — a non-TypeScript
  black-box validator. It imports no Atum application code, opens no socket,
  and touches no database.
- [`INTEGRATION.md`](INTEGRATION.md) — how Moon's real 5-entry menu and Andy's
  real ladder map onto this contract.
- [`PINNED-SHA256`](PINNED-SHA256) — the frozen digests of the schema and the
  vectors, in `shasum -c` order.

Run from the repository root:

```bash
python3 -m pip install -r spec/affordance/v1/conformance/requirements.txt
pnpm verify:affordance-v1
```

Requires Python 3.11+.

---

## 1. The ruling this encodes (ATUM-PLAN DR-5)

> **The app declares FACTS; the platform authors any sentence that carries
> RISK.**

- **App-published, per locale, inside `app_version`:** affordance labels, hints,
  artifact titles, tab names. The platform validates **shape only**.
- **Platform-authored from declared structured facts:** consent, cost,
  reversibility, and execution-lifecycle copy. That is today's `copy_key`
  catalogue, resolved in
  `apps/shell/src/components/audience-one-trust-experience.tsx:171-181`
  against the client allowlist in
  `apps/shell/src/lib/audience-one/browser-view-model.ts:138`. **That mechanism
  is kept exactly as it is.** No field in this contract can author it, and
  `copy_key` is a forbidden key here (rule F1), as are `consent_text`,
  `cost_text`, `risk_text`, `reversibility_text`, and `confirmation_tier`.

The acceptance test for the framework is that a second app declares its
equivalents and appears **with zero client code changes**.

## 2. Document shape

A declaration is one document per certified `app_version`:

```
AffordanceSet
├─ profile        const "atum.affordance/1"
└─ affordances    1..12 × Affordance
```

`Affordance` has an **exact** key set — every key is required, optional values
are explicit `null`:

| Field | Type | Author | Notes |
|---|---|---|---|
| `id` | `^[a-z][a-z0-9]*(_[a-z0-9]+)*$`, 3..64 | app | stable across versions; the client keys UI state on it |
| `kind` | namespaced id, 3..100 | app | **byte-identical pattern to migration `0029`** `action_kind` / `ActionClassSchema` |
| `surface` | closed enum: `composer_plus` | platform | the axis is reserved so a v2 surface is additive |
| `order` | integer 0..99 | app | ordering hint within `surface`; the host still owns final placement |
| `action_domain` | closed enum: `self \| platform \| outbound \| machine` | platform | governs risk — see §3 |
| `label` | locale map, `vi` REQUIRED, ≤8 locales, ≤40 code points | **app** | the DR-5 field |
| `hint` | locale map or `null`, ≤120 code points | **app** | |
| `icon` | closed glyph token or `null` | platform | see §5 |
| `emits` | `{envelope, action_kind}` | app | what pressing it produces — see §6 |
| `entitlement` | `{gate_key}` or `null` | app | opaque gate hint — see §7 |
| `availability` | `{visibility, requires_intake, requires_capabilities}` | app | platform-evaluable conditions only — see §7 |

Document byte bound: **16384 bytes**, canonical form
`utf8_nfc_sorted_keys_no_bom_no_duplicate_keys_safe_integers_only` — the same
canonical rule as `spec/workspace/v1`. All v1 keys are ASCII, so validator
key ordering is byte-identical across languages; a future version must define
Unicode key collation before permitting non-ASCII keys.

## 3. `action_domain` stays closed, and it is not the executor axis

`action_domain` is exactly the four values checked in
`supabase/migrations/0029_action_execution_control_plane.sql:17` and mirrored by
`ActionBlastDomainSchema` (`packages/protocol/src/index.ts:245`). It stays
closed because it is the input to the platform's own risk derivation
(`0029:390`: `self→low, platform→medium, outbound→high, machine→destructive`)
and therefore to the consent sentence the platform authors. An app that could
mint a domain could mint its own risk level.

`provider` and `device` are **not** domains. They are `executor_kind`, a
separate, platform-selected axis; migration `0029:9-11` is explicit that
"action producers describe work; they cannot choose whether Atum dispatches it
to the provider or to the owner's paired device." Declaring either as a domain
is a mandatory negative vector (`executor_kind_smuggled_as_domain`,
`device_smuggled_as_domain`), and `executor_kind` is a forbidden key.

## 4. Label rules — the normative shape validation

These apply identically to every value of `label` and `hint`. The JSON Schema
carries the ASCII-expressible half; `conformance/validate.py` carries the
Unicode half. **Both layers are normative.**

| # | Rule | Why this and not something else |
|---|---|---|
| **L1** | The map MUST contain `vi`. Other locales optional, ≤8 total, keys `^[a-z]{2}(-[A-Z]{2})?$` | Atum is Vietnamese-first. `vi` is the only locale guaranteed to render, so it is the only one that can be required. English is not required — requiring it would tax Vietnamese-only apps for no user benefit. The ≤8 ceiling keeps the document inside the byte bound and keeps review tractable. |
| **L2** | `label` ≤ **40** Unicode code points; `hint` ≤ **120** | 40 is not invented: it is the existing `ActionDetailSchema.label` bound (`packages/protocol/src/index.ts:249`), so the platform's own presentation text and an app's menu label agree. Moon's longest live entry is 13 characters ("Liên kết Zalo"), so 40 leaves ~3× headroom for German/English expansion while still fitting one line of a menu row at the client's minimum width. Counted in **code points, not bytes** — a byte bound would silently give Latin scripts three times the room of Vietnamese. |
| **L3** | NFC-normalised | Two visually identical labels with different byte sequences would defeat the digest pin, the duplicate check, and any future moderation list. NFC is the canonical form the rest of the stack already assumes. |
| **L4** | No leading/trailing whitespace, no doubled whitespace, not blank after trim | Whitespace padding is the cheapest way to fake alignment, indentation, or an "empty" menu row that is still clickable. |
| **L5** | No Unicode `Cc`, `Cf`, `Zl`, `Zp`, `Cs`, `Co`; no Hangul/halfwidth fillers `U+1160`, `U+3164`, `U+FFA0` | Bidi overrides (`U+202E`) can reverse a label so it reads as a different action; zero-width characters defeat duplicate and moderation checks; the fillers render as blank width and are the standard way to fabricate invisible padding. This is the same character class the protocol already applies to action presentation text (`index.ts:243`), extended with the blank homoglyphs. |
| **L6** | No HTML/XML tags, no Markdown link syntax `](`, no character entities `&…;` | `docs/GENERIC-ACTIONS-AND-RECEIPTS.md:45` forbids app-defined HTML and Markdown. Entities are included because they are the escape hatch a tag-only check misses. |
| **L7** | No URL schemes, no `www.`, no host-with-path, no bare high-risk authority | A label is chrome, not navigation. Every destination in Atum is resolved host-side from a resource ref; a label containing a URL is either a phishing surface or an attempt to route around that. The bare-authority check closes the `moon.vn` case that a scheme-or-path-only check would pass. |
| **L8** | No `{ } $ % < > \ \` \| ^ ~` | Two jobs in one rule. First, it removes every interpolation and template form at once (`{name}`, `${x}`, `<%= x %>`, `%s`, backtick templates) — a label is a finished string, and an app that could interpolate could inject platform-looking values. Second, banning `$` and `%` structurally prevents an app from writing **price or discount copy in a label**, which DR-5 reserves to the platform. "Giảm 50%" and "90K $" are cost sentences; they are not the app's to author. Digits stay legal, so "Nhìn lại 30 ngày" is fine. |
| **L9** | A value MUST NOT equal a platform copy key, nor match `^(proposal\|execution)\.[a-z_]+$` | Otherwise an app could render text that a user reads as platform-authored lifecycle status. |
| **F1** | No key anywhere in the document may be one of the 34 forbidden keys (`copy_key`, `consent_text`, `cost_text`, `risk_text`, `reversibility_text`, `confirmation_tier`, `executor_kind`, `price`, `amount`, `currency`, `discount`, `product_code`, `url`, `href`, `link`, `icon_url`, `image`, `image_url`, `svg`, `html`, `markdown`, `script`, `onclick`, `style`, `css`, `color`, `accent`, `app_id`, `app_version_id`, `user_id`, `subject_id`, `installation_id`, `conversation_id`, `turn_id`) | Scanned recursively, so nesting does not smuggle. Authority and identity are derived from the authenticated certification context, never from this document — the same invariant as `atum.claims/1` §1. |

## 5. Why an app cannot ship an image in v1

`icon` is a token from a closed, platform-owned glyph vocabulary
(`document`, `sparkles`, `people`, `wallet`, `link`, `calendar`, `chart`,
`message`, `shield`, `gift`, `compass`, `note`), or `null`. Apps ship no image
bytes and no image URL. Three reasons, in order of weight:

1. **An image is unreviewable copy.** Every rule in §4 exists because a label
   is text that can be checked. A raster or vector image can carry text,
   branding, a URL, a QR code, or a pixel-perfect imitation of a platform
   control, and none of L1–L9 can see any of it. Allowing images would make the
   label rules decorative.
2. **The formats are hostile.** SVG carries `<script>`, `<foreignObject>`, and
   external references; a remote image URL is a beacon that tells the app when
   and how often the user opened the menu, which is exactly the presence leak
   the URL-free resource-ref discipline exists to prevent.
3. **Icons must theme with the host.** The client renders one liquid-glass
   chrome in light and dark, at several sizes, in a Vietnamese-first layout.
   Host-owned glyphs theme; app-supplied bitmaps do not.

A v2 may add a reviewed, content-addressed, host-hosted glyph — reviewed at
certification, stored by digest, served by the platform. That is additive and
does not require changing v1 bytes.

## 6. `emits` — what pressing it produces

```
emits = { envelope: "action.request", action_kind: <namespaced id> }
```

`envelope` is a closed set with exactly one v1 member: the existing
`action.request` / `ActionProposal` path (`packages/protocol/src/index.ts:310`,
`0029:27`). The field exists so a second envelope is additive rather than
breaking.

Normative certification rules:

- **A2** `emits.action_kind` MUST differ from the affordance's own `kind`. The
  affordance class names the entry point; the action class names the work.
- **A4 (cross-document)** `emits.action_kind` MUST appear in the same
  `app_version`'s `atum.app_version_action_capabilities` rows. An affordance
  that emits an undeclared action kind is unapprovable at execution time
  (`0029` requires exactly one matching capability row), so it MUST be rejected
  at certification rather than shipped as a dead menu entry. This rule cannot
  be checked from this document alone and is therefore stated here rather than
  encoded in the validator.

Note the consequence for Moon's "Nạp tin nhắn", which on the web simply
navigates to `/messages`: under this contract it cannot ship a URL. It declares
an action kind with `action_domain: platform`, and the destination is resolved
host-side. That is the intended difference between a platform and a bundle of
integrations.

## 7. Gating and availability — conditions, not a language

```
entitlement  = { gate_key: <opaque app-scoped key> } | null
availability = { visibility, requires_intake, requires_capabilities }
```

- `gate_key` is **opaque**. The app resolves it to a boolean per user. The
  platform and the client never parse it and never derive price, tier, product,
  or currency from it. This is how "render a gated state without knowing the
  app's pricing" is satisfied — and it is why `price`, `amount`, `currency`,
  `discount`, and `product_code` are forbidden keys.
- `visibility ∈ always | when_gate_met | when_gate_unmet | locked_when_unmet`.
  `locked_when_unmet` is the one that renders the host's generic locked state.
- **A1** `visibility = always` REQUIRES `entitlement = null`; every other value
  REQUIRES `entitlement ≠ null`. A gate with nothing to gate, or a gated state
  with no gate, is a certification failure rather than a runtime surprise.
- `requires_capabilities` is a subset of the closed six negotiated capabilities
  (`ATUM_CAPABILITIES`, `packages/protocol/src/index.ts:26-33`). An affordance
  requiring a capability the deployed shell has not negotiated is simply not
  offered — which is the correct behaviour for `panel.progress` today, since it
  is declared by Moon but absent from `SHELL_CAPABILITIES`.
- There is deliberately **no predicate language**. Every condition is a
  platform-evaluable fact. An app-authored expression string is a mandatory
  negative vector (`app_authored_visibility_predicate`).

**A3 uniqueness fences,** within one document: `id`, `kind`,
`emits.action_kind`, and `(surface, order)` are each unique.

## 8. Known v1 gaps, named rather than hidden

- **No state-dependent label mutation.** Moon's Tarot entry changes its label
  mid-session. v1 expresses this as two affordances on the same `gate_key` with
  opposite `visibility`. That is more declarations but no client code.
- **No nag/badge channel.** Moon's dismissible red dots have no field here.
- **No progress meter on a locked entry.** Andy's "≥80 messages" material
  requirement resolves to a boolean gate; the meter itself is v2 work.
- **No `surface` beyond the composer's "+" menu.** The axis is reserved.

## 9. Compatibility status and relationship to frozen contracts

This pack is **additive**. It modifies no byte of `spec/match`, `spec/claims`,
`spec/workspace`, or `spec/audience-one`. Once merged, do not edit v1 bytes;
mint v2 for additive or breaking changes.

Where a future v2 of an existing contract would reference this one:

- **`packages/protocol` v1** — an `affordance.declared` capability, or an
  `AffordanceSetSchema` mirror, would consume this document. `protocol_version`
  is `0` today; this is a `protocol_version: 1` concern.
- **`spec/workspace/v2`** — `intent_capabilities` would gain the capability that
  an affordance press resolves to when the emitted action produces a workspace
  intent rather than a proposal.
- **`atum.app_versions`** — `manifest_digest` is today "a digest of a manifest
  that lives somewhere else." This document is the first thing that digest could
  honestly pin. Storing it is platform work, not contract work.
- **`spec/artifact/v1`** — `Requirement.affordance_id` in that pack points into
  the `id` space defined here. The two packs are designed to be adopted
  together but validate independently.

Within a published major profile: new optional fields may be added; unknown
fields remain rejected; new required fields, a widened `action_domain`, weaker
label rules, or changed risk semantics require a new major profile and a
dual-support window.
