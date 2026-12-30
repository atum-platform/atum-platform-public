# atum.company-store/1

Additive frozen company Store profile. Negotiate `X-Atum-Company-Store: 1` on every
route in contract.json. Missing/unsupported profiles return 404. Successful responses
carry the same header and Cache-Control: no-store. The path is the sole company/payer
selector; bodies may not set principal, company, price or actor. Strict request schemas
live in @atum/protocol. Store item, offer, entitlement and result validation is generated
from packages/store-contract public validators by scripts/sync-company-store-validators.mjs;
--check detects drift. No earlier Store profile changes.

Purchases require Idempotency-Key equal to the body's UUID idempotencyKey. `target`
is exactly `{hire:{}}` or `{agentId:UUID}`. Monthly purchase requires consentRenewal:true;
Marketplace remains the authority for offer version, renewal consent and exact price.
Price is listing price plus usage at cost from the company wallet, no additional seat fee.
A fresh renewal is the same purchase request targeting the retained agent with a new key.

Owner/admin may purchase/cancel/renew and read receipts. Members browse catalog, inventory
and roster, with viewer.canAct=false; desktop copy is "Owners and admins can hire." No
request flow. Retired/suspended companies and outsiders receive 403. Malformed requests
return 400 {"error":"matrix_400"}; conflicting key reuse returns 409.

Catalog reuses Store v1.1 public items and ownership (including each assistantId), adds
viewer.canAct and required deliverable. Only declared company audiences qualify, never
slug heuristics. Deliverable requires both validated Marketplace readiness and SQL runtime
kind readiness. Undeliverable purchase is refused before begin, signing a purchase, hold
or order. Empty catalog is valid; transport/malformed dependency errors are 503, never empty.
Result reuses MatrixStoreResult with agentId and optional shortfallMicroProtons (SQL computed
only after insufficient_protons). Inventory/roster exposes no wallet balances to members.

S0-S2 is built-not-live. 0420's company_store_runtime returns no kinds or agents and
company_store_target returns null. S3 replaces those concrete seams with the hired-agent
identity/outbox/roster and native hydration authority; it also binds receipts to entitlements.
The current Marketplace catalog has no audiences field: its publication/projection must
carry listing.json audiences before any listing qualifies. Paid and free skills also wait
for S3/S4 hydration; free Hub installation is not a money purchase. S5 and R1 remain gates.

examples.json uses the real Researcher first/renewal prices observed read-only
2026-11-07. UUIDs and identities are synthetic. contract.json enumerates acceptance states;
protocol and Shell tests exercise the corresponding public shapes and guards.

Protocol release 0.8.3 follows S0 0.8.2. Release metadata and the canonical
manifest digest are authored by `spec/company-store/author-release.mjs`;
run with `--check` to verify them. Fixtures and wire shapes are unchanged.
