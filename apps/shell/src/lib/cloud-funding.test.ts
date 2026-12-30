import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError } from "./matrix-authority.ts";
import { cloudFunding } from "./cloud-funding.ts";

const owner = { issuer: "https://auth.test/", subject: "human", principal: "15100000-0000-4000-8000-000000000001" };
const requestId = "15100000-0000-4000-8000-000000000002";
const trial = { trial: { status: "preparing", offerVersion: 1, startsAt: null, endsAt: null, extendedByMs: 0 } };

function fixture(result: unknown = trial) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  return { calls, funding: cloudFunding(async (name, args) => { calls.push({ name, args }); return result; }) };
}
async function status(promise: Promise<unknown>) { try { await promise; return 200; } catch (error) { assert.ok(error instanceof MatrixAuthorityError); return error.status; } }

test("accept/decline bind the authenticated owner and preserve the exact request shape", async () => {
  const f = fixture();
  assert.deepEqual(await f.funding.decideTrial(owner, { requestId, operation: "accept", offerVersion: 1, disclosureVersion: 7 }), trial);
  assert.deepEqual(f.calls, [{ name: "cloud_trial_decide", args: { p_owner: owner.principal, p_request_id: requestId,
    p_operation: "accept", p_offer_version: 1, p_disclosure_version: 7 } }]);
  const declined = fixture({ trial: { ...trial.trial, status: "declined" } });
  await declined.funding.decideTrial(owner, { requestId, operation: "decline", offerVersion: 1 });
  assert.equal(declined.calls[0]!.args.p_disclosure_version, null);
});

test("funding is durable owner consent and never includes an owner or money field", async () => {
  const f = fixture({ wallet: { walletForCloud: true } });
  assert.deepEqual(await f.funding.setWalletFunding(owner, { requestId, walletForCloud: true }), { wallet: { walletForCloud: true } });
  assert.deepEqual(f.calls[0], { name: "cloud_wallet_funding_set", args: { p_owner: owner.principal, p_request_id: requestId, p_wallet_for_cloud: true } });
  for (const body of [{ requestId, walletForCloud: true, owner: "other" }, { requestId, walletForCloud: true, amount: 1 },
    { requestId: "no", walletForCloud: true }, { requestId, walletForCloud: "yes" }]) {
    const denied = fixture(); assert.equal(await status(denied.funding.setWalletFunding(owner, body)), 400); assert.equal(denied.calls.length, 0);
  }
});

test("malformed inputs are rejected before the RPC and malformed provider values are unavailable", async () => {
  for (const body of [{ requestId, operation: "accept", offerVersion: 1 }, { requestId, operation: "decline", offerVersion: 1, disclosureVersion: 7 },
    { requestId, operation: "unknown", offerVersion: 1 }, { requestId, operation: "accept", offerVersion: 0, disclosureVersion: 7 }]) {
    const f = fixture(); assert.equal(await status(f.funding.decideTrial(owner, body)), 400); assert.equal(f.calls.length, 0);
  }
  assert.equal(await status(fixture({ trial: { status: "free" } }).funding.decideTrial(owner,
    { requestId, operation: "accept", offerVersion: 1, disclosureVersion: 7 })), 503);
});
