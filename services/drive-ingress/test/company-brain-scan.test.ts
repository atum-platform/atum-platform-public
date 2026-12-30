import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import test, { type TestContext } from "node:test";

import { companyBrainScan, startCompanyBrainScan } from "../src/company-brain-scan.ts";
import type { BrainFile, ScanClaim } from "../src/company-brain-rpc.ts";
import { companyFileStorage } from "../src/company-file-storage.ts";
import { fakeOpenCloud, SERVICE_ACCOUNT } from "./fake-opencloud.ts";

interface Observation {
  p_claim: string;
  p_company: string;
  p_complete: boolean;
  p_more: boolean;
  p_entries: BrainFile[];
  p_gone: { resource: string; reason: string }[];
  p_error: string | null;
}

async function harness(t: TestContext) {
  const cloud = await fakeOpenCloud();
  t.after(cloud.close);
  cloud.put("Shared");
  const storage = { ...cloud.config, serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret };
  const config = { storage, ingress: { apiKey: "anon", authorityToken: "ingress" }, supabaseUrl: "https://sql.invalid/" };
  const claim: ScanClaim = { company: randomUUID(), claim: randomUUID(), leaseSeconds: 90,
    spaceId: cloud.storage + "$" + cloud.space, bindingGeneration: 3, baseManifest: 7, files: [] };
  const calls: string[] = [], observations: Observation[] = [];
  const state = { idle: false, rejectGuard: 0, guardOffline: false, loseAck: false, observedAt: 0, time: 0, remaining: 88_000 };
  const rpc: typeof fetch = async (url, init) => {
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer ingress");
    assert.equal(new Headers(init?.headers).get("apikey"), "anon");
    const name = String(url).split("company_brain_").at(-1)!;
    const args = JSON.parse(String(init?.body));
    calls.push(name);
    if (name === "scan_claim") {
      assert.deepEqual(args, {});
      claim.claim = randomUUID();
      state.time += 30;
      return Response.json(state.idle ? null : claim);
    }
    assert.equal(args.p_company, claim.company);
    assert.equal(args.p_claim, claim.claim);
    if (name === "scan_guard") {
      if (state.guardOffline) throw Error("guard_offline");
      if (state.rejectGuard && --state.rejectGuard === 0)
        return Response.json({ message: "brain_scan_superseded" }, { status: 400 });
      return Response.json({ bindingGeneration: claim.bindingGeneration, spaceId: claim.spaceId,
        baseManifest: claim.baseManifest, leaseRemainingMs: state.remaining });
    }
    assert.equal(name, "manifest_observe");
    assert.deepEqual(Object.keys(args).sort(), ["p_claim", "p_company", "p_complete", "p_entries", "p_error", "p_gone", "p_more"]);
    observations.push(args);
    if (args.p_complete) {
      state.observedAt = state.time;
      claim.files = args.p_entries;
      claim.baseManifest++;
    }
    if (state.loseAck) throw Error("lost_ack");
    return Response.json({ accepted: true });
  };
  const downloads: string[] = [];
  const faults = { list: "", hide: false, stat: "", ambiguous: false, capacity: 0, wide: false, childrenRead: 0 };
  const open: typeof companyFileStorage = async (c, signal) => {
    const api = await companyFileStorage(c, signal);
    const { list, stat, hashAt } = api.shared;
    api.shared.list = async (space, path) => {
      if (faults.list && faults.list === path) throw Error("cs3_invalid_response");
      if (faults.wide && path) {
        faults.childrenRead++;
        return new Array(5001);
      }
      const rows = await list(space, path);
      if (faults.capacity) return Array.from({ length: faults.capacity }, (_, i) =>
        ({ ...rows[0]!, name: i + ".md", id: { ...rows[0]!.id, opaque: String(i) } }));
      return faults.hide ? [] : rows;
    };
    api.shared.stat = async (space, path) => {
      if (faults.stat && faults.stat === path) throw Error("cs3_transport");
      const item = await stat(space, path);
      if (faults.ambiguous && path && item) return { ...item, etag: "raced" };
      return item;
    };
    api.shared.hashAt = async (space, path, expected) => {
      downloads.push(path);
      return hashAt(space, path, expected);
    };
    return api;
  };
  const scan = companyBrainScan(config, rpc, open);
  const observe = async () => {
    const count = observations.length;
    await scan();
    assert.equal(observations.length, count + 1);
    return observations.at(-1)!;
  };
  return { cloud, claim, calls, observations, state, faults, downloads, scan, observe };
}

