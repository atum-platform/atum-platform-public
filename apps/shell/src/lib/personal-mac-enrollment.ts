import { isPlainObject, UUID_LOWER_RE } from "./http-guards.ts";
import {
  matrixExecutorAuthority, verifyMatrixBindingRequest,
  type DomainIdentity, type MasAuthority, type Rpc,
} from "./matrix-authority.ts";
import { matrixScopeDevices, personalSessionExpiry } from "./matrix-device-session.ts";

type Target = {
  owner: DomainIdentity; agent: string; deviceServiceId: string; executorId: string;
  roomId: string; hostDevice: string; agentUserId: string;
};
type Initializer = {
  executorId: string; agentPrincipal: string; deviceId: string; userId: string; initializer: true;
};
type Credential = Omit<Initializer, "initializer"> & {
  accessToken: string; expiresAt: number; sessionId: string;
};
type Operator = {
  enabled?: boolean;
  config: Parameters<typeof verifyMatrixBindingRequest>[1];
  pg: { query(sql: string, args: unknown[]): Promise<{ rows: Record<string, unknown>[] }> };
  rpc: Rpc;
  mas: Pick<MasAuthority, "userStatus" | "session" | "introspect" | "personalSessionStatus"
    | "personalActorSessions" | "synapseJoinedRooms">;
  // Trusted service verifies operator approval, signed possession and replay,
  // enrollment epoch/key, verified host fingerprint, sole DM, other session
  // families and receiving guard. current() must invalidate on any drift.
  verifyHost(action: "enroll" | "renew", pins: Readonly<Target>): Promise<{ request: Request; current(): boolean }>;
  whoami(token: string): Promise<unknown>;
  adopt(credential: Credential, initializer: Initializer | null): true;
  close(): void;
};

function requireProof(value: unknown): asserts value {
  if (!value) throw Error("personal_mac_unconfirmed");
}

// One autocommit read after external waits. The 0686 definers independently
// lock and recheck registration pins on each write. Never hold locks over MAS.
const live = `select jsonb_build_object('lease',c.lease_id,'term',c.executor_term,
    'publisher',(select q.publisher_device from atum_private.personal_mac_registrations q
      where q.owner_id=$1 and q.agent=$2 and q.service=$3 and q.executor=$4)) as result
  from atum_private.device_services s
  left join atum_private.agent_home_current_executor($1,$2) c on c.executor=$4 and c.device_service=$3
  where (atum.agent_home_cloud_only_status()->'enabled')='false'::jsonb
    and atum.owner_mcp_human_binding($5,$6)=$1
    and s.owner_principal=$1 and s.device_service_id=$3 and s.platform='macos'
    and s.state='active' and s.matrix_device_id=$7
    and ($8::text is null or exists (
      select from atum.matrix_executors e join atum_private.personal_mac_registrations p on p.executor=e.id
      where e.owner=$1 and e.agent=$2 and e.id=$4 and e.state=$8 and e.operation_id=$9
        and e.session_id is not distinct from $10 and e.host_device=$7 and e.device=$11
        and p.service=$3 and p.room=$12 and p.key_id=s.identity_key_id and p.enrollment_epoch=s.enrollment_epoch
        and (e.state<>'active' or e.expires_at>clock_timestamp())))`;

/** One operator-reserved executor. The trusted caller generates and retains
 * executorId before the first attempt. On uncertainty reconcile that exact
 * reservation and MAS inventory. No HTTP entry point or automatic retry. */
