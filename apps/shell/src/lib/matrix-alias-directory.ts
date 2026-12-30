import {
  MatrixAuthorityError,
  matrixRpcError,
  type DomainIdentity,
  type Rpc,
} from "./matrix-authority.ts";

/** The longest wait a rename refusal can name: 0208's 30 days, and a day's margin. */
const RENAME_WAIT_MAX_SECONDS = 31 * 86400;

/**
 * Only alias RPCs classify SQL invalid_parameter_value as caller input. Two refusals keep a
 * reason (spec/public-handles/v1): claims and renames before the owner approves the naming
 * policy, and a second rename inside 0208's 30 days, with the seconds left as Retry-After.
 */
export function matrixAliasRpcError(error: { code?: string; message?: string; details?: string }): MatrixAuthorityError {
  if (error.code === "22023") return new MatrixAuthorityError(400);
  if (error.code === "42501" && error.message === "alias_claims_closed")
    return new MatrixAuthorityError(403, undefined, undefined, undefined, "alias_claims_closed");
  if (error.code === "PT429" && error.message === "alias_rename_too_soon") {
    const wait = Number(error.details);
    return new MatrixAuthorityError(429, undefined,
      Number.isSafeInteger(wait) && wait >= 1 && wait <= RENAME_WAIT_MAX_SECONDS ? wait : RENAME_WAIT_MAX_SECONDS,
      undefined, "alias_rename_too_soon");
  }
  return matrixRpcError(error);
}

/**
 * Alias transport seam. The Matrix domain has already authenticated the MAS
 * token and resolved `owner`; this module deliberately accepts neither a
 * caller-named owner nor a caller-named target principal.
 */
export type MatrixAliasResource = {
  kind: "alias";
  action: "check" | "lookup" | "search" | "contacts" | "claim" | "current" | "rename" | "invite" | "accept";
};

/**
 * Injectable after MAS owner resolution by matrixDomainHandler. `accepted` is called once,
 * as soon as the request's input is valid and before any directory RPC: the domain starts
 * recording the caller's own Matrix ID (0177) only then, so a malformed request costs no
 * MAS or database read.
 */
export type MatrixAliasDirectory = (
  owner: DomainIdentity,
  resource: MatrixAliasResource,
  input: unknown,
  accepted?: () => void,
) => Promise<unknown>;

export interface MatrixAliasCheck {
  handle: string | null;
  available: boolean;
  code: string | null;
}

export interface MatrixAliasLookup {
  handle: string | null;
  state: "invalid" | "available" | "unavailable" | "assigned";
  principal?: string;
  kind?: "human" | "agent" | "app" | "organization";
  generation?: number;
  matrixUser?: string | null;
}

export interface MatrixAliasClaim {
  handle: string;
  state: "assigned";
  principal: string;
  generation: number;
  replayed?: true;
}

/** A rename (0208): the new assignment, and the handle it replaced (now held 30 days). */
export interface MatrixAliasRename extends MatrixAliasClaim {
  previous: string;
}

/** The authenticated human or selected active assistant's assigned alias. */
export interface MatrixAliasCurrent {
  handle: string;
  generation: number;
}

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const HANDLE = /^[a-z][a-z0-9_]{2,31}$/;
const MATRIX_USER = /^@[^\s:]{1,255}:[^\s]{1,1024}$/;
const KINDS = new Set(["human", "agent", "app", "organization"]);
const LOOKUP_STATES = new Set(["invalid", "available", "unavailable", "assigned"]);
const CHECK_CODES = new Set([
  "alias_invalid",
  "alias_bot_suffix_required",
  "alias_bot_suffix_reserved",
  "alias_reserved",
  "alias_unavailable",
]);

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);
const uuid = (value: unknown): value is string =>
  typeof value === "string" && UUID.test(value);
const ownKeys = (value: Record<string, unknown>, keys: readonly string[]) =>
  Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key));
const boundedString = (value: unknown, maximum: number): value is string =>
  typeof value === "string" && value.length > 0 && Buffer.byteLength(value, "utf8") <= maximum;
const handleInput = (value: unknown): value is string => boundedString(value, 33);
const validHandle = (value: unknown): value is string => typeof value === "string" && HANDLE.test(value);
const safeGeneration = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 1;

function unavailable(): never {
  throw new MatrixAuthorityError(503);
}

function call(rpc: Rpc, name: string, args: Record<string, unknown>): Promise<unknown> {
  return rpc(name, args).catch((error: unknown) => {
    if (error instanceof MatrixAuthorityError) throw error;
    throw new MatrixAuthorityError(503);
  });
}

function checkInput(input: unknown): { handle: string; assistantId?: string } {
  if (!object(input) || !Object.keys(input).every((key) => key === "handle" || key === "assistantId")
    || !Object.hasOwn(input, "handle") || !handleInput(input.handle)
    || (Object.hasOwn(input, "assistantId") && !uuid(input.assistantId)))
    throw new MatrixAuthorityError(400);
  return !Object.hasOwn(input, "assistantId")
    ? { handle: input.handle }
    : { handle: input.handle, assistantId: input.assistantId as string };
}

