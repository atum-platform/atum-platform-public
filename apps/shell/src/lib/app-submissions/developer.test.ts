// @vitest-environment node
import {
  AppIntakeErrorSchema,
  AppIntakeFileStoredResponseSchema,
  AppIntakeSubmissionListResponseSchema,
  AppIntakeSubmissionResponseSchema,
  AppIntakeVerifyDomainResponseSchema,
  appSubmissionBundleV2ManifestText,
  lookPackCanonicalJson,
} from "@atum-platform/app-protocol";
import { describe, expect, it, vi } from "vitest";
import { clone, dbError, fakeService, intakeVectors, memoryStore, sha256, streamOf, type RpcHandler } from "./test-support";

vi.mock("server-only", () => ({}));

const developer = await import("./developer");
const { generateDeveloperToken, parseDeveloperToken } = await import("./tokens");

const DEV_A = "65300000-0000-4000-8000-00000000000a";
const DEV_B = "65300000-0000-4000-8000-00000000000b";
const ID = "5d0c1f0e-7a3b-4c2d-9e1f-0a1b2c3d4e5f";
const BASE = "https://atum.test/api/apps/v1/submissions";
const tokenA1 = generateDeveloperToken();
const tokenA2 = generateDeveloperToken();
const tokenB = generateDeveloperToken();
const principals = new Map([[tokenA1.digest, DEV_A], [tokenA2.digest, DEV_A], [tokenB.digest, DEV_B]]);

const uploadingView = () => clone(intakeVectors.begin.responses[0].body.submission);
const statusCase = (name: string) => clone(intakeVectors.status.responses.find((entry: { name: string }) => entry.name === name).body.submission);

/** Authentication answers for the three tokens; every other handler is supplied per test. */
function service(handlers: Record<string, RpcHandler>, windows: { ip?: boolean; key?: boolean } = {}) {
  return fakeService({
    app_intake_failure_check: (args) => ({
      allowed: args.p_cost === 0 ? (args.p_bucket === "failed_auth_ip" ? windows.ip !== false : windows.key !== false) : true,
      count: 1,
      retry_after_seconds: 1234,
    }),
    app_developer_token_authenticate: (args) => {
      const principal = principals.get(String(args.p_digest));
      if (!principal) throw dbError("app_intake:unauthorized", "42501");
      return { principal, key_id: args.p_key_id };
    },
    ...handlers,
  });
}
function request(path: string, init: RequestInit & { token?: string | null } = {}) {
  const headers = new Headers(init.headers);
  if (init.token !== null) headers.set("authorization", `Bearer ${init.token ?? tokenA1.token}`);
  headers.set("x-vercel-forwarded-for", "203.0.113.9");
  return new Request(`${BASE}${path}`, { ...init, headers, ...(init.body instanceof ReadableStream ? { duplex: "half" } : {}) } as RequestInit);
}
async function expectError(response: Response, status: number, code: string) {
  expect(response.status).toBe(status);
  expect(response.headers.get("cache-control")).toBe("no-store");
  const body = await response.json();
  expect(AppIntakeErrorSchema.safeParse(body).success, JSON.stringify(body)).toBe(true);
  expect(body.error).toBe(code);
  return body;
}

