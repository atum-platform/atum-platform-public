# `atum.model-choice/1.8`: Nhật Thực 1.2 on GPT-6.1 Terra

Additive over frozen 1.7. Negotiate
`x-atum-model-choice-profile: atum.model-choice/1.8` on GET
`/api/matrix/v1/agents/{agent}/models` for `{profile,snapshot,catalog}`. Existing
writes, source choices, revisions and no-header responses remain unchanged.

Policy `2026-11-10.1` moves only the managed `nhat-thuc` alias from
`openai/gpt-6.1-sol` to `openai/gpt-6.1-terra` and bumps the product label from
Nhật Thực 1.1 to 1.2. Its 120,000-token context, 65,536-token output, low/medium/high
efforts, medium default, file/image/text modalities and provider-policy routing stay
fixed. Prices halve to USD 1.00 / 5.00 per million input/output tokens, so the exact
full-turn hold halves to 21,757,248,000 micro-Protons under 40,500 Protons/USD and
the 1.20× reservation margin.

The policy digest is `ac97cd76…2087`; the twelve-row shelf digest is
`1e0d0d50…553f6`. Ten candidate rows remain inactive. The dated OpenRouter capture
under `evidence/openrouter/2026-11-09` already contains Terra's canonical
`openai/gpt-6.1-terra-20261026` row and provider bounds. Subscription and own-key
Sol identifiers are inherited compatibility fixtures and are intentionally unchanged.

## Privacy and capture

No-training (`data_collection: deny`) remains mandatory on every route. Live
models keep their current provider policy (`retention: provider_policy`); no
Azure-only or new ZDR routing constraint is imposed on them. New non-Gemini
choices use captured qualifying ZDR provider tags; new Gemini rows explicitly
allow Safety Retention (provider abuse-monitoring retention), per owner ruling.
That is not strict zero retention. S2 shows this field in privacy/details; no
extra confirmation is required. Protected-Google routing stays unchanged.

The dated public models/ZDR JSON and SHA-256 manifest are under
`evidence/openrouter/2026-11-09`. Current public headline prices do not replace
live compatibility prices. Argon has no healthy qualifying captured endpoint;
the Pro candidate is explicitly Gemini 3.1 Pro Preview. Qwen Max Prime/GLM Prime
lack eligible ZDR endpoints, so the alternatives remain Qwen3.8 2.4T/GLM FlashX.
Public metadata is not authenticated-account or live inference acceptance.

Use `scripts/repin-openrouter-catalog.py --out /tmp/openrouter-candidate-NEW` for
public GETs only, or add `--snapshot evidence/openrouter/2026-11-09` to reproduce
offline. It writes a candidate and hashes, never changes active policy or config.
The selection explicitly preserves live compatibility pins. A deployment re-pin
requires a reviewed successor contract/controller/policy activation; never edit
an applied migration or silently broaden the live digest.

Protocol 0.10.1 exports `MANAGED_OPENROUTER_CATALOG_18`,
`ManagedOpenRouterCatalog18Schema` and `ModelChoiceCatalogSnapshot18Schema`.
Migration 0436 stops predecessor Atum grants, advances the policy/company digest,
updates the one catalog row and lowers the dispatch ceiling. The controller must
accept the successor digest and bounds before 0436 is applied.
