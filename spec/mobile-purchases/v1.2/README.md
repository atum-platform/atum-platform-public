# atum.mobile-purchases/1.2 — TestFlight and App Review on production

Owner decision 2026-11-10 resolves d1 O3/O8. Frozen amendment over existing Store-acquisition `spec/mobile-purchases/v1.1`,
SHA-256 `6342cbb5d7b1046e93e253ffaa5a5b0895521b630fa1d4a9964676e53814a9bb`. Its d1 wire base
`spec/mobile-purchases/v1` retains SHA-256
`5f607d7ef5395dfc9a0e706eb1c1f8d7c73f2334a418467c28c548e645b9166f`.
Both earlier frozen packs are unchanged; the existing Store-acquisition rules remain. This amendment takes precedence for Sandbox admission,
Sandbox ledger destination and the accepted verification interpretation. All remaining
signatures, limits, routes, response keys, account binding, state transitions,
Production behavior and deferred Phase 2 work remain d1.

## Admission and verifier selection

TestFlight and App Review use the production API origin with StoreKit Sandbox.
`ATUM_APPLE_ENVIRONMENT=production` remains the deployment configuration. The
server may select the Sandbox verifier **only** after looking up the hinted
appAccountToken and confirming its owner is allowlisted. Neither the caller's
allowlist membership nor an unsigned environment claim authorizes credit.
The selected verifier still checks Apple's G3 chain with online checks, bundle
com.atum.mobile and the matching Apple environment, with appAppleId 6819235537
configured. **Owner-accepted interpretation:** signed bundle and environment bind
standalone transactions; appAppleId is validated where present. Its absence from
a standalone transaction is accepted. The new verified-facts fixtures express
this rule without changing d1’s illustrative frozen facts.
The verified token's owner is checked again atomically under lock before credit.

`atum_private.apple_sandbox_allowlist(principal, added_by, reason, created_at,
updated_at, enabled, lifetime_cap_micro_protons)` starts **empty**. Only a direct
operator may manage it via `atum_private.operator_apple_sandbox_allowlist`.
No client or service API can add entries, reset usage or change caps. Disabled,
unknown, tombstoned or inactive bindings cannot establish Sandbox eligibility;
production refuses them with d1's `409 environment_mismatch`, without finishing.
For those Sandbox bindings this admission rule precedes d1's support/orphan path.
Production transactions retain d1's orphan behavior. No account token is rebound.
Sandbox TEST and other metadata-only notices can be verified and recorded without
an allowlisted owner, because no transaction is admitted or credited. Any notice
containing a signed transaction still requires its token owner on the allowlist.
Production TEST notifications remain supported. No global reviewer flag exists.

GET products and account-token select Sandbox for an allowlisted principal.
This context selection is account-based; the server cannot infer a device's
StoreKit environment. Before offering Buy, clients **must compare** the returned
catalogue environment with the device's StoreKit environment and refuse a mismatch.
An allowlisted account can also be used on a Production StoreKit device.
The catalogue's environment is `sandbox`; checkoutOpen follows the sandbox
apple_checkout_enabled switch. For other production principals the catalogue
remains Production and closed. Production checkout remains disabled. Closing
Sandbox checkout stops new token issuance/CTA; eligible purchases already in
flight can still settle within the cap. Every transaction row records environment.

Sandbox purchase admission does not restrict storefront: US and other App Review
Sandbox accounts use the same allowlist and lifetime cap. Production retains its
VNM purchase check.

## Sandbox credit and lifetime cap

Sandbox never credits paid or earned and never draws from PayOS topup, the
Production Apple source or the generic promo source. One operation moves the
pack's full headline amount from `topup_apple_sandbox` into the token owner's
promo bucket. Its kind is grant_promo, with source=topup_apple_sandbox and
environment=sandbox tags, reference `apple-sandbox:<transactionId>` and key
`apple:sandbox:<transactionId>:promo`. Existing promo provenance prevents Store
spending from turning this test value into permanent seller earnings.

The unchanged response keys describe actual ledger destinations: Sandbox
credited.paidMicroProtons=0 and credited.bonusMicroProtons=the complete promo
credit. Catalogue paid/bonus fields continue to describe the advertised pack;
StoreKit alone supplies displayPrice. Internal pack IDs are pack_100k and
pack_500k, satisfying d1’s unchanged `[a-z0-9_]+` pattern. The owner chose
prices and Proton amounts, not those internal IDs. Product IDs remain
com.atum.mobile.protons.100k/com.atum.mobile.protons.500k, with the unchanged
95,000 paid + 5,000 bonus / 395,000 paid + 105,000 bonus Proton headlines.
Owner correction: the Vietnam App Store price points are 95,000 ₫ / 395,000 ₫,
matching the web packs in migration 0164 exactly. StoreKit remains the only
source of displayed localized prices; the API sends no price field.

Default lifetime cap: **1,000,000 Protons = 1,000,000,000,000 micro-Protons** per
principal, configurable by the operator. `apple_sandbox_usage` is separate from
the allowlist, monotonically counts all Sandbox issuance, and is never reset by
spending, refunds, cap changes or disable/re-enable. A principal lock serializes
all app/V2 deliveries, cap updates and allowlist changes. Replays consume no quota.
A new credit that would exceed the cap is refused atomically with HTTP 403,
`{"error":"matrix_403","details":{"reason":"sandbox_cap_exceeded"}}`.
There is no finish or guessed durable outcome on this error. No row, notification,
ledger leg or quota increment from that attempt commits. An operator can raise
the cap; retry then uses the same transaction ID and credits at most once.

Migration 0440 refuses databases containing legacy Sandbox paid operations from
the earlier local-only 0439 draft. There is no automatic reversal or balance
migration. Apply 0439 then 0440 together on the first deployment, before enabling
any reviewer account. Production catalogue rows and switch stay disabled, and
this amendment adds no operator entries or deployment authorization.
The constraint `check(environment='sandbox' or not apple_checkout_enabled)` stays.
**Production gate:** refunds after credit currently keep their Protons. Phase 2
refund clawback **must ship in the same change that relaxes that constraint**;
recording refunds alone does not satisfy the gate.

Wallet history aggregates Apple operations by reference before pagination into
one topup with the full amount, and omits the internal reference. Users never see
a paid/bonus split or `apple-sandbox:` reference; ledger records remain unchanged.

## Acceptance

Both contract_pack.py and contract_pack.mjs must validate the base and amendment.
Fixtures accept an eligible Sandbox owner on production (including a caller who
is not the owner), actual promo-only credit, cap equality, replay, owner catalogue
and the closed cap error. Reject fixtures cover non-allowlisted owners, selecting
the Production verifier for Sandbox, paid-bucket credits, the PayOS source,
cap overflow, quota reset, hyphenated pack IDs, incorrect appAppleId and
client-authored principals. Verified transaction facts accept an absent appAppleId. Runtime tests additionally
prove concurrent distinct transactions cannot exceed the cap; allowlist removal
and re-enable preserve lifetime usage; Production crediting is unchanged;
notifications/app delivery deduplicate; and ledger.check_invariants() holds.
Live TestFlight, App Review accounts, allowlist entries and Apple setup remain
operator/coordinator work. No separate Sandbox stack is needed.