export function personalMacEnrollment(target: Target, deps: Operator) {
  const { agent, deviceServiceId, executorId, roomId, hostDevice, agentUserId } = target;
  const owner = Object.freeze({ ...target.owner });
  const pins = Object.freeze({ ...target, owner });
  const { principal, issuer, subject } = owner;
  const { mas, config } = deps;
  const deviceId = "ATUM_MAC_" + executorId;
  const tuple = [principal, agent, deviceServiceId, executorId, roomId];
  const identity = { executorId, agentPrincipal: agent, deviceId, userId: agentUserId };
  const query = async (sql: string, args: unknown[]) => {
    const { rows } = await deps.pg.query(sql, args);
    requireProof(rows.length === 1);
    return rows[0]!.result;
  };
  let closed = false, busy = false, enrolled = false, closeFailed = false;
  function close() {
    if (closed && !closeFailed) return;
    closed = true;
    try { deps.close(); closeFailed = false; } catch { closeFailed = true; }
  }

  async function run(action: "enroll" | "renew" | "withdraw") {
    const renew = action === "renew";
    let proof: Awaited<ReturnType<Operator["verifyHost"]>>;
    let operation: string | null = null, prior: string | null = null, actor: string;
    let lease: string | null = null, publisher: string | null = null;
    function current() {
      requireProof(!closed && deps.enabled === true && proof.current() === true);
    }
    async function check(state: string | null, session: string | null) {
      current();
      const auth = await verifyMatrixBindingRequest(proof.request, config, mas);
      requireProof(auth.clientId === config.macCombinedClientId && auth.issuer === issuer
        && auth.subject === subject && auth.deviceId === hostDevice);
      requireProof(await mas.userStatus({ issuer, masUser: subject }) === "active");
      if (operation) requireProof(await mas.userStatus({ issuer, masUser: actor }) === "active");
      const joined = await mas.synapseJoinedRooms?.(agentUserId);
      requireProof(Array.isArray(joined) && joined.length === 1 && joined[0] === roomId);
      const row = await query(live, [principal, agent, deviceServiceId, executorId, issuer,
        subject, hostDevice, state, operation, session, deviceId, roomId]);
      requireProof(isPlainObject(row) && auth.expiresAt * 1000 > Date.now());
      if (renew) {
        requireProof(typeof row.lease === "string" && UUID_LOWER_RE.test(row.lease) && Number.isSafeInteger(row.term)
          && typeof row.publisher === "string" && row.publisher);
        publisher = row.publisher;
        const value = row.lease + ":" + row.term;
        lease ??= value;
        requireProof(value === lease);
      }
      current();
    }
    const lifecycle = matrixExecutorAuthority({
      userStatus: b => mas.userStatus(b),
      async session(kind, binding) {
        if (kind === "revoke") {
          await mas.session("revoke", binding);
          requireProof(await mas.personalSessionStatus?.(binding.sessionId) === "revoked");
          return;
        }
        current();
        const sessions = await mas.personalActorSessions?.(actor);
        requireProof(Array.isArray(sessions));
        // The registered publisher mints its own short session for this actor
        // during a send. Rotation leaves it alone. Any other device is foreign.
        const held = renew ? sessions.filter(s => matrixScopeDevices(s.scope).join() !== publisher) : sessions;
        requireProof(renew ? held.length === 1 && held[0]!.id === prior : !held.length);
        await check(renew ? "rotating" : "creating", prior);
        current();
        const result = await mas.session(kind, binding);
        if (renew) requireProof(isPlainObject(result) && isPlainObject(result.data) && result.data.id === prior);
        return result;
      },
    }, deps.rpc, () => {}, {
      async begin(kind, checkedActor) {
        if (kind === "revoke") {
          close();
          const b = await query("select atum_private.personal_mac_withdraw($1,$2,$3) as result",
            [principal, agent, executorId]);
          requireProof(isPlainObject(b) && b.agentPrincipal === agent && b.deviceId === deviceId &&
            b.issuer === issuer && b.userId === agentUserId && (b.action === "done" || b.action === "pending"
              || (b.action === "revoke" && typeof b.sessionId === "string" && /^[a-zA-Z0-9]{1,255}$/.test(b.sessionId))));
          return b;
        }
        current();
        requireProof(checkedActor && checkedActor !== subject);
        if (!renew) {
          const existing = await mas.personalActorSessions?.(checkedActor);
          requireProof(Array.isArray(existing) && existing.length === 0);
        }
        await check(null, null);
        current();
        const b = await query(renew ? "select atum_private.personal_mac_renew($1,$2,$3,$4,$5) as result"
          : "select atum_private.personal_mac_enroll($1,$2,$3,$4,$5) as result", tuple);
        requireProof(isPlainObject(b) && b.action === (renew ? "rotate" : "create")
          && b.deviceId === deviceId && b.agentPrincipal === agent && b.userId === agentUserId
          && b.issuer === issuer && b.masUser === checkedActor
          && typeof b.operationId === "string" && UUID_LOWER_RE.test(b.operationId)
          && (renew ? typeof b.sessionId === "string" && /^[a-zA-Z0-9]{1,255}$/.test(b.sessionId) : b.sessionId === null));
        operation = b.operationId;
        actor = checkedActor;
        prior = renew ? String(b.sessionId) : null;
        return b;
      },
      async verify(session, token, expiresAt) {
        current();
        requireProof(!/[\s\0]/.test(token));
        const claims = await mas.introspect(token);
        const validUntil = personalSessionExpiry(claims, issuer, actor, deviceId, expiresAt);
        current();
        const me = await deps.whoami(token);
        requireProof(isPlainObject(me) && me.user_id === agentUserId && me.device_id === deviceId && me.is_guest !== true);
        requireProof(await mas.personalSessionStatus?.(session) === "active");
        await check(renew ? "rotating" : "creating", prior);
        requireProof(validUntil > Date.now());
        return validUntil;
      },
      async finish(op, session, expiresAt, late) {
        // The shared compensation path records the known ID only after withdrawal.
        if (!late) current();
        return (await query("select atum_private.personal_mac_finish($1,$2,$3,$4,$5) as result",
          [principal, executorId, op, session, new Date(expiresAt).toISOString()])) === true;
      },
      async activate(sessionId, accessToken, expiresAt) {
        await check("active", sessionId);
        let initializer: Initializer | null = null;
        if (!renew) {
          current();
          const result = await query("select atum_private.personal_mac_initialize($1,$2,$3,$4,$5) as result", tuple);
          requireProof(isPlainObject(result) && result.initializer === true && result.executorId === executorId
            && result.agentPrincipal === agent && result.userId === agentUserId && result.deviceId === deviceId);
          initializer = { ...identity, initializer: true };
        }
        requireProof(await mas.personalSessionStatus?.(sessionId) === "active");
        await check("active", sessionId);
        current();
        requireProof(expiresAt > Date.now() && deps.adopt({ ...identity, sessionId, accessToken, expiresAt }, initializer) === true);
      },
    });
    if (action !== "withdraw") {
      requireProof(!closed && deps.enabled === true && config.macCombinedClientId && config.issuer === issuer
        && mas.personalSessionStatus && mas.personalActorSessions && mas.synapseJoinedRooms);
      proof = await deps.verifyHost(action, pins);
      await check(null, null);
    }
    await lifecycle.enroll(owner, executorId, action === "withdraw", undefined, agent);
  }

  const withdraw = async () => {
    try { await run("withdraw"); requireProof(!closeFailed); }
    catch { throw Error("personal_mac_withdraw_unconfirmed"); }
  };
  const issue = async (action: "enroll" | "renew") => {
    requireProof(!closed && !busy && (action === "renew" || !enrolled)
      && (deps.enabled === true || (enrolled && action === "renew")));
    busy = true;
    try { await run(action); enrolled = true; }
    catch {
      if (!closed && action === "renew") await withdraw().catch(() => {});
      if (!closed) close();
      throw Error("personal_mac_unconfirmed");
    } finally { busy = false; }
  };
  return { enroll: () => issue("enroll"), renew: () => issue("renew"), withdraw };
}
