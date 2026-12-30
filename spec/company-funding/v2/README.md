# `atum.company-funding/2`: company wallet, top-up and paid Company AI

Status: frozen Company AI Release B funding contract. The v1 legacy project
reservation remains unchanged. Version 2 opens owner-only company top-up and
freezes the later `company_channel` execution seam used by the included shared
Chief of Staff.

Amendment A1 fixes migration ownership. **0322 is wallet-only:** balances,
packs, top-up orders, verified credits, refunds/late-payment handling and owner
transfer. It creates no reservation, settlement or cloud-admission object.
**0323** owns `company_ai_runs`, the `company_wallet` cloud-admission branch and
company-channel reserve/check/settle. `cloudAdmissionReservationId` remains a
required frozen field and is populated by 0323.

One Proton is exactly 1,000,000 micro-Protons. Every JSON amount is a
nonnegative safe integer; SQL uses bigint. Company AI never consults an
employee wallet, trial, personal managed allowance, personal model key or
personal Google session.

Native routes negotiate `X-Atum-Company-Funding: 2`:

- `GET /api/matrix/v1/companies/{companyId}/wallet`
- `GET /api/matrix/v1/companies/{companyId}/wallet/packs`
- `POST /api/matrix/v1/companies/{companyId}/wallet/orders`
- `GET /api/matrix/v1/companies/{companyId}/wallet/orders/{orderId}`

Owners/admins may read wallet and packs. Only the current owner creates and
reads orders. An ordinary member receives HTTP 403 for wallet, packs and orders
and uses `CompanyAIView.enabled/state` for the actionable pause state; balances
never reach the member renderer. The server selects price and order code;
the request contains only request and pack IDs. `checkoutUrl` is an exact
credential-free `https://pay.payos.vn/web/{provider-id}` URL and appears only
while pending. A return-page visit grants nothing. Signed paid verification and
credit are atomic and idempotent.

At dispatch, the controller names only the canonical task and bounded model/
compute limits. The platform derives company, requester, channel, agent,
admission/publication fences and payer, then creates exactly one company ledger
hold and one attached cloud-admission reservation. The `legacy_project` and
`company_channel` branches have disjoint required fields. Company settlement
closes that one hold once and returns unused original buckets.

Since COST-PT P3 (migration 0394), the company hold combines the model-cost
ceiling and the existing at-cost compute ceiling. `modelCeilingMicroProtons`
must fit `ceilingMicroProtons`; equality remains valid for older reservations.
Settlement uses metered model usage plus measured compute under the existing
rate; recovery does not bill controller downtime. This supersedes the original
v2 pack's model-only hold rule without changing its wire fields. A reservation is
closed exactly when `chargedMicroProtons` is non-null, the charge cannot exceed
the ceiling, and settlement must satisfy `charged + released == ceiling`.
Wallet projection satisfies `available + held == paid + earned + promo`.

`taskId` is the natural reserve idempotency key. Exact task/ceiling/duration
replay returns the same reservation; reusing the task with a different model
ceiling or compute bound conflicts. `check` takes the reservation identity and
returns the same closed `reservation.response` after current authority
revalidation. P4 must cover reserved, revoked, closed and budget-exhausted
checks before activation.

The gateway check result has `grantProfile:"atum.company-ai/1"`, explicit
organization owner/payer branches, `funding:"company_wallet"`, the server-issued
answer scope and current lease. It cannot parse as the personal grant shape;
the personal shape cannot parse as Company AI. `gateway-grant.response.json` is
the exact cross-language vector consumed by the TypeScript and Python verifiers.

P2 implements wallet/top-up and the Python gateway parser. P4 implements the
0323 reserve/check/settle provider; R2 consumes those execution seams. D1/D2
consume wallet, packs and orders.
This pack creates no migration, payment, model call, deployment or production
mutation.

Time comparison is explicit: inherited lease/home values are epoch
milliseconds; new observation/validity values are UTC RFC3339. Consumers
convert both to UTC instants before comparison and never compare mixed units or
serialized representations.
