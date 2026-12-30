import { createHash, timingSafeEqual } from "node:crypto";
import { z } from "zod";
import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";
import { readBoundedJson } from "./http-body.ts";

const uuid = z.string().regex(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u);
const eventId = z.string().regex(/^\$[!-~]{1,511}$/u);
const queryText = z.string().trim().min(1).max(256);
const room = z.object({ roomId: z.string().startsWith("!"), targetId: uuid, displayName: z.string().nullable(),
  kind: z.enum(["channel", "dm", "group_dm"]),
  peer: z.object({ matrixUser: z.string().nullable(), handle: z.string().nullable() }).nullish() });
const scope = z.object({ matrixUser: z.string().nullable(), rooms: z.array(room),
  members: z.array(z.object({ memberRef: z.string(), matrixUser: z.string().startsWith("@"), handle: z.string().nullish() })) });
const message = z.object({ event_id: eventId, room_id: z.string(), sender: z.string(),
  origin_server_ts: z.number().int(), content: z.object({ body: z.string() }).passthrough() }).passthrough();
const file = z.object({ file: z.object({ file_id: uuid, v: z.union([z.literal(1), z.literal(2)]) }).passthrough() }).passthrough();
const cursor = z.string().regex(/^[A-Za-z0-9_-]{1,4096}$/u);
const postingPolicy = z.object({ requestId: uuid, announcement: z.boolean(), expectedChannelGeneration: z.number().int().positive(),
  postMemberRefs: z.array(z.string().min(1).max(128)).max(100) }).strict();
const draft = {
  requestId: uuid,
  sendAt: z.string().datetime({ offset: true }),
  body: z.string().max(12000).refine(value => !!value.trim() && !value.includes("\u0000")),
  formattedBody: z.string().max(16000).refine(value => !value.includes("\u0000")).optional(),
  threadRootEventId: eventId.optional(),
};
const create = z.object({ ...draft, targetKind: z.enum(["channel", "conversation"]), targetId: uuid }).strict();
const edit = z.object({ ...draft, expectedRevision: z.number().int().positive() }).strict();
const cancel = z.object({ requestId: uuid, expectedRevision: z.number().int().positive() }).strict();

export type TeamSpaceWave2Action = "team-space-capabilities" | "team-space-search" | "team-space-file-search"
  | "team-space-moderation" | "team-space-scheduled" | "team-space-scheduled-post" | "team-space-scheduled-cancel";

const headers = { "cache-control": "private, no-store", "content-type": "application/json", vary: "Atum-Company-Wire" };
export const TEAM_SPACE_BRIDGE_PATH = "/_matrix/client/unstable/io.atum.team_space/v1";
type Env = Record<string, string | undefined>;
export function teamSpaceWave2Capabilities(env: Env) {
  const workspace = env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true";
  const matrix = workspace && env.ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED === "true";
  const bridge = matrix && validBridgeToken(env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN) && !!env.ATUM_MATRIX_HOMESERVER_URL;
  return {
    messageSearch: bridge && env.ATUM_TEAM_SPACE_MESSAGE_SEARCH === "true",
    fileSearch: matrix && env.ATUM_MATRIX_COMPANY_DRIVE_FILES_ENABLED === "true" && env.ATUM_TEAM_SPACE_FILE_SEARCH === "true",
    scheduledPosts: bridge && env.ATUM_TEAM_SPACE_SCHEDULED_POSTS === "true",
    channelModeration: matrix && env.ATUM_TEAM_SPACE_MODERATION === "true"
      && env.ATUM_TEAM_SPACE_CONTROLLER_SCHEMA_6_READY === "true",
  };
}

function parse<T>(schema: z.ZodType<T>, value: unknown, status: 400 | 503 = 400): T {
  const decoded = schema.safeParse(value);
  if (!decoded.success) throw new MatrixAuthorityError(status);
  return decoded.data;
}

async function readBody(request: Request): Promise<unknown> {
  if (!request.headers.get("content-type")?.match(/^application\/json(?:\s*;|$)/iu))
    throw new MatrixAuthorityError(400);
  try {
    return await readBoundedJson(request, 65536, { requireBody: true, fatalUtf8: true });
  } catch { throw new MatrixAuthorityError(400); }
}

