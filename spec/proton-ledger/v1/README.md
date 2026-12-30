# Proton ledger v1

Status: implementation contract, 2026-09-26. Plan:
`docs/plans/2026-09-26-commerce-build.md`. Implementation:
`supabase/migrations/0142_proton_ledger_core.sql` (vendored pgledger) and
`supabase/migrations/0143_proton_ledger.sql` (Atum layer).

The ledger is the only authority for Proton balances in the new platform. The
gateway (AI usage) and the marketplace (purchases) call it; neither keeps its own
balance. It is double-entry: every movement is a transfer between two accounts, and
all balances always sum to zero.

## Units

All amounts are **integers in micro-Protons** (µP): 1 Proton = 1,000,000 µP,
stored as `bigint`. Top-ups and prices are whole Protons in the product. AI usage is
priced to the micro-Proton, so nothing is rounded inside the ledger. The ledger
currency code is `PROTON_MICRO`.

## Accounts

- **Per principal.** Each active human principal (`atum.principals`, kind `human`)
  gets six accounts on first use, none of which may go negative:
  - available buckets: `paid`, `earned`, `promo`;
  - holding buckets: `held_paid`, `held_earned`, `held_promo`.
- **System accounts:**

  | Name | Role | May go negative |
  |---|---|---|
  | `topup` | Protons issued against cash received through PayOS | yes |
  | `promo` | Protons issued as promotions | yes |
  | `commission` | Atum's marketplace commission | no |
  | `usage` | Atum's AI usage revenue | no |

The **available** balance is `paid + earned + promo`. The **held** balance is money
reserved for an AI call or a purchase in progress.

## Rules

- **Spend order:** promo, then earned, then paid.
- **Creator share follows the buyer's bucket:**
  - the part of a price the buyer paid from `paid` or `earned` reaches the seller's
    `earned`;
  - the part paid from `promo` reaches the seller's `promo`.

  Promotional Protons can never become permanent earnings.
- **Commission:** `ledger.settings.commission_bps`, set to 3000 (30 percent) by
  owner decision on 2026-09-26. For each bucket share `b` of a price, the seller
  receives `floor(b × (10000 − bps) / 10000)` and the commission is the rest. The
  split never loses a micro-Proton.
- **Refunds:** there is no customer-initiated refund. Only `ledger.reverse` (callable
  by `service_role` and `ledger_operator`) compensates for errors and fraud, and only
  `ledger.claw_back` (migration 0190, callable by no API role; the operator's top-up
  refund function uses it) returns part of a top-up or promo credit for a cash refund.
- **Closed loop:** nothing converts Protons to cash.

## Operations

All operations are functions in schema `ledger`. Writes take `p_key text`, an
idempotency key of 1–200 characters, and return `jsonb`:

- **Replay:** a retry with the same key and the same arguments returns the original
  result and moves nothing.
- **Conflict:** the same key with different arguments raises
  `ledger_idempotency_conflict`.

Every result contains `operation` (uuid) and `kind`.

| Function | Effect | Callers |
|---|---|---|
| `topup(p_principal uuid, p_amount bigint, p_reference text, p_key text)` | `topup` → `paid`. `p_reference` is the payment provider's order code. One credit per reference, even under different keys | service_role |
| `grant_promo(p_principal uuid, p_amount bigint, p_reason text, p_key text)` | `promo` (system) → the principal's `promo` | service_role |
| `hold(p_principal uuid, p_amount bigint, p_purpose text, p_key text)` | Reserves `p_amount` in spend order into the held buckets. `p_purpose` is `usage` or `purchase`. All or nothing | service_role, ledger_service |
| `settle_usage(p_hold uuid, p_amount bigint, p_key text)` | Charges `0 ≤ p_amount ≤ held` in spend order to `usage` and returns the remainder to its own buckets. Usage holds only | service_role, ledger_service |
| `settle_purchase(p_hold uuid, p_seller uuid, p_order text, p_key text)` | Charges the whole hold with the commission split. Purchase holds only. One settlement per `p_order` | service_role, ledger_service |
| `release(p_hold uuid, p_key text)` | Returns an open hold to its buckets | service_role, ledger_service |
| `settle_stale_usage_hold(p_older_than interval)` | Charges the oldest open **usage** hold older than `p_older_than` (minimum 5 minutes) its full held amount and returns its id, or null when none is left: a restart, a crash or a failed settlement never makes a call free. One hold per call, so each call locks one principal's accounts (a batch could deadlock with `settle_purchase`); a hold that cannot settle is skipped. Purchase holds are never touched. The gateway loops it on a schedule | service_role, ledger_service |
| `release_stale_holds(p_older_than interval, p_limit integer)` | Releases up to `p_limit` open holds of any purpose older than `p_older_than` (minimum 5 minutes). Operator tool: a purchase hold must only be released once its order is confirmed cancelled | service_role only |
| `reverse(p_operation uuid, p_reason text, p_actor text, p_key text)` | Compensates a `topup`, `grant_promo`, `settle_usage` or `settle_purchase` once. Money that went out of a holding bucket returns to that principal's matching available bucket. Refused for an operation that was clawed back | service_role, ledger_operator |
| `claw_back(p_operation uuid, p_amount bigint, p_reason text, p_actor text, p_key text)` | Returns `0 < p_amount ≤ original` of one `topup` (from `paid`) or `grant_promo` (from `promo`) to its system source, once per operation, never below zero. An operation is either reversed or clawed back, never both (0190) | none directly; `atum.operator_topup_refund` |
| `balances(p_principal uuid)` | `{paid, earned, promo, held, available}` | service_role, ledger_service |
| `statement(p_principal uuid, p_limit integer, p_before timestamptz)` | The principal's entries, newest first, with operation, kind, bucket, signed amount and reference | service_role, ledger_service |
| `check_invariants()` | Rows of `(check_name, ok, detail)` | service_role, ledger_service, ledger_monitor |

