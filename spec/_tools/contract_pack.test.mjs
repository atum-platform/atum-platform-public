// Both contract-pack checkers accept the G8 packs and refuse mutated copies of them.
// Run: node --test spec/_tools/contract_pack.test.mjs
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const tools = dirname(fileURLToPath(import.meta.url));
const spec = dirname(tools);
const PACKS = [
  "cloud-execution", "cloud-first-use", "drive-identity", "awareness", "launch-p0",
  "mobile-native-api", "mobile-push", "agent-turns", "mobile-purchases", "apple-identity", "account-deletion",
  "room-context", "room-participation", "agent-conversation", "agent-sources", "agent-source-gates",
  "occurrence-outcome", "device-fleet",
];

const checkers = {
  python: (pack) => spawnSync("python3", [join(tools, "contract_pack.py"), pack], { encoding: "utf8" }),
  node: (pack) => spawnSync(process.execPath, [join(tools, "contract_pack.mjs"), pack], { encoding: "utf8" }),
};
const digestOf = (pack) =>
  spawnSync("python3", [join(tools, "contract_pack.py"), "--print-digest", pack], { encoding: "utf8" }).stdout.trim();

function copyPack(name) {
  const root = mkdtempSync(join(tmpdir(), "contract-pack-"));
  const pack = join(root, name);
  cpSync(join(spec, name, "v1"), pack, { recursive: true });
  return { root, pack };
}

function repin(pack) {
  writeFileSync(join(pack, "PINNED-SHA256"), `${digestOf(pack)}\n`);
}

function expectBothFail(pack, pattern) {
  for (const [name, run] of Object.entries(checkers)) {
    const result = run(pack);
    assert.notEqual(result.status, 0, `${name} accepted a mutated pack`);
    assert.match(result.stderr, pattern, `${name}: ${result.stderr}`);
  }
}

for (const name of PACKS) {
  test(`${name}: both checkers accept the pinned pack with the same digest`, () => {
    const outputs = Object.entries(checkers).map(([checker, run]) => {
      const result = run(join(spec, name, "v1"));
      assert.equal(result.status, 0, `${checker}: ${result.stderr}`);
      return result.stdout.trim();
    });
    assert.equal(outputs[0], outputs[1]);
  });
}

test("mobile-push/1.1: both checkers accept the pinned hex-token amendment with the same digest", () => {
  const outputs = Object.entries(checkers).map(([checker, run]) => {
    const result = run(join(spec, "mobile-push", "v1.1"));
    assert.equal(result.status, 0, `${checker}: ${result.stderr}`);
    return result.stdout.trim();
  });
  assert.equal(outputs[0], outputs[1]);
});

test("mobile-native-api/1.4: both checkers accept the text amendment, pinned on the exact 1.3 base", () => {
  const pack = join(spec, "mobile-native-api", "v1.4");
  const outputs = Object.entries(checkers).map(([checker, run]) => {
    const result = run(pack);
    assert.equal(result.status, 0, `${checker}: ${result.stderr}`);
    return result.stdout.trim();
  });
  assert.equal(outputs[0], outputs[1]);
  const contract = JSON.parse(readFileSync(join(pack, "contract.json"), "utf8"));
  const base = JSON.parse(readFileSync(join(spec, "mobile-native-api", "v1.3", "contract.json"), "utf8"));
  assert.equal(contract.base.path, "spec/mobile-native-api/v1.3");
  assert.equal(contract.base.sha256, readFileSync(join(spec, "mobile-native-api", "v1.3", "PINNED-SHA256"), "utf8").trim());
  assert.equal(contract.base.sha256, digestOf(join(spec, "mobile-native-api", "v1.3")));
  // A text amendment: no shapes; the one superseded base rule exists in 1.3.
  for (const key of ["types", "directions", "messages", "state_machines"]) assert.deepEqual(contract[key], {});
  assert.deepEqual(contract.fixtures, []);
  const superseded = contract.amendments.filter((a) => a.supersedes).map((a) => a.supersedes);
  assert.deepEqual(superseded, ["atum.mobile-native-api/1.3#routes-unchanged"]);
  assert.ok(base.amendments.some((a) => a.id === "routes-unchanged"));
  const held = contract.amendments.find((a) => a.id === "ios-commerce-pages-held").change;
  for (const route of ["purchase_route_id", "top-up", "topup", "purchase", "purchases", "buy", "pricing", "plans",
    "upgrade", "checkout", "billing", "payment", "payments", "subscribe", "subscription", "wallet"]) {
    assert.match(held, new RegExp(`(^|[ ,])${route}([ ,.]|$)`), route);
  }
});