function lookupInput(input: unknown): { handle: string } {
  if (!object(input) || !ownKeys(input, ["handle"]) || !handleInput(input.handle))
    throw new MatrixAuthorityError(400);
  return { handle: input.handle };
}

function claimInput(input: unknown): { handle: string; requestId: string; assistantId?: string } {
  if (!object(input) || !Object.keys(input).every((key) => key === "handle" || key === "requestId" || key === "assistantId")
    || !Object.hasOwn(input, "handle") || !Object.hasOwn(input, "requestId")
    || !handleInput(input.handle) || !uuid(input.requestId)
    || (Object.hasOwn(input, "assistantId") && !uuid(input.assistantId)))
    throw new MatrixAuthorityError(400);
  return !Object.hasOwn(input, "assistantId")
    ? { handle: input.handle, requestId: input.requestId }
    : { handle: input.handle, requestId: input.requestId, assistantId: input.assistantId as string };
}

function renameInput(input: unknown): { handle: string; from: string; requestId: string; assistantId?: string } {
  if (!object(input) || !Object.keys(input).every((key) => ["handle", "from", "requestId", "assistantId"].includes(key))
    || !Object.hasOwn(input, "handle") || !Object.hasOwn(input, "from") || !Object.hasOwn(input, "requestId")
    || !handleInput(input.handle) || !handleInput(input.from) || !uuid(input.requestId)
    || (Object.hasOwn(input, "assistantId") && !uuid(input.assistantId)))
    throw new MatrixAuthorityError(400);
  const rename = { handle: input.handle, from: input.from, requestId: input.requestId };
  return !Object.hasOwn(input, "assistantId") ? rename : { ...rename, assistantId: input.assistantId as string };
}

function currentInput(input: unknown): { assistantId?: string } {
  if (!object(input) || !Object.keys(input).every((key) => key === "assistantId")
    || (Object.hasOwn(input, "assistantId") && !uuid(input.assistantId)))
    throw new MatrixAuthorityError(400);
  return Object.hasOwn(input, "assistantId") ? { assistantId: input.assistantId as string } : {};
}

/** The roster is owner-scoped in SQL. It is not returned, so only its binding fields are read. */
async function targetFor(
  rpc: Rpc,
  owner: DomainIdentity,
  assistantId: string | undefined,
): Promise<{ target: string; kind: "human" | "agent" }> {
  if (assistantId === undefined) return { target: owner.principal, kind: "human" };
  const projection = await call(rpc, "matrix_agents_projection", { p_owner: owner.principal });
  if (!Array.isArray(projection)) unavailable();
  let target: string | undefined;
  for (const record of projection) {
    // Retired agents are deliberately absent from the real projection. A stale
    // record remains structurally recognizable but can never be selected.
    if (!object(record) || !uuid(record.id) || !uuid(record.principal)
      || (record.status !== "active" && record.status !== "retired")) unavailable();
    if (record.status === "active" && record.id.toLowerCase() === assistantId.toLowerCase()) {
      if (target !== undefined) unavailable();
      target = record.principal;
    }
  }
  if (target === undefined) throw new MatrixAuthorityError(404);
  return { target, kind: "agent" };
}

function aliasCheck(value: unknown): MatrixAliasCheck {
  if (!object(value) || !ownKeys(value, ["handle", "available", "code"])
    || !(value.handle === null || validHandle(value.handle)) || typeof value.available !== "boolean"
    || !(value.code === null || (boundedString(value.code, 128) && CHECK_CODES.has(value.code)))
    || (value.available !== (value.code === null))) unavailable();
  return { handle: value.handle, available: value.available, code: value.code };
}

function aliasLookup(value: unknown): MatrixAliasLookup {
  if (!object(value) || typeof value.state !== "string" || !LOOKUP_STATES.has(value.state)
    || !(value.handle === null || validHandle(value.handle))) unavailable();
  if (value.state === "assigned") {
    if (!ownKeys(value, ["handle", "state", "principal", "kind", "generation", "matrixUser"])
      || !validHandle(value.handle) || !uuid(value.principal) || typeof value.kind !== "string" || !KINDS.has(value.kind)
      || !safeGeneration(value.generation) || !(value.matrixUser === null || (boundedString(value.matrixUser, 1024) && MATRIX_USER.test(value.matrixUser))))
      unavailable();
    return { handle: value.handle, state: "assigned", principal: value.principal, kind: value.kind as NonNullable<MatrixAliasLookup["kind"]>,
      generation: value.generation, matrixUser: value.matrixUser };
  }
  if (!ownKeys(value, ["handle", "state"]) || (value.state === "invalid") !== (value.handle === null)) unavailable();
  return { handle: value.handle, state: value.state as Exclude<MatrixAliasLookup["state"], "assigned"> };
}

