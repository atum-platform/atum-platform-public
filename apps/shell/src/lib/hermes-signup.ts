import { randomUUID } from "node:crypto";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";
import { providerCustody, sealProviderKey, openProviderKey } from "./provider-connection-custody.ts";
import { UUID_LOWER_RE as UUID, exactKeys as exactRecordKeys, isPlainObject as isRecord } from "./http-guards.ts";

const HERMES_DEVICE_ID = /^ATUM_HERMES_[0-9a-f]{32}$/u;
const COMPANY_SESSION_KEYS_COMPANY = [
  "agent", "companyRole", "computer", "deviceId", "generation", "incarnation", "masUser", "owner",
] as const;
const COMPANY_SESSION_KEYS_MEMBER = [
  "agent", "companyRole", "computer", "deviceId", "generation", "incarnation", "masUser", "membershipIncarnation", "owner",
] as const;

export interface CompanyMatrixSessionProjection {
  companyRole: "company-cos" | "member-pair";
  owner: string;
  agent: string;
  masUser: string;
  deviceId: string;
  generation: number;
  computer: string;
  incarnation: string;
  membershipIncarnation?: string;
}

export function parseCompanyMatrixSessionProjection(raw: unknown): CompanyMatrixSessionProjection | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const r = raw as Record<string, unknown>;
  if (r.companyRole !== "company-cos" && r.companyRole !== "member-pair") return null;
  const expectedKeys = r.companyRole === "member-pair" ? COMPANY_SESSION_KEYS_MEMBER : COMPANY_SESSION_KEYS_COMPANY;
  const actualKeys = Object.keys(r);
  if (actualKeys.length !== expectedKeys.length || !expectedKeys.every(k => Object.hasOwn(r, k))) return null;
  if (
    typeof r.owner !== "string" || !UUID.test(r.owner)
    || typeof r.agent !== "string" || !UUID.test(r.agent)
    || typeof r.computer !== "string" || !UUID.test(r.computer)
    || typeof r.incarnation !== "string" || !UUID.test(r.incarnation)
    || typeof r.masUser !== "string" || r.masUser.length < 1 || r.masUser.length > 255
    || typeof r.deviceId !== "string" || !HERMES_DEVICE_ID.test(r.deviceId)
    || r.deviceId !== `ATUM_HERMES_${r.agent.replaceAll("-", "")}`
    || typeof r.generation !== "number" || !Number.isSafeInteger(r.generation) || r.generation < 0
  ) {
    return null;
  }
  if (r.companyRole === "member-pair") {
    if (typeof r.membershipIncarnation !== "string" || !UUID.test(r.membershipIncarnation)) return null;
    return {
      companyRole: "member-pair",
      owner: r.owner,
      agent: r.agent,
      masUser: r.masUser,
      deviceId: r.deviceId,
      generation: r.generation,
      computer: r.computer,
      incarnation: r.incarnation,
      membershipIncarnation: r.membershipIncarnation,
    };
  }
  return {
    companyRole: "company-cos",
    owner: r.owner,
    agent: r.agent,
    masUser: r.masUser,
    deviceId: r.deviceId,
    generation: r.generation,
    computer: r.computer,
    incarnation: r.incarnation,
  };
}

const MAS_SESSION_ID = /^[A-Za-z0-9]{1,255}$/u;

export interface CompanySessionBegin {
  operation: string;
  session: CompanyMatrixSessionProjection;
  revoke: string[];
}

/** Strictly parse `atum.company_s2_session_begin` (0655 §3.4). */
export function parseCompanySessionBegin(raw: unknown): CompanySessionBegin | null {
  if (!isRecord(raw) || !exactRecordKeys(raw, ["schemaVersion", "operation", "session", "revoke"])
    || raw.schemaVersion !== 1 || typeof raw.operation !== "string" || !UUID.test(raw.operation)
    || !Array.isArray(raw.revoke) || raw.revoke.length > 64
    || !raw.revoke.every(id => typeof id === "string" && MAS_SESSION_ID.test(id))
    || new Set(raw.revoke).size !== raw.revoke.length) {
    return null;
  }
  const session = parseCompanyMatrixSessionProjection(raw.session);
  if (!session) return null;
  return { operation: raw.operation, session, revoke: [...raw.revoke] as string[] };
}

