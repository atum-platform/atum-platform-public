import { createHash } from "node:crypto";
import { describe, expect, it, vi } from "vitest";
import { agentHomePublicationWorker } from "../agent-home-publication-worker.ts";

vi.mock("server-only", () => ({}));

const owner = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const agent = "11111111-1111-4111-8111-111111111111";
const publisher = "22222222-2222-4222-8222-222222222222";
const publisherDevice = "ATUM_AGENT_EXISTING_DEVICE";
const outbox = "33333333-3333-4333-8333-333333333333";
const lease = "44444444-4444-4444-8444-444444444444";
const payloadText = JSON.stringify({ msgtype: "m.text", body: "encrypted-or-plain exact bytes" });
const payloadBase64 = Buffer.from(payloadText).toString("base64");
const payloadSha256 = createHash("sha256").update(payloadText).digest("hex");

function claim(overrides: Record<string, unknown> = {}) {
  return {
    outboxId: outbox,
    ownerPrincipal: owner,
    agentPrincipal: agent,
    homeEpoch: 4,
    placementRevision: 9,
    transactionId: "agent-home-transaction-1",
    leaseToken: lease,
    publisherId: publisher,
    publisherDeviceId: publisherDevice,
    attempt: 1,
    state: "admitted",
    ...overrides,
  };
}

function sending(overrides: Record<string, unknown> = {}) {
  return {
    outcome: "sending",
    outboxId: outbox,
    ownerPrincipal: owner,
    agentPrincipal: agent,
    homeEpoch: 4,
    placementRevision: 9,
    roomId: "!room:atum.test",
    transactionId: "agent-home-transaction-1",
    payloadSha256,
    eventType: "m.room.message",
    payloadBase64,
    publisherId: publisher,
    publisherDeviceId: publisherDevice,
    leaseToken: lease,
    ...overrides,
  };
}

function fixture(options: {
  claims?: Array<Record<string, unknown>>;
  leaseResult?: Record<string, unknown>;
  completeFails?: boolean;
  payloadMismatch?: boolean;
  matrixStatus?: number;
  pendingSessionId?: string | null;
  targetOutboxId?: string;
} = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const sent: Array<{ url: string; init: RequestInit }> = [];
  const dispositions: string[] = [];
  let completeFails = options.completeFails ?? false;
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "agent_home_publication_claim" || name === "agent_home_publication_claim_one") {
      return { rows: options.claims ?? [claim()] };
    }
    if (name === "agent_home_publication_publisher_binding") return {
      issuer: "https://mas.test", masUser: "AGENT", agentPrincipal: agent,
      publisherId: publisher, deviceId: publisherDevice, sessionId: options.pendingSessionId ?? null,
    };
    if (name === "agent_home_publication_publisher_session"
      || name === "agent_home_publication_publisher_session_clear") return true;
    if (name === "agent_home_publication_lease") return options.leaseResult ?? sending(options.payloadMismatch
      ? { payloadSha256: "f".repeat(64) } : {});
    if (name === "agent_home_publication_complete") {
      if (completeFails) throw new Error("lost_complete");
      return { outcome: "published", eventId: "$event:atum.test" };
    }
    if (name === "agent_home_publication_fail") {
      dispositions.push(String(args.p_disposition));
      return { outcome: args.p_disposition === "retry" ? "retry_scheduled" : "refused" };
    }
    if (name === "agent_home_publication_receipts_sweep") return { completed: 0 };
    throw new Error(`unexpected rpc ${name}`);
  });
  const mas = {
    userStatus: vi.fn(async () => "active" as const),
    session: vi.fn(async (action: string, _binding: Record<string, unknown>) => action === "revoke" ? null : ({
      data: { id: "MASSESSION1", attributes: {
        access_token: "ephemeral-agent-token",
        expires_at: new Date(Date.now() + 3_600_000).toISOString(),
      } },
    })),
  };
  const fetch = vi.fn(async (input: string | URL, init?: RequestInit) => {
    sent.push({ url: String(input), init: init ?? {} });
    return new Response(options.matrixStatus === undefined ? JSON.stringify({ event_id: "$event:atum.test" }) : "{}", {
      status: options.matrixStatus ?? 200, headers: { "content-type": "application/json" },
    });
  });
  const run = agentHomePublicationWorker({ rpc, mas, homeserverUrl: "https://matrix.test",
    workerId: "test-worker", fetch, ...(options.targetOutboxId ? { targetOutboxId: options.targetOutboxId } : {}) });
  return { run, rpc, mas, fetch, calls, sent, dispositions,
    setCompleteFails: (value: boolean) => { completeFails = value; } };
}