describe("developer authentication and failed-auth limits", () => {
  it("answers one unauthorized body for a missing, malformed or wrong token and counts each failure", async () => {
    for (const token of [null, "atum_not_a_developer_token", `atumdev_${"A".repeat(12)}_${"x".repeat(43)}`]) {
      const fake = service({});
      const response = await developer.listSubmissions(request("", { token }), { service: fake.client });
      await expectError(response, 401, "unauthorized");
      const recorded = fake.calls.filter((call) => call.name === "app_intake_failure_check" && call.args.p_cost === 1);
      expect(recorded.map((call) => call.args.p_bucket)).toEqual(
        token?.startsWith("atumdev_") ? ["failed_auth_ip", "failed_auth_key"] : ["failed_auth_ip"]);
      expect(recorded[0]!.args.p_subject).toBe("203.0.113.9");
    }
  });

  it("refuses a source address past 60 failures with budget_exceeded and never authenticates", async () => {
    const fake = service({}, { ip: false });
    const body = await expectError(await developer.listSubmissions(request(""), { service: fake.client }), 429, "budget_exceeded");
    expect(body.retry_after_seconds).toBe(1234);
    expect(fake.names()).not.toContain("app_developer_token_authenticate");
  });

  it("refuses a key id past 20 failures for the window, even with the right secret", async () => {
    const fake = service({}, { key: false });
    await expectError(await developer.listSubmissions(request(""), { service: fake.client }), 401, "unauthorized");
    expect(fake.names()).not.toContain("app_developer_token_authenticate");
  });

  it("scopes every call to the authenticated principal: two developers, several tokens each", async () => {
    const list: RpcHandler = () => [];
    for (const [token, principal] of [[tokenA1, DEV_A], [tokenA2, DEV_A], [tokenB, DEV_B]] as const) {
      const fake = service({ app_submission_list: list });
      const response = await developer.listSubmissions(request("", { token: token.token }), { service: fake.client });
      expect(response.status).toBe(200);
      expect(AppIntakeSubmissionListResponseSchema.safeParse(await response.json()).success).toBe(true);
      expect(fake.calls.find((call) => call.name === "app_submission_list")!.args).toEqual({ p_principal: principal });
    }
    // Developer B naming A's submission gets the database's own-resources refusal.
    const fake = service({ app_submission_status: () => { throw dbError("app_intake:not_found", "P0002"); } });
    await expectError(await developer.readSubmission(request(`/${ID}`, { token: tokenB.token }), ID, { service: fake.client }), 404, "not_found");
    expect(fake.calls.at(-1)!.args).toEqual({ p_principal: DEV_B, p_submission: ID });
  });

  it("is unavailable, not unauthorized, when the database is down", async () => {
    await expectError(await developer.listSubmissions(request(""), { service: null }), 503, "temporarily_unavailable");
    const fake = fakeService({ app_intake_failure_check: () => { throw dbError("connection reset", "08006"); } });
    await expectError(await developer.listSubmissions(request(""), { service: fake.client }), 503, "temporarily_unavailable");
  });

  it("parses only the developer token shape", () => {
    expect(parseDeveloperToken(tokenA1.token)).toEqual({ keyId: tokenA1.keyId, digest: tokenA1.digest });
    expect(parseDeveloperToken(`${tokenA1.token}x`)).toBeNull();
    expect(parseDeveloperToken(tokenA1.token.replace("atumdev_", "atum_"))).toBeNull();
    expect(new Set([tokenA1.keyId, tokenA2.keyId, tokenB.keyId]).size).toBe(3);
  });
});

