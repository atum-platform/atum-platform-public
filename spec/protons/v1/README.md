> **RETIRED 2026-10-05.** The legacy desktop wallet checkout this contract
> describes (`/api/desktop/v1/protons/orders`, `desktop_create_proton_order`,
> `proton_order_for_provider` and the `atum_private.proton_wallets` credit path)
> was retired by `supabase/migrations/0191_retire_desktop_checkout.sql`. Do not
> build a new cross-home interface on it. Matrix top-ups and the Atum Store use
> the principal ledger (`0142`/`0143`) and `0164_matrix_proton_checkout.sql`.
> History and data locations: `docs/archive/legacy-desktop-checkout/README.md`.

# Protons v1 — top-up-first commercial amendment

Owner direction, 2026-09-08: launch PayOS first, cards next. Free has Bình Minh;
a verified funded account adds Nguyệt Thực. Nhật Thực remains reserved.
Subscription Basic/Pro/Max checkout is superseded for this launch.

Protons are internal spending units with a list value of 1 VND each. Proposed
packs are `protons-100k` (95,000 VND, 95,000 paid + 5,000 bonus Protons) and
`protons-500k` (395,000 VND, 395,000 paid + 105,000 bonus Protons). They are not
cash withdrawal balances. AI provider micro-USD accounting remains a separate
ledger; it must not be relabeled or silently converted to Protons. AI retail
rates and payment terms are still pending. Checkout ships disabled until those
are configured and the spending path is verified. Discovery ownership for a
skill, agent or pet will be a separate purchase entitlement, not inferred from
the current balance. No expiry, refunds, transfers or recurring charges are
silently invented by this implementation.

## parallel MECE workstreams

After this contract is frozen: coordinator owns PayOS HTTP adapter and API
routes and 0106 wallet/order authority; the test worker owns real database tests;
client worker owns the wallet presentation/transport after the API types are
available. Model authorization integrates after the wallet tables exist.
Portability is independently verified before the combined assembly review.
No worker launches another review, PR or CI run.

## Database contract

All new tables live in `atum_private`, have RLS enabled and no direct client or
service-role grants. Service-only functions in `atum` take an authenticated
owner supplied by the desktop API. No renderer may supply an owner, price,
credit amount, provider order code or settlement state.

- `desktop_proton_wallet(target_user_id uuid)` returns `{balance_protons,
  funded, checkout_enabled, packages, orders}`. Packages contain `id`,
  `amount_vnd`, `paid_protons`, `bonus_protons`, `total_protons`. Orders are
  the owner's latest 20 safe order projections.
- `desktop_create_proton_order(target_user_id uuid, target_package_id text,
  target_idempotency_key uuid)` persists the catalog snapshot and server-issued
  unique numeric order code. Same owner/key/package returns the same order;
  a changed package on that key raises `idempotency_conflict`. At most one
  unresolved order per owner, including ambiguous creates, prevents accidental
  repeated top-ups. Disabled checkout raises `checkout_unavailable`.
- `desktop_proton_order(target_user_id uuid, target_order_id uuid)` returns an
  owner-bound order or `not_found`.
- `claim_proton_order_creation(target_order_id uuid)` atomically marks the
  first provider-create attempt and returns `{claimed:boolean, order}`. The
  private claim includes the server-configured checkout origin; it is not
  returned in the desktop projection. Recheck the checkout switch at claim.
  Never
  automatically POST another create after an ambiguous outcome.
- `record_proton_payment(target_order_code bigint, target_provider_id text,
  target_amount_vnd bigint, target_status text, target_checkout_url text)`
  accepts only the PayOS adapter's verified response. Status is `pending`,
  `paid`, `cancelled` or `expired`. Exact amount and existing provider identity
  must match. `paid` locks the order and wallet and appends exactly one credit
  event with paid/bonus provenance; repeated and out-of-order deliveries cannot
  double-credit or undo payment. A paid order is terminal. An unknown order is
  `not_found` (including merchant webhook probes). Never retain full webhook
  payer/bank data. Partial/overpayment goes to reconciliation, not a guessed
  credit. Authenticated provider status read repairs a missed webhook.
- `proton_order_for_provider(target_order_code bigint)` is a service-only
  webhook lookup returning the safe order projection or null, never payer data.

Order projection: `{id, package_id, amount_vnd, paid_protons, bonus_protons,
total_protons, order_code, status, checkout_url, created_at, paid_at}`. The
internal claim includes `provider_id`. Status begins `creating`, becomes
`pending`, `paid`, `cancelled` or `expired`; ambiguous creation stays `creating`
and the user sees a pending confirmation, never a fabricated failure/success.

## HTTP contract

`GET /api/desktop/v1/protons` reads the wallet/catalog. `POST
/api/desktop/v1/protons/orders` accepts only `{package_id,idempotency_key}`.
`GET /api/desktop/v1/protons/orders/{id}` reads and reconciles an owned order
through PayOS. `POST /api/payments/payos/webhook` verifies the signature then
re-reads authoritative provider status before settling; a browser return URL
can never credit a wallet. HTTP responses are private/no-store.

PayOS keys stay server-only (`PAYOS_CLIENT_ID`, `PAYOS_API_KEY`,
`PAYOS_CHECKSUM_KEY`). Use a dedicated Atum merchant channel, never Moon's.
PayOS create uses the official SDK with automatic create retries disabled.
Return/cancel URLs are server-owned configuration, not supplied by the client.
No raw payment details, bank identifiers or card data belong in a desktop cache.
Desktop `openCheckout(orderId)` refetches that owned pending order in main and
opens only its exact `https://pay.payos.vn/web/{provider-id}` URL. The renderer
does not choose an external URL or carry an account bearer.

## State and release boundary

UI states: loading, zero balance, funded, checkout not open, order creating /
confirmation pending, ready to pay, paid, cancelled/expired, unavailable/retry.
Never optimistically credit on opening or returning from checkout. A funded
account means verified paid provenance, independent of a free usage grant.
Actual paid AI spending must enforce the wallet's available balance separately.

Cards share the same order/ledger authority when their provider is selected;
this version does not claim card checkout or Proton spending is live. Release
requires reviewed AI pricing, spending settlement, terms, Atum merchant setup,
verified webhook delivery, and a real two-device balance/access check.
