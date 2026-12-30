import { randomBytes } from "node:crypto";

import { graphServiceToken, invalidateServiceAccountToken, machineUserToken, type OpenCloudPrivateConfig } from "./opencloud-private.ts";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const OPAQUE = /^[A-Za-z0-9$._:-]{1,512}$/u;
const USER_ID = /^[A-Za-z0-9-]{1,255}$/u;
const SHARE_PERMISSION_ID = /^[A-Za-z0-9$._-]{1,255}:[A-Za-z0-9$._-]{1,255}:[A-Za-z0-9-]{1,255}$/u;
const USER_PERMISSION_ID = /^u:[A-Za-z0-9-]{1,255}$/u;
const GROUP_PERMISSION_ID = /^g:[A-Za-z0-9-]{1,255}$/u;
const MAX_JSON_BYTES = 64 * 1024;
const CUSTODIAN_USERNAME = /^[A-Z][A-Z0-9]{2,63}$/u;

export const COMPANY_SPACE_VIEWER_ROLE = "a8d5fe5e-96e3-418d-825b-534dbdf22b99";
export const COMPANY_SPACE_EDITOR_ROLE = "58c63c02-1d89-4572-916a-870abc5a1b7d";
export const COMPANY_SPACE_MANAGER_ROLE = "312c0871-5ef7-4b3a-85b6-0e4074c64049";
export const COMPANY_CUSTODIAN_SPACE_ADMIN_ROLE = "2aadd357-682c-406b-8874-293091995fdd";

export interface CompanySpaceConfig extends OpenCloudPrivateConfig {
  graphOrigin: string;
  companySpaceQuotaBytes: number;
  companyCustodianUsername: string;
  graphApplicationId: string;
}

export interface CompanySpace {
  id: string;
  name: string;
  alias: string;
  quotaBytes: number;
  rootResource: { storage: string; space: string; opaque: string };
}

interface GraphPermission {
  id: string;
  roles: string[];
  userIds: string[];
}

interface CompanyCustodian {
  userId: string;
  token: string;
}

export class CompanySpaceError extends Error {
  readonly code: string;
  readonly retry: boolean;

  constructor(code: string, retry: boolean) {
    super(code);
    this.code = code;
    this.retry = retry;
  }
}

function fail(code: string, retry = false): never {
  throw new CompanySpaceError(code, retry);
}

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function permissionId(value: unknown): value is string {
  return typeof value === "string"
    && [SHARE_PERMISSION_ID, USER_PERMISSION_ID, GROUP_PERMISSION_ID].some(pattern => pattern.test(value));
}

async function boundedJson(response: Response): Promise<unknown> {
  const length = response.headers.get("content-length");
  if (length !== null && (!/^\d+$/u.test(length) || Number(length) > MAX_JSON_BYTES)) {
    await response.body?.cancel();
    return fail("company_space_graph_response_invalid");
  }
  if (!response.body) return fail("company_space_graph_response_invalid");
  const reader = response.body.getReader();
  const parts: Uint8Array[] = [];
  let size = 0;
  try {
    for (;;) {
      const item = await reader.read();
      if (item.done) break;
      size += item.value.byteLength;
      if (size > MAX_JSON_BYTES) {
        await reader.cancel();
        return fail("company_space_graph_response_invalid");
      }
      parts.push(item.value);
    }
  } finally {
    reader.releaseLock();
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const part of parts) {
    bytes.set(part, offset);
    offset += part.byteLength;
  }
  try {
    return JSON.parse(new TextDecoder().decode(bytes));
  } catch {
    return fail("company_space_graph_response_invalid");
  }
}

function graphUrl(config: CompanySpaceConfig, path: string): URL {
  const origin = new URL(config.graphOrigin);
  if (!["http:", "https:"].includes(origin.protocol) || origin.username || origin.password || origin.search || origin.hash) {
    return fail("company_space_config_invalid");
  }
  return new URL(`graph/${path}`, origin);
}

async function graph(
  config: CompanySpaceConfig,
  token: string,
  path: string,
  init: RequestInit = {},
  request: typeof fetch = fetch,
): Promise<Response> {
  try {
    const response = await request(graphUrl(config, path), {
      ...init,
      redirect: "error",
      signal: AbortSignal.timeout(15_000),
      headers: {
        "x-access-token": token,
        accept: "application/json",
        ...(init.headers ?? {}),
      },
    });
    if (response.status === 401) invalidateServiceAccountToken(config, token);
    return response;
  } catch {
    return fail("company_space_graph_transport", true);
  }
}

