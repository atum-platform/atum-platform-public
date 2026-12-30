import { isIPv4, isIPv6 } from "node:net";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority } from "./matrix-authority.ts";

export interface MatrixPeopleSearchDependencies {
  mas: Pick<MasAuthority, "userByEmail" | "userMatrixId" | "synapseUserAccountData">;
  consume(owner: string): Promise<{ allowed: boolean; retryAfterSeconds: number }>;
}

const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/u;
const MATRIX_USER = /^@[^:\s]+:[^\s]+$/u;
const MATRIX_LOCALPART = /^[a-z0-9._=\/+-]+$/u;
const DNS_LABEL = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$/u;
const IPV6_LITERAL_CHARS = /^[0-9A-Fa-f:.]+$/u;
const MATRIX_PORT = /^[1-9][0-9]{0,4}$/u;

function isValidPort(portStr: string): boolean {
  if (!MATRIX_PORT.test(portStr)) return false;
  const port = Number(portStr);
  return Number.isInteger(port) && port >= 1 && port <= 65535;
}

function isValidMatrixServerName(serverName: string): boolean {
  if (serverName.length === 0) return false;
  if (serverName.startsWith("[")) {
    const close = serverName.indexOf("]");
    if (close < 2) return false;
    const literal = serverName.slice(1, close);
    if (!IPV6_LITERAL_CHARS.test(literal) || !isIPv6(literal)) return false;
    const rest = serverName.slice(close + 1);
    if (rest.length === 0) return true;
    return rest.startsWith(":") && isValidPort(rest.slice(1));
  }
  const colon = serverName.lastIndexOf(":");
  const host = colon === -1 ? serverName : serverName.slice(0, colon);
  if (colon !== -1 && !isValidPort(serverName.slice(colon + 1))) return false;
  if (host.length === 0 || host.length > 253) return false;
  if (isIPv4(host)) return true;
  const labels = host.split(".");
  return labels.every((label) => DNS_LABEL.test(label));
}

function isValidMatrixUserId(key: string): boolean {
  if (key.length > 255 || Buffer.byteLength(key, "utf8") > 255 || !key.startsWith("@")) return false;
  const colon = key.indexOf(":");
  if (colon <= 1) return false;
  const localpart = key.slice(1, colon);
  const serverName = key.slice(colon + 1);
  return MATRIX_LOCALPART.test(localpart) && isValidMatrixServerName(serverName);
}

const isPlainObject = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function isDiscoverable(accountData: Record<string, unknown>): boolean {
  const value = accountData["io.atum.profile.discovery"];
  return !(isPlainObject(value) && value.enabled === false);
}

/**
 * Fail-closed: returns true when `otherMatrixUser` is ignored OR when `m.ignored_user_list`
 * is malformed (missing `ignored_users`, non-object map, invalid Matrix user ID key or >255 chars,
 * or any entry value that is not a plain empty `{}` object).
 */
function ignoresUser(accountData: Record<string, unknown>, otherMatrixUser: string): boolean {
  if (!Object.hasOwn(accountData, "m.ignored_user_list") || accountData["m.ignored_user_list"] === undefined) {
    return false;
  }
  const entry = accountData["m.ignored_user_list"];
  if (!isPlainObject(entry) || !Object.hasOwn(entry, "ignored_users") || !isPlainObject(entry.ignored_users)) {
    return true;
  }
  const ignoredUsers = entry.ignored_users;
  for (const [key, value] of Object.entries(ignoredUsers)) {
    if (!isValidMatrixUserId(key)) {
      return true;
    }
    if (!isPlainObject(value) || Object.keys(value).length !== 0) {
      return true;
    }
  }
  return Object.hasOwn(ignoredUsers, otherMatrixUser);
}

function miss() {
  return { kind: "search" as const, matrixUser: null };
}

async function guardUpstream<T>(read: () => Promise<T>): Promise<T> {
  try {
    return await read();
  } catch (error) {
    if (error instanceof MatrixAuthorityError) throw error;
    throw new MatrixAuthorityError(503);
  }
}

/** Thin seam around MAS's exact user-email lookup. Name/handle search stays in Synapse. */
export function matrixPeopleSearch(dependencies: MatrixPeopleSearchDependencies) {
  return async (owner: DomainIdentity, input: unknown) => {
    if (!input || typeof input !== "object" || Array.isArray(input) ||
      Object.keys(input).length !== 1 || !Object.hasOwn(input, "email")) throw new MatrixAuthorityError(400);
    const raw = (input as { email?: unknown }).email;
    if (typeof raw !== "string" || raw !== raw.trim() || raw !== raw.toLowerCase() ||
      raw.length > 254 || !EMAIL.test(raw)) throw new MatrixAuthorityError(400);
    const limit = await dependencies.consume(owner.principal).catch(() => null);
    if (!limit) throw new MatrixAuthorityError(503);
    if (!limit.allowed) throw new MatrixAuthorityError(429, undefined, limit.retryAfterSeconds);
    const { userByEmail, userMatrixId, synapseUserAccountData } = dependencies.mas;
    if (!userByEmail || !userMatrixId || !synapseUserAccountData) {
      throw new MatrixAuthorityError(503);
    }
    const found = await guardUpstream(() => userByEmail(raw));
    if (!found) return miss();
    if (typeof found.matrixUser !== "string" || !MATRIX_USER.test(found.matrixUser)) {
      throw new MatrixAuthorityError(503);
    }
    const searcherMatrixUser = await guardUpstream(() =>
      userMatrixId({ issuer: owner.issuer, masUser: owner.subject }),
    );
    if (typeof searcherMatrixUser !== "string" || !MATRIX_USER.test(searcherMatrixUser)) {
      throw new MatrixAuthorityError(503);
    }
    const readAccountData = async (matrixUser: string): Promise<Record<string, unknown>> => {
      const data = await guardUpstream(() => synapseUserAccountData(matrixUser));
      if (!isPlainObject(data)) throw new MatrixAuthorityError(503);
      return data;
    };
    const [targetData, searcherData] = searcherMatrixUser === found.matrixUser
      ? await readAccountData(found.matrixUser).then((data) => [data, data] as const)
      : await Promise.all([readAccountData(found.matrixUser), readAccountData(searcherMatrixUser)]);
    if (!isDiscoverable(targetData)) return miss();
    if (ignoresUser(targetData, searcherMatrixUser)) return miss();
    if (ignoresUser(searcherData, found.matrixUser)) return miss();
    return { kind: "search" as const, matrixUser: found.matrixUser };
  };
}