test("idle needs no Drive session, an empty Shared is complete, guards bind both sides of the work", async t => {
  const h = await harness(t);
  h.state.idle = true;
  assert.equal(await h.scan(), "idle");
  assert.deepEqual(h.cloud.state.calls, []);
  h.state.idle = false;
  const empty = await h.observe();
  assert.equal(empty.p_complete, true);
  assert.deepEqual(empty.p_entries, []);
  assert.deepEqual(h.calls, ["scan_claim", "scan_claim", "scan_guard", "scan_guard", "manifest_observe"]);
  const doc = h.cloud.put("Shared/sub/hello.md", "hello");
  h.cloud.put("Leadership/no.txt", "private");
  h.cloud.put("Shared/?.md", "invalid");
  h.cloud.put("Shared/blob.txt", Buffer.alloc(65537));
  h.cloud.put("Shared/link.md", "link", 4);
  const file = { resource: doc.id, path: "sub/hello.md", size: 5, etag: doc.etag,
    sha256: createHash("sha256").update("hello").digest("hex") };
  assert.deepEqual((await h.observe()).p_entries, [file]);
  doc.name = "renamed.txt";
  assert.deepEqual((await h.observe()).p_entries, [{ ...file, path: "sub/renamed.txt" }]);
  assert.deepEqual(h.downloads, ["sub/hello.md"]);
});

test("B0-9: missing root, truncated listing, capacity, depth, ambiguous or failed stat cannot certify absence", async t => {
  const h = await harness(t);
  h.cloud.put("Shared/original.md", "keep");
  await h.observe();
  const previous = h.state.observedAt;
  const incomplete = async (error = "scan_incomplete") => {
    const result = await h.observe();
    assert.equal(result.p_complete, false);
    assert.equal(result.p_error, error);
    assert.deepEqual(result.p_gone, []);
    assert.deepEqual(result.p_entries, []);
    assert.equal(h.state.observedAt, previous);
  };
  h.faults.hide = true;
  await incomplete(); // id still at old path
  h.faults.stat = "original.md";
  await incomplete();
  h.faults.hide = false;
  h.faults.stat = "";
  h.faults.capacity = 5001;
  await incomplete("over_capacity");
  h.faults.capacity = 1001;
  await incomplete("over_capacity");
  h.faults.capacity = 0;
  h.cloud.put("Shared/a/b/c/d/e/f/g/h/i.txt", "deep");
  h.faults.list = "a";
  await incomplete();
  h.faults.list = "";
  await incomplete("over_capacity");
  h.cloud.remove("Shared/a");
  h.cloud.put("Shared/original.md", Buffer.alloc(65537));
  h.faults.ambiguous = true;
  await incomplete();
  h.cloud.remove("Shared");
  await incomplete();
});

test("BFS stops scheduling sibling listings as soon as a response exceeds capacity", async t => {
  const h = await harness(t);
  for (let i = 0; i < 12; i++) h.cloud.put(`Shared/dir-${i}/doc.md`, "doc");
  h.faults.wide = true;
  const observation = await h.observe();
  assert.equal(observation.p_complete, false);
  assert.equal(observation.p_error, "over_capacity");
  assert.equal(h.faults.childrenRead, 5);
  assert.deepEqual(observation.p_gone, []);
});

test("confirmed stat by path distinguishes left_shared from ineligible, including a 60→70 KiB replacement", async t => {
  const h = await harness(t);
  const old = h.cloud.put("Shared/old.md", "gone");
  const replaced = h.cloud.put("Shared/swap.md", "old");
  const large = h.cloud.put("Shared/large.md", Buffer.alloc(60 * 1024, 65));
  const renamed = h.cloud.put("Shared/rename.txt", "hello");
  const invalid = h.cloud.put("Shared/invalid.txt", "hello");
  const folder = h.cloud.put("Shared/folder.txt", "hello");
  await h.observe();
  h.cloud.remove("Shared/old.md");
  h.cloud.remove("Shared/swap.md");
  const next = h.cloud.put("Shared/swap.md", "new");
  h.cloud.put("Shared/large.md", Buffer.alloc(70 * 1024));
  renamed.name = "renamed.pdf";
  invalid.name = "bad!.md";
  folder.type = 2;
  const result = await h.observe();
  assert.equal(result.p_complete, true);
  assert.deepEqual(result.p_gone, [old, replaced, large, renamed, invalid, folder].map((node, index) =>
    ({ resource: node.id, reason: index < 2 ? "left_shared" : "ineligible" })));
  assert.deepEqual(result.p_entries.map(f => f.resource), [next.id]);
});

