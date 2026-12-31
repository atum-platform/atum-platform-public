import { createHash } from "node:crypto";
import {
  canonicalJson, LedgerStateSchema, PersonalHostSchema, TurnGrantSchema,
  WORK_TERMINAL_THREAD_STATUSES, WorkRunIdSchema, WorkThreadIdSchema,
} from "@atum/protocol";
import { z } from "zod";
import { MatrixAuthorityError, verifyMatrixBindingRequest, type MasAuthority } from "./matrix-authority.ts";
import { personalLaunchFingerprint, type PersonalWorkConnection } from "./personal-work-host.ts";

const id = PersonalHostSchema.shape.environmentId;
const digest = PersonalHostSchema.shape.environmentKeySha256;
const target = z.strictObject({
  requestId: id, agent: id, deviceServiceId: id,
  roomId: TurnGrantSchema.shape.roomId.unwrap(), eventId: TurnGrantSchema.shape.eventId.unwrap(),
});
const work = z.strictObject({
  principal: z.string(), fingerprint: digest, threadId: WorkThreadIdSchema,
  runId: WorkRunIdSchema, documentSha256: digest,
});
const projection = z.strictObject({
  threadId: WorkThreadIdSchema, runId: WorkRunIdSchema, work: work.nullable(),
  status: z.enum(["preparing", "queued", "starting", "running", "waiting", ...WORK_TERMINAL_THREAD_STATUSES]),
});
const original = z.object({
  requestId: id, owner: id, agent: id, inputDigest: digest, workspaceId: id, documentId: id,
  model: z.string().min(1), fingerprint: digest, expiresAt: z.int().positive(),
});
const receipt = original.extend({
  host: PersonalHostSchema, connectionId: id, providerBindingSha256: digest,
  principal: z.string(), work: work.nullable(), launch: LedgerStateSchema,
  document: LedgerStateSchema, publish: LedgerStateSchema,
});
type Receipt = z.infer<typeof receipt>;
type Connect = () => Promise<{
  query(sql: string, args?: unknown[]): Promise<{ rows: Record<string, unknown>[] }>;
  release(discard?: boolean): void;
}>;
// The private transport authenticates the environment key, independently of
// execution eligibility. A new connection to the same installation can recover.
type Peer = Pick<PersonalWorkConnection, "current" | "environmentId" | "environmentKeyPem"> & {
  stop(requestId: string, signal: AbortSignal): Promise<unknown>;
  reconcile(requestId: string, signal: AbortSignal): Promise<unknown>;
};
type Receiver = {
  enabled?: boolean;
  phone: {
    request: Request;
    config: Parameters<typeof verifyMatrixBindingRequest>[1];
    mas: Pick<MasAuthority, "introspect" | "userStatus">;
  };
  connect: Connect; // Private 0683 receipt reconciler, never a client connection.
  onFence(requestId: string): void; // Synchronously invalidate local effect and send checks, including on replay.
  peer?: Peer | null;
};
type Outcome = "refused" | "uncertain" | "requested" | "interrupted" | "already_terminal";
export type PersonalMacStopResult = {
  outcome: Outcome;
  fenced: boolean | null; // null when the database acknowledgement is unknown
  document?: Receipt["document"];
  publish?: Receipt["publish"];
};

// Neither lookup follows a new placement or requires a live execution grant.
// Use only the immutable approval and generated handles from the original turn.
const select = `select request_id as "requestId", owner_id as owner, agent, input_digest as "inputDigest",
  workspace_id as "workspaceId", document_id as "documentId", approval#>>'{selection,model}' as model,
  approval->>'launchFingerprint' as fingerprint, floor(extract(epoch from expires_at)*1000)::float8 as "expiresAt",
  approval->'host' as host, approval->>'connectionId' as "connectionId",
  approval->>'providerBindingSha256' as "providerBindingSha256", approval->>'workPrincipal' as principal,
  work_receipt as work, launch, document, publish
  from atum_private.personal_mac_turns where request_id=$1 and agent=$2
  and approval->>'deviceServiceId'=$3 and approval->>'source'='encrypted_owner_dm'`;

function matches(peer: Peer, row: Receipt) {
  const { host, principal, fingerprint, workspaceId, work } = row;
  return peer.current() === true && peer.environmentId === host.environmentId
    && createHash("sha256").update(peer.environmentKeyPem).digest("hex") === host.environmentKeySha256
    && principal === "personal-document:" + host.environmentId
    && fingerprint === personalLaunchFingerprint(host, row.connectionId, row.inputDigest, row.providerBindingSha256)
    && (!work || (work.principal === principal && work.fingerprint === fingerprint && work.threadId === workspaceId));
}

/** Attach only to the authenticated Work connection's original/fenceStop
 * callbacks. Neither callback can create a Stop, renew a grant or resolve
 * execution. Work calls fenceStop again immediately before native interrupt. */