function aliasClaim(value: unknown): MatrixAliasClaim {
  if (!object(value) || !Object.keys(value).every((key) => ["handle", "state", "principal", "generation", "replayed"].includes(key))
    || !(ownKeys(value, ["handle", "state", "principal", "generation"])
      || (ownKeys(value, ["handle", "state", "principal", "generation", "replayed"]) && value.replayed === true))
    || !validHandle(value.handle) || value.state !== "assigned"
    || !uuid(value.principal) || !safeGeneration(value.generation)
  ) unavailable();
  return value.replayed === true
    ? { handle: value.handle, state: "assigned", principal: value.principal, generation: value.generation, replayed: true }
    : { handle: value.handle, state: "assigned", principal: value.principal, generation: value.generation };
}

function aliasRename(value: unknown): MatrixAliasRename {
  if (!object(value) || !Object.keys(value).every((key) => ["handle", "state", "principal", "generation", "previous", "replayed"].includes(key))
    || !(ownKeys(value, ["handle", "state", "principal", "generation", "previous"])
      || (ownKeys(value, ["handle", "state", "principal", "generation", "previous", "replayed"]) && value.replayed === true))
    || !validHandle(value.handle) || !validHandle(value.previous) || value.handle === value.previous
    || value.state !== "assigned" || !uuid(value.principal) || !safeGeneration(value.generation)
  ) unavailable();
  const rename = { handle: value.handle, state: "assigned" as const, principal: value.principal, generation: value.generation,
    previous: value.previous };
  return value.replayed === true ? { ...rename, replayed: true } : rename;
}

function aliasCurrent(value: unknown): MatrixAliasCurrent | null {
  if (value === null) return null;
  if (!object(value) || !ownKeys(value, ["handle", "generation"])
    || !validHandle(value.handle) || !safeGeneration(value.generation)) unavailable();
  return { handle: value.handle, generation: value.generation };
}

/**
 * Calls only alias RPCs: 0154's alias_of and alias_claim, 0208's alias_rename, and 0177's owner-bound
 * alias_directory_check and alias_directory_lookup, which count each check and lookup
 * against the signed-in owner (a spent budget is PT429, answered as 429 with
 * Retry-After). SQL remains the alias registry and policy authority; this adapter only
 * owns HTTP-shaped input, the authenticated target binding, and public response
 * validation.
 */
export function matrixAliasDirectory(
  rpc: Rpc,
  options: {
    peopleSearch?: (owner: DomainIdentity, input: unknown) => Promise<unknown>;
    /** Handles for people the caller already knows (spec/public-handles/v1.1). It validates its own input and calls `accepted`. */
    contacts?: (owner: DomainIdentity, input: unknown, accepted?: () => void) => Promise<unknown>;
    /** Personal "join Atum" invitations (0558): invite an address, accept a link. */
    contactInvitations?: { invite(owner: DomainIdentity, input: unknown): Promise<unknown>;
      accept(owner: DomainIdentity, input: unknown): Promise<unknown> };
  } = {},
): MatrixAliasDirectory {
  return async (owner, resource, input, accepted) => {
    if (resource.kind !== "alias") throw new MatrixAuthorityError(400);
    if (resource.action === "search") {
      if (!options.peopleSearch) throw new MatrixAuthorityError(503);
      accepted?.();
      return options.peopleSearch(owner, input);
    }
    if (resource.action === "contacts") {
      if (!options.contacts) throw new MatrixAuthorityError(503);
      return options.contacts(owner, input, accepted);
    }
    if (resource.action === "invite" || resource.action === "accept") {
      if (!options.contactInvitations) throw new MatrixAuthorityError(503);
      accepted?.();
      return resource.action === "invite"
        ? options.contactInvitations.invite(owner, input)
        : options.contactInvitations.accept(owner, input);
    }
    if (resource.action === "lookup") {
      const { handle } = lookupInput(input);
      accepted?.();
      return aliasLookup(await call(rpc, "alias_directory_lookup", { p_owner: owner.principal, p_handle: handle }));
    }
    if (resource.action === "check") {
      const { handle, assistantId } = checkInput(input);
      accepted?.();
      const selected = await targetFor(rpc, owner, assistantId);
      return aliasCheck(await call(rpc, "alias_directory_check", {
        p_owner: owner.principal,
        p_handle: handle,
        p_kind: selected.kind,
      }));
    }
    if (resource.action === "current") {
      const { assistantId } = currentInput(input);
      accepted?.();
      const selected = await targetFor(rpc, owner, assistantId);
      return aliasCurrent(await call(rpc, "alias_of", { p_principal: selected.target }));
    }
    if (resource.action === "claim") {
      const { handle, requestId, assistantId } = claimInput(input);
      accepted?.();
      const selected = await targetFor(rpc, owner, assistantId);
      return aliasClaim(await call(rpc, "alias_claim", {
        p_owner: owner.principal,
        p_target: selected.target,
        p_handle: handle,
        p_request: requestId,
      }));
    }
    if (resource.action === "rename") {
      const { handle, from, requestId, assistantId } = renameInput(input);
      accepted?.();
      const selected = await targetFor(rpc, owner, assistantId);
      return aliasRename(await call(rpc, "alias_rename", {
        p_owner: owner.principal,
        p_target: selected.target,
        p_from: from,
        p_handle: handle,
        p_request: requestId,
      }));
    }
    throw new MatrixAuthorityError(400);
  };
}