describe("begin", () => {
  const first = intakeVectors.begin.requests.first_submission;
  const json = (body: unknown) => ({ method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });

  it("stores the server's canonical texts and answers 201, then 200 for a retry", async () => {
    let replayed = false;
    const fake = service({ app_submission_begin: () => ({ ...uploadingView(), replayed }) });
    const response = await developer.beginSubmission(request("", json(first)), { service: fake.client });
    expect(response.status).toBe(201);
    const body = await response.json();
    expect(AppIntakeSubmissionResponseSchema.safeParse(body).success).toBe(true);
    expect(body.submission).not.toHaveProperty("replayed");
    const args = fake.calls.find((call) => call.name === "app_submission_begin")!.args;
    expect(args).toEqual({
      p_principal: DEV_A,
      p_submission: lookPackCanonicalJson(first.submission),
      p_manifest: appSubmissionBundleV2ManifestText(first.manifest),
      p_predecessor_version_id: null,
      p_supersedes_submission_id: null,
    });
    expect(String(args.p_manifest).endsWith("}\n")).toBe(true);
    replayed = true;
    expect((await developer.beginSubmission(request("", json(first)), { service: fake.client })).status).toBe(200);
  });

  it("passes an update's predecessor and superseded ids", async () => {
    const update = intakeVectors.begin.requests.update;
    const fake = service({ app_submission_begin: () => ({ ...uploadingView(), replayed: false }) });
    expect((await developer.beginSubmission(request("", json(update)), { service: fake.client })).status).toBe(201);
    const args = fake.calls.find((call) => call.name === "app_submission_begin")!.args;
    expect(args.p_predecessor_version_id).toBe(update.predecessor_version_id);
    expect(args.p_supersedes_submission_id).toBe(update.supersedes_submission_id);
  });

  it("refuses a manifest that disagrees with the submission, extra keys, bad JSON and the wrong type", async () => {
    const fake = service({ app_submission_begin: () => { throw new Error("must not be called"); } });
    const tampered = clone(first);
    tampered.manifest.bundle_id = "0".repeat(64);
    const dropped = clone(first);
    dropped.manifest.bundle_files = dropped.manifest.bundle_files.filter((file: { role: string }) => file.role !== "source");
    for (const body of [tampered, dropped, { ...first, developer: DEV_B }, { ...first, app_id: ID }]) {
      const error = await expectError(await developer.beginSubmission(request("", json(body)), { service: fake.client }), 422, "invalid_request");
      expect(error.issues.length).toBeGreaterThan(0);
    }
    await expectError(await developer.beginSubmission(request("", { method: "POST", headers: { "content-type": "application/json" }, body: "{" }),
      { service: fake.client }), 422, "invalid_request");
    await expectError(await developer.beginSubmission(request("", { method: "POST", headers: { "content-type": "text/plain" }, body: "{}" }),
      { service: fake.client }), 422, "invalid_request");
    expect(fake.names()).not.toContain("app_submission_begin");
  });

  it("caps the JSON body at 2 MiB without trusting content-length", async () => {
    const fake = service({});
    const huge = `{"pad":"${"x".repeat(2 * 1024 * 1024)}"}`;
    await expectError(await developer.beginSubmission(request("", { method: "POST", headers: { "content-type": "application/json" }, body: huge }),
      { service: fake.client }), 413, "payload_too_large");
    const streamed = request("", { method: "POST", headers: { "content-type": "application/json" }, body: streamOf([huge.slice(0, 1_500_000), huge.slice(1_500_000)]) });
    await expectError(await developer.beginSubmission(streamed, { service: fake.client }), 413, "payload_too_large");
  });

  it.each([
    ["app_intake:budget_exceeded:open_submissions", "PT429", 429, "budget_exceeded"],
    ["app_intake:budget_exceeded:daily_submissions", "PT429", 429, "budget_exceeded"],
    ["app_intake:stale_revision", "PT409", 409, "stale_revision"],
    ["app_intake:invalid_request:manifest.bundle_files.source", "22023", 422, "invalid_request"],
    ["app_intake:not_found:principal", "P0002", 404, "not_found"],
    ["some unexpected failure", "XX000", 503, "temporarily_unavailable"],
  ])("maps the database refusal %s", async (message, code, status, error) => {
    const fake = service({ app_submission_begin: () => { throw dbError(message, code); } });
    const body = await expectError(await developer.beginSubmission(request("", json(first)), { service: fake.client }), status, error);
    if (error === "budget_exceeded") expect(body.retry_after_seconds).toBeGreaterThan(0);
    expect(JSON.stringify(body)).not.toContain("unexpected");
  });
});

