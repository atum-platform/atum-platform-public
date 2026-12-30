import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";

/** Canonical enrichment for native name/global/company invite results. An allocated
 * discoverable identity is visible without a room or company relationship (owner
 * 2026-11-09). SQL-known relationships retain their existing visibility. Opted-out
 * unlinked IDs and unknown IDs remain indistinguishable; exact @handle resolution
 * stays separate. Transport failures are errors, never missing handles. */
export const CONTACT_HANDLES_MAX = 50;
/** 50 IDs of at most 255 bytes, quotes and commas, with room to spare. */
export const CONTACT_HANDLES_BODY_BYTES = 16 * 1024;

export interface MatrixAliasContact {
  matrixUser: string;
  handle: string | null;
  status?: "resolved" | "not_visible" | "unknown";
  generation?: number | null;
}

export interface MatrixAliasContactsDependencies {
  rpc: Rpc;
  mas: Pick<MasAuthority, "userMatrixId" | "synapseJoinedRooms" | "userDiscoveryEnabled">;
  now?: () => number;
  /** How long a joined-rooms or discovery read is reused (default 60 s). Never longer: rooms change. */
  cacheMs?: number;
  /** Concurrent Synapse reads in one request (default 6). */
  concurrency?: number;
}

const MATRIX_USER = /^@[a-z0-9._=/-]{1,255}:[A-Za-z0-9.-]{1,253}(?::[0-9]{1,5})?$/u;
const HANDLE = /^[a-z][a-z0-9_]{2,31}$/u;

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);
const matrixUser = (value: unknown): value is string =>
  typeof value === "string" && value.length <= 255 && Buffer.byteLength(value, "utf8") <= 255 && MATRIX_USER.test(value);
const unavailable = (): never => { throw new MatrixAuthorityError(503); };

function parseInput(input: unknown): { users: string[]; v2: boolean } {
  if (!object(input) || !Object.keys(input).every(key=>key==="matrixUsers" || key==="schemaVersion")
    || input.schemaVersion!==undefined && input.schemaVersion!==2 || !Object.hasOwn(input, "matrixUsers")) throw new MatrixAuthorityError(400);
  const users = input.matrixUsers;
  if (!Array.isArray(users) || users.length < 1 || users.length > CONTACT_HANDLES_MAX || !users.every(matrixUser)
    || new Set(users).size !== users.length) throw new MatrixAuthorityError(400);
  return {users:users as string[],v2:input.schemaVersion===2};
}

interface SqlContact { matrixUser: string; handle: string | null; generation:number|null; linked: boolean }

function parseSql(value: unknown, requested: readonly string[]): { caller: string | null; contacts: SqlContact[]; revision:number } {
  if (!object(value) || !Object.keys(value).every(key=>["caller","contacts","revision"].includes(key)) || !Object.hasOwn(value, "caller") || !Array.isArray(value.contacts)
    || !(value.caller === null || matrixUser(value.caller)) || value.contacts.length !== requested.length) return unavailable();
  const contacts = value.contacts.map((entry, index): SqlContact => {
    if (!object(entry) || !Object.keys(entry).every(key=>["matrixUser","handle","generation","linked"].includes(key)) || entry.matrixUser !== requested[index]
      || !(entry.handle === null || (typeof entry.handle === "string" && HANDLE.test(entry.handle)))
      || typeof entry.linked !== "boolean" || entry.generation!==undefined && entry.handle!==null &&
        (typeof entry.generation!=="number" || !Number.isSafeInteger(entry.generation) || entry.generation<1)) return unavailable();
    return { matrixUser: entry.matrixUser as string, handle: entry.handle as string | null, generation:entry.handle===null ? null : Number(entry.generation ?? 1), linked: entry.linked };
  });
  const revision=value.revision ?? 0;
  if (typeof revision!=="number" || !Number.isSafeInteger(revision) || revision<0 || contacts.some(c=>c.handle!==null && (!Number.isSafeInteger(c.generation) || c.generation!<1))) return unavailable();
  return { caller: value.caller as string | null, contacts, revision };
}

export function matrixAliasContacts(dependencies: MatrixAliasContactsDependencies) {
  const now = dependencies.now ?? Date.now;
  const cacheMs = dependencies.cacheMs ?? 60_000;
  const concurrency = Math.max(1, dependencies.concurrency ?? 6);
  const MAX_ENTRIES = 1_000;
  const discovery = new Map<string, { at: number; value: boolean }>();

  const remember = <T>(cache: Map<string, { at: number; value: T }>, key: string, value: T) => {
    if (cache.size >= MAX_ENTRIES) cache.delete(cache.keys().next().value as string);
    cache.set(key, { at: now(), value });
    return value;
  };
  const fresh = <T>(cache: Map<string, { at: number; value: T }>, key: string): T | undefined => {
    const hit = cache.get(key);
    if (!hit) return undefined;
    if (now() - hit.at < cacheMs) return hit.value;
    cache.delete(key);
    return undefined;
  };
  const guard = <T>(read: () => Promise<T>): Promise<T> => read().catch((error: unknown) => {
    if (error instanceof MatrixAuthorityError) throw error;
    throw new MatrixAuthorityError(503);
  });
  const discoverable = async (user: string): Promise<boolean> => {
    const hit = fresh(discovery, user);
    if (hit !== undefined) return hit;
    const read = dependencies.mas.userDiscoveryEnabled;
    if (!read) return unavailable();
    const value = await guard(() => read(user));
    if (typeof value !== "boolean") return unavailable();
    return remember(discovery, user, value);
  };

  return async (owner: DomainIdentity, input: unknown, accepted?: () => void): Promise<{ contacts: MatrixAliasContact[]; schemaVersion?:2; revision?:number }> => {
    const {users:requested,v2} = parseInput(input);
    accepted?.();
    const sql = parseSql(await guard(() => dependencies.rpc("alias_directory_contacts", {
      p_owner: owner.principal,
      p_matrix_users: requested,
    })), requested);

    const allowed = new Set<string>();
    const candidates: SqlContact[] = [];
    for (const contact of sql.contacts) {
      if (contact.handle === null) continue;
      if (contact.linked) allowed.add(contact.matrixUser);
      else candidates.push(contact);
    }
    if (candidates.length > 0) {
      let next=0;
      const worker=async()=>{
        while(next<candidates.length){
          const contact=candidates[next++]!;
          if(await discoverable(contact.matrixUser))allowed.add(contact.matrixUser);
        }
      };
      await Promise.all(Array.from({ length: Math.min(concurrency, candidates.length) }, worker));
    }
    return { ...(v2 ? {schemaVersion:2 as const,revision:sql.revision}:{}), contacts: sql.contacts.map(({matrixUser:user,handle,generation,linked}) => {
      const visible=handle!==null && allowed.has(user);
      return {matrixUser:user,handle:visible ? handle:null,...(v2 ? {
        status:visible ? "resolved" as const : !linked || handle===null ? "unknown" as const : "not_visible" as const,
        generation:visible ? generation:null,
      }:{})};
    })};
  };
}