describe("agent-home publication worker", () => {
  it("reuses one ephemeral agent session, rechecks every row, and sends each exact txnId", async () => {
    const secondOutbox = "55555555-5555-4555-8555-555555555555";
    const secondLease = "66666666-6666-4666-8666-666666666666";
    const f = fixture({ claims: [claim(), claim({ outboxId: secondOutbox, leaseToken: secondLease,
      transactionId: "agent-home-transaction-2" })] });
    f.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      f.calls.push({ name, args });
      if (name === "agent_home_publication_claim") return { rows: [claim(), claim({ outboxId: secondOutbox,
        leaseToken: secondLease, transactionId: "agent-home-transaction-2" })] };
      if (name === "agent_home_publication_publisher_binding") return { issuer: "https://mas.test", masUser: "AGENT",
        agentPrincipal: agent, publisherId: publisher, deviceId: publisherDevice, sessionId: null };
      if (name === "agent_home_publication_publisher_session"
        || name === "agent_home_publication_publisher_session_clear") return true;
      if (name === "agent_home_publication_lease") return sending({ outboxId: args.p_outbox,
        leaseToken: args.p_lease, transactionId: args.p_outbox === secondOutbox
          ? "agent-home-transaction-2" : "agent-home-transaction-1" });
      if (name === "agent_home_publication_complete") return { outcome: "published", eventId: "$event:atum.test" };
      if (name === "agent_home_publication_receipts_sweep") return { completed: 0 };
      throw new Error(`unexpected rpc ${name}`);
    });

    await expect(f.run()).resolves.toEqual({ claimed: 2, published: 2, refused: 0, retryScheduled: 0,
      completionPending: 0, receiptsCompleted: 0, sessionRevocationPending: 0 });
    expect(f.mas.session.mock.calls.map(([action]) => action)).toEqual(["create", "revoke"]);
    expect(f.sent).toHaveLength(2);
    expect(f.sent[0]!.url).toContain("/agent-home-transaction-1");
    expect(f.sent[1]!.url).toContain("/agent-home-transaction-2");
    expect(f.sent[0]!.init).toMatchObject({ method: "PUT", body: payloadText });
    expect(new Headers(f.sent[0]!.init.headers).get("authorization")).toBe("Bearer ephemeral-agent-token");
    expect(f.calls.filter(call => call.name === "agent_home_publication_lease")).toHaveLength(2);
  });

  it("fails closed when the final epoch check refuses and never calls Matrix", async () => {
    const f = fixture({ leaseResult: { outcome: "refused", reason: "stale_authority" } });
    await expect(f.run()).resolves.toEqual({ claimed: 1, published: 0, refused: 1, retryScheduled: 0,
      completionPending: 0, receiptsCompleted: 0, sessionRevocationPending: 0 });
    expect(f.fetch).not.toHaveBeenCalled();
    expect(f.calls.some(call => call.name === "agent_home_publication_complete")).toBe(false);
  });

  it("re-PUTs a stale sending row on the pinned device after a lost completion", async () => {
    const f = fixture({ completeFails: true });
    await expect(f.run()).resolves.toMatchObject({ claimed: 1, completionPending: 1, published: 0 });
    expect(f.sent[0]!.url).toContain("/agent-home-transaction-1");
    expect(f.dispositions).toEqual([]);
    f.setCompleteFails(false);
    await expect(f.run()).resolves.toMatchObject({ claimed: 1, completionPending: 0, published: 1 });
    expect(f.sent).toHaveLength(2);
    expect(f.sent[1]!.url).toBe(f.sent[0]!.url);
    expect(f.sent[1]!.init.body).toBe(f.sent[0]!.init.body);
    const creates = f.mas.session.mock.calls.filter(([action]) => action === "create");
    expect(creates).toHaveLength(2);
    expect(creates.map(([, binding]) => binding.deviceId)).toEqual([publisherDevice, publisherDevice]);
  });

  it("targets the just-enqueued row inline and preserves its txnId across a lost completion", async () => {
    const f = fixture({ targetOutboxId: outbox, completeFails: true });
    await expect(f.run()).resolves.toMatchObject({ claimed: 1, completionPending: 1, published: 0 });
    expect(f.calls.find(call => call.name === "agent_home_publication_claim_one")?.args).toEqual({
      p_outbox: outbox, p_worker: "test-worker", p_lease_seconds: 45,
    });
    expect(f.calls.some(call => call.name === "agent_home_publication_claim")).toBe(false);
    f.setCompleteFails(false);
    await expect(f.run()).resolves.toMatchObject({ claimed: 1, completionPending: 0, published: 1 });
    expect(f.sent).toHaveLength(2);
    expect(f.sent[1]!.url).toBe(f.sent[0]!.url);
    expect(f.sent[1]!.init.body).toBe(f.sent[0]!.init.body);
  });

  it("refuses corrupt payload bytes before Matrix and records only a closed failure disposition", async () => {
    const f = fixture({ payloadMismatch: true });
    await expect(f.run()).resolves.toMatchObject({ claimed: 1, refused: 1, published: 0 });
    expect(f.fetch).not.toHaveBeenCalled();
    expect(f.dispositions).toEqual(["permanent"]);
  });

  it("treats removed room membership as a permanent refusal", async () => {
    const f = fixture({ matrixStatus: 403 });
    await expect(f.run()).resolves.toMatchObject({ refused: 1, retryScheduled: 0, published: 0 });
    expect(f.dispositions).toEqual(["permanent"]);
  });

  it("revokes a retained session before minting and revokes the sweep session at the end", async () => {
    const f = fixture({ pendingSessionId: "STALESESSION1" });
    await expect(f.run()).resolves.toMatchObject({ published: 1, sessionRevocationPending: 0 });
    expect(f.mas.session.mock.calls.map(([action, binding]) => [action, binding.sessionId ?? binding.deviceId])).toEqual([
      ["revoke", "STALESESSION1"],
      ["create", publisherDevice],
      ["revoke", "MASSESSION1"],
    ]);
  });
});