describe("file upload (streamed into quarantine)", () => {
  const content = "source archive bytes, streamed";
  const hash = sha256(content);
  const viewWithSource = (state: "expected" | "stored" | "missing" = "expected") => {
    const view = uploadingView();
    const source = view.files.find((file: { role: string }) => file.role === "source");
    Object.assign(source, { sha256: hash, bytes: Buffer.byteLength(content), storage_state: state });
    return view;
  };
  function uploadService(view = viewWithSource(), extra: Record<string, RpcHandler> = {}) {
    return service({
      app_submission_status: () => view,
      app_developer_budget: () => ({ remaining_bytes: 33_554_432 }),
      app_submission_file_stored: (args) => {
        const after = clone(view);
        after.files.find((file: { path: string }) => file.path === args.p_path).storage_state = "stored";
        return { path: args.p_path, sha256: args.p_sha256, bytes: args.p_bytes, replayed: false, submission: after };
      },
      ...extra,
    });
  }
  const put = (body: BodyInit | ReadableStream<Uint8Array> | null, sha = hash, headers: Record<string, string> = {}) =>
    request(`/${ID}/files/${sha}`, { method: "PUT", body: body as BodyInit, headers });

  it("streams, verifies, stores at <id>/<sha256>, and writes the receipt only after the store confirms", async () => {
    const fake = uploadService();
    const memory = memoryStore();
    const response = await developer.uploadSubmissionFile(put(streamOf(["source archive ", "bytes, streamed"], 5)), ID, hash,
      { service: fake.client, store: memory.store });
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(AppIntakeFileStoredResponseSchema.safeParse(body).success, JSON.stringify(body)).toBe(true);
    expect(body.stored).toEqual({ sha256: hash, bytes: Buffer.byteLength(content), paths: ["source.tar"] });
    expect(Buffer.from(memory.objects.get(`${ID}/${hash}`)!).toString()).toBe(content);
    expect(fake.calls.find((call) => call.name === "app_submission_file_stored")!.args)
      .toEqual({ p_principal: DEV_A, p_submission: ID, p_path: "source.tar", p_sha256: hash, p_bytes: Buffer.byteLength(content) });
  });

  it("repairs a missing object with the same bytes", async () => {
    const fake = uploadService(viewWithSource("missing"));
    const memory = memoryStore();
    expect((await developer.uploadSubmissionFile(put(content), ID, hash, { service: fake.client, store: memory.store })).status).toBe(200);
    expect(memory.objects.has(`${ID}/${hash}`)).toBe(true);
  });

  it("aborts an oversized body mid-stream: nothing stored, no receipt", async () => {
    const fake = uploadService();
    const memory = memoryStore();
    await expectError(await developer.uploadSubmissionFile(put(streamOf([content, "more bytes than expected"])), ID, hash,
      { service: fake.client, store: memory.store }), 413, "payload_too_large");
    expect(memory.objects.size).toBe(0);
    expect(fake.names()).not.toContain("app_submission_file_stored");
    await expectError(await developer.uploadSubmissionFile(put(content, hash, { "content-length": "999999" }), ID, hash,
      { service: fake.client, store: memory.store }), 413, "payload_too_large");
  });

  it("refuses wrong bytes of the right size, and a short body, with file_mismatch", async () => {
    for (const body of ["Source archive bytes, streamed", "source archive"]) {
      const fake = uploadService();
      const memory = memoryStore();
      await expectError(await developer.uploadSubmissionFile(put(body), ID, hash, { service: fake.client, store: memory.store }), 422, "file_mismatch");
      expect(memory.objects.size).toBe(0);
      expect(fake.names()).not.toContain("app_submission_file_stored");
    }
  });

  it("refuses a hash the manifest does not list, a non-uploading submission and a spent byte budget", async () => {
    const memory = memoryStore();
    await expectError(await developer.uploadSubmissionFile(put(content, sha256("other")), ID, sha256("other"),
      { service: uploadService().client, store: memory.store }), 422, "file_not_expected");
    await expectError(await developer.uploadSubmissionFile(put(content, "not-a-hash"), ID, "not-a-hash",
      { service: uploadService().client, store: memory.store }), 422, "file_not_expected");
    const received = statusCase("awaiting domain proof");
    await expectError(await developer.uploadSubmissionFile(put(content), ID, hash,
      { service: uploadService(received).client, store: memory.store }), 409, "invalid_state");
    const spent = uploadService(viewWithSource(), { app_developer_budget: () => ({ remaining_bytes: 3 }) });
    const body = await expectError(await developer.uploadSubmissionFile(put(content), ID, hash,
      { service: spent.client, store: memory.store }), 429, "budget_exceeded");
    expect(body.retry_after_seconds).toBeGreaterThan(0);
    expect(memory.objects.size).toBe(0);
  });

  it("treats an existing object with the right bytes as the same object, and replaces a corrupt one", async () => {
    const memory = memoryStore();
    memory.objects.set(`${ID}/${hash}`, new TextEncoder().encode(content));
    expect((await developer.uploadSubmissionFile(put(content), ID, hash, { service: uploadService().client, store: memory.store })).status).toBe(200);
    memory.objects.set(`${ID}/${hash}`, new TextEncoder().encode("corrupt"));
    await expectError(await developer.uploadSubmissionFile(put(content), ID, hash,
      { service: uploadService().client, store: memory.store }), 503, "temporarily_unavailable");
    expect(memory.removed).toEqual([`${ID}/${hash}`]);
    expect((await developer.uploadSubmissionFile(put(content), ID, hash, { service: uploadService().client, store: memory.store })).status).toBe(200);
  });

  it("is unavailable when the store fails or the receipt cannot see the object", async () => {
    await expectError(await developer.uploadSubmissionFile(put(content), ID, hash,
      { service: uploadService().client, store: memoryStore({ failPut: true }).store }), 503, "temporarily_unavailable");
    const vanished = uploadService(viewWithSource(), {
      app_submission_file_stored: () => { throw dbError("app_intake:temporarily_unavailable:object_missing", "PT503"); },
    });
    await expectError(await developer.uploadSubmissionFile(put(content), ID, hash,
      { service: vanished.client, store: memoryStore().store }), 503, "temporarily_unavailable");
  });
});