test("mobile-native-api/1.5: both checkers accept the disconnect amendment and all 20 wire fixtures on the exact 1.4 base", () => {
  const pack = join(spec, "mobile-native-api", "v1.5");
  const outputs = Object.entries(checkers).map(([checker, run]) => {
    const result = run(pack);
    assert.equal(result.status, 0, `${checker}: ${result.stderr}`);
    return result.stdout.trim();
  });
  assert.equal(outputs[0], outputs[1]);
  const contract = JSON.parse(readFileSync(join(pack, "contract.json"), "utf8"));
  assert.equal(contract.base.path, "spec/mobile-native-api/v1.4");
  assert.equal(contract.base.sha256, readFileSync(join(spec, "mobile-native-api", "v1.4", "PINNED-SHA256"), "utf8").trim());
  assert.equal(contract.base.sha256, digestOf(join(spec, "mobile-native-api", "v1.4")));
  assert.equal(contract.fixtures.length, 20);
  const declaredFixtures = contract.fixtures.map((entry) => entry.file).sort();
  assert.deepEqual(
    contract.pack_files.filter((file) => file.startsWith("fixtures/")),
    declaredFixtures,
  );
});

test("a changed byte breaks the pin", () => {
  const { root, pack } = copyPack("cloud-execution");
  try {
    const file = join(pack, "README.md");
    writeFileSync(file, `${readFileSync(file, "utf8")}\n`);
    expectBothFail(pack, /does not match PINNED-SHA256/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a reject fixture that stops failing is caught", () => {
  const { root, pack } = copyPack("cloud-execution");
  try {
    const file = join(pack, "fixtures", "enrollment-create-forged-owner.request.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    delete body.owner;
    writeFileSync(file, `${JSON.stringify(body, null, 2)}\n`);
    repin(pack);
    expectBothFail(pack, /expected reject/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("an accept fixture that breaks its invariant is caught", () => {
  const { root, pack } = copyPack("cloud-first-use");
  try {
    const file = join(pack, "fixtures", "status-active.response.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    body.trial.endsAt += 1;
    writeFileSync(file, `${JSON.stringify(body, null, 2)}\n`);
    repin(pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a forbidden field in an accepted fixture is caught", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const file = join(pack, "fixtures", "recall-args.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    body.filters.owner = "5b0f3a1e-6c2d-4e8f-9a7b-1c2d3e4f5a61";
    writeFileSync(file, `${JSON.stringify(body, null, 2)}\n`);
    repin(pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("an undeclared fixture file is caught", () => {
  const { root, pack } = copyPack("drive-identity");
  try {
    writeFileSync(join(pack, "fixtures", "stray.json"), "{}\n");
    expectBothFail(pack, /exists but is not declared/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a fractional number or a duplicate key is refused", () => {
  const { root, pack } = copyPack("launch-p0");
  try {
    const file = join(pack, "fixtures", "pin-with-a-tag-as-commit.json");
    writeFileSync(file, readFileSync(file, "utf8").replace('"asOf": "2026-09-29",', '"asOf": "2026-09-29", "asOf": "2026-09-30",'));
    repin(pack);
    expectBothFail(pack, /duplicate object key/);
    writeFileSync(file, readFileSync(file, "utf8").replace('"asOf": "2026-09-29", "asOf": "2026-09-30",', '"asOf": "2026-09-29", "n": 1.5,'));
    repin(pack);
    expectBothFail(pack, /non-integer number/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a state machine sequence that skips a declared step is caught", () => {
  const { root, pack } = copyPack("cloud-first-use");
  try {
    const file = join(pack, "fixtures", "trial-week.sequence.json");
    writeFileSync(file, `${JSON.stringify({ steps: [{ from: "eligible", to: "active", event: "first_admission" }] }, null, 2)}\n`);
    repin(pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a reader cannot commit a lost-receipt retry without a durable receipt", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const file = join(pack, "fixtures", "reader-receipt-retry.sequence.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    body.steps = body.steps.filter((step) => step.event !== "duplicate_receipt");
    repinAfterWrite(file, body, pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a reader restore must rewind before replaying the lost source interval", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const file = join(pack, "fixtures", "reader-restore-rewind.sequence.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    body.steps.shift();
    repinAfterWrite(file, body, pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a cloud reservation cannot commit apart from its durable dispatch", () => {
  const { root, pack } = copyPack("cloud-execution");
  try {
    const file = join(pack, "fixtures", "commerce-dispatch-reserve-atomic.facts.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    body.dispatchCommitted = false;
    repinAfterWrite(file, body, pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("a fault extension cannot mint additional trial funds", () => {
  const { root, pack } = copyPack("cloud-first-use");
  try {
    const file = join(pack, "fixtures", "trial-extension-confirmed-fault.sequence.json");
    const body = JSON.parse(readFileSync(file, "utf8"));
    body.after.grantedMicroProtons += 1;
    repinAfterWrite(file, body, pack);
    expectBothFail(pack, /expected accept/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

function repinAfterWrite(file, body, pack) {
  writeFileSync(file, `${JSON.stringify(body, null, 2)}\n`);
  repin(pack);
}

test("coverage priority: every count-presence subset permits exactly its normative state", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const path = join(pack, "contract.json");
    const contract = JSON.parse(readFileSync(path, "utf8"));
    const original = JSON.parse(readFileSync(join(pack, "fixtures", "coverage-summary.json"), "utf8"));
    // Independent normative oracle: not calculated from the validator's rule.
    const priority = ["error", "needs_keys", "offline", "paused", "partial", "catching_up", "ready"];
    const states = [...priority, "excluded"];
    for (let mask = 0; mask < 256; mask++) {
      const counts = Object.fromEntries(states.map((state, i) => [state, mask & (1 << i) ? i + 1 : 0]));
      const expected = priority.find((state) => counts[state]) ?? (counts.excluded ? "excluded" : "ready");
      for (const state of states) {
        const file = `fixtures/priority-${mask}-${state}.json`;
        writeFileSync(join(pack, file), JSON.stringify({ ...original, state, counts }));
        contract.pack_files.push(file);
        contract.fixtures.push({ file, message: "coverage.summary", expect: state === expected ? "accept" : "reject",
          ...(state === expected ? {} : { violation: "invariant" }) });
      }
    }
    contract.pack_files.sort();
    writeFileSync(path, JSON.stringify(contract));
    repin(pack);
    const outputs = Object.entries(checkers).map(([name, run]) => {
      const result = run(pack);
      assert.equal(result.status, 0, `${name}: ${result.stderr}`);
      return result.stdout.trim();
    });
    assert.equal(outputs[0], outputs[1]);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("coverage priority cannot be removed or silently reordered", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const file = join(pack, "contract.json");
    const contract = JSON.parse(readFileSync(file, "utf8"));
    const rule = contract.invariants.find((r) => r.id === "coverage.summary_priority");
    [rule.priority[1], rule.priority[3]] = [rule.priority[3], rule.priority[1]];
    repinAfterWrite(file, contract, pack);
    expectBothFail(pack, /expected accept/);
    contract.invariants = contract.invariants.filter((r) => r !== rule);
    repinAfterWrite(file, contract, pack);
    expectBothFail(pack, /expected reject/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("coverage priority rejects malformed declarative configuration", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const file = join(pack, "contract.json");
    const original = JSON.parse(readFileSync(file, "utf8"));
    for (const change of [
      (r) => r.priority.push("error"),
      (r) => r.priority.push(r.ignored),
      (r) => r.empty = "excluded",
      (r) => r.priority = [],
    ]) {
      const contract = structuredClone(original);
      change(contract.invariants.find((r) => r.id === "coverage.summary_priority"));
      repinAfterWrite(file, contract, pack);
      expectBothFail(pack, /invalid count_priority configuration/);
    }
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("coverage never accepts unsupported counts as a summary", () => {
  const { root, pack } = copyPack("awareness");
  try {
    const file = join(pack, "fixtures", "coverage-summary.json");
    const original = JSON.parse(readFileSync(file, "utf8"));
    for (const change of [
      (b) => delete b.counts.needs_keys,
      (b) => b.counts.error = -1,
      (b) => b.counts.error = true,
      (b) => b.counts.unknown = 1,
      (b) => b.counts = null,
    ]) {
      const body = structuredClone(original); change(body);
      repinAfterWrite(file, body, pack);
      expectBothFail(pack, /expected accept/);
    }
    const overflow = structuredClone(original);
    overflow.counts.error = Number.MAX_SAFE_INTEGER + 1;
    repinAfterWrite(file, overflow, pack);
    expectBothFail(pack, /integer outside the safe range/);
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("escrow handoff facts bind actual decrypted wire bytes to independent enrollment/Olm facts", () => {
  const { root, pack } = copyPack("cloud-execution");
  try {
    const wireFile = join(pack, "fixtures", "identity-escrow.to-device.json");
    const factsFile = join(pack, "fixtures", "handoff-check-escrow.facts.json");
    const originalWire = JSON.parse(readFileSync(wireFile, "utf8"));
    const originalFacts = JSON.parse(readFileSync(factsFile, "utf8"));
    const bindings = ["enrollmentId", "executorId", "agentUserId", "expiresAt", "slot"];
    for (const key of bindings) assert.deepEqual(originalWire[key], originalFacts.event[key], key);
    for (const change of [
      (w) => w.agentUserId = "@agent-other:atumplatform.com",
      (w) => w.executorId = "11111111-1111-4111-8111-111111111111",
      (w) => w.enrollmentId = "11111111-1111-4111-8111-111111111111",
      (w) => w.expiresAt = originalFacts.now,
      (w) => w.expiresAt = originalFacts.enrollment.handoffUntil + 1,
    ]) {
      const wire = structuredClone(originalWire), facts = structuredClone(originalFacts);
      change(wire);
      // Metadata/roster/enrollment remain independent; don't repair them to match the payload.
      for (const key of bindings) facts.event[key] = wire[key];
      writeFileSync(wireFile, JSON.stringify(wire));
      repinAfterWrite(factsFile, facts, pack);
      expectBothFail(pack, /handoff-check-escrow.facts.json: expected accept/);
    }
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("renewing a handoff cannot revive an expired escrow or restore event", () => {
  const { root, pack } = copyPack("cloud-execution");
  try {
    for (const name of ["handoff-check-escrow", "handoff-check-restore"]) {
      const file = join(pack, "fixtures", `${name}.facts.json`);
      const original = JSON.parse(readFileSync(file, "utf8"));
      for (const delta of [0, 1]) {
        const body = structuredClone(original);
        body.enrollment.handoffUntil += 600000;
        body.now = body.event.expiresAt + delta;
        repinAfterWrite(file, body, pack);
        expectBothFail(pack, /handoff.event_not_expired/);
      }
      repinAfterWrite(file, original, pack);
    }
  } finally { rmSync(root, { recursive: true, force: true }); }
});

test("company Matrix keys use literal path segments in both invariant checkers", () => {
  const root = mkdtempSync(join(tmpdir(), "company-presentation-pack-"));
  const pack = join(root, "v1.6");
  try {
    cpSync(join(spec, "agent-turns/v1.6"), pack, { recursive: true });
    for (const checker of Object.values(checkers)) {
      const accepted = checker(pack);
      assert.equal(accepted.status, 0, accepted.stdout + accepted.stderr);
    }
    const file = join(pack, "fixtures/company-channel-progress.json");
    const value = JSON.parse(readFileSync(file, "utf8"));
    value["m.relates_to"].event_id = "$wrong-root";
    writeFileSync(file, JSON.stringify(value, null, 2) + "\n");
    repin(pack);
    for (const checker of Object.values(checkers)) {
      const rejected = checker(pack);
      assert.notEqual(rejected.status, 0);
      assert.match(rejected.stdout + rejected.stderr, /company_progress_root/);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("prefixed_same catches mismatched aud vs mac.id in work-phone/v1 in both checkers", () => {
  const root = mkdtempSync(join(tmpdir(), "work-phone-pack-"));
  const pack = join(root, "v1");
  try {
    cpSync(join(spec, "work-phone/v1"), pack, { recursive: true });
    for (const checker of Object.values(checkers)) {
      const accepted = checker(pack);
      assert.equal(accepted.status, 0, accepted.stdout + accepted.stderr);
    }
    const file = join(pack, "fixtures/assertion/claims-read.accept.json");
    const value = JSON.parse(readFileSync(file, "utf8"));
    value.aud = "atum-work-phone:99999999-9999-4999-8999-999999999999";
    writeFileSync(file, JSON.stringify(value, null, 2) + "\n");
    repin(pack);
    for (const checker of Object.values(checkers)) {
      const rejected = checker(pack);
      assert.notEqual(rejected.status, 0);
      assert.match(rejected.stdout + rejected.stderr, /assertion_aud_matches_mac_id/);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("difference_bounds enforces exact safe-integer bounds and rejects non-numeric/boolean/missing inputs in both checkers", () => {
  const root = mkdtempSync(join(tmpdir(), "diff-bounds-pack-"));
  const pack = join(root, "v1");
  try {
    mkdirSync(join(pack, "fixtures"), { recursive: true });
    writeFileSync(join(pack, "README.md"), "# difference_bounds test pack\n");
    const baseContract = {
      contract_id: "atum.test-diff-bounds",
      version: 1,
      status: "frozen",
      pack_files: ["README.md", "contract.json", "fixtures/case.json"],
      directions: { d: { forbidden_fields: [] } },
      types: {},
      messages: {
        m: {
          direction: "d",
          schema: {
            type: "object",
            required: {},
            optional: {
              issuedAt: { anyOf: [{ type: "integer", min: -9007199254740991, max: 9007199254740991 }, { type: "string" }, { type: "boolean" }] },
              expiresAt: { anyOf: [{ type: "integer", min: -9007199254740991, max: 9007199254740991 }, { type: "string" }, { type: "boolean" }] },
            },
            additional: false,
          },
        },
      },
      invariants: [
        { id: "lifetime_bounds", message: "m", op: "difference_bounds", left: "expiresAt", right: "issuedAt", min: 1, max: 900000, required: true },
      ],
      state_machines: {},
      fixtures: [{ file: "fixtures/case.json", message: "m", expect: "accept" }],
    };
    writeFileSync(join(pack, "contract.json"), JSON.stringify(baseContract, null, 2) + "\n");

    const base = 1797140000000;
    for (const [label, body, shouldAccept] of [
      ["diff=1", { issuedAt: base, expiresAt: base + 1 }, true],
      ["diff=900000", { issuedAt: base, expiresAt: base + 900000 }, true],
      ["diff=0", { issuedAt: base, expiresAt: base }, false],
      ["diff=-1", { issuedAt: base, expiresAt: base - 1 }, false],
      ["diff=900001", { issuedAt: base, expiresAt: base + 900001 }, false],
      ["string-left", { issuedAt: base, expiresAt: String(base + 100) }, false],
      ["boolean-left", { issuedAt: 0, expiresAt: true }, false],
      ["boolean-right", { issuedAt: false, expiresAt: 10 }, false],
      ["missing-left", { issuedAt: base }, false],
    ]) {
      writeFileSync(join(pack, "fixtures/case.json"), JSON.stringify(body, null, 2) + "\n");
      repin(pack);
      for (const [name, checker] of Object.entries(checkers)) {
        const res = checker(pack);
        if (shouldAccept) {
          assert.equal(res.status, 0, `${name} ${label}: ${res.stdout}${res.stderr}`);
        } else {
          assert.notEqual(res.status, 0, `${name} ${label} should fail`);
          assert.match(res.stdout + res.stderr, /lifetime_bounds/, `${name} ${label}`);
        }
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("work-route/1.7 difference_bounds rejects 0, -1, and 900001 ms lifetimes even with in-range ttlMs", () => {
  const root = mkdtempSync(join(tmpdir(), "work-route-17-pack-"));
  const pack = join(root, "v1.7");
  try {
    cpSync(join(spec, "work-route/v1.7"), pack, { recursive: true });
    const file = join(pack, "fixtures/1.7/host-set.request.accept.json");
    const original = JSON.parse(readFileSync(file, "utf8"));
    for (const delta of [0, -1, 900001]) {
      const mutated = structuredClone(original);
      mutated.ttlMs = 300000;
      mutated.statement.expiresAt = mutated.statement.issuedAt + delta;
      writeFileSync(file, JSON.stringify(mutated, null, 2) + "\n");
      repin(pack);
      for (const [name, checker] of Object.entries(checkers)) {
        const res = checker(pack);
        assert.notEqual(res.status, 0, `${name} delta=${delta} should fail`);
        assert.match(res.stdout + res.stderr, /wp_host_statement_lifetime_bounds/, `${name} delta=${delta}`);
      }
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});