test("B0-23: bad bytes beside healthy text, memo, replacement withdrawal and recovery", async t => {
  const h = await harness(t);
  const utf16 = Buffer.from("\ufeffbroken", "utf16le");
  h.cloud.put("Shared/ok.md", "📖");
  const doc = h.cloud.put("Shared/doc.md", "first");
  await h.observe();
  h.cloud.put("Shared/utf16.txt", utf16);
  h.cloud.put("Shared/nul.md", "a\0b");
  h.cloud.put("Shared/latin1.txt", Buffer.from("café", "latin1"));
  const result = await h.observe();
  assert.equal(result.p_complete, true);
  assert.equal(result.p_more, false);
  assert.deepEqual(result.p_entries.map(f => f.path), ["ok.md", "doc.md"]);
  assert.deepEqual(result.p_gone, []);
  h.downloads.length = 0;
  await h.observe();
  assert.deepEqual(h.downloads, []);
  h.cloud.put("Shared/doc.md", utf16);
  const bad = await h.observe();
  assert.deepEqual(bad.p_gone, [{ resource: doc.id, reason: "ineligible" }]);
  assert.deepEqual(bad.p_entries.map(f => f.path), ["ok.md"]);
  await h.observe();
  assert.deepEqual(h.downloads, ["doc.md"]);
  h.cloud.put("Shared/doc.md", "restored");
  assert.deepEqual((await h.observe()).p_entries.map(f => f.path), ["ok.md", "doc.md"]);
  assert.deepEqual(h.downloads, ["doc.md", "doc.md"]);
});

test("uncertain new bytes set more, changed files run first and uncertainty discards all decisions", async t => {
  const h = await harness(t);
  h.cloud.put("Shared/new.md", "new");
  h.cloud.put("Shared/existing.md", "old");
  h.cloud.state.failNextDownload = true;
  const partial = await h.observe();
  assert.equal(partial.p_complete, true);
  assert.equal(partial.p_more, true);
  assert.deepEqual(partial.p_entries.map(f => f.path), ["existing.md"]);
  h.downloads.length = 0;
  h.cloud.put("Shared/existing.md", "edited");
  h.cloud.state.failNextDownload = true;
  const uncertain = await h.observe();
  assert.equal(uncertain.p_complete, false);
  assert.deepEqual(uncertain.p_gone, []);
  assert.deepEqual(h.downloads, ["existing.md"]);
  assert.equal(h.state.observedAt, 30);
  const recovery = await h.observe();
  assert.equal(recovery.p_complete, true);
  assert.equal(recovery.p_more, false);
  assert.deepEqual(recovery.p_entries.map(f => f.path), ["existing.md", "new.md"]);
});

test("no submission on either guard refusal or expiry, no replay after a lost acknowledgement", async t => {
  const h = await harness(t);
  h.cloud.put("Shared/ok.md", "hello");
  h.state.guardOffline = true;
  await assert.rejects(h.scan, /guard_offline/);
  assert.deepEqual(h.calls, ["scan_claim", "scan_guard"]);
  h.state.guardOffline = false;
  h.state.rejectGuard = 1;
  await h.scan();
  assert.deepEqual(h.downloads, []);
  h.state.rejectGuard = 2;
  await h.scan();
  assert.deepEqual(h.downloads, ["ok.md"]);
  h.state.remaining = 0;
  await h.scan();
  assert.equal(h.observations.length, 0);
  h.state.remaining = 80_000;
  h.state.loseAck = true;
  await assert.rejects(h.scan, /lost_ack/);
  assert.equal(h.observations.length, 1);
  const consumed = h.claim.claim;
  h.state.loseAck = false;
  assert.notEqual((await h.observe()).p_claim, consumed);
});