describe("complete, verify-domain and withdraw", () => {
  it("lists what is still missing, then completes", async () => {
    const missing = uploadingView().files.filter((file: { storage_state: string }) => file.storage_state !== "stored");
    const incomplete = service({ app_submission_complete: () => ({ complete: false, missing, submission: uploadingView() }) });
    const body = await expectError(await developer.completeSubmission(request(`/${ID}/complete`, { method: "POST" }), ID,
      { service: incomplete.client }), 409, "files_incomplete");
    expect(body.missing).toEqual(missing);
    const received = statusCase("awaiting domain proof");
    const done = service({ app_submission_complete: () => ({ complete: true, replayed: false, submission: received }) });
    const response = await developer.completeSubmission(request(`/${ID}/complete`, { method: "POST", body: "{}" }), ID, { service: done.client });
    expect(response.status).toBe(200);
    expect((await response.json()).submission).toEqual(received);
    await expectError(await developer.completeSubmission(request(`/${ID}/complete`, { method: "POST", body: "{\"force\":true}" }), ID,
      { service: done.client }), 422, "invalid_request");
  });

  it("issues a challenge token once, sending only its digest", async () => {
    const issuedView = clone(intakeVectors.verify_domain.responses[0].body.submission);
    const received = clone(issuedView);
    Object.assign(received, { state: "received", domain_proof: null });
    let digest = "";
    const fake = service({
      app_submission_status: () => received,
      app_submission_challenge_issue: (args) => {
        digest = String(args.p_token_digest);
        return { issued: true, expires_at: issuedView.domain_proof.expires_at, submission: issuedView };
      },
    });
    const response = await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID, { service: fake.client });
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(AppIntakeVerifyDomainResponseSchema.safeParse(body).success, JSON.stringify(body)).toBe(true);
    expect(sha256(body.challenge.token)).toBe(digest);
    expect(JSON.stringify(fake.calls)).not.toContain(body.challenge.token);
  });

  it("rotates the token on reissue", async () => {
    const awaiting = statusCase("awaiting domain proof");
    const fake = service({
      app_submission_status: () => awaiting,
      app_submission_challenge_issue: () => ({ issued: true, expires_at: awaiting.domain_proof.expires_at, submission: awaiting }),
    });
    const response = await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`,
      { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ reissue: true }) }), ID, { service: fake.client });
    expect(response.status).toBe(200);
    expect(fake.calls.find((call) => call.name === "app_submission_challenge_issue")!.args.p_reissue).toBe(true);
    await expectError(await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`,
      { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ reissue: "yes" }) }), ID,
    { service: fake.client }), 422, "invalid_request");
  });

  it("checks the proof through the guarded fetch and sends its digest; a lost race is origin_owned", async () => {
    const awaiting = statusCase("awaiting domain proof");
    const pending = statusCase("pending review");
    const fetchProofDigest = vi.fn(async () => ({ digest: "a".repeat(64), failure: null }));
    const proven = service({
      app_submission_status: () => awaiting,
      app_submission_domain_verified: () => ({ outcome: "verified", replayed: false, submission: pending }),
    });
    const response = await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: proven.client, fetchProofDigest });
    expect(AppIntakeVerifyDomainResponseSchema.safeParse(await response.json()).success).toBe(true);
    expect(fetchProofDigest).toHaveBeenCalledWith(awaiting.origin, ID);
    expect(proven.calls.find((call) => call.name === "app_submission_domain_verified")!.args.p_token_digest).toBe("a".repeat(64));

    const failed = vi.fn(async () => ({ digest: null, failure: "redirect" as const }));
    const mismatch = service({
      app_submission_status: () => awaiting,
      app_submission_domain_verified: () => ({ outcome: "mismatch", replayed: false, submission: awaiting }),
    });
    expect((await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: mismatch.client, fetchProofDigest: failed })).status).toBe(200);
    expect(mismatch.calls.find((call) => call.name === "app_submission_domain_verified")!.args.p_token_digest).toBeNull();

    const lost = service({
      app_submission_status: () => awaiting,
      app_submission_domain_verified: () => ({ outcome: "origin_owned", replayed: false, submission: awaiting }),
    });
    await expectError(await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: lost.client, fetchProofDigest }), 403, "origin_owned");
  });

  it("does not fetch for a proven submission and refuses a closed one", async () => {
    const fetchProofDigest = vi.fn();
    const pending = service({ app_submission_status: () => statusCase("pending review") });
    expect((await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: pending.client, fetchProofDigest })).status).toBe(200);
    const closed = service({ app_submission_status: () => statusCase("superseded") });
    await expectError(await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: closed.client, fetchProofDigest }), 409, "invalid_state");
    expect(fetchProofDigest).not.toHaveBeenCalled();
    const exhausted = service({
      app_submission_status: () => statusCase("awaiting domain proof"),
      app_submission_domain_verified: () => { throw dbError("app_intake:invalid_state:proof_attempts_exhausted", "PT409"); },
    });
    await expectError(await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: exhausted.client, fetchProofDigest: vi.fn(async () => ({ digest: null, failure: null })) }), 409, "invalid_state");

    const zeroRemainingView = statusCase("awaiting domain proof");
    zeroRemainingView.domain_proof.attempts_remaining = 0;
    const preExhaustedFetch = vi.fn(async () => ({ digest: "a".repeat(64), failure: null }));
    const preExhausted = service({ app_submission_status: () => zeroRemainingView });
    await expectError(await developer.verifySubmissionDomain(request(`/${ID}/verify-domain`, { method: "POST" }), ID,
      { service: preExhausted.client, fetchProofDigest: preExhaustedFetch }), 409, "invalid_state");
    expect(preExhaustedFetch).not.toHaveBeenCalled();
    expect(preExhausted.names()).not.toContain("app_submission_domain_verified");
  });

  it("withdraws, records a request once live, and answers a strict view", async () => {
    for (const name of ["pending review", "withdrawal requested after live"]) {
      const view = statusCase(name);
      const fake = service({ app_submission_withdraw: () => ({ ...view, replayed: false }) });
      const response = await developer.withdrawSubmission(request(`/${ID}/withdraw`, { method: "POST" }), ID, { service: fake.client });
      const body = await response.json();
      expect(AppIntakeSubmissionResponseSchema.safeParse(body).success).toBe(true);
      expect(body.submission).not.toHaveProperty("replayed");
    }
  });

  it("answers not_found for an id that is not a UUID, after authenticating", async () => {
    const fake = service({});
    await expectError(await developer.readSubmission(request("/../../admin"), "../../admin", { service: fake.client }), 404, "not_found");
    expect(fake.names()).toContain("app_developer_token_authenticate");
  });
});
