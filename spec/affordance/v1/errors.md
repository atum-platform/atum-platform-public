# Stable error contract — `atum.affordance/1`

Certification rejects a declaration with one of these stable identifiers.
Messages are safe for an app developer to read but are not stable machine
identifiers; tooling branches only on `error`. A rejection names **one** error
— the first failing gate in the order below — so that a developer fixing one
finding does not have to guess which of ten messages was the real cause.

Gate order: bytes → schema → text → cross-field → cross-document.

| Error | Stage | Retryable | Meaning |
|---|---|---:|---|
| `document_too_large` | bytes | no | declaration exceeds 16384 bytes |
| `not_canonical_json` | bytes | no | BOM, duplicate key, unsorted keys, non-NFC key, indentation, ASCII-escaped non-ASCII, fractional number, or unsafe integer |
| `invalid_utf8` | bytes | no | bytes are not valid UTF-8 |
| `invalid_request` | schema | no | not JSON, or not an object |
| `unsupported_affordance_profile` | schema | no | `profile` is not exactly `atum.affordance/1` |
| `unknown_field` | schema | no | a key outside the exact key set for its object |
| `forbidden_field` | schema | no | a key in the forbidden list (rule F1) at any depth — authority, identity, risk copy, pricing, chrome, or URL |
| `missing_field` | schema | no | a required key is absent; v1 has no optional keys, only explicit `null` values |
| `invalid_id` | schema | no | `id` fails `^[a-z][a-z0-9]*(_[a-z0-9]+)*$` or the 3..64 bound |
| `invalid_kind` | schema | no | `kind` or `emits.action_kind` fails the `0029` namespaced pattern or the 3..100 bound |
| `unknown_action_domain` | schema | no | `action_domain` outside `self \| platform \| outbound \| machine` — including `provider` and `device`, which are `executor_kind` |
| `unknown_surface` | schema | no | `surface` outside the closed set |
| `unknown_icon` | schema | no | `icon` is not a platform glyph token or `null` |
| `unknown_envelope` | schema | no | `emits.envelope` outside the closed set |
| `unknown_capability` | schema | no | `availability.requires_capabilities` names a capability outside `ATUM_CAPABILITIES`, or repeats one |
| `invalid_gate_key` | schema | no | `entitlement.gate_key` fails the opaque-key pattern |
| `invalid_order` | schema | no | `order` is not an integer in 0..99 |
| `too_many_affordances` | schema | no | more than 12 affordances, or none |
| `missing_required_locale` | text | no | a label or hint map has no `vi` (rule L1) |
| `too_many_locales` | text | no | more than 8 locales, or a locale key outside `^[a-z]{2}(-[A-Z]{2})?$` |
| `label_too_long` | text | no | label > 40 or hint > 120 Unicode code points (rule L2) |
| `label_not_normalized` | text | no | not NFC, or fails whitespace hygiene (rules L3, L4) |
| `label_has_invisible_characters` | text | no | control, format, bidi, surrogate, private-use, or blank-homoglyph character (rule L5) |
| `label_has_markup` | text | no | HTML/XML tag, Markdown link syntax, or character entity (rule L6) |
| `label_has_url` | text | no | URL scheme, `www.`, host-with-path, or bare high-risk authority (rule L7) |
| `label_has_template_token` | text | no | interpolation, format, currency, or percentage metacharacter (rule L8) |
| `label_impersonates_platform_copy` | text | no | value equals or imitates a platform-authored lifecycle copy key (rule L9) |
| `gate_visibility_mismatch` | cross-field | no | `visibility = always` with an entitlement, or a gated visibility without one (rule A1) |
| `kind_collides_with_emitted_action` | cross-field | no | `kind` equals `emits.action_kind` (rule A2) |
| `duplicate_affordance` | cross-field | no | duplicate `id`, `kind`, `emits.action_kind`, or `(surface, order)` (rule A3) |
| `undeclared_action_kind` | cross-document | no | `emits.action_kind` has no matching row in this `app_version`'s action capabilities (rule A4) |
| `temporarily_unavailable` | — | yes | transient certification-pipeline failure; the declaration was not judged |

Every error above except `temporarily_unavailable` is non-retryable: the
declaration is deterministic bytes, so retrying identical bytes produces an
identical verdict.

A rejected declaration MUST NOT be partially applied. There is no "accepted
with warnings" state, and there is no state in which some affordances of a
document ship and others do not — a partially rendered "+" menu is worse than
none, because the user cannot tell which entries are missing.
