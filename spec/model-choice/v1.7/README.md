# `atum.model-choice/1.7`: dormant curated shelf, live pins preserved

Additive over frozen 1.5. The unpublished 1.6 pack/export/reader branch is removed.
S0/S1 is built-not-live; ten new aliases are inserted inactive and absent from the
live dispatch allowlist. Installed pickers continue to offer the two branded Atum
models only. S2/S3 and a separate reviewed activation must ship before new choices.

Negotiate `x-atum-model-choice-profile: atum.model-choice/1.7` on GET
`/api/matrix/v1/agents/{agent}/models` for `{profile,snapshot,catalog}`. Existing
writes, sources, revisions and no-header responses remain unchanged. The snapshot
and catalog retain live `policyVersion: 2026-10-31.1` and digest `08310d28…615c`.
`live-policy.json` is the exact two-row 0366 map. New rows, reserve rates and routes
are separately bound by `shelfPolicyVersion` / `shelfPolicyDigest`; this candidate
identity is not an active grant digest and never replaces the deployed pin.

`fixtures/shelf-policy.json` declares twelve entries: the original two unchanged,
plus ten future choices. `shelf-reservation-input-prices.json` has separate input
reservation rates. Sonnet/Opus holds cover the highest public cache-write price
(including 1h writes, 2× ordinary input); ordinary input labels and token fallback
are not silently repriced. usage.cost remains settlement authority; unresolved
stream behavior and fallback estimates are unchanged. Conversion is 40,500
Protons/USD (1.5×); the extra 1.20× is only the hold's safety margin.

Live Nguyệt Thực / Nhật Thực names, prices, 140K/120K cloud budgets, 64K grants,
3,749,611,500 / 43,514,496,000 ceilings and policy digest stay as deployed. Gateway
output and effort caps now honor those existing 64K grants. Luna retains its
0.20/0.75 long-prompt ceiling, including its existing Mac file-estimation budget;
existing default/nguyet-thuc/binh-minh/nhat-thuc provider routing is unchanged.
Mac claim input limits apply only to new aliases. No live grant is stopped.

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

Protocol 0.9.1 exports MANAGED_OPENROUTER_CATALOG_17,
ManagedOpenRouterCatalog17Schema and ModelChoiceCatalogSnapshot17Schema. Use
snapshot eligibility; metadata is not admission. S3 must first accept the full
shelf digest/aliases/budgets (including cache-write holds). Only then may a later
migration enable the ten rows, publish the successor policy and raise dispatch
ceilings. The old controller intentionally refuses new aliases. 0431 rollback
is safe only while dormant; it leaves the original live objects intact.
