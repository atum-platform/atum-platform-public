// MAS side of the owner console's people pages. MAS owns account email truth, the sign-in
// method (a linked upstream provider such as Google, or email + password) and sessions; the
// platform database never stored them. The directory is ONE bulk, paginated walk of each list
// resource (users, user emails, upstream links, upstream providers) per cache period, never a
// call per person. The per-person page adds that one person's sessions.
//
// Everything here is parsing and bounded paging over an injected `read(route)`, so it is tested
// without a network. Session IP addresses are deliberately not kept.

export type MasAdminRead = (route: string) => Promise<unknown>;

export interface MasDirectoryEntry {
  masUser: string;
  username: string | null;
  createdAt: string | null;
  status: "active" | "locked" | "deactivated" | null;
  emails: string[];
  signIn: string[];
}

export type MasDirectory = ReadonlyMap<string, MasDirectoryEntry>;

export interface MasSession {
  kind: "browser" | "app" | "matrix";
  createdAt: string;
  lastActiveAt: string | null;
  finishedAt: string | null;
  device: string;
}

interface Resource { id: string; attributes: Record<string, unknown> }

const ULID = /^[0-9A-HJKMNP-TV-Z]{26}$/u;
const PAGE_SIZE = 100;
/** 50 pages of 100: the directory covers 5,000 accounts, matching the SQL report's cap. */
const MAX_PAGES = 50;

const object = (value: unknown): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value);
const text = (value: unknown, max = 512): string | null =>
  typeof value === "string" && value.length > 0 && value.length <= max ? value : null;
const timestamp = (value: unknown): string | null => {
  const raw = text(value, 64);
  return raw && Number.isFinite(Date.parse(raw)) ? raw : null;
};

function resources(body: unknown, type: string): { items: Resource[]; next: string | null } {
  if (!object(body) || !Array.isArray(body.data)) throw new Error("mas_shape");
  const items = body.data.map((item: unknown) => {
    if (!object(item) || item.type !== type || typeof item.id !== "string" || !ULID.test(item.id) || !object(item.attributes))
      throw new Error("mas_shape");
    return { id: item.id, attributes: item.attributes };
  });
  const links = object(body.links) ? body.links : {};
  const next = typeof links.next === "string" ? links.next : null;
  return { items, next };
}

/** The cursor of a MAS `links.next`, accepted only when it continues the same list. */
function nextCursor(next: string | null, path: string): string | null {
  if (!next) return null;
  let url: URL;
  try { url = new URL(next, "https://mas.invalid"); } catch { throw new Error("mas_shape"); }
  if (url.pathname !== path) throw new Error("mas_shape");
  const after = url.searchParams.get("page[after]");
  if (!after || !ULID.test(after)) throw new Error("mas_shape");
  return after;
}

async function listAll(read: MasAdminRead, resource: string, type: string, filters: Record<string, string> = {}) {
  const path = `/api/admin/v1/${resource}`;
  const all: Resource[] = [];
  let after: string | null = null;
  for (let page = 0; page < MAX_PAGES; page += 1) {
    const query = new URLSearchParams({ ...filters, "page[first]": String(PAGE_SIZE), count: "false" });
    if (after) query.set("page[after]", after);
    const { items, next } = resources(await read(`${path}?${query}`), type);
    all.push(...items);
    after = items.length < PAGE_SIZE ? null : nextCursor(next, path);
    if (!after) return all;
  }
  return all;
}

function userStatus(attributes: Record<string, unknown>): MasDirectoryEntry["status"] {
  if (attributes.deactivated_at) return "deactivated";
  if (attributes.locked_at) return "locked";
  return "active";
}

function providerNames(providers: Resource[]): Map<string, string> {
  return new Map(providers.map((provider) => {
    const a = provider.attributes;
    const issuer = text(a.issuer, 2048);
    let fallback = "SSO";
    if (issuer) { try { fallback = new URL(issuer).hostname === "accounts.google.com" ? "Google" : new URL(issuer).hostname; } catch { /* keep */ } }
    return [provider.id, text(a.human_name, 64) ?? text(a.brand_name, 64) ?? fallback];
  }));
}

/** Merges the four list resources into one entry per MAS user id. */
export function masDirectoryFrom(
  users: Resource[], emails: Resource[], links: Resource[], providers: Resource[],
): Map<string, MasDirectoryEntry> {
  const names = providerNames(providers);
  const directory = new Map<string, MasDirectoryEntry>();
  const entry = (masUser: string) => {
    let found = directory.get(masUser);
    if (!found) {
      found = { masUser, username: null, createdAt: null, status: null, emails: [], signIn: [] };
      directory.set(masUser, found);
    }
    return found;
  };
  for (const user of users) {
    const e = entry(user.id);
    e.username = text(user.attributes.username, 255);
    e.createdAt = timestamp(user.attributes.created_at);
    e.status = userStatus(user.attributes);
  }
  for (const email of emails) {
    const owner = text(email.attributes.user_id, 64), address = text(email.attributes.email, 254);
    if (owner && ULID.test(owner) && address) entry(owner).emails.push(address.toLowerCase());
  }
  for (const link of links) {
    const owner = text(link.attributes.user_id, 64), provider = text(link.attributes.provider_id, 64);
    if (!owner || !ULID.test(owner) || !provider) continue;
    const name = names.get(provider) ?? "SSO";
    const e = entry(owner);
    if (!e.signIn.includes(name)) e.signIn.push(name);
  }
  for (const e of directory.values()) {
    e.emails = [...new Set(e.emails)].sort();
    if (e.signIn.length === 0 && e.emails.length > 0) e.signIn.push("Email");
  }
  return directory;
}

