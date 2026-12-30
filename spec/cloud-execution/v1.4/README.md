# `atum.cloud-execution/1.4`: a busy admission waits, and the task bound counts per agent (text amendment to `/1.3`)

- **Row:** Cloud limits audit (owner, 2026-10-10: no unnecessary constraints on agents), migration 0215. Authored on 2026-10-11.
- **Base:** `atum.cloud-execution/1.3` at `spec/cloud-execution/v1.3`, pinned `3e2b8927061a32a3ac6655a63c30e3c051028e11e7dd256378dd57a940296ad1`, which amends `/1.2` and through it `/1.1` and the merged, frozen `atum.cloud-execution/1`. None is edited; this directory records the amendment beside them, and all earlier amendments still apply.
- **Shapes: as written, plus one reason given in text.** Every type, message, invariant, state machine and fixture is the base's. `commerce.reserve.result`, the dispatch route and the occurrence dispatch gain one denial reason, `busy` (A2, A4, A5). A consumer that does not know it treats it as any unknown refusal, which is what it did with the `budget_exhausted` that `busy` replaces; it then drops a message it could have answered a moment later, so a controller learns `busy` before the platform sends it (A4). The original reject fixture `commerce-reserve-capacity-not-money.result.json` still holds: `capacity_unavailable` is not a reserve reason. Host capacity is still checked before the reservation (§6.1); `busy` is the owner's own running work.
- **Status:** unmerged 1.4 candidate; frozen when merged, and never edited after.
- **Checked by** `pnpm verify:s1-contracts` (both `spec/_tools/contract_pack.*` checkers). Authored and re-checked by `spec/_tools/s1/author-packs.mjs`.

## A1. The task bound counts per agent

`atum.cloud_trial_offers.concurrent_tasks` (shown to the person as `atum.cloud-first-use/1` `trial.terms.concurrentTasks`, and reused for paid hosting) bounds the open reservations of **one agent**. Before 0215 it counted every open reservation of the owner, so while one cloud agent answered, every other cloud agent of the same owner was refused.

That count bounded neither money nor hosts. Every reservation already holds its whole model ceiling and its compute seconds (§6.2: "concurrency tokens are not either budget"), so N turns at once need N full holds from the trial grant or the wallet. A controller hosts a bounded number of agents, and each agent's queue worker runs one turn at a time. The owner's funds stay account-wide: admissions of the owner's agents still serialize on the owner (0158's owner lock), so two agents never both take the same money. An owner who has allowed the wallet may therefore have several agents' turns held against it at once, each a full hold, all bounded by the balance.

The person was told this number as "up to N tasks at once". Before this amendment reaches production, the client's disclosure says the number is per assistant (or drops the clause), so the words match what the platform does.

## A2. `busy`: refused by the owner's other running work, not by money

`atum.cloud_admission_reserve` returns `{state: "denied", reason: "busy"}` when the refusal is caused only by other open reservations of the same owner:

- this agent already holds as many open reservations as its bound (A1); or
- the active trial would fund this admission once the owner's other open trial reservations close. The trial stays strictly first (§6.2): the admission then waits for it, and the wallet is not tried, so no wallet Proton pays for a turn the trial will fund; or
- the trial could not fund it whole even then (or there is no trial), the owner has allowed the wallet, and the wallet would fund it once the owner's other open wallet reservations close.

"Once they close" is the best case: what those reservations hold and have not yet been charged comes back, and all of their held compute seconds. The other turns may still spend some of it, so a wait can end in `budget_exhausted`; it never ends in a dropped message. `budget_exhausted` keeps its place and now means exactly that: this admission could not be funded even in that best case. Money already charged is never a wait. `trial_expired` and `entitlement_required` are unchanged and are checked first.

## A3. `busy` is never stored

§6.2's immutable replay covers stored results only. A `busy` result is not stored (`atum.cloud_admission_denials` gets no row), so an identical retry under the same key is evaluated again, and is admitted once the other work has closed. A `busy` refusal holds no money and no compute and starts no `preparing` trial. Reserved and stored denied results replay as before, and a changed argument under a key that has a stored result is still `409 request_conflict`.

## A4. Dispatch: `429 busy`, and the controller waits

A dispatch whose admission is `busy` answers `429` `{"error": "matrix_429", "details": {"reason": "busy"}}` with `Retry-After: 15`. The SQL raises `matrix_denied` with `DETAIL` `busy` (0168's `cloud_controller_invocation` already passes the admission's reason through), which rolls the dispatch back: nothing is reserved or granted, and the invocation stays `claimed` until its claim expires (§6.1). §10's table gains the row `429 | busy (with Retry-After)`.

The controller treats it as a wait, never as a funding refusal: it does not post "unfunded" or any notice, keeps the owner's message, waits, and runs the same message again (claim, then dispatch). A claim that expired meanwhile is renewed by that claim under a new `invocationId` (0146), and the same admission key is evaluated again (A3). The controller's local dispatch fence for that message records a definite refusal, not an uncertain dispatch. It may give up after a bound of its own (longer than a turn's deadline, `computeSeconds`), and then says the message could not start because other work was still running, not that money ran out.

## A5. Occurrences: a `busy` run waits inside its catch-up window

§9 rule 3 keeps its committed denials, and `busy` is not one of them. An occurrence dispatch whose admission is `busy` answers as a turn's does (A4): `429` `{"error": "matrix_429", "details": {"reason": "busy"}}` with `Retry-After: 15`, rolled back, so the occurrence stays `claimed` and nothing is reserved or stored. The lease holder waits and dispatches it again.

So that the wait does not lose the run to its claim's 120 s, the term that claimed an occurrence may dispatch its own claim after that time, for as long as it still holds the agent's lease and the occurrence's catch-up window (`occurrenceAt + catchupWindowMs`) has not ended. No other term can claim it meanwhile, so this is the claim taken again under a valid lease (§11). It also starts a run that queued behind a turn longer than 120 s, which was refused `wrong_state` before. Past the window, that dispatch records the expired claim `skipped: missed` (rule 2), never replayed. An unexpired claim dispatches exactly as before. `unfunded` stays for a real funding denial (`budget_exhausted`), still stored under `occurrence:<occurrenceId>`, and `capacity_unavailable` for no active dispatch policy.

A controller that does not know `busy` drops the run as an unknown refusal, as it dropped the `unfunded` skip before; it learns `busy` first (A4).

## What does not change

Every other route, shape, state machine, error, bound and fixture of the base, and every conformance duty in its §13. The model ceiling and compute seconds per dispatch, the trial's precedence over the wallet and its isolation from it, the wallet opt-in, the full holds, settlement and expiry are unchanged. Rolling 0215 back restores the owner-wide count, `budget_exhausted` for both refusals and the occurrence's 120 s dispatch limit; reservations opened under 0215 stay open and settle or expire as usual. The amendments are also listed in `contract.json` `amendments`.