test("a broken data stream after invalid bytes cannot withdraw a previously admitted file", async t => {
  const h = await harness(t);
  h.cloud.put("Shared/doc.md", "hello");
  await h.observe();
  h.cloud.put("Shared/doc.md", Buffer.from([255, 0, 1, 2]));
  let sent = false;
  t.mock.method(globalThis, "fetch", async () => new Response(new ReadableStream({
    pull(controller) {
      if (sent) controller.error(Error("connection lost"));
      else { sent = true; controller.enqueue(Buffer.from([255, 0])); }
    },
  })));
  const result = await h.observe();
  assert.ok(sent);
  assert.equal(result.p_complete, false);
  assert.deepEqual(result.p_gone, []);
  assert.equal(h.state.observedAt, 30);
});

test("scan timer ticks independently every five seconds, never overlaps and can stop", async t => {
  t.mock.timers.enable({ apis: ["setInterval"] });
  let releaseGate!: () => void;
  const gatePromise = new Promise<void>(resolve => { releaseGate = resolve; });
  let started = 0;
  const timer = startCompanyBrainScan(async () => { started++; await gatePromise; });
  t.mock.timers.tick(4999);
  assert.equal(started, 0);
  t.mock.timers.tick(1);
  t.mock.timers.tick(10_000);
  assert.equal(started, 1);
  releaseGate();
  await new Promise(resolve => setImmediate(resolve));
  t.mock.timers.tick(5000);
  assert.equal(started, 2);
  timer.stop();
  await new Promise(resolve => setImmediate(resolve));
  t.mock.timers.tick(5000);
  assert.equal(started, 2);
});

test("only sustained empty claims slow polling, work and errors restore five seconds", async t => {
  t.mock.timers.enable({ apis: ["setInterval"] });
  const tick = async () => {
    t.mock.timers.tick(5000);
    await new Promise(resolve => setImmediate(resolve));
  };
  let calls = 0;
  let outcome: "idle" | "work" | "failure" = "idle";
  const timer = startCompanyBrainScan(async () => {
    calls++;
    if (outcome === "failure") throw new Error("unavailable");
    if (outcome === "idle") return "idle" as const;
  });
  t.after(timer.stop);
  for (let n = 1; n <= 7; n++) { await tick(); assert.equal(calls, n); }
  for (let i = 0; i < 12; i++) await tick();
  assert.equal(calls, 11);
  outcome = "work";
  await tick(); await tick();
  assert.equal(calls, 11);
  await tick(); await tick();
  assert.equal(calls, 13);
  outcome = "idle";
  for (let i = 0; i < 7; i++) await tick();
  assert.equal(calls, 20);
  outcome = "failure";
  await tick(); await tick(); await tick();
  assert.equal(calls, 21);
  outcome = "idle";
  await tick(); await tick();
  assert.equal(calls, 23);
});

