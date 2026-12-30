# `atum.company-funding/2.1`: a member funds the company wallet

Status: frozen additive minor version over `atum.company-funding/2`
(`spec/company-funding/v2`, whose pin and every message stay unchanged). Owner
decision D2 (2026-11-02): owners and admins may fund the company wallet from their
own Protons.

One route, negotiated with the same `X-Atum-Company-Funding: 2` header as the /2
wallet routes (a server without 2.1 answers 404):

- `POST /api/matrix/v1/companies/{companyId}/wallet/fund`

The request names only a request ID and whole Protons, 1 to 1,000,000. The platform
derives the actor (the authenticated MAS principal), the company (the path) and the
split. It never accepts a bucket, payer, actor or company in the body.

Authority: the active owner or an active admin of a live company. An ordinary member,
an outsider, a retired company and a suspended company all receive 403 `denied`. The
role is checked before any balance is read, and again under the company workspace
lock.

Money: one ledger operation of kind `company_member_transfer`. Promo Protons move
first, then paid, each into the company's bucket of the same kind. Earned Protons
(marketplace sales) and held Protons never move. The actor's available balance falls
by exactly `amountMicroProtons`, and the company's rises by the same amount. A transfer
is final; no route undoes it.

Replay: the same `requestId` with the same actor, company and amount returns the
recorded transfer and the company wallet as it is now. Any other reuse is 409
`conflict`. A wallet that cannot cover the amount is 409 `insufficient_protons`
(the one error code this version adds). A malformed request is 400 with the bare
`{"error":"matrix_400"}` body, as in /2.

The answer, `fund.response`, carries the transfer (`protons`, `amountMicroProtons`,
`fromPromoMicroProtons`, `fromPaidMicroProtons`, whose sum is the amount) and the
company wallet in its unchanged /2 shape. The person's own wallet history lists the
transfer as kind `company_transfer` with a negative amount and the company ID as its
reference.

The retirement boundary from 0390 holds: once a transfer funds a company, its last
member cannot leave (and so retire) it (`company_wallet_not_empty`).

Released by migration `0392_company_member_fund.sql`; the protocol release is pending
the coordinator's version allocation.