function hasDeviceScope(scope: string, deviceId: string): boolean {
  return scope.split(" ").includes(`urn:matrix:org.matrix.msc2967.client:device:${deviceId}`);
}

/** Idempotent MAS session revocation: revoking an already-revoked session confirms terminal state via read-back. */
export async function revokeMasSessionIdempotent(mas: MasAuthority, sessionId: string): Promise<void> {
  try {
    await mas.session("revoke", { sessionId });
  } catch (error) {
    if (mas.personalSessionStatus) {
      const status = await mas.personalSessionStatus(sessionId);
      if (status === "revoked") return;
    }
    throw error;
  }
}

/**
 * Revoke every recorded and active MAS personal session for a company agent's fixed device,
 * then read back the device's active session list to prove zero live sessions remain (§4.4 / §7.3).
 */
export async function revokeCompanyMatrixSessions(
  mas: MasAuthority,
  input: { masUser: string; deviceId: string; sessionIds?: readonly string[] },
): Promise<{ revokedSessionIds: string[] }> {
  if (!mas.personalSessions) throw new Error("runtime_mas_unavailable");
  if (!HERMES_DEVICE_ID.test(input.deviceId)) throw new MatrixAuthorityError(403);
  const toRevoke = new Set<string>(input.sessionIds ?? []);
  const activeBefore = await mas.personalSessions({ masUser: input.masUser, deviceId: input.deviceId });
  for (const existing of activeBefore) {
    if (hasDeviceScope(existing.scope, input.deviceId)) toRevoke.add(existing.id);
  }
  const revokeList = [...toRevoke];
  for (let i = 0; i < revokeList.length; i += 6) {
    await Promise.all(revokeList.slice(i, i + 6).map((sessionId) => revokeMasSessionIdempotent(mas, sessionId)));
  }
  const revokedSessionIds = revokeList;
  const activeAfter = await mas.personalSessions({ masUser: input.masUser, deviceId: input.deviceId });
  if (activeAfter.some(session => hasDeviceScope(session.scope, input.deviceId))) {
    throw new Error("runtime_session_revoke_incomplete");
  }
  return { revokedSessionIds };
}

/** A1 owns placement; K1 owns the per-owner model key. Only sealed Matrix bytes enter SQL. */
export function hermesSignup(rpc: Rpc, mas: MasAuthority, env: Record<string, string | undefined> = process.env) {
  return async (owner: DomainIdentity, agent: string): Promise<"cloud" | "preparing" | "capacity" | "existing_account"> => {
    const placed: any = await rpc("agent_runtime_provision", { p_owner: owner.principal, p_agent: agent });
    if (placed?.state === "capacity") return "capacity";
    if (placed?.state === "legacy") return "existing_account";
    if (placed?.state !== "placed") throw new Error("runtime_provision_invalid");
    const claim = randomUUID();
    const base = { p_owner: owner.principal, p_agent: agent, p_claim: claim };
    const row: any = await rpc("agent_runtime_signup_claim", base);
    if (row?.state === "cloud") return "cloud";
    const custody = providerCustody(env);
    if (!custody || !mas.personalSessions || !mas.ownerDirectRoom) throw new Error("runtime_custody_unavailable");
    if (row?.state === "busy") return "preparing";
    if (!row || typeof row.masUser !== "string" || typeof row.deviceId !== "string") throw new Error("runtime_claim_invalid");
    const aad = `${owner.principal}:${agent}`;
    let session = row.sessionId, sealed = row.sealedSession, expires = row.sessionExpiresAt;
    let token: string;
    if (sealed && Date.parse(expires) > Date.now() + 300_000) {
      token = openProviderKey(sealed, custody, "matrix_runtime", aad);
    } else {
      // Complete bounded enumeration recovers a crash between MAS create and SQL seal.
      // Revoke all sessions on this exact device before a fresh create; unknown outcomes fail closed.
      const sessions = await mas.personalSessions({ masUser: row.masUser, deviceId: row.deviceId });
      const matchingSessions = sessions.filter((old) =>
        old.scope.split(" ").includes(`urn:matrix:org.matrix.msc2967.client:device:${row.deviceId}`),
      );
      for (let i = 0; i < matchingSessions.length; i += 6) {
        await Promise.all(
          matchingSessions.slice(i, i + 6).map((old) => mas.session("revoke", { sessionId: old.id })),
        );
      }
      const created: any = await mas.session("create", { masUser: row.masUser, deviceId: row.deviceId, kind: "hermes", executorId: agent });
      session = created?.data?.id;
      const attrs = created?.data?.attributes;
      token = attrs?.access_token;
      expires = attrs?.expires_at;
      if (typeof session !== "string" || typeof token !== "string" || !Number.isFinite(Date.parse(expires)) || Date.parse(expires) <= Date.now()) throw new Error("runtime_session_invalid");
      sealed = sealProviderKey(token, custody, "matrix_runtime", aad);
    }
    const room = await mas.ownerDirectRoom({ owner, agent: row.matrixUser, token, deviceId: row.deviceId });
    await rpc("agent_runtime_signup_store", { ...base, p_room: room, p_session: session, p_sealed: sealed, p_expires: expires });
    const finished: any = await rpc("agent_runtime_signup_finish", base);
    return finished?.state === "cloud" ? "cloud" : "preparing";
  };
}