/** One bulk walk of the four MAS list resources. */
export async function readMasDirectory(read: MasAdminRead): Promise<Map<string, MasDirectoryEntry>> {
  const [users, emails, links, providers] = await Promise.all([
    listAll(read, "users", "user"),
    listAll(read, "user-emails", "user-email"),
    listAll(read, "upstream-oauth-links", "upstream-oauth-link"),
    listAll(read, "upstream-oauth-providers", "upstream-oauth-provider"),
  ]);
  return masDirectoryFrom(users, emails, links, providers);
}

/** One person's MAS facts for the detail page: account, emails, sign-in method, and (when MAS
 * answers that part too) their 20 most recent sessions of each kind; `sessions` is null when not. */
export async function readMasPerson(
  read: MasAdminRead, masUser: string, clientLabels: Readonly<Record<string, string>> = {},
): Promise<{ entry: MasDirectoryEntry; sessions: MasSession[] | null }> {
  if (!ULID.test(masUser)) throw new Error("mas_shape");
  const byUser = { "filter[user]": masUser };
  const recent = new URLSearchParams({ ...byUser, "page[last]": "20", count: "false" });
  const sessionsRead = Promise.all([
    read(`/api/admin/v1/user-sessions?${recent}`),
    read(`/api/admin/v1/oauth2-sessions?${recent}`),
    read(`/api/admin/v1/compat-sessions?${recent}`),
  ]).then(([browser, apps, matrix]) => [
    ...resources(browser, "user-session").items.map((s) => session("browser", s, clientLabels)),
    ...resources(apps, "oauth2-session").items.map((s) => session("app", s, clientLabels)),
    ...resources(matrix, "compat-session").items.map((s) => session("matrix", s, clientLabels)),
  ].filter((s): s is MasSession => s !== null)
    .sort((a, b) => (b.lastActiveAt ?? b.createdAt).localeCompare(a.lastActiveAt ?? a.createdAt)))
    .catch(() => null);
  const [user, emails, links, providers, sessions] = await Promise.all([
    read(`/api/admin/v1/users/${masUser}`),
    listAll(read, "user-emails", "user-email", byUser),
    listAll(read, "upstream-oauth-links", "upstream-oauth-link", byUser),
    listAll(read, "upstream-oauth-providers", "upstream-oauth-provider"),
    sessionsRead,
  ]);
  if (!object(user) || !object(user.data) || user.data.type !== "user" || user.data.id !== masUser || !object(user.data.attributes))
    throw new Error("mas_shape");
  const entry = masDirectoryFrom([{ id: masUser, attributes: user.data.attributes }], emails, links, providers).get(masUser)!;
  return { entry, sessions };
}

function session(kind: MasSession["kind"], resource: Resource, clientLabels: Readonly<Record<string, string>>): MasSession | null {
  const a = resource.attributes;
  const createdAt = timestamp(a.created_at);
  if (!createdAt) return null;
  const client = text(a.client_id, 128);
  const device = text(a.human_name, 80)
    ?? (client ? clientLabels[client] : undefined)
    ?? userAgentLabel(text(a.user_agent, 1024))
    ?? (kind === "browser" ? "Browser" : kind === "app" ? "App" : "Matrix client");
  return { kind, createdAt, lastActiveAt: timestamp(a.last_active_at), finishedAt: timestamp(a.finished_at), device };
}

/** A short "Safari on iPhone" style label. Unknown agents get null, never the raw string. */
export function userAgentLabel(agent: string | null): string | null {
  if (!agent) return null;
  const os = /iPhone|iPad/u.test(agent) ? "iPhone" : /Android/u.test(agent) ? "Android"
    : /Mac OS X|Macintosh/u.test(agent) ? "Mac" : /Windows/u.test(agent) ? "Windows" : /Linux/u.test(agent) ? "Linux" : null;
  const app = /\bAtum\b/u.test(agent) ? "Atum app" : /Edg\//u.test(agent) ? "Edge" : /Firefox\//u.test(agent) ? "Firefox"
    : /Chrome\//u.test(agent) ? "Chrome" : /Safari\//u.test(agent) ? "Safari" : null;
  if (!os && !app) return null;
  return [app, os].filter(Boolean).join(" on ");
}