export function matrixOrigin(value: string | undefined): string {
  try {
    const url = new URL(value ?? "");
    if (url.protocol === "https:" && !url.username && !url.password && url.pathname === "/" && !url.search && !url.hash)
      return url.origin;
  } catch { /* Invalid configuration. */ }
  throw new MatrixAuthorityError(503);
}

export async function matrixJson(fetcher: typeof fetch, origin: string, path: string, token: string, payload?: unknown, bridgeToken?: string) {
  try {
    const response = await fetcher(origin + path, { method: payload === undefined ? "GET" : "POST",
      redirect: "error", cache: "no-store", signal: AbortSignal.timeout(8000),
      headers: { authorization: `Bearer ${token}`, ...(payload === undefined ? {} : { "content-type": "application/json" }),
        ...(bridgeToken ? { "x-atum-team-space-bridge": bridgeToken } : {}) },
      ...(payload === undefined ? {} : { body: JSON.stringify(payload) }) });
    if (!response.ok) {
      await response.body?.cancel();
      if (response.status === 429) throw new MatrixAuthorityError(429, undefined, 1);
      throw new MatrixAuthorityError(response.status === 401 ? 401 : 503);
    }
    return await response.json() as unknown;
  } catch (error) {
    if (error instanceof MatrixAuthorityError) throw error;
    throw new MatrixAuthorityError(503);
  }
}

function day(value: string): number {
  const date = Date.parse(`${value}T00:00:00Z`);
  if (!/^\d{4}-\d{2}-\d{2}$/u.test(value) || !Number.isFinite(date) || new Date(date).toISOString().slice(0, 10) !== value)
    throw new MatrixAuthorityError(400);
  return date;
}

function localDayStart(date: number, zone: Intl.DateTimeFormat | undefined): number {
  if (!zone) return date;
  // Find the first instant of the calendar day, including DST changes at midnight.
  const label = new Date(date).toISOString().slice(0, 10);
  let left = date - 86400000;
  let right = date + 86400000;
  while (left < right) {
    const mid = Math.floor((left + right) / 2);
    const parts = zone.formatToParts(mid);
    const fields = Object.fromEntries(parts.map(part => [part.type, part.value]));
    const local = `${fields.year!.padStart(4, "0")}-${fields.month}-${fields.day}`;
    if (local < label) left = mid + 1;
    else right = mid;
  }
  return left;
}