function graphFailure(response: Response, operation: string): never {
  return fail(
    `company_space_${operation}_http_${response.status}`,
    response.status === 408 || response.status === 429 || response.status >= 500,
  );
}

function checkedSpace(value: unknown, alias: string, name: string, quotaBytes: number): CompanySpace {
  if (!object(value)) return fail("company_space_graph_space_invalid");
  const quota = object(value.quota) ? value.quota : undefined;
  if (
    typeof value.id !== "string" ||
    !OPAQUE.test(value.id) ||
    value.driveType !== "project" ||
    value.driveAlias !== alias ||
    value.name !== name ||
    !quota ||
    Number(quota.total) !== quotaBytes
  ) {
    return fail("company_space_graph_space_mismatch");
  }
  const parts = value.id.split("$");
  if (parts.length !== 2 || parts.some(part => !/^[!-#%-~]{1,255}$/u.test(part))) {
    return fail("company_space_graph_space_invalid");
  }
  return { id: value.id, name, alias, quotaBytes,
    rootResource: { storage: parts[0]!, space: parts[1]!, opaque: parts[1]! } };
}

function checkedPermissions(value: unknown): GraphPermission[] {
  if (!object(value) || !Array.isArray(value.value) || value.value.length > 200) {
    return fail("company_space_graph_permissions_invalid");
  }
  return value.value.map(raw => {
    if (!object(raw) || !permissionId(raw.id)
      || !Array.isArray(raw.roles)
      || !object(raw.grantedToV2)) {
      return fail("company_space_graph_permissions_invalid");
    }
    const roles = raw.roles.filter((role): role is string => typeof role === "string" && UUID.test(role));
    if (roles.length !== raw.roles.length || roles.length !== 1) return fail("company_space_graph_permissions_invalid");
    let userIds: string[] = [];
    if (raw.grantedToV2.user !== undefined) {
      if (!object(raw.grantedToV2.user) || typeof raw.grantedToV2.user.id !== "string"
        || !USER_ID.test(raw.grantedToV2.user.id)
        || (USER_PERMISSION_ID.test(raw.id) && raw.id !== `u:${raw.grantedToV2.user.id}`)
        || GROUP_PERMISSION_ID.test(raw.id)) {
        return fail("company_space_graph_permissions_invalid");
      }
      userIds = [raw.grantedToV2.user.id];
    } else if (raw.grantedToV2.group !== undefined) {
      if (!object(raw.grantedToV2.group) || typeof raw.grantedToV2.group.id !== "string"
        || !USER_ID.test(raw.grantedToV2.group.id)
        || (GROUP_PERMISSION_ID.test(raw.id) && raw.id !== `g:${raw.grantedToV2.group.id}`)
        || USER_PERMISSION_ID.test(raw.id)) {
        return fail("company_space_graph_permissions_invalid");
      }
    } else return fail("company_space_graph_permissions_invalid");
    return { id: raw.id, roles, userIds };
  });
}

function aliasFor(companyId: string): string {
  if (!UUID.test(companyId)) return fail("company_space_company_invalid");
  return `project/atum-company-${companyId}`;
}

function checkedName(name: string): string {
  if (name !== name.trim() || [...name].length < 1 || [...name].length > 120 || /[\u0000-\u001f\u007f]/u.test(name)) {
    return fail("company_space_name_invalid");
  }
  return name;
}

function checkedQuota(value: number): number {
  if (!Number.isSafeInteger(value) || value < 2 ** 20 || value > 2 ** 44) {
    return fail("company_space_quota_invalid");
  }
  return value;
}

function checkedCustodianUser(value: unknown, username: string): string {
  if (!object(value) || typeof value.id !== "string" || !USER_ID.test(value.id)
    || value.onPremisesSamAccountName !== username) {
    return fail("company_space_custodian_user_mismatch");
  }
  return value.id;
}

function checkedCustodianRole(value: unknown, userId: string, applicationId: string): boolean {
  if (!object(value) || !Array.isArray(value.value) || value.value.length > 2) {
    return fail("company_space_custodian_role_invalid");
  }
  const roles = value.value.map(raw => {
    if (!object(raw) || typeof raw.appRoleId !== "string" || !UUID.test(raw.appRoleId)
      || raw.principalId !== userId || raw.resourceId !== applicationId) {
      return fail("company_space_custodian_role_invalid");
    }
    return raw.appRoleId;
  });
  if (roles.length > 1) return fail("company_space_custodian_role_invalid");
  return roles[0] === COMPANY_CUSTODIAN_SPACE_ADMIN_ROLE;
}

/**
 * OpenCloud 7.2.5 service accounts deliberately have a reduced node permission
 * set. They can administer accounts/roles and perform Atum's protected byte
 * operations, but the gateway cannot grant one the mandatory initial full
 * manager share on a new project Space. Reconcile one passwordless-in-practice
 * ordinary account instead: its generated password is discarded, its role is
 * pinned here, and only private machine authentication ever acts as it.
 */
async function reconcileCustodian(
  config: CompanySpaceConfig,
  guard: () => Promise<void>,
  serviceToken: string,
  request: typeof fetch,
  userTokenProvider: (userId: string) => Promise<string>,
): Promise<CompanyCustodian> {
  const username = config.companyCustodianUsername;
  if (!CUSTODIAN_USERNAME.test(username) || !UUID.test(config.graphApplicationId)) {
    return fail("company_space_config_invalid");
  }
  const userPath = `v1.0/users/${encodeURIComponent(username)}`;
  await guard();
  let response = await graph(config, serviceToken, userPath, {}, request);
  if (response.status === 404) {
    await guard();
    const create = await graph(config, serviceToken, "v1.0/users", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        displayName: "Atum Company Drive Custodian",
        onPremisesSamAccountName: username,
        passwordProfile: { password: randomBytes(36).toString("base64url") },
      }),
    }, request);
    if (create.status === 201) response = create;
    else if (create.status === 409) {
      await guard();
      response = await graph(config, serviceToken, userPath, {}, request);
    } else return graphFailure(create, "custodian_create");
  }
  if (!response.ok) return graphFailure(response, "custodian_lookup");
  const userId = checkedCustodianUser(await boundedJson(response), username);
  const rolesPath = `v1.0/users/${encodeURIComponent(userId)}/appRoleAssignments`;
  await guard();
  let roles = await graph(config, serviceToken, rolesPath, {}, request);
  if (!roles.ok) return graphFailure(roles, "custodian_role_lookup");
  if (!checkedCustodianRole(await boundedJson(roles), userId, config.graphApplicationId)) {
    await guard();
    const assigned = await graph(config, serviceToken, rolesPath, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        appRoleId: COMPANY_CUSTODIAN_SPACE_ADMIN_ROLE,
        principalId: userId,
        resourceId: config.graphApplicationId,
      }),
    }, request);
    if (assigned.status !== 201 && assigned.status !== 409) return graphFailure(assigned, "custodian_role_assign");
    await assigned.body?.cancel();
    await guard();
    roles = await graph(config, serviceToken, rolesPath, {}, request);
    if (!roles.ok || !checkedCustodianRole(await boundedJson(roles), userId, config.graphApplicationId)) {
      return fail("company_space_custodian_role_unconfirmed", true);
    }
  }
  await guard();
  const token = await userTokenProvider(userId);
  await guard();
  return { userId, token };
}

