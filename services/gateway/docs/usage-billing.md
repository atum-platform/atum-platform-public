# Hermes usage billing (G6, r6)

Built locally; not activated. The coordinator owns review, scheduling, credentials,
provider provisioning and release. No owner enrollment is approved by this file.

0474 adds gateway-only `provision()` and sealed owner-key custody. The S2 billing
unit enables a durable active-runtime scan with `--sealing-key-file`, enrolling
newly finished runtimes through the existing G6 adapter. Native hire/pet/transfer
consumers keep the synchronous contract below. See
[the gateway activation sequence](../../../deploy/gateway/S2-MODEL-KEY.md).

`settlement.limit` computes S + min(max(0, W − reserve − G), A_cap), converting
wallet micro-Protons to micro-USD with the existing pricing conversion. Default
A_cap is US$2. S is settled cumulative provider usage, not observed usage. Fresh
zero-usage/zero-limit lifetime keys are required before enrollment. This bounds
ledger-issued unsettled allowance; it does not bound the declared provider
in-flight overshoot. Do not retrofit the bound onto an existing larger key cap.

Native consumers stay synchronous. The account balance trigger updates enrolled
payers' desired_rev and the cap outbox in the same transaction. Credits, holds,
releases, purchases, renewals, refunds and clawbacks retain native semantics.
No cooperative debit guard or ordering GUC exists. The native SQL cron renews
all due seats itself; billing must not also schedule adapter renewals.

The existing writer coalesces current ledger state, persists an in-flight attempt
before HTTP, reads back unknown outcomes, and records settlement/receipts/losses
atomically through native ledger. `save` preserves revisions created by native
transfers within the same transaction. Connections must be dedicated service-role
sessions with affinity, never transaction poolers (standard port 6543 is refused).
Enrollment and raises require active Hermes authority. Settlement, lowers,
disables and hold recovery run across runtime moves. The runtime fence rejects
reverse completion until key retirement. Final keys are polled hourly for 30 days after confirmed retirement, then leave polling.
Idle live keys are polled hourly after five minutes without usage; pending cap changes wake immediately.

Run the job with a nonsecret JSON config, for example:

```json
{"allowance_micro_usd":2000000,"poll_seconds":15,"replenish_percent":5,"replenish_floor_micro_usd":50000}
```

```sh
python -m atum_gateway.usage_billing --dsn-env BILLING_DSN --management-token-env MANAGEMENT_KEY --config billing.json --loop
```

These CLI arguments are environment variable **names**, not credential values.
Omit `--loop` for one tick. Continuous mode polls enrolled keys at the configured
15–30 second cadence, including recently active keys. Below the configured usage
threshold it avoids unnecessary settlements/raises; native wakeups still reconcile
immediately. At **5% of the issued allowance** — about US$0.10 at the approved US$2
window, 4,050 Protons — it reads, settles, then raises (owner decision 2026-11-19,
replacing the previous 50%). A step is never larger than the allowance it is a share
of, and never smaller than `replenish_floor_micro_usd` (US$0.05), so a wallet thinned
to a few cents settles what it has left instead of stalling below its own step. The
step bounds only *when* a settlement happens: `limit()` still issues at most the
allowance, so unbilled exposure per key is now at most one 5% step instead of half a
window. The current loop is serial; no thousand-key or real-provider latency
certification exists. A blocked provider or a large serial batch can exceed a poll interval.

The defaults ship in `BillingConfig`; `billing.json` can still pin any field, and the
deploy stage installs `{}` (defaults). Changing the step therefore needs a rebuilt
gateway image — or an operator edit of `/etc/atum-gateway/billing.json` plus
`systemctl restart atum-hermes-billing`. `replenish_percent` must be 1–100 and
`replenish_floor_micro_usd` 0–2,000,000; anything else refuses to start.

