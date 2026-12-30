# Atum marketplace

Managed marketplace for Atum (`docs/plans/2026-09-26-commerce-build.md`, W3): sellers list,
Atum approves, buyers pay in Protons, Atum keeps 30 percent.

It is the **Mercur `basic` template at v2.3.5** (github.com/mercurjs/mercur, MIT, fetched
file-for-file from `templates/basic` on 2026-09-26, upgraded to Medusa 2.22.7 on
2026-12-14): Medusa 2.22.7, `@mercurjs/core`
2.3.5, and the admin (`/dashboard`) and seller (`/seller`) panels. The Next.js storefront
is not included; the Atum app will be the storefront.

## What Atum added (`packages/api/src/`)

| File | Role |
|---|---|
| `modules/proton-payment/` | Payment provider `pp_proton_proton`, closed to new payments since 2026-10-05 (details below) |
| `api/middlewares.ts` | Refuses a Proton payment-session request with 403 `medusa_checkout_closed` |
| `subscribers/proton-settle-order-group.ts` | Releases, never settles, a Proton hold on a Mercur order group (details below) |
| `scripts/seed-atum-staging.ts` | Idempotent staging seed: Proton region, one approved seller, one 250-Proton offer, free digital delivery |
| `scripts/link-customer-principal.ts` | Operator step that records a customer's principal until Atum sign-in links accounts itself |

**Medusa checkout is closed to Protons (2026-10-05).** Every Atum Store sale goes
through `AtumStoreService.purchase` (`/atum-store/purchases`): it checks the offer can
be delivered, holds and settles in the ledger itself (`store:<purchase>:hold`,
`store:<purchase>:settle`, 70/30 to `seller_principal`), creates the Medusa order with
`createOrderWorkflow` and grants the entitlement. It never opens a Medusa payment
session or a Mercur order group. Medusa's own cart checkout (`/store/carts` with a
publishable key, then `pp_proton_proton`) skipped all of that: it could take Protons
for a product with no `atum_store` entitlement, which is a charge with nothing
delivered. Nothing legitimate used it: the desktop and the Shell call only
`/atum-store/*`, the seller panel never checks out, and no CI proof or production step
paid through it. So:

- **Payment provider** (`pp_proton_proton`, still registered so the production region
  and `provision-atum-store-production.ts` stay valid): initiate, update and authorize
  refuse with `medusa_checkout_closed`. Authorize first releases any hold a session
  took before the closure. Cancel and delete release a hold. Refunds are refused; an
  operator reverses in the ledger (`manage-atum-store-purchase.ts`).
- **Middleware**: a payment-session request for `pp_proton_proton` gets 403
  `medusa_checkout_closed` before any customer lookup.
- **Order-group subscriber**: never settles to a seller. A Proton hold that still
  reaches `order_group.created` (one taken before the closure) is released for the
  buyer and logged for an operator.

Seller payouts are unaffected: Store purchases settle in `AtumStoreService`. Reopening
Medusa checkout for third-party sellers is a reviewed code change that routes it
through the same offer, delivery and entitlement checks, never a setting.
`link-customer-principal.ts` and the staging seed's region provider no longer let a
customer pay.

Prices are whole Protons carried in Medusa's `vnd` currency slot, because 1 Proton
sells for 1 VND. User-facing copy always says Protons.

**Customer metadata.** Medusa 2.22.7's store customer routes (`POST /store/customers`,
`POST /store/customers/me`) accept arbitrary `metadata`. `refuseClientAtumMetadata`
refuses any `atum_*` key there with 400 `atum_reserved_metadata`, so only server-side
code (`ensureCustomer`) links a customer to a principal.

## Build, test, run (staging)

- **Build.** `Dockerfile` has two stages: bun and turbo build the panels and
  `.medusa/server`, then the runtime installs only production dependencies. It builds on
  the `t4g.small` staging host in about 8 minutes, with the gateway paused.
- **Unit tests.** `bun run test:unit` in `packages/api` (CI's commerce job runs the
  Store, scripts, proton-payment, middleware and subscriber specs).
- **Deploy.** `infra/aws/staging/deploy-marketplace.sh`, run through `ssm-run.sh`. It
  writes env files from SSM and starts `marketplace-db` (Postgres 17) and `marketplace`,
  which migrates before starting. The server listens on 127.0.0.1:9000.

## Staging acceptance, 2026-09-26 (Medusa checkout, closed since 2026-10-05)

Historical: this proved the Medusa-checkout path that is now closed. A registered customer, linked to principal `…a001`, bought the seeded 250-Proton offer
through the store API:

- **Account override.** The client sent a different, empty principal in the
  payment-session data. The middleware replaced it, and the hold was taken from `…a001`.
- **Checkout.** Created order group `og_01M3CYR2…`. The settlement gave the seller
  (`…b001`) 175 Protons in its earned bucket and Atum 75 Protons commission.
- **Ledger state.** No holds left open, and all invariants true.
- **Medusa.** The payment is recorded as captured.

## Known gaps

- **Third-party seller checkout.** Closed with Medusa checkout (above). Reopening it
  needs the Store's offer, delivery and entitlement checks on that path, a split
  settlement in the ledger for multi-seller carts, and customer sign-in with the Atum
  (MAS) domain token instead of an operator-linked principal.
- **Ledger TLS.** The connection uses `sslmode=no-verify`, because Node `pg` treats
  `require` as `verify-full` and the Supabase pooler chain is self-signed. Pin Supabase's
  root CA here and in the gateway.
- **Single-instance defaults.** No Redis yet: the event bus, locking and sessions are
  in-memory, which is fine for one staging instance only.
- **Unused Mercur features.** Mercur payouts and payout accounts are unused, because
  sellers are paid in Protons at settlement.
- **Automated skill vetting** (Hermes `skills_guard`) is not wired in yet.
- **Public access.** The admin and seller panels are not public; staging has no tunnel
  yet.