test("Batch 5B: inventory BFS, reconcile stat, and reconcile hashAt run with bounded concurrency and preserve previous-first & abort semantics", async t => {
  const h = await harness(t);
  // Build 8 sibling folders each containing a document so BFS depth-2 listing fans out concurrently.
  for (let i = 0; i < 8; i++) {
    h.cloud.put(`Shared/dir-${i}/doc-${i}.md`, `content-${i}`);
  }

  let activeList = 0, peakList = 0;
  let activeStat = 0, peakStat = 0;
  let activeHash = 0, peakHash = 0;
  let hashDelayMs = 15;
  let abortOnHashPath: string | null = null;
  let abortController: AbortController | null = null;

  const originalScan = companyBrainScan(
    {
      storage: { ...h.cloud.config, serviceAccountId: SERVICE_ACCOUNT.id, serviceAccountSecret: SERVICE_ACCOUNT.secret },
      ingress: { apiKey: "anon", authorityToken: "ingress" },
      supabaseUrl: "https://sql.invalid/",
    },
    async (url, init) => {
      const name = String(url).split("company_brain_").at(-1)!;
      const args = JSON.parse(String(init?.body));
      if (name === "scan_claim") {
        h.claim.claim = randomUUID();
        return Response.json(h.claim);
      }
      if (name === "scan_guard") {
        return Response.json({
          bindingGeneration: h.claim.bindingGeneration,
          spaceId: h.claim.spaceId,
          baseManifest: h.claim.baseManifest,
          leaseRemainingMs: 80_000,
        });
      }
      assert.equal(name, "manifest_observe");
      h.observations.push(args);
      if (args.p_complete) {
        h.claim.files = args.p_entries;
        h.claim.baseManifest++;
      }
      return Response.json({ accepted: true });
    },
    async (c, signal) => {
      const effectiveSignal = abortController ? AbortSignal.any([signal, abortController.signal]) : signal;
      const api = await companyFileStorage(c, effectiveSignal);
      const { list, stat, hashAt } = api.shared;
      api.shared.list = async (space, path) => {
        if (path !== "") {
          activeList++;
          peakList = Math.max(peakList, activeList);
          await new Promise(resolve => setTimeout(resolve, 15));
        }
        try { return await list(space, path); }
        finally { if (path !== "") activeList--; }
      };
      api.shared.stat = async (space, path) => {
        if (path !== "") {
          activeStat++;
          peakStat = Math.max(peakStat, activeStat);
          await new Promise(resolve => setTimeout(resolve, 15));
        }
        try { return await stat(space, path); }
        finally { if (path !== "") activeStat--; }
      };
      api.shared.hashAt = async (space, path, expected) => {
        activeHash++;
        peakHash = Math.max(peakHash, activeHash);
        if (abortOnHashPath === path && abortController) abortController.abort();
        await new Promise(resolve => setTimeout(resolve, hashDelayMs));
        try { return await hashAt(space, path, expected); }
        finally { activeHash--; }
      };
      return api;
    },
  );

  // 1. Initial scan: BFS lists 8 folders & hashes 8 new files concurrently, capped at <= 5.
  await originalScan();
  const first = h.observations.at(-1)!;
  assert.equal(first.p_complete, true);
  assert.equal(first.p_more, false);
  assert.equal(first.p_entries.length, 8);
  assert.ok(peakList >= 2 && peakList <= 5, `expected bounded BFS concurrency 2..5, got ${peakList}`);
  assert.ok(peakHash >= 2 && peakHash <= 5, `expected bounded hash concurrency 2..5, got ${peakHash}`);
  assert.deepEqual(
    first.p_entries.map(e => e.path),
    Array.from({ length: 8 }, (_, i) => `dir-${i}/doc-${i}.md`),
  );

  // 2. Remove 6 files so reconcile stat pass fans out concurrently (capped <= 5) in deterministic order.
  for (let i = 0; i < 6; i++) h.cloud.remove(`Shared/dir-${i}/doc-${i}.md`);
  peakStat = 0;
  await originalScan();
  const afterRemove = h.observations.at(-1)!;
  assert.equal(afterRemove.p_complete, true);
  assert.equal(afterRemove.p_gone.length, 6);
  assert.ok(peakStat >= 2 && peakStat <= 5, `expected bounded stat concurrency 2..5, got ${peakStat}`);
  assert.deepEqual(afterRemove.p_entries.map(e => e.path), ["dir-6/doc-6.md", "dir-7/doc-7.md"]);

  // 3. Abort during new-file hashing: existing files complete first, remaining new files set p_more = true.
  for (let i = 0; i < 6; i++) h.cloud.put(`Shared/dir-${i}/doc-${i}.md`, `re-added-${i}`);
  h.cloud.put("Shared/dir-6/doc-6.md", "updated-6");
  // Inject abort via AbortSignal.timeout override on the scan work signal.
  abortController = new AbortController();
  const realAny = AbortSignal.any;
  t.mock.method(AbortSignal, "any", (signals: AbortSignal[]) => realAny([...signals, abortController!.signal]));
  abortOnHashPath = "dir-0/doc-0.md";
  hashDelayMs = 10;
  await originalScan();
  const aborted = h.observations.at(-1)!;
  assert.equal(aborted.p_complete, true);
  assert.equal(aborted.p_more, true);
  assert.ok(aborted.p_entries.some(e => e.path === "dir-6/doc-6.md"), "previous changed file must settle before new files");
});