General raises stop at 9,000 shared daily attempts, preserving up to 1,000 for
lowers/disables; attempts with unknown results count too. There is a ten-second
writer floor and a 360 raise-attempt/key/hour guard. At a 15-second poll,
regular replenishment requires at most 240 writes/key/hour, so the guard binds only
lowers/disables, not 5% steps. What 5% changes is the *spend* that reaches that
ceiling: a write every poll now needs US$0.10 per 15 seconds (US$24/hour) instead of
US$1.00 (US$240/hour). Reaching the cadence bound for a whole day costs US$576 of
usage and 5,760 writes of the 9,000 daily budget — the wallet's US$2 window cannot
fund it, so ordinary days stay far below: US$50 of managed spend is 500 writes.
Lowers and emergency disables can exceed the per-key raise budget. Structured poll
output reports actual last-hour attempts, the configured cadence, the regular
cadence bound and the configured step. When the worker books an attempt at or
above 50% (4,500) or 80% (7,200) of the shared UTC daily raise budget,
`hermes_raise_budget` logs the highest threshold reached, the key-write count,
and the shared count including provisioning. See the
[launch checklist](../../../docs/operations/wallet-live-balance.md#launch-checklist)
for the response. Key-write history is indexed/pruned.

[OpenRouter's official limits](https://openrouter.ai/docs/api_reference/limits)
state a default **account/org-wide** 10,000 management writes/day, reset at 00:00
UTC. Creates, PATCHes (including disables), deletes, and failed requests share it.
Reads do not count toward that daily ceiling, but have separate per-IP burst
limits. Numeric burst ceilings are not published. Provisioner activity must share
the operational write budget; the local table cannot measure unrelated writers.
Do not promise one-poll recovery when throttled, daily-exhausted or offline.
A higher A_cap needs a new owner decision; this job refuses values above US$2.

An empty wallet leaves no model headroom, and the tick/poll emits
`wallet_notice=add_protons` plus the durable owner notice described below.
A topup funds an active-authority raise; empty wallets do not latch payer stops.
Loss stops remain latched across credits. The US$2/check and US$10/30-day lines
record and disable; the rolling allowance is the preventive exposure control.
The shared provider prepaid balance without auto-refill remains an outer wall.

Official refusal shapes distinguish HTTP **402**, numeric `error.code=402`, and
HTTP **403**, numeric `error.code=403`. Both can have
`error.metadata.limit_source=openrouter_key_limit`; generic 402 can instead mean
account credits or in-flight budget. The runtime wait/backoff adapter must branch
on structured metadata and wallet state, not message text or every 402. No Hermes
source change is included here. Management throttles are HTTP 429/code 429;
honor Retry-After and X-RateLimit-Reset where present. Loop retries use the configured cadence and bounded per-key backoff described
below, retaining the existing local attempt budgets.

**Production meaning of G:** it is currently a reserve floor subtracted from
the model limit, not an enforced allocation quota on pets/embeddings. Those
consumers retain their synchronous native wallet holds and do not call
`gateway_use`. That helper is an explicit allocation/fixture path; do not claim
that the515 native-consumer assertions prove that all production spend uses G.
Native debits can reduce W below G, and `load` clamps the reserve to W.
Migration0468 and the billing tick restore **only G's lower-first refill**, not the removed
cooperative ordering of ordinary native consumers. Below500 Protons, an active,
unstopped Hermes key queues exactly enough to restore G to2000 Protons, only if
the wallet funds the whole refill. `start_debit(...,refill=True)` also accepts an
explicit scoped refill key. The existing writer confirms the current lower (or
an already-equal cap), reads usage, then `complete_debit` releases the temporary
ledger hold and adds precisely that amount to G atomically. **A refill is not a
charge or credit.** The released W and increased G cancel in the model limit.
Pending money is unavailable to `gateway_use`; an oversized gateway hold waits
for a later retry after confirmation. A short wallet waits for funding, never
partially allocates or borrows another payer's wallet.

`hermes_gateway_refills` binds `(key_hash,request_id)` to the native hold, exact
micro-Proton amount, payer and audience. Same-key replays have zero money effect;
changed amounts conflict. The key lock serializes competing refill identities,
and native wallet locks serialize other consumers. Model usage keeps first claim
when the lower arrives too late, and its settlement/overrun receipt stays exact
in whole micro-USD. Native clawback debt is rechecked after release, so held
money cannot manufacture an allocation. Loss stops, runtime moves and the
ten-minute timeout refuse/release pending refills without spending. No refill
clears a payer stop. A restart resumes the same persisted hold; unknown provider
answers still require the existing readback before allocation.

**Top-up write coalescing:** the tick queues refill **before** `drain`, so the
writer computes the funded top-up and the new reserve together. An ordinary
successful near-empty top-up, without intervening spend, needs at most one PATCH; confirmation exchanges
equal W/G and requires no follow-up lower. A three-cycle native regression
proves one write per5000-Proton top-up, including subsequent confirmation polls;
this already passed at reviewed766d0352a4. No new money rule is needed.
If a credit was already written by a direct writer call, another pending hold
prevented refill, or0468/retry becomes available only later, the newly funded
reserve can require a later lower. That is a genuine cap change, not a duplicate;
omitting it would leave reserved money available to the model key. Gate3 must
force and receipt the actual refill transition, not infer production G usage.

Aged adapter holds release after ten minutes, before provider I/O. Ordinary
production consumers keep their original synchronous native RPCs, unchanged.
Other `start_debit`/`complete_debit`/`renew_due_seats` operations remain compatibility
fixtures and recovery, not the production r5 consumer workflow.
`retire` disables/readbacks/releases/final-settles before a fresh `rotate` enrolls.
A delayed provider PATCH remains a documented residual requiring readback repair.

The disposable native harness replays migrations, rolls 0457 down/up, checks
inherited settlement/recovery contracts using explicit historical test allowances,
and checks unmodified r6 defaults separately. Existing consumer suites run with
test-only enrollment and desired_rev assertions at their native balance boundary.
Session logs distinguish real tested paths from pending integration work.

Apply0468 before the worker when possible;0467 belongs to S5 D0 and is not
a dependency. The worker also tolerates reversed deployment: startup reports
`hermes_gateway_refill_schema_pending`, eligible automatic refill checks table
presence on each attempt, and legacy billing/hold recovery continues without0468.
Applying0468 later enables refill without restarting. Explicit refill requests
before the migration refuse with `gateway_refill_schema_pending`.
A failed optional refill rolls back its transaction but **does not skip that
tick's limit writer** or back off future limit ticks. Poll output and the existing
daily-deduplicated page record only the exception class, never its private body.
0468 checks the exact existing wallet-lock predecessor, advances the
I1A ceiling only, and adds no public RPC. The down migration refuses **any** refill
receipt rather than erase replay evidence. Deploy the predecessor worker before
an empty-state rollback; occupied-state reversal needs coordinator reconciliation,
not deletion of money records. Native proof (disposable loopback PG17 only):

```sh
ATUM_CLOUD_TEST_MAX=0468 ATUM_CLOUD_TEST_PORT=55568 \
  ATUM_CLOUD_TEST_ONLY=0468_hermes_gateway_refill \
  G6_PYTHON=/path/to/python-with-psycopg bash scripts/test-cloud-native.sh
```

0461 review repairs: settlement and rolling reserve use database time, including
when a persisted clock jumped forward. Confirmed loss/counter stops live per payer
and survive topups and rotation. Only a trusted human operator may clear the
payer row and the affected key disable_reason after investigating; never
expose reset as an owner or service_role API. A routine empty allowance uses
W-R-G<=0 and emits add_protons through the existing notice seam, with no disable
or operator page. The private agent lane owns delivery of that owner notice.
Continuous mode isolates and pages key failures without terminating other keys.
A cleared or resetting provider limit causes an immediate bounded disable,
then automatic repair/re-enable after a valid readback, without a new payer latch.
Official budget documentation (checked 2026-11-13, no provider API calls):
https://github.com/OpenRouterTeam/docs/blob/main/api_reference/limits.mdx
Daily guardrail 403 has limit_source=openrouter_guardrail_budget; workspace
budgets use openrouter_workspace_budget; the own-key limit uses
openrouter_key_limit. Never classify every403 as a top-up delay.

### Follow-up repairs (0462)
All live enrolled keys, including keys idle for days, are read every configured
15–30 seconds. Reads consume no write budget. The proactive settlement described
above (5% steps since 2026-11-19) remains, with the same money fences and bounded
PATCH budget. Retired keys keep the finite hourly reconciliation period.

Provider limit drift triggers an immediate bounded disable/repair, but is no
longer a confirmed-loss payer stop. A valid readback clears only transient drift;
the next fast poll re-enables the key, even if its numeric limit already matches.
Management read failures retry at 15/30/60-second backoff (30/60 for 30-second
config), page with durable daily dedup, and never persist a stop. Confirmed
counter/loss stops remain human-reset only across refill and rotation. Historical
payer stop rows written by an older deployment remain operator-owned; this code
does not silently clear existing payer stop evidence.

Empty-wallet intent and typed terminal failure resolution use native wallet
truth in `atum.hermes_wallet_notice`, called after each successful billing tick
and by authenticated W3 `host_owner_notice`. See the §13 Q2 amendment in
`docs/operations/s2-host-bridge-contract-13-alignment.md` for the exact read/ack,
episode idempotency, copy key, and supervisor delivery obligations. No Matrix
credentials, amounts or new public-facing copy enter billing or W3.

### Live balance (0522)

Every successful poll also writes the cumulative provider usage it just read into
`atum_private.hermes_usage_keys.observed_micro_usd`, inside the same transaction as
that poll's state save. That column is a **display cache**: settlement, `limit()`,
the allowance and the raise budget never read it; they keep using the settled
watermark in `state`. `atum.matrix_wallet` reports `unbilled_micro_protons`
(`observed − settled`, floored at zero, converted at the same 27,000 x 15,000 bps
the wallet already quotes as `ai_protons_per_usd`) and `spendable_micro_protons`
(`max(0, balances.available − unbilled)`), so a balance can move with the burn
instead of waiting for the next settlement. `balances` keeps its exact ledger
meaning. Both keys are only serialized for `X-Atum-Wallet-Projection: 1.4`; the
legacy and 1.3 responses are byte-identical to before, because shipped native
decoders reject additional keys. The current worker requires 0522.
Guest and stranger month reconciliation reads both observed fields before
the optional cache write, including on owner ticks. Keep 0522 installed when
rolling back 0632. See
[wallet live balance](../../../docs/operations/wallet-live-balance.md).

### Counter evidence (0632)

The same poll transaction also records whether the reading it just cached passes
settlement's own counter check: `counter_state` is `verified` or `decreased`, and
null means unknown. The check is `settlement.counter_regressed`, extracted from
`settle` so both use one predicate: the raw reading is below the raw high-water
mark, or (non-final keys) its floored micro-USD is below the settled watermark.
`record_observation` takes the state `tick` loaded under the key advisory lock and
the row lock, writes the observation with the unchanged 0522 statement, then sets
the verdict in a second statement in the same transaction. A 0632 trigger clears
the verdict on every insert and every update that names `observed_micro_usd` or
`observed_at`, including identical values, so an older worker, a manual write or a
combined statement can never leave a verdict next to a reading it was not computed
for. Settlement, stops and debits never name those columns and keep the verdict.

`verified` means consistent with settlement history, not monotonic since the last
settlement: the high-water mark advances only at settlement, so `0.05 → 0.04` with
nothing settled is `verified`. A `decreased` verdict commits with its reading, before
any `counter_decreased` stop, so it stays visible if settlement then fails. Nothing
reads the column yet; money, limits, admission and the 1.4 projection never will.
The writer probes for the column per tick, like 0522, so it runs before the
migration and after its rollback with today's exact statement.
