import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { walletView } from "./matrix-wallet.ts";

// 0522's live balance (GET /api/matrix/v1/wallet). Managed inference is debited in
// settlement steps, so between steps the ledger wallet is higher than what the
// person actually has: the wallet read also reports the burn since the last
// settlement and what is left after it. `balances` keeps its exact ledger meaning,
// because every shipped decoder rejects a changed `available`.
const P = 1_000_000;

const wallet = (extra: Record<string, unknown> = {}) => ({
  unit: "micro_proton", checkout_open: false, allowance: null,
  balances: { paid: 7 * P, earned: 0, promo: 50_000 * P, held: 0, available: 50_007 * P },
  ...extra
});

/** Only a client that asked for the live projection gets these keys at all. */
const liveView = (extra: Record<string, unknown> = {}) => walletView(wallet(extra), false, true);

const spendableOf = (available: number, unbilled: number) => Math.max(0, available - unbilled);

test("a client that does not opt in keeps the exact legacy projection", () => {
  const view = walletView(wallet({ unbilled_micro_protons: 1000, spendable_micro_protons: 50_007 * P - 1000 }));
  assert.equal(view.balances.available, 50_007 * P);
  assert.ok(!("spendableMicroProtons" in view));
  assert.ok(!("unbilledMicroProtons" in view));
});

test("a database without 0522 reads, with no live projection to show", () => {
  const view = liveView();
  assert.equal(view.balances.available, 50_007 * P);
  assert.equal(view.spendableMicroProtons, null);
  assert.equal(view.unbilledMicroProtons, null);
});

test("the burn is reported and the spendable balance is the wallet less it", () => {
  const unbilled = 4_050_000_000; // one ten-cent step at 40,500 Protons/USD
  const view = liveView({ unbilled_micro_protons: unbilled,
    spendable_micro_protons: spendableOf(50_007 * P, unbilled) });
  assert.equal(view.unbilledMicroProtons, unbilled);
  assert.equal(view.spendableMicroProtons, 50_007 * P - unbilled);
  // The ledger wallet is untouched: existing readers keep the same number.
  assert.equal(view.balances.available, 50_007 * P);
});

test("a burn larger than the wallet spends nothing, never a debt", () => {
  const view = liveView({ unbilled_micro_protons: 60_000 * P, spendable_micro_protons: 0 });
  assert.equal(view.spendableMicroProtons, 0);
});

test("the two projections arrive together or the read is an error, never a guess", () => {
  for (const broken of [
    wallet({ unbilled_micro_protons: 1000 }),
    wallet({ spendable_micro_protons: 1000 }),
    wallet({ unbilled_micro_protons: 1000, spendable_micro_protons: 2000 }),
    wallet({ unbilled_micro_protons: -1, spendable_micro_protons: 50_007 * P + 1 }),
    wallet({ unbilled_micro_protons: 1.5, spendable_micro_protons: 50_007 * P - 1.5 })
  ]) {
    assert.throws(() => liveView(broken), (error: unknown) =>
      error instanceof MatrixAuthorityError && error.status === 503);
  }
});

test("the compact native projection carries the same live balance", () => {
  const unbilled = 4_050_000_000;
  const view = walletView(wallet({ unbilled_micro_protons: unbilled,
    spendable_micro_protons: spendableOf(50_007 * P, unbilled) }), true, true);
  assert.deepEqual(view.balances, { available: 50_007 * P, held: 0 });
  assert.equal(view.spendableMicroProtons, 50_007 * P - unbilled);
});