export function parseMessageSearch(query: string, timeZone = "UTC") {
  let zone: Intl.DateTimeFormat | undefined;
  try {
    if (timeZone !== "UTC") zone = new Intl.DateTimeFormat("en-US", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" });
  } catch { throw new MatrixAuthorityError(400); }
  const operators: Record<"from" | "in", Array<{ value: string; exclude: boolean }>> = { from: [], in: [] };
  const terms: Array<{ value: string; exclude: boolean; phrase: boolean }> = [];
  let after: number | undefined;
  let before: number | undefined;
  const oneDay = 86400000;
  const tokens = query.match(/(?:[^"\s]+|"[^"]*")+/gu) ?? [];
  for (let index = 0; index < tokens.length; index++) {
    const current = tokens[index]!;
    const token = /^-?(?:from|in|after|before|on):$/iu.test(current) && tokens[index + 1]
      ? current + tokens[++index] : current;
    if ((token.match(/"/gu)?.length ?? 0) > 2) throw new MatrixAuthorityError(400);
    const exclude = token.startsWith("-");
    const text = exclude ? token.slice(1) : token;
    const filter = /^(from|in|after|before|on):(.*)$/iu.exec(text);
    const literal = filter?.[2] ?? text;
    const phrase = literal.startsWith('"') && literal.endsWith('"');
    const value = (phrase ? literal.slice(1, -1) : literal).trim();
    if (!value || value.includes('"')) throw new MatrixAuthorityError(400);
    const op = filter?.[1]?.toLowerCase();
    if (op === "from" || op === "in") operators[op].push({ value, exclude });
    else if (op) {
      if (exclude) throw new MatrixAuthorityError(400);
      const date = day(value);
      if (op !== "before") after = Math.max(after ?? -Infinity, localDayStart(date + (op === "after" ? oneDay : 0), zone));
      if (op !== "after") before = Math.min(before ?? Infinity, localDayStart(date + (op === "on" ? oneDay : 0), zone));
    } else {
      if (!phrase && value.includes("*") && !/^[\p{L}\p{N}_.-]+\*$/u.test(value)) throw new MatrixAuthorityError(400);
      terms.push({ value, exclude, phrase });
    }
  }
  // The tokenizer skips unmatched quotes, so account for every quote explicitly.
  if ((query.match(/"/gu)?.length ?? 0) !== tokens.reduce((n, token) => n + (token.match(/"/gu)?.length ?? 0), 0)
    || !tokens.length || tokens.length > 32) throw new MatrixAuthorityError(400);
  return { ...operators, terms, before, after };
}

function selection<T>(values: T[], filters: Array<{ value: string; exclude: boolean }>, matches: (item: T, filter: string) => boolean) {
  const include = filters.filter(item => !item.exclude);
  const exclude = filters.filter(item => item.exclude);
  return values.filter(item => (!include.length || include.some(filter => matches(item, filter.value)))
    && !exclude.some(filter => matches(item, filter.value)));
}

function cursorValue(value: string | undefined) {
  if (!value) return null;
  try { return JSON.parse(Buffer.from(parse(cursor, value), "base64url").toString("utf8")) as unknown; }
  catch { throw new MatrixAuthorityError(400); }
}
function encodeCursor(value: unknown) { return Buffer.from(JSON.stringify(value)).toString("base64url"); }

async function messageSearch(owner: DomainIdentity, company: string, request: Request, rpc: Rpc, origin: string, bridgeToken: string, fetcher: typeof fetch) {
  const input = parse(z.object({ query: queryText, timeZone: z.string().min(1).max(128).optional(), cursor: cursor.optional(), limit: z.number().int().min(1).max(50).default(25) }).strict(),
    await readBody(request));
  const grammar = parseMessageSearch(input.query, input.timeZone);
  const readScope = async () => parse(scope, await rpc("team_space_search_scope", { p_actor: owner.principal, p_company: company }), 503);
  const initial = await readScope();
  const token = /^Bearer ([^\s]{1,16384})$/u.exec(request.headers.get("x-atum-matrix-authorization") ?? "")?.[1];
  if (!token || !initial.matrixUser) throw new MatrixAuthorityError(401);
  const whoami = parse(z.object({ user_id: z.string() }), await matrixJson(fetcher, origin, "/_matrix/client/v3/account/whoami", token), 503);
  if (whoami.user_id !== initial.matrixUser) throw new MatrixAuthorityError(401);
  const targets = selection(initial.rooms, grammar.in, (candidate, value) =>
    candidate.targetId === value || candidate.roomId === value
    || candidate.displayName?.toLowerCase() === value.replace(/^#/u, "").toLowerCase()
    || candidate.displayName?.toLowerCase().replace(/\s+/gu, "-") === value.replace(/^#/u, "").toLowerCase()
    || candidate.peer?.matrixUser === value || candidate.peer?.handle === value.replace(/^@/u, ""));
  const roomLimit = 100;
  const eligibility = z.object({ rooms: z.array(z.string()), partial: z.boolean() });
  const selected = targets.slice(0, roomLimit);
  const eligible = parse(eligibility, await matrixJson(fetcher, origin, TEAM_SPACE_BRIDGE_PATH + "/search-scope",
    token, { rooms: selected.map(item => item.roomId) }, bridgeToken), 503);
  const partial = eligible.partial || targets.length > roomLimit;
  const joinedRooms = new Set(eligible.rooms);
  const rooms = selected.map(item => item.roomId).filter(roomId => joinedRooms.has(roomId));
  const digest = createHash("sha256").update(JSON.stringify([company, owner.principal, input.query, input.timeZone ?? "UTC", rooms])).digest("hex");
  const continuation = input.cursor ? parse(z.object({ digest: z.literal(digest), next: z.string().max(2700) }), cursorValue(input.cursor)) : null;
  const matchesSender = (member: z.infer<typeof scope>["members"][number], value: string) =>
    member.matrixUser === value || member.memberRef === value
      || member.handle === value.replace(/^@/u, "")
      || member.matrixUser.startsWith(`@${value.replace(/^@/u, "")}:`);
  const hasSenderInclusion = grammar.from.some(item => !item.exclude);
  const matchedSenders = [...new Set(selection(initial.members, grammar.from, matchesSender).map(member => member.matrixUser))];
  if (!rooms.length || (hasSenderInclusion && !matchedSenders.length)
    || (grammar.after ?? -Infinity) >= (grammar.before ?? Infinity))
    return { schemaVersion: 1, items: [], nextCursor: null, partial };
  const excludedSenders = [...new Set(initial.members.filter(member =>
    grammar.from.some(filter => filter.exclude && matchesSender(member, filter.value))).map(member => member.matrixUser))];
  const page = parse(z.object({ items: z.array(message), next: z.string().nullable() }),
    await matrixJson(fetcher, origin, TEAM_SPACE_BRIDGE_PATH + "/search-history", token, {
      rooms, after: grammar.after, before: grammar.before, limit: input.limit, terms: grammar.terms,
      senders: hasSenderInclusion ? matchedSenders : undefined, excludedSenders,
      cursor: continuation?.next,
    }, bridgeToken), 503);
  const hitRooms = [...new Set(page.items.map(item => item.room_id))].filter(roomId => rooms.includes(roomId));
  const joined = hitRooms.length ? parse(eligibility,
    await matrixJson(fetcher, origin, TEAM_SPACE_BRIDGE_PATH + "/search-scope", token, { rooms: hitRooms }, bridgeToken), 503)
    : { rooms: [], partial: false };
  const current = await readScope();
  const currentRooms = new Map(current.rooms.filter(item => joined.rooms.includes(item.roomId)).map(item => [item.roomId, item]));
  const visible = page.items.flatMap(item => {
    const target = currentRooms.get(item.room_id);
    if (!target) return [];
    return [{ roomId: target.roomId, targetId: target.targetId, displayName: target.displayName, kind: target.kind,
      eventId: item.event_id, sender: item.sender, sentAtMs: item.origin_server_ts, body: item.content.body }];
  });
  return { schemaVersion: 1, items: visible, partial: partial || joined.partial,
    nextCursor: page.next ? encodeCursor({ digest, next: page.next }) : null };
}

export function teamSpaceWave2(rpc: Rpc, env: Env, fetcher = fetch) {
  return async (owner: DomainIdentity, request: Request, action: TeamSpaceWave2Action, companyId?: string, resourceId?: string) => {
    const capabilities = teamSpaceWave2Capabilities(env);
    if (request.headers.get("Atum-Company-Wire") !== "1.13") throw new MatrixAuthorityError(404);
    const url = new URL(request.url);
    if (action !== "team-space-file-search" && url.search) throw new MatrixAuthorityError(400);
    const moderationReady = async () => capabilities.channelModeration
      && await rpc("team_space_moderation_ready", {}) === true;
    const respond = (result: unknown, extra?: Record<string, string>) => Response.json(result, { headers: { ...headers, ...extra } });
    if (action === "team-space-capabilities") {
      if (request.method !== "GET") throw new MatrixAuthorityError(400);
      const channelModeration = await moderationReady();
      return respond({ schemaVersion: 1, ...capabilities, channelModeration }, {
        "Atum-Team-Space-Message-Search": capabilities.messageSearch ? "1" : "0",
        "Atum-Team-Space-File-Search": capabilities.fileSearch ? "1" : "0",
        "Atum-Team-Space-Scheduled-Posts": capabilities.scheduledPosts ? "1" : "0",
        "Atum-Team-Space-Channel-Moderation": channelModeration ? "1" : "0",
      });
    }
    const company = parse(uuid, companyId);
    const args = { p_actor: owner.principal, p_company: company };
    if (action === "team-space-search") {
      if (!capabilities.messageSearch) throw new MatrixAuthorityError(503);
      if (request.method !== "POST") throw new MatrixAuthorityError(400);
      return respond(await messageSearch(owner, company, request, rpc, matrixOrigin(env.ATUM_MATRIX_HOMESERVER_URL), env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN!, fetcher));
    }
    if (action === "team-space-file-search") {
      if (!capabilities.fileSearch) throw new MatrixAuthorityError(503);
      if (request.method !== "GET" || new Set(url.searchParams.keys()).size !== [...url.searchParams].length)
        throw new MatrixAuthorityError(400);
      const input = parse(z.object({ q: queryText, cursor: cursor.optional(),
        limit: z.string().regex(/^(?:[1-9]|[1-4][0-9]|50)$/u).optional() }).strict(), Object.fromEntries(url.searchParams));
      const limit = Number(input.limit ?? 25);
      const filePosition = z.object({ id: uuid, version: z.union([z.literal(1), z.literal(2)]) });
      const after = input.cursor ? parse(filePosition, cursorValue(input.cursor)) : null;
      const page = parse(z.object({ items: z.array(file), next: filePosition.nullable() }),
        await rpc("team_space_file_search", { ...args, p_query: input.q, p_limit: limit,
          p_after: after?.id ?? null, p_after_version: after?.version ?? null }), 503);
      return respond({ schemaVersion: 1, items: page.items, nextCursor: page.next ? encodeCursor(page.next) : null });
    }
    if (action === "team-space-moderation") {
      if (!await moderationReady()) throw new MatrixAuthorityError(503);
      if (request.method !== "GET" && request.method !== "POST") throw new MatrixAuthorityError(400);
      const input = request.method === "POST" ? parse(postingPolicy, await readBody(request)) : null;
      return respond(await rpc("team_space_channel_moderation", { ...args, p_channel: parse(uuid, resourceId), p_input: input }));
    }
    if (!capabilities.scheduledPosts) throw new MatrixAuthorityError(503);
    if (action === "team-space-scheduled" && request.method === "GET")
      return respond({ schemaVersion: 1, items: await rpc("team_space_scheduled_command", { ...args, p_action: "list", p_id: null, p_input: null }) });
    if (request.method !== "POST") throw new MatrixAuthorityError(400);
    const cmd = action === "team-space-scheduled" ? "create" : action === "team-space-scheduled-cancel" ? "cancel" : "edit";
    const raw = await readBody(request);
    let payload: unknown;
    if (cmd === "cancel") payload = parse(cancel, raw);
    else {
      const { body, formattedBody, threadRootEventId, ...rest } = cmd === "create" ? parse(create, raw) : parse(edit, raw);
      payload = { ...rest, content: { msgtype: "m.text", body,
        ...(formattedBody === undefined ? {} : { format: "org.matrix.custom.html", formatted_body: formattedBody }),
        ...(threadRootEventId === undefined ? {} : { "m.relates_to": { rel_type: "m.thread", event_id: threadRootEventId,
          is_falling_back: true, "m.in_reply_to": { event_id: threadRootEventId } } }),
      } };
    }
    return respond({ schemaVersion: 1, item: await rpc("team_space_scheduled_command", { ...args, p_action: cmd,
      p_id: cmd === "create" ? null : parse(uuid, resourceId), p_input: payload }) });
  };
}

function validBridgeToken(token: string | undefined): token is string {
  return /^[A-Za-z0-9_-]{32,256}$/u.test(token ?? "");
}

export function teamSpaceBridgeAuthorized(request: Request, token: string | undefined) {
  if (!validBridgeToken(token)) return false;
  const expected = Buffer.from(`Bearer ${token}`);
  const actual = Buffer.from(request.headers.get("authorization") ?? "");
  return expected.length === actual.length && timingSafeEqual(actual, expected);
}

const bridgeInput = z.object({ operation: z.literal("delivery"), id: uuid, lease: uuid }).strict();
export function teamSpaceWave2Bridge(rpc: Rpc, env: Env) {
  return async (request: Request) => {
    if (!teamSpaceBridgeAuthorized(request, env.ATUM_TEAM_SPACE_MATRIX_BRIDGE_TOKEN))
      return Response.json({ error: "matrix_401" }, { status: 401, headers: { ...headers, "cache-control": "no-store" } });
    try {
      if (new URL(request.url).search) throw new MatrixAuthorityError(400);
      const input = parse(bridgeInput, await readBody(request));
      const delivery = await rpc("team_space_scheduled_delivery", { p_id: input.id, p_lease: input.lease });
      return Response.json({ delivery }, { headers });
    } catch (error) {
      const status = error instanceof MatrixAuthorityError && error.status === 400 ? 400 : 503;
      return Response.json({ error: `matrix_${status}` }, { status, headers });
    }
  };
}
