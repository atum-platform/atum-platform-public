# Company funding v1 — first project contract

Depends on Company Workspace C1 / migration 0166. This is an additive authority
contract; personal wallet, allowance, invocation and cloud enrollment stay human-only.

The existing pgledger accounts and holds remain the sole source of funds. Private
account creation, credit and hold algorithms are shared with the personal ledger,
while its existing public functions retain their human eligibility checks. Only a
registered active organization can enter the new company path. No employee wallet
or trial is consulted, and insufficient funds fail the reservation.

## Native admin HTTP

Both routes use the existing MAS-native authentication and the default-off
`ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED` and `ATUM_MATRIX_COMPANY_FUNDING_ENABLED`
gates. Origin, cookies, principal headers, query strings and unexpected body fields
are denied. Company membership is rechecked in SQL, with current admin role required.

- `GET /api/matrix/v1/companies/{companyId}/wallet`: empty body. Returns
  `{schemaVersion:1,companyId,unit:"micro_proton",balances:{paid,earned,promo,held,available},
  checkoutOpen:false,funding:{enabled,taskLimit,revision}}`. An untouched company
  has real zero balances and funding `{enabled:false,taskLimit:null,revision:0}`.
- `POST /api/matrix/v1/companies/{companyId}/funding`: exact
  `{requestId:UUID,enabled:boolean,taskLimit:positive safe integer}`. An immutable
  actor/request intent prevents replay from changing payer or configuration.
  An exact replay returns the current view without restoring an older policy.
  Each new configuration increments the policy revision, invalidating admission
  for older reservations. This policy is not employee spending delegation.

The balance view contains no private prompts, room/task identifiers, dates,
member attribution or turn history. Company checkout is explicitly closed until
the verified company PayOS flow exists. No credit/hold/settle HTTP routes exist.

## Trusted execution/payment functions

All functions below are service-role only. Private tables/helpers are unavailable
to service_role, ledger_service, authenticated and anonymous callers.

- `company_funding_credit(company,amount,verifiedPaymentReference,request)`:
  trusted payment/operator credit to the company paid bucket, using the existing
  global payment-reference deduplication. This is not an authenticated user's
  chosen amount and is not a second payment reconciler.
- `company_funding_reserve(actor,company,project,audienceGeneration,request,ceiling)`:
  current active **admin**, explicit project roster, current C1 generation,
  enabled policy and per-task ceiling required. Reserves atomically from the
  company wallet. Actor/request is bound immutably to the company, project,
  audience generation and ceiling. Exact replay produces one hold.
  After revocation, an exact retry still returns the immutable reservation ID
  with `state:"revoked"`; it cannot admit work, but trusted recovery can settle
  with zero if no effect occurred. A financially closed reservation returns
  `closed` even after authority changes. Changed replay input always conflicts.
- `company_funding_check(reservation)`: rechecks the stored actor, audience and
  funding-policy revision. A paid hold is not by itself execution authority.
- `company_funding_settle(reservation,charged)`: trusted receipt/recovery closes
  only the stored hold, bounded by its ceiling; unused funds return to their
  original buckets. Settlement remains possible after member/payer suspension.
  Exact settlement retries move no funds; changed charges conflict.

Reserve/check return
`{schemaVersion:1,reservationId,companyId,payer:companyId,ceiling,state:"reserved"|"revoked"|"closed",charged:null|integer}`.
Only `reserved` permits admission. The ledger's existing conservative stale-usage
settlement can close abandoned holds; a closed hold cannot authorize new work.
Late conflicting receipts cannot refund or replace that final charge.

The first executor consumer must bound tasks below the existing operational
stale-hold window or introduce an authorized finite extension before longer work.
Company-wide C1 generation is intentionally conservative: unrelated C1 changes
can revoke a reservation. The recoverable retry prevents that from orphaning its
money. Per-project generation refinement and controller/model receipt integration
are separate authority work; neither widens this foundation's admission.

## State matrix and verification

Admin view: untouched/empty, funded, disabled, enabled, denied/revoked, unavailable
and malformed-provider states are distinct. Monetary/provider errors are never a
zero wallet. Reservation: disabled, unappointed member, non-roster admin, stale
audience, over-limit, insufficient funds, reserved, exact replay, changed intent,
revoked/policy-changed and closed. Settlement: open, duplicate, changed charge,
over-ceiling and post-suspension recovery.

Parallel MECE workstreams for this checkpoint: the coordinator owns migration,
HTTP adapter/shared routes, contract and assembly; one native worker owns only
new SQL regression tests after this contract exists. No worker launches review,
PR or CI. One assembled cross-family review and exact-head hosted SQL proof gate
merge. Public activation, actual company checkout, member/private CoS entitlements,
agent/controller/model binding, model suballocation/receipts, employee daily
aggregates and hosted project acceptance remain dependent work, not inferred
from these financial primitives.
