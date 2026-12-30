# Stable error contract — `atum.artifact/1`

A rejection names **one** stable identifier — the first failing gate in the
order bytes → schema → text → cross-field → cross-document. Messages are safe
for an app developer to read but are not stable machine identifiers; tooling
branches only on `error`.

| Error | Stage | Retryable | Meaning |
|---|---|---:|---|
| `document_too_large` | bytes | no | document exceeds 65536 bytes |
| `not_canonical_json` | bytes | no | BOM, duplicate key, unsorted keys, non-NFC key, indentation, ASCII-escaped non-ASCII, fractional number, or unsafe integer |
| `invalid_utf8` | bytes | no | bytes are not valid UTF-8 |
| `invalid_request` | schema | no | not JSON, or not an object |
| `unsupported_artifact_profile` | schema | no | `profile` is not exactly `atum.artifact/1` |
| `unknown_field` | schema | no | a key outside the exact key set for its object |
| `forbidden_field` | schema | no | a forbidden key (rule F1) at any depth — authority, identity, risk copy, commerce, chrome, or location |
| `missing_field` | schema | no | a required key is absent; v1 has no optional keys, only explicit `null` values |
| `invalid_artifact_id` | schema | no | `artifact_id` or a `reference` token fails `^[A-Za-z0-9][A-Za-z0-9._:-]{7,127}$` |
| `invalid_kind` | schema | no | `kind` fails the `0029` namespaced pattern or the 3..100 bound |
| `unknown_state` | schema | no | `state` outside `start_required \| generating \| ready \| failed`, including legacy values such as `completed` or `paid_unstarted` |
| `unknown_panel_intent` | schema | no | `panel.intent` outside `none \| open \| open_focused`, or `panel` supplied in the superseded single-literal shape |
| `unknown_panel_view` | schema | no | `panel.view` outside `interactive_view \| document \| image \| file`, including the legacy Moon nouns `chart` and `reading` |
| `unknown_failure_reason` | schema | no | `failure.reason` outside the seven closed codes, or a prose sentence in place of a code |
| `invalid_requirement` | schema | no | `requirement.affordance_id` fails the affordance id pattern, or `requirement.gate_key` fails the opaque-key pattern |
| `too_many_artifacts` | schema | no | more than 100 artifacts, or none |
| `missing_required_locale` | text | no | a title, body, or cta map has no `vi` (rule L1) |
| `too_many_locales` | text | no | more than 8 locales, or a locale key outside `^[a-z]{2}(-[A-Z]{2})?$` |
| `text_too_long` | text | no | title > 80, body > 240, or cta > 24 Unicode code points (rule L2) |
| `text_not_normalized` | text | no | not NFC, or fails whitespace hygiene (rules L3, L4) |
| `text_has_invisible_characters` | text | no | control, format, bidi, surrogate, private-use, or blank-homoglyph character (rule L5) |
| `text_has_markup` | text | no | HTML/XML tag, Markdown link syntax, or character entity (rule L6) |
| `text_has_url` | text | no | URL scheme, `www.`, host-with-path, or bare high-risk authority (rule L7) |
| `text_has_template_token` | text | no | interpolation, format, currency, or percentage metacharacter (rule L8) |
| `text_impersonates_platform_copy` | text | no | value equals or imitates a platform-authored lifecycle copy key (rule L9) |
| `panel_intent_view_mismatch` | cross-field | no | `intent = none` with a view, or an opening intent with no view (rule P1) |
| `state_invariant_violated` | cross-field | no | rules S1–S4: `ready`/`generating` without a reference or with a failure or requirement; `failed` without a failure code, with a requirement, or opening the panel; `start_required` without a requirement, with a reference or failure, or opening the panel |
| `duplicate_artifact` | cross-field | no | duplicate `artifact_id`, or duplicate `(kind, reference.resource_id)` (rules U1, U2) |
| `unknown_affordance_reference` | cross-document | no | `requirement.affordance_id` names no affordance in this `app_version`'s `atum.affordance/1` declaration |
| `temporarily_unavailable` | — | yes | transient pipeline failure; the document was not judged |

Every error except `temporarily_unavailable` is non-retryable: the document is
deterministic bytes, so identical bytes produce an identical verdict.

## Rendering-time obligations

These are not validation errors but are normative for any consumer:

1. A descriptor that fails validation MUST NOT be partially rendered. A
   half-parsed artifact card is how `failed` currently reaches the user as a
   card that says "generating" forever.
2. An unknown `kind` is **not** an error. `kind` is app-published and open by
   design; a client that has never seen a kind renders it from `presentation`
   and `panel` exactly like every other kind. **A client that branches on
   `kind` has broken the contract**, and the framework has failed its
   acceptance test.
3. `failure.retryable = true` permits offering a retry; it never authorises
   performing one. Re-execution is an approval decision on the action control
   plane, not a presentation decision.