export async function companySpaceSession(
  config: CompanySpaceConfig,
  guard: () => Promise<void>,
  request: typeof fetch = fetch,
  tokenProvider: () => Promise<string> = () => graphServiceToken(config),
  custodianProvider?: () => Promise<CompanyCustodian>,
  userTokenProvider: (userId: string) => Promise<string> = userId => machineUserToken(config, userId),
) {
  checkedQuota(config.companySpaceQuotaBytes);
  await guard();
  const token = await tokenProvider();
  const custodian = await (custodianProvider?.() ?? reconcileCustodian(config, guard, token, request, userTokenProvider));
  if (!USER_ID.test(custodian.userId) || !custodian.token || /[\s\0]/u.test(custodian.token)) {
    return fail("company_space_custodian_invalid");
  }

  const listSpaces = async (alias: string, name: string): Promise<CompanySpace[]> => {
    await guard();
    const url = new URL("v1.0/drives", "https://graph.invalid/");
    // OpenCloud 7.2.5 only translates driveType and id OData filters to CS3.
    // A driveAlias filter is silently ignored, which also returns the service
    // account's personal drive. Narrow to project drives server-side, then match
    // the immutable Atum alias in the bounded response.
    url.searchParams.set("$filter", "driveType eq 'project'");
    const response = await graph(config, token, `${url.pathname.slice(1)}${url.search}`, {}, request);
    if (!response.ok) return graphFailure(response, "lookup");
    const value = await boundedJson(response);
    // The pinned Graph handler renders JSON null when no drive matches.
    if (value === null) return [];
    if (!object(value) || !Array.isArray(value.value) || value.value.length > 200) {
      return fail("company_space_graph_space_invalid");
    }
    const matching = value.value.filter(space => {
      if (!object(space)) return fail("company_space_graph_space_invalid");
      if (space.driveAlias === undefined || space.driveAlias === null) return false;
      if (typeof space.driveAlias !== "string") return fail("company_space_graph_space_invalid");
      return space.driveAlias === alias;
    });
    return matching.map(space => checkedSpace(space, alias, name, config.companySpaceQuotaBytes));
  };

  const reconcileSpace = async (companyId: string, displayName: string): Promise<CompanySpace> => {
    const alias = aliasFor(companyId);
    const name = checkedName(`${displayName} · Attachments`);
    const existing = await listSpaces(alias, name);
    if (existing.length > 1) return fail("company_space_graph_duplicate");
    if (existing.length === 1) return existing[0]!;

    await guard();
    const response = await graph(config, custodian.token, "v1.0/drives", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        name,
        driveAlias: alias,
        description: "Atum Team Space company attachments",
        quota: { total: config.companySpaceQuotaBytes },
      }),
    }, request);
    if (response.status === 409) {
      const raced = await listSpaces(alias, name);
      if (raced.length === 1) return raced[0]!;
    }
    if (response.status !== 201) return graphFailure(response, "create");
    return checkedSpace(await boundedJson(response), alias, name, config.companySpaceQuotaBytes);
  };

  const permissions = async (spaceId: string): Promise<GraphPermission[]> => {
    if (!OPAQUE.test(spaceId)) return fail("company_space_id_invalid");
    await guard();
    const response = await graph(
      config,
      token,
      `v1beta1/drives/${encodeURIComponent(spaceId)}/root/permissions`,
      {},
      request,
    );
    if (!response.ok) return graphFailure(response, "permissions");
    return checkedPermissions(await boundedJson(response));
  };

  const reconcileMember = async (
    spaceId: string,
    userId: string,
    role: typeof COMPANY_SPACE_VIEWER_ROLE | typeof COMPANY_SPACE_EDITOR_ROLE | typeof COMPANY_SPACE_MANAGER_ROLE | null,
  ): Promise<void> => {
    if (!OPAQUE.test(spaceId) || !USER_ID.test(userId)) return fail("company_space_member_invalid");
    const current = (await permissions(spaceId)).filter(permission => permission.userIds.includes(userId));
    const actorToken = custodian.token;

    if (role === null) {
      for (const permission of current) {
        await guard();
        const response = await graph(
          config,
          actorToken,
          `v1beta1/drives/${encodeURIComponent(spaceId)}/root/permissions/${encodeURIComponent(permission.id)}`,
          { method: "DELETE" },
          request,
        );
        if (response.status !== 204 && response.status !== 404) return graphFailure(response, "member_remove");
      }
      if ((await permissions(spaceId)).some(permission => permission.userIds.includes(userId))) {
        return fail("company_space_member_remove_unconfirmed", true);
      }
      return;
    }

    if (![COMPANY_SPACE_VIEWER_ROLE, COMPANY_SPACE_EDITOR_ROLE, COMPANY_SPACE_MANAGER_ROLE].includes(role)) {
      return fail("company_space_role_invalid");
    }
    if (current.length > 1) return fail("company_space_member_duplicate");
    if (current.length === 1) {
      if (current[0]!.roles[0] === role) return;
      await guard();
      const response = await graph(
        config,
        actorToken,
        `v1beta1/drives/${encodeURIComponent(spaceId)}/root/permissions/${encodeURIComponent(current[0]!.id)}`,
        { method: "DELETE" },
        request,
      );
      if (response.status !== 204 && response.status !== 404) return graphFailure(response, "member_remove");
      if ((await permissions(spaceId)).some(permission => permission.userIds.includes(userId))) {
        return fail("company_space_member_remove_unconfirmed", true);
      }
    }

    await guard();
    const response = await graph(config, actorToken, `v1beta1/drives/${encodeURIComponent(spaceId)}/root/invite`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        recipients: [{ "@libre.graph.recipient.type": "user", objectId: userId }],
        roles: [role],
      }),
    }, request);
    if (!response.ok) return graphFailure(response, "member_invite");

    const confirmed = (await permissions(spaceId)).filter(permission => permission.userIds.includes(userId));
    if (confirmed.length !== 1 || confirmed[0]!.roles[0] !== role) {
      return fail("company_space_member_unconfirmed", true);
    }
  };

  return { custodianId: custodian.userId, reconcileSpace, reconcileMember, permissions };
}