Result shapes:

- `hold`: `{operation, kind, hold, principal, amount, breakdown: {promo, earned, paid}}`.
- `settle_usage`: `{…, hold, charged, released, charged_breakdown}`.
- `settle_purchase`: `{…, hold, order, seller, amount, commission_bps, seller_share,
  commission, seller_breakdown: {earned, promo}}`.
- Every write that changes a principal's balance also returns
  `balances: {paid, earned, promo, held, available}` for that principal.

## Errors

Raised with SQLSTATE `P0001` and one of these messages:

| Message | Meaning |
|---|---|
| `ledger_invalid_argument` | A non-positive amount, a bad purpose, over-charging a hold, the wrong settle function for the hold's purpose, or a key or reference of bad length |
| `ledger_unknown_principal` | The principal doesn't exist, isn't human, or isn't active |
| `ledger_insufficient_protons` | Not enough available Protons, or a reversal whose money is gone |
| `ledger_idempotency_conflict` | The same key was used with different arguments |
| `ledger_hold_not_found` | No such hold |
| `ledger_hold_not_open` | The hold is already settled or released |
| `ledger_self_purchase` | The seller is the buyer |
| `ledger_not_reversible` | The operation kind can't be reversed, or it was already reversed |
| `ledger_duplicate_reference` | This top-up reference or purchase order was already applied under another key |

## Invariants

`check_invariants()` reports:

1. `balanced`: all `PROTON_MICRO` balances sum to zero.
2. `no_negative_user_balances`: no principal account is below zero.
3. `revenue_non_negative`: `commission` and `usage` are not below zero.
4. `held_matches_open_holds`: each holding bucket equals the matching portions of
   that principal's open holds, so a settled or released hold leaves nothing
   behind.
5. `holds_resolved_within_1h`: no hold has stayed open for more than an hour. The
   gateway and the marketplace settle or release within minutes, so an older open
   hold means a caller crashed in between. The gateway's scheduled
   `settle_stale_usage_hold` closes usage holds; a stale purchase hold needs an
   operator to check its order first.

A scheduled job runs the check and alerts on any row where `ok` is false.

## Access

- **Not exposed:** schema `ledger` is not exposed through the Supabase Data API.
  `anon` and `authenticated` have no privileges on it.
- **Callers:** `service_role` (the platform) may execute every function above.
  `ledger_service` (the gateway and marketplace) may hold, settle, release and read,
  but not `topup`, `grant_promo`, `reverse` or `release_stale_holds`. Only the platform
  issues Protons or refunds stale holds, so a compromised service can neither mint
  nor refund a standing order. `ledger_monitor` may only run `check_invariants()`.
  `ledger_operator` (0190, `NOLOGIN` until an operator enables it) may `reverse`, read
  `balances`, `statement` and `check_invariants()`, and run the operator top-up refund
  and support lookup functions; it cannot mint, hold, spend or claw back directly.
  - `ledger_service` is created `NOLOGIN`. An operator enables login with a
    password per environment for the gateway and marketplace, which connect
    through the Supabase pooler.
  - Tables and the vendored pgledger functions are callable by no API role.
  - Every `ledger` function sets `search_path` to `''` or ends it with `pg_temp`,
    so owner-privileged code never resolves names through a caller's temporary
    schema. New functions in the schema start closed to `PUBLIC`.
- **Identity:** callers pass principal IDs they have already authenticated. The
  ledger checks that each principal exists, is human and is active. It does not
  authenticate end users.

## Vendored code

- pgledger, MIT, commit `5e2c1fe2ee7b` from `github.com/pgr0ss/pgledger`, with its
  ULID helper from scoville-pgsql-ulid (BSD-3-Clause).
- Both are installed unchanged in schema `ledger`, with two additions:
  - the functions get a fixed `search_path`;
  - public execute rights are revoked.
