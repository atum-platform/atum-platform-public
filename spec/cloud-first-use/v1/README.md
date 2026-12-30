# `atum.cloud-first-use/1`: the account, the seven-day trial and cloud status

- **Row:** G8-01 of the public launch plan (the account, offer and status contract of the
  trial plan §6), written by CO on 2026-09-29.
- **Sources:** the trial plan (atum-app `codex/plan-cloud-agents-and-drive@a8fe72d533`,
  `docs/plans/2026-09-28-cloud-trial-and-first-use-journeys.md` §1–§7), the cloud plan §8–§9,
  the owner's decisions O13, O21, A3 and A7 (public launch plan §2), and first sign-in
  (0144) at atum-platform `main@b74a1216`.
- **Providers:** DA (the routes, the browser adapter G8-42·DA, readiness), CM (the offer, the
  trial grant, funding and entitlements, G8-27), ID (the browser clients' MAS registration).
  **Consumers:** UI (G8-09, G8-33), CX (the browser and phone runtime G8-22, and the
  journeys J1–J3: one runtime for web and phone, since the phone entry is the responsive
  browser client, A3; no native phone runtime in this launch), RT (the desktop's status
  bridge).
- **Status:** unmerged v1 candidate, frozen only when merged. `contract.json` uses the
  checker's `frozen` enum for a pin-ready candidate, not a released contract. No offer is
  live and no price or wallet rule changes here.
  Numeric allowances are measured in S1 before they are published (A7).
- **Agreement (2026-09-30):** DA agreed with six amendments
  (`docs/reviews/2026-09-29-da-provider-cloud-first-use.md`), ID to §5 with four notes
  (`docs/reviews/2026-09-29-id-provider-cloud-first-use.md` on `feat/id-opaque-ids-alias-directory`)
  and CX with one amendment and one scope confirmation (atum-app `feat/matrix-parity`
  `docs/reviews/2026-09-29-cx-consumer-cloud-first-use.md`); all are folded in below.
  CM agrees with C1–C6 in `docs/reviews/2026-09-30-cm-provider-cloud-contracts.md`,
  incorporated below; these are future provider commitments. UI agrees to the screens'
  obligations, and CX confirms ID's two browser clients (§5 rule 3) and the clarified
  accounting/publication seam shared with execution in app
  `b03dbd73917c2aa2ce70cbbc3201997a037eaeeb`,
  `docs/reviews/2026-09-30-{ui,cx}-launch-provider-response.md`.
  DA confirmed that seam in `docs/reviews/2026-09-30-da-cm-bounded-admission-confirmation.md`.
  Each
  amendment's disposition is in `docs/reviews/2026-09-30-co-contract-reconciliation.md`.

## 1. One account on every surface

A person signs in on a phone, the web or the Mac and gets the same account, the same
default assistant and, when they accept it, the same trial. Nothing here creates a second
login, wallet or assistant.

## 2. The account's first sign-in

`POST /assistant` with `{}` is today's operation (0144), frozen here as
`bootstrap.response`: the default agent's principal and Matrix user, and the starter
Protons, `granted` (with the amount in micro-Protons) or `deferred` (the daily ceiling).

1. The client never names an identity; every step is idempotent, so any device, native or
   browser, simply retries. Two devices signing in at once still produce **exactly one
   agent and one starter allocation**. The same holds when a browser loses its local device
   (§5 rule 5): re-establishing it consumes no second starter allocation and no second
   trial, because the account, the agent and the trial are unchanged; only the browser's own
   Matrix device is new.
2. A phone or web account reaches it through the browser adapter (§5), with no desktop.
3. Starter Protons keep their rules (O13). The trial never replaces them, and they fund
   cloud work only if the person explicitly allows the wallet for it (§3.6, §6).

## 3. The trial

### 3.1 The offer

An offer version is CM's record of: seven consecutive 24-hour periods; no card; no
automatic renewal or conversion; the Default model only; the included model allowance,
compute seconds, storage and concurrent tasks; and the cloud disclosure version. The status
shows it as `trial.terms` before anything starts, so the person sees what is included, and
that nothing is charged automatically, before accepting.

### 3.2 States

`trial.status` is one of `eligible`, `preparing`, `active`, `expired`, `declined`
(the `trial_offer` machine):

| From | To | Event |
|---|---|---|
| `eligible` | `preparing` | The person accepts |
| `eligible`, `preparing` | `declined` | The person declines. It never uses up eligibility |
| `declined` | `preparing` | The person accepts later |
| `preparing` | `active` | The first cloud task is admitted: atomically with its dispatch, in CM's `atum.cloud_admission_reserve` (`atum.cloud-execution/1` §6.2) |
| `active` | `active` | One 24-hour extension, by support (§3.5) |
| `active` | `expired` | `endsAt` is reached |

`expired` is final for that offer version. Signing up, downloading, enrolling cloud or a
failed setup never starts the clock: setup that fails stays `preparing` and is retried.

### 3.3 Accepting and declining: `POST /cloud/trial`

Body `trial.request`: `requestId`, `operation` (`accept` or `decline`), `offerVersion`, and
for `accept` the `disclosureVersion` the person saw. Response `trial.response`.

1. One trial per principal and offer version, on every device: a second accept, from any
   device, returns the same record. The same `requestId` with another body is
   `409 request_conflict`.
2. Accepting needs the account's default agent (`403 bootstrap_required` otherwise), the
   current disclosure (`400 consent_required`), and `startableNow` (§3.4): otherwise
   `403 cohort_budget_exhausted`, `503 capacity_unavailable` with `Retry-After`, or
   `403 verification_required`.
3. An offer version the account doesn't have is `403 not_offered`; an expired one is
   `403 trial_used`.
4. After accepting, the client enrolls the default agent in the cloud
   (`POST /cloud/enrollments`, `atum.cloud-execution/1` §3.1) and completes the identity
   handoff (§8 there). The first task admitted after that starts the clock.

### 3.4 Can it start now?

`trial.startableNow` is false when the cohort's subsidy budget is spent, capacity is full,
or the account needs a check it hasn't passed; `trial.blockedReason` says which. The
trial is not offered as if it would start, and no days are spent on setup (the trial
plan §3).

### 3.5 The clock

- `startsAt` is the first admission; `endsAt` is `startsAt` plus seven days plus
  `extendedByMs`. The status shows both; the surfaces show `endsAt` in the person's time
  zone.
- `extendedByMs` is 0, or 86,400,000 once per offer version: support's remedy when a
  confirmed Atum fault prevented the first useful result. It is recorded through CM's
  service-role-only
  `atum.cloud_trial_extend(p_owner uuid, p_offer_version integer, p_actor text, p_reason text, p_fault_evidence_id uuid, p_key text)`.
  The actor is audited and the reason is allowlisted (`runtime_failure`,
  `control_plane_failure`, `result_publication_failure`). The referenced immutable Atum
  fault record binds this owner, offer and first accepted admission, attributes the fault
  to Atum and records that no first useful result was published. CM checks DA's durable
  publication fence under the extension transaction; support text alone is not evidence.
  A **first useful result** is the trial's first `answered` task with a durable published reply
  receipt (including a published committed artifact when applicable), not a mere dispatch,
  `complete`, progress message, stop/failure notice or uncertain effect. The extension
  succeeds only while the trial is active and `now < endsAt`, before that result, with
  unique `(owner, offer_version)` and unique fault-evidence link. It adds exactly 24 hours
  once, changes neither funding nor usage/holds, and never mints another grant. Denials are
  `wrong_state`, `first_result_already_published`, `fault_evidence_required` or
  `request_conflict`. The key binds every argument, including evidence; an identical
  replay returns the original result, while a changed body or second extension conflicts.
  Remaining tagged units follow the extended trial's derived expiry; their issued amount
  and usage/holds stay unchanged. No already-admitted task's deadline is extended.
- `reminders` are `endsAt` minus 48 hours and minus 24 hours, while they are in the future.
- At `endsAt`, by the server's clock, no new cloud task or chargeable effect is admitted
  under the trial. A task already admitted keeps only its reserved allowance and its
  deadline. History, agent state and published files are kept under the published
  retention policy, and the cloud executor stays enrolled and dormant.

### 3.6 Funding

Only at the first successful admission from `preparing`, atomically with its dispatch,
CM issues **one immutable principal-and-offer-bound trial grant** with provenance
`cloud_trial` and dedicated available/held balances inside the existing ledger (G8-27).
Accepting remains `preparing`: no clock, grant or budget reservation exists yet. Failed
admission creates none of them. The tagged grant:

- it pays only for trial cloud work (turns and occurrences admitted under the trial), and
  is spent first for them;
- it can't be transferred, spent on local work, used for purchases, or turned into
  purchased balance; it expires with the trial;
- it is separate from the starter Protons, and local work never spends it;
- the rest of the wallet (starter, earned and paid Protons) funds cloud work only after the
  person has explicitly allowed it (`POST /cloud/funding`, §6); otherwise an exhausted
  allowance stops cloud admissions with `budget_exhausted`, and nothing is debited by
  surprise.

Generic `ledger.hold` cannot draw the dedicated trial account; its ordinary promo-first
order does not implement trial isolation. 0151's founding/starter grant remains ordinary
promo, never relabeled `cloud_trial`. Admission reserves both model micro-Protons and
compute seconds, and settlement records use and releases unused units; a task/concurrency
token is not budget. One reservation uses `funding: "trial"` or `"wallet"`, never `"paid"`
and never silent mixed funding. `wallet` may contain ordinary promo, earned and paid
Protons, but it requires the principal's persisted opt-in at admission.

Buying Protons doesn't extend hosting, and moving to a computer doesn't refill the trial.

### 3.7 After the trial, and paid cloud

`access.effective` is derived on the server: `trial` while the trial is `preparing` or
`active`, `paid` while a paid cloud entitlement is valid (until `access.paidThrough`), and
`none` otherwise. A trial and a paid entitlement can coexist during a purchase; an expired
trial record never disables paid access. The purchase flow itself is G2-02's and G8-12's.
`paid` grants hosting access, not model money: with no trial allowance and no wallet
opt-in, admission is still `budget_exhausted`.

## 4. Status: `GET /cloud/status`

`status.response` keeps three things apart, as the trial plan requires: the **offer**
(`trial.status`), each agent's **readiness**, and **funding**. A cloud outage is never
reported as an expired trial, and an exhausted allowance is never reported as the clock.

- `access`: the effective cloud access (§3.7).
- `trial`: the offer, or `null` when no offer applies to this account.
- `funding`: `trialModel` (micro-Protons), `compute` (seconds) and `storage` (bytes), each
  `available`, `limited` or `exhausted`, each `null` until it exists; and `wallet`: the
  available wallet balance and whether the person has allowed it for cloud work.
- `agents`: for each active agent (at most 50), its `readiness` and, when known, which
  executor kind answers it and its cloud enrollment:

  | Readiness | Meaning |
  |---|---|
  | `ready` | An eligible executor holds the answering lease or can take it now |
  | `starting` | The cloud executor is provisioning, awaiting its identity handoff, or starting |
  | `busy` | The holder is running a task; new work waits |
  | `offline` | No eligible executor: no cloud access and no computer online |
  | `recovery_needed` | The executor needs its identity or keys recovered |

- `scheduling.available` is false (`not_yet_supported`) until the occurrence authority is
  live and J4 is accepted; then false only for `no_cloud_access` or `agent_not_ready`. A
  surface never offers scheduling while it is false, and the cloud never accepts a schedule
  it can't run (`atum.cloud-execution/1` §9).

What the surfaces show for each situation of the trial plan (§4), and the fields they read:

| Situation | Status fields |
|---|---|
| New phone or web account | `trial.status = eligible`, `terms`, agent `offline` |
| Getting ready | `trial.status = preparing`, agent `starting` |
| Working, app closed | agent `busy`; the result arrives in the conversation |
| Trial running | `trial.status = active`, `endsAt`, `funding.*` |
| Allowance used up before the end | `funding.trialModel.state = exhausted`, `trial.status = active` |
| Trial ended, computer available | `trial.status = expired`, agent `ready` with executor `local` |
| Trial ended, nothing available | `trial.status = expired`, agent `offline` |
| Paid cloud, capacity short | `access.effective = paid`, agent `starting` or `busy`; never an upsell |

## 5. The browser adapter

The web and phone entry (A3) calls the same operations at **`/api/matrix/web/v1`**. The
native routes at `/api/matrix/v1` are unchanged: they still refuse any `Origin`, and they
refuse the browser clients' tokens. DA builds this adapter in its composition (G8-42·DA); ID
registers the browser clients in MAS; HO provides its origin and redirect URIs (G8-38·HO).

Exposed operations, with the native bodies, responses and errors:
`GET /me`, `POST /assistant`, `GET /agents`, `GET /cloud/status`, `POST /cloud/trial`,
`POST /cloud/funding`, `GET /wallet`, `GET /wallet/history`, `GET /cloud/enrollments`,
`POST /cloud/enrollments`, `DELETE /cloud/enrollments/{id}`,
`POST /cloud/enrollments/{id}/handoff`, `POST /cloud/stop`, and `POST /drive/account`
(`atum.drive-identity/1` §2). Nothing under `/local-hermes` (a browser is never an executor)
and nothing else. The two wallet reads are the native ones, unchanged and read-only (0151,
the new app's wallet contract `atum.protons/1` in atum-app), so the web and phone show the
same wallet as the Mac; `status.funding.wallet` stays the status's own summary.

**Configuration, off by default.** Besides the domain's settings, the adapter needs
`ATUM_MATRIX_BROWSER_CLIENT_ID`, which must differ from the native, introspection, operator,
browser Matrix and Drive companion client IDs (checked where `matrixAuthorityConfig` checks
the others; DA's B1 named the first three, and CO adds the two clients that ID's W2 and the
Drive pack introduce), and `ATUM_MATRIX_BROWSER_ORIGINS`, a list of exact origins
(`https://host[:port]`: no path, no wildcard, no trailing slash). Until both are set the
adapter answers `503`, as the native routes do without `ATUM_MATRIX_DOMAIN_ENABLED`. A missing
or malformed origin list fails closed at startup, never as "allow all". Both are
configuration, not secrets.

Rules:
1. `Origin` must be exactly one of the configured HTTPS origins of the browser client.
   There are no wildcards. Anything else is `403`, **with no CORS headers at all**, so a
   foreign page can't read even the refusal; `Vary: Origin` is still set.
2. The only credential is `Authorization: Bearer <token>`. Cookies are never read and never
   set, and no response allows credentials, so there is no cross-site request to forge.
3. The token is introspected as on the native routes, except that `client_id` must be the
   **browser domain client**'s: `active`, `token_type` `access_token`, `scope` exactly
   `openid`, unexpired, `nbf` at most five seconds ahead, and `iss`, when present, the issuer
   (MAS leaves `iss` out of access-token introspection, which this allows). The subject then
   resolves through the same `matrix_resolve_principal`, so a browser token and a native token
   of the same person reach the same principal, agent and wallet with no linking step.
   **Two browser clients, as on the Mac** (ID's W2): the browser's Matrix SDK also needs
   `urn:matrix:client:api:*` and a device scope, which MAS's policy grants only to an
   interactive grant and which the adapter must refuse. So the browser has a **browser Matrix
   client** (for the homeserver) and a **browser domain client** (for this adapter), both
   public, with PKCE and the same exact redirect URIs, chained in one browser trip like the
   Mac's `01J…001` and `01J…003`, and distinct from the native, introspection, operator and
   Drive companion clients. The adapter accepts only the domain client's token, so it tells
   the two apart by client, not only by scope (`browser-matrix-client-token.facts.json`).
   **CX confirms the two clients** when it builds the two grants (G8-22).
4. A preflight `OPTIONS` from an allowed origin answers `204` with
   `Access-Control-Allow-Origin: <that origin>`, `Access-Control-Allow-Methods: GET, POST, DELETE`,
   `Access-Control-Allow-Headers: authorization, content-type`, `Access-Control-Max-Age: 600`
   and `Vary: Origin`. Each adapter route exports its own `OPTIONS`, because Next answers
   `OPTIONS` without CORS headers. Every response to an allowed origin carries
   `Access-Control-Allow-Origin: <that origin>`, echoed only after it matches the list, and
   every response carries `Vary: Origin`, besides the native `Cache-Control: no-store`,
   `nosniff` and `no-referrer`. Every adapter path goes on the middleware's exact bearer
   allowlist (`apps/shell/src/middleware.ts`), or the middleware redirects it to `/login`
   first.
5. Where the browser keeps its tokens, how it refreshes and signs out (a public client
   revokes its own tokens at MAS's `/oauth2/revoke`), and which tab owns the Matrix crypto
   store are the browser runtime's (CX, G8-22). The platform needs no refresh token and holds
   no browser session. **Losing the browser's crypto store is a device loss, never a new
   identity:** the browser can evict its IndexedDB (private mode, storage pressure, cleared
   site data), which takes the browser device's keys with it while the account stays signed
   in at the platform. CX's runtime then runs the SDK's recovery flow (a fresh human device
   that recovers room keys from the backup), never silently mints an identity that reads
   history it can't decrypt, and never uses an operator bypass (`atum.cloud-execution/1` §8).
   It is not a new signup (§2 rule 1).
6. Rate limits and abuse controls for signup and bootstrap are ID's rows (G4); this adapter
   applies them unchanged, plus DA's per-owner bounds (0150) on anything it reaches. It adds
   no executor route, so a browser can't touch the executor bounds. MAS's own registration
   limit (by default a burst of 3, then 3 an hour per requester) guards only email and
   password signup; a **Google** signup passes no MAS registration limit, so G4-13 covers it
   (the CAPTCHA at signup, O13's limits on bootstrap and the allowance, and the
   header-spoofing and storage rules).

**Registering the clients (ID).** Each browser client is a static public client
(`client_auth_method: none`) whose `redirect_uris` are the exact HTTPS URIs HO provides; MAS
matches a non-loopback redirect exactly, port and path included. ID adds them in their own
MAS overlay file (for example `mas/clients.browser.yaml`), never by editing the private
`config.yaml`: MAS merges its configuration files and concatenates lists, so the overlay adds
clients and leaves the base's clients, keys and secrets alone. The same rule makes stacking
a second *restricting* overlay dangerous, which is why the signup revisions replace
`registration.yaml` and `google.yaml` rather than add files. HO adds the file to MAS's Compose
command. ID also adds both browser clients to the consent template's first-party list
(`deploy/chat/templates.py`), as for the Mac's clients: they are Atum's own, with exact
redirects on Atum's HTTPS origin, PKCE and `state`; until then the browser shows one consent
click per sign-in.

`browser.request_facts` writes rules 1 to 3 as a schema. Its fixtures use placeholder
configuration: the origin `https://web.atum.test`, the browser domain client's ID
`01JWEBCXPQ7R8S9T0V2W3X4Y5Z` (the browser Matrix client's is `01JWEBMXPQ7R8S9T0V2W3X4Y5Z`)
and the issuer `https://auth.atum.test/`; the adapter compares against its configured
values.

## 6. Allowing the wallet for cloud work: `POST /cloud/funding`

Body `funding.request`: `requestId` and `walletForCloud`. Response `funding.response`. It is
the person's explicit, reversible choice (default: not allowed). It never moves money; it
only lets CM's admission use the wallet's Protons (in the ledger's own spend order) for cloud
work when the trial allowance is spent or there is no trial.

CM persists `wallet_for_cloud` per principal, with the authenticated owner and request
fingerprint, across devices and sessions. The same `requestId` and body replays; changed
body is `409 request_conflict`. A read, signup, trial acceptance, Proton purchase or paid
hosting never enables it. Opting out prevents future wallet reservations, but does not
cancel or refund previously admitted work. This control and the tagged grant are unbuilt
ledger extensions, not behavior asserted about the present wallet.

## 7. Errors

The envelope of `atum.cloud-execution/1` §10, with these reasons. As there, the SQL raises
the reason in the exception's `DETAIL` and the composition passes through only the reasons
listed here; **a client treats a missing `details.reason` as `unavailable`**.

| Status | Reasons |
|---|---|
| 400 | `invalid`, `consent_required` |
| 403 | `bootstrap_required`, `cohort_budget_exhausted`, `verification_required`, `not_offered`, `trial_used` |
| 409 | `request_conflict` |
| 503 | `capacity_unavailable` (with `Retry-After`) |

## 8. Parameters measured, not frozen

The included model allowance, compute seconds, storage and concurrent tasks of the first
offer version (S1 and representative journeys, A7); the cohort's subsidy budget and
capacity (G5-13); the thresholds between `available` and `limited`. Frozen: seven days, no
card, no automatic renewal, the Default model only, one 24-hour extension, reminders at 48
and 24 hours.

## 9. Conformance and agreement

`contract.json` holds the shapes, the `trial_offer` machine, the invariants and the
fixtures; `pnpm verify:g8-p0-contracts` checks them. Before merge: DA and CM (providers),
ID for §5's browser clients, and UI and CX (consumers) agree on the PR. **Status on
2026-09-30:** DA, ID, CX, CM and UI have agreed to their stated obligations; CX's
two-client/accounting confirmation is retained at app `b03dbd73`. Agreement is not
runtime acceptance: UI-A2–A4 retain authoritative delivery, qualified copy and
scoped fixture/consumer acceptance; browser-client registration, the adapter and
live ledger/publication proofs remain open. Afterwards UI builds G8-09 and G8-33
on these fixtures (playground data), CX's runtime parses every response fixture, and DA's
and CM's tests produce them. The typed `trial.*_facts` fixtures (including files named
`*.sequence.json`) describe before/after evidence and denial attempts; they are not
public payloads or implementation acceptance. Both shape validators must pass after
assembly/repinning; SQL rollback, concurrent first admission, tagged-account isolation,
persisted wallet opt-in and fault/publication-race tests remain required. After release,
changing anything here is `atum.cloud-first-use/2`; this unmerged amendment retains v1.
