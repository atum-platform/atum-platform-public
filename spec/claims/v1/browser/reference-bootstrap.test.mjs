import assert from "node:assert/strict";
import test from "node:test";

import { consumeClaimFragment } from "./reference-bootstrap.mjs";

const TOKEN = "4haQfgb7LeVUEDsGDQu_wMIkAqPWP4CG0FtMBBOhO8s";

function browser(fragment, search = "") {
  const events = [];
  const location = { pathname: "/connect", search, hash: fragment };
  const history = {
    replaceState(_state, _title, url) {
      events.push({ type: "clean", url });
      location.hash = "";
    },
  };
  return { events, history, location };
}

test("cleans the fragment synchronously before exchanging the token", async () => {
  const state = browser(`#${TOKEN}`, "?continue=login");
  const result = await consumeClaimFragment({
    ...state,
    exchange: async (request) => {
      state.events.push({ type: "exchange", request, hash: state.location.hash });
      return { claim_id: "11111111-1111-4111-8111-111111111111" };
    },
  });

  assert.deepEqual(result, { status: "exchanged" });
  assert.deepEqual(state.events, [
    { type: "clean", url: "/connect?continue=login" },
    {
      type: "exchange",
      request: { profile: "atum.claims/1", claim_token: TOKEN },
      hash: "",
    },
  ]);
  assert.equal(JSON.stringify(result).includes(TOKEN), false);
});

test("cleans malformed or encoded fragments without exchanging them", async () => {
  for (const fragment of ["#short", `#${TOKEN}%2F`, "#email@example.com"]) {
    const state = browser(fragment);
    let exchanges = 0;
    const result = await consumeClaimFragment({
      ...state,
      exchange: async () => {
        exchanges += 1;
      },
    });
    assert.equal(result.status, "invalid");
    assert.equal(exchanges, 0);
    assert.equal(state.location.hash, "");
  }
});

test("does nothing when no claim fragment is present", async () => {
  const state = browser("");
  let exchanges = 0;
  const result = await consumeClaimFragment({
    ...state,
    exchange: async () => {
      exchanges += 1;
    },
  });
  assert.deepEqual(result, { status: "absent" });
  assert.equal(exchanges, 0);
  assert.deepEqual(state.events, []);
});

test("normalizes an empty fragment marker without exchanging", async () => {
  const state = browser("#");
  const result = await consumeClaimFragment({
    ...state,
    exchange: async () => assert.fail("empty fragments are not exchanged"),
  });
  assert.deepEqual(result, { status: "absent" });
  assert.deepEqual(state.events, [{ type: "clean", url: "/connect" }]);
});

test("keeps the URL clean and suppresses exception material on exchange failure", async () => {
  const state = browser(`#${TOKEN}`);
  const result = await consumeClaimFragment({
    ...state,
    exchange: async () => {
      throw new Error(`upstream echoed ${TOKEN}`);
    },
  });
  assert.deepEqual(result, { status: "exchange_failed" });
  assert.equal(state.location.hash, "");
  assert.equal(JSON.stringify(result).includes(TOKEN), false);
});

test("fails closed without exchange when browser history cleanup fails", async () => {
  let exchanges = 0;
  await assert.rejects(
    consumeClaimFragment({
      location: { pathname: "/connect", search: "", hash: `#${TOKEN}` },
      history: { replaceState: () => { throw new Error(`leak ${TOKEN}`); } },
      exchange: async () => { exchanges += 1; },
    }),
    (error) => error instanceof Error
      && error.message === "claim fragment cleanup failed"
      && !error.message.includes(TOKEN),
  );
  assert.equal(exchanges, 0);
});

test("verifies the fragment is actually gone before exchange", async () => {
  let exchanges = 0;
  await assert.rejects(
    consumeClaimFragment({
      location: { pathname: "/connect", search: "", hash: `#${TOKEN}` },
      history: { replaceState: () => undefined },
      exchange: async () => { exchanges += 1; },
    }),
    /claim fragment cleanup failed/,
  );
  assert.equal(exchanges, 0);
});