/** Open only the envelope authorized by G12's live process credential. */
export function hermesMatrixToken(rpc: Rpc, env: Record<string, string | undefined> = process.env, mas?: MasAuthority) {
  return async (credential: string, onCompanySession?: (revoke: () => Promise<void>) => void): Promise<Record<string, unknown>> => {
    let row: any = await rpc("agent_runtime_matrix_session", { p_credential: credential });
    if (row?.companyRole === "company-cos" || row?.companyRole === "member-pair") {
      if (env.ATUM_COMPANY_S2_RUNTIME_ENABLED !== "true") {
        throw new MatrixAuthorityError(403);
      }
      if (!parseCompanyMatrixSessionProjection(row)) throw new MatrixAuthorityError(403);
      if (!mas || !mas.personalSessions) throw new Error("runtime_mas_unavailable");
      // 0655 §3.4, revoke-then-create. `begin` re-derives the live projection, moves every recorded
      // session of the agent to `revoking`, opens one `issuing` row and names what must be revoked first.
      const begin = parseCompanySessionBegin(await rpc("company_s2_session_begin", { p_credential: credential }));
      if (!begin || JSON.stringify(begin.session) !== JSON.stringify(parseCompanyMatrixSessionProjection(row))) {
        throw new MatrixAuthorityError(403);
      }
      const projection = begin.session;
      // Ledger sessions first, plus bounded device enumeration as belt-and-suspenders; the device must
      // read back empty before anything new is created.
      await revokeCompanyMatrixSessions(mas, { ...projection, sessionIds: begin.revoke });
      for (let i = 0; i < begin.revoke.length; i += 6) {
        await Promise.all(begin.revoke.slice(i, i + 6).map(async (sessionId) => {
          if (mas.personalSessionStatus && await mas.personalSessionStatus(sessionId) !== "revoked") {
            throw new Error("runtime_session_revoke_incomplete");
          }
          const acknowledged = await rpc("company_s2_session_revoked", { p_agent: projection.agent, p_session_id: sessionId });
          if (!isRecord(acknowledged) || acknowledged.schemaVersion !== 1 || acknowledged.revoked !== true) {
            throw new Error("runtime_session_ledger_failed");
          }
        }));
      }
      // Create fresh 24h MAS personal session (expires_in: 86400 via kind: "hermes"); no personal signup.
      const created: any = await mas.session("create", {
        masUser: projection.masUser,
        deviceId: projection.deviceId,
        kind: "hermes",
        executorId: projection.agent,
      });
      const session = created?.data?.id;
      const attrs = created?.data?.attributes;
      try {
        if (
          typeof session !== "string" || !MAS_SESSION_ID.test(session)
          || typeof attrs?.access_token !== "string" || !attrs.access_token
          || /\s/.test(attrs.access_token)
          || typeof attrs?.expires_at !== "string"
          || !Number.isFinite(Date.parse(attrs.expires_at))
          || Date.parse(attrs.expires_at) <= Date.now()
        ) {
          throw new Error("runtime_session_invalid");
        }
        // Recheck live binding authority AFTER MAS I/O before recording or returning.
        const current = await rpc("agent_runtime_matrix_session", { p_credential: credential });
        if (JSON.stringify(parseCompanyMatrixSessionProjection(current)) !== JSON.stringify(projection)) {
          throw new MatrixAuthorityError(403);
        }
        // Record the created session as the one `live` ledger row. SQL refuses while any earlier session is
        // not revoked; on any failure the session just created is revoked before answering.
        const recorded = await rpc("company_s2_session_record", {
          p_credential: credential,
          p_operation: begin.operation,
          p_session_id: session,
          p_expires_at: attrs.expires_at,
        });
        if (!isRecord(recorded) || !exactRecordKeys(recorded, ["schemaVersion", "recorded", "session"])
          || recorded.schemaVersion !== 1 || recorded.recorded !== true
          || JSON.stringify(parseCompanyMatrixSessionProjection(recorded.session)) !== JSON.stringify(projection)) {
          throw new Error("runtime_session_ledger_failed");
        }
        // Two overlapping pulls can both observe an empty device before either creates.
        // Release only if MAS confirms this exact ledger entry is the sole live session.
        const live = (await mas.personalSessions(projection)).filter(item => hasDeviceScope(item.scope, projection.deviceId));
        if (live.length !== 1 || live[0]?.id !== session) throw new Error("runtime_session_rotation_conflict");
        onCompanySession?.(() => revokeMasSessionIdempotent(mas, session));
        return { accessToken: attrs.access_token, expiresAt: attrs.expires_at };
      } catch (error) {
        if (typeof session === "string" && session) {
          await revokeMasSessionIdempotent(mas, session);
        }
        throw error;
      }
    }
    if (row?.companyRole === "company-agent") {
      if (!mas || typeof row.masUser !== "string" || row.deviceId !== `ATUM_HERMES_${row.agent.replaceAll("-", "")}`)
        throw new Error("runtime_binding_invalid");
      // Native MAS device session; no personal signup, private room or owner token.
      const created: any = await mas.session("create", { masUser: row.masUser,
        deviceId: row.deviceId, kind: "hermes", executorId: row.agent });
      const session = created?.data?.id, attrs = created?.data?.attributes;
      try {
        if (typeof session !== "string" || typeof attrs?.access_token !== "string" || !attrs.access_token
            || /\s/.test(attrs.access_token) || !Number.isFinite(Date.parse(attrs.expires_at))
            || Date.parse(attrs.expires_at) <= Date.now()) throw new Error("runtime_session_invalid");
        const current = await rpc("agent_runtime_matrix_session", { p_credential: credential });
        if (JSON.stringify(current) !== JSON.stringify(row)) throw new Error("runtime_binding_changed");
        return { accessToken: attrs.access_token, expiresAt: attrs.expires_at };
      } catch (error) {
        if (typeof session === "string") await mas.session("revoke", { sessionId: session });
        throw error;
      }
    }
    if (Date.parse(row?.expiresAt) < Date.now() + 300_000 && mas) {
      await hermesSignup(rpc, mas, env)({ principal: row.owner, issuer: row.issuer, subject: row.subject }, row.agent);
      // Authority and custody re-read after MAS I/O, never release the prior epoch's token.
      row = await rpc("agent_runtime_matrix_session", { p_credential: credential });
    }
    if (!Number.isFinite(Date.parse(row?.expiresAt)) || Date.parse(row.expiresAt) <= Date.now()) throw new Error("runtime_session_expired");
    const custody = providerCustody(env);
    if (!custody || typeof row?.owner !== "string" || typeof row?.agent !== "string") throw new Error("runtime_custody_unavailable");
    return { accessToken: openProviderKey(row.sealedSession, custody, "matrix_runtime", `${row.owner}:${row.agent}`), expiresAt: row.expiresAt };
  };
}