export function personalMacStopBindings(scope: {
  connect: Connect; owner: string; agent: string; deviceServiceId: string; peer: Peer;
}) {
  const lookup = async (requestId: string) => {
    const { owner, agent, deviceServiceId, peer } = scope;
    if (!id.safeParse(requestId).success || !peer.current()) return null;
    const client = await scope.connect();
    try {
      const { rows } = await client.query(select + " and owner_id=$4 and stopped_at is not null",
        [requestId, agent, deviceServiceId, owner]);
      const row = receipt.safeParse(rows[0]);
      return row.success && scope.peer === peer && matches(peer, row.data) ? original.parse(row.data) : null;
    } finally {
      client.release();
    }
  };
  return { original: lookup, fenceStop: lookup };
}

async function fence(receiver: Receiver, input: z.infer<typeof target>) {
  const { request, config, mas } = receiver.phone;
  const proof = await verifyMatrixBindingRequest(request, config, mas);
  if ((proof.clientId !== config.iosCombinedClientId && proof.clientId !== config.iosMatrixClientId)
    || await mas.userStatus({ issuer: proof.issuer, masUser: proof.subject }) !== "active") return null;
  const { requestId, agent, roomId, eventId, deviceServiceId } = input;
  const client = await receiver.connect();
  let committed = false;
  try {
    await client.query("begin");
    await client.query("set local statement_timeout='3s'");
    const { rows } = await client.query(select + `
      and room=$4 and event=$5 and approval->>'senderDevice'=$6
      and owner_id=atum.owner_mcp_human_binding($7,$8) for update`,
    [requestId, agent, deviceServiceId, roomId, eventId, proof.deviceId, proof.issuer, proof.subject]);
    if (!rows.length || receiver.enabled !== true || proof.expiresAt * 1000 <= Date.now()) return null;
    await client.query("select atum_private.personal_mac_record($1,'stop','stopped',null)", [requestId]);
    // Fail closed locally even if COMMIT's reply is lost. An offline transport
    // must never roll back cancellation. The database fence is permanent.
    try { receiver.onFence(requestId); } catch { /* the connection can already be closed */ }
    await client.query("commit");
    committed = true;
    return receipt.safeParse(rows[0]);
  } finally {
    let discard = false;
    if (!committed) {
      try { await client.query("rollback"); } catch { discard = true; }
    }
    client.release(discard);
  }
}

async function interrupt(receiver: Receiver, row: Receipt): Promise<Outcome> {
  const { peer } = receiver;
  if (!peer || !matches(peer, row) || row.launch === "not_started") return "uncertain";
  const controller = new AbortController();
  const current = () => !controller.signal.aborted && receiver.peer === peer && matches(peer, row);
  const read = async () => {
    const run = projection.parse(await peer.reconcile(row.requestId, controller.signal));
    if (!current() || run.threadId !== row.workspaceId || (run.work && (run.status !== "completed"
      || run.work.principal !== row.principal || run.work.fingerprint !== row.fingerprint
      || run.work.threadId !== run.threadId || run.work.runId !== run.runId))
      || (row.work && canonicalJson(run.work) !== canonicalJson(row.work))) throw Error("unconfirmed");
    return run;
  };
  const terminal = (run: z.infer<typeof projection>) => run.status === "interrupted" ? "interrupted"
    : WORK_TERMINAL_THREAD_STATUSES.some(status => status === run.status) ? "already_terminal" : null;
  const reconcile = async (): Promise<Outcome> => {
    const before = await read();
    const done = terminal(before);
    if (done) return done;
    if (!current()) return "uncertain";
    // Work deduplicates personal-stop:<requestId> and never follows a restart.
    const ack = await peer.stop(row.requestId, controller.signal);
    if (!current()) return "uncertain";
    const after = await read();
    if (after.runId !== before.runId) return "uncertain";
    return terminal(after) ?? (ack === "interrupt_requested" ? "requested" : "uncertain");
  };
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([reconcile(), new Promise<"uncertain">(resolve => {
      timer = setTimeout(() => { controller.abort(); resolve("uncertain"); }, 3000);
    })]);
  } finally {
    clearTimeout(timer);
  }
}

/** Private receiver only. Replay the same target after loss or restart. No
 * interrupt acknowledgement alone proves that the original run stopped. */
export async function personalMacStop(receiver: Receiver, raw: unknown): Promise<PersonalMacStopResult> {
  const input = target.safeParse(raw);
  const refused = { outcome: "refused", fenced: false } as const;
  if (!input.success || receiver.enabled !== true) return refused;
  let result;
  try {
    result = await fence(receiver, input.data);
  } catch (error) {
    if (error instanceof MatrixAuthorityError && [401, 403].includes(error.status)) return refused;
    return { outcome: "uncertain", fenced: null };
  }
  if (!result) return refused;
  if (!result.success) return { outcome: "uncertain", fenced: true };
  const row = result.data;
  const outcome = await interrupt(receiver, row).catch(() => "uncertain" as const);
  return { outcome, fenced: true, document: row.document, publish: row.publish };
}
