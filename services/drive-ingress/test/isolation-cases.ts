// Person-to-person isolation cases for the Drive ingress, as data. Two runners use them:
// - isolation.seam.test.ts: the real ingress with stand-ins for MAS, the SQL RPCs and a
//   deliberately permissive OpenCloud, so the ingress alone must hold;
// - deploy/drive/ci/live-proof.ts: the same cases against production's stack in CI (real MAS
//   tokens, real OpenCloud 7.2.5, the real SQL authority), with the real IDs of two people.
// Every case is A's request (the runner adds A's bearer) aimed at B's space, user or files, or
// at a route Drive doesn't serve. Each says which statuses and which x-atum-drive-denial
// reasons it may end with; none may reach OpenCloud.

export interface IsolationWorld {
  /** The ingress's public origin, with its trailing slash (https://drive.atumplatform.com/). */
  origin: string;
  subA: string;
  subB: string;
  /** Personal space IDs: <storage>$<space>. */
  spaceA: string;
  spaceB: string;
  /** File IDs: <storage>$<space>!<node>. */
  fileA: string;
  fileB: string;
}

export type CaseHeaders = Record<string, string>;
export interface CaseRequest { method: string; path: string; headers: CaseHeaders; body?: string }
export interface Attack extends CaseRequest { group: string; statuses: readonly number[]; denials: readonly string[] }

const enc = encodeURIComponent;
const TUS = { "Tus-Resumable": "1.0.0", "Upload-Length": "5", "Upload-Metadata": "filename eC50eHQ=" };

function host(world: IsolationWorld): string { return new URL(world.origin).host; }

/** Every WebDAV/TUS method the ingress carries, each with what it needs (no Authorization). */
export function methods(world: IsolationWorld, path: string): CaseRequest[] {
  const list: Array<[string, CaseHeaders, string?]> = [
    ["PROPFIND", { Depth: "0" }], ["PROPFIND", { Depth: "1" }], ["PROPFIND", { Depth: "infinity" }],
    ["PROPFIND", {}], ["GET", {}], ["HEAD", {}], ["OPTIONS", {}], ["PUT", {}, "stolen"],
    ["DELETE", {}], ["MKCOL", {}], ["PROPPATCH", {}, "<propertyupdate/>"], ["LOCK", {}, "<lockinfo/>"],
    ["UNLOCK", { "Lock-Token": "<urn:x>" }], ["REPORT", {}, "<filter-files/>"], ["POST", { ...TUS }],
    ["PATCH", { "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" }, "bytes"],
    ["COPY", { Destination: `${world.origin}dav/spaces/${world.spaceA}/copy.txt` }],
    ["MOVE", { Destination: `${world.origin}dav/spaces/${world.spaceA}/moved.txt` }],
  ];
  return list.map(([method, headers, body]) => ({ method, path, headers, ...(body !== undefined ? { body } : {}) }));
}

/** B's space, user and files by every DAV family, spelling and method: 403 not_owner (or invalid_destination). */
export function crossSpaceAttacks(world: IsolationWorld): Attack[] {
  const { spaceA, spaceB, subB, fileB } = world;
  const bPaths = [
    `/dav/spaces/${spaceB}/`, `/dav/spaces/${enc(spaceB)}/report.pdf`, `/remote.php/dav/spaces/${spaceB}/folder/`,
    `/dav/spaces/trash-bin/${spaceB}/`, `/remote.php/dav/spaces/trash-bin/${enc(spaceB)}/deleted-key`,
    `/remote.php/dav/files/${subB}/`, `/dav/files/${subB}/notes.txt`, `/remote.php/dav/trash-bin/${subB}/`,
    `/dav/meta/${enc(fileB)}`, `/remote.php/dav/meta/${fileB}/v`,
    // B's space ID spelled otherwise: its bare space part, other case, percent-encoded twice.
    `/dav/spaces/${spaceB.split("$")[1]}/`, `/dav/spaces/${spaceB.toUpperCase()}/`, `/dav/spaces/${enc(enc(spaceB))}/`,
    `/remote.php/dav/files/${subB.toLowerCase()}/`, `/dav/files/${enc(subB)}%20/`,
    // A file ID of B's under A's space ID, and A's ID used as a prefix of something else.
    `/dav/meta/${enc(`${spaceA}x!b1`)}`, `/dav/spaces/${spaceA}x/`,
    // A's space ID followed by B's whole file ID (a spliced ID): not one of A's nodes.
    `/dav/meta/${enc(`${spaceA}!${fileB}`)}`, `/remote.php/dav/meta/${spaceA}!${fileB}/v`,
  ];
  return bPaths.flatMap(path => methods(world, path).map(request =>
    ({ ...request, group: "cross-space", statuses: [403], denials: ["not_owner", "invalid_destination"] })));
}

/** Dot segments, encoded slashes, empty segments, NUL, overlong UTF-8 and backslashes. */
export function pathTrickAttacks(world: IsolationWorld): Attack[] {
  const { spaceA, spaceB, subA, subB } = world;
  const tricks: Array<[string, readonly string[]]> = [
    // Dot segments, plain and encoded: normalized first, then refused as B's.
    [`/dav/spaces/${spaceA}/../${spaceB}/x`, ["not_owner"]],
    [`/dav/spaces/${spaceA}/%2e%2e/${spaceB}/x`, ["not_owner"]],
    [`/dav/spaces/${spaceA}/.%2E/${enc(spaceB)}/x`, ["not_owner"]],
    [`/dav/spaces/${spaceA};/../${spaceB}/`, ["not_owner"]],
    [`/remote.php/dav/files/${subA}/../${subB}/x`, ["not_owner"]],
    // Encoded slashes: reva decodes once and path.Cleans, so these would reach B there.
    [`/dav/spaces/${spaceA}/x%2F..%2F..%2F${spaceB}/f`, ["invalid_path"]],
    [`/dav/spaces/${spaceA}/x%2f..%2f..%2f${enc(spaceB)}/f`, ["invalid_path"]],
    [`/dav/spaces/${spaceA}%2F..%2F${spaceB}/f`, ["invalid_path"]],
    [`/remote.php/dav/files/${subA}%2F..%2F${subB}/f`, ["invalid_path"]],
    [`/dav/spaces/${spaceA}/..%2F${spaceB}`, ["invalid_path"]],
    // Empty segments (path.Clean collapses them), NUL, overlong UTF-8 dots.
    [`/dav//spaces//${spaceB}/`, ["invalid_path"]],
    [`/dav/spaces//${spaceB}/`, ["invalid_path"]],
    [`/dav/spaces/${spaceA}/x%00/f`, ["invalid_path"]],
    // (an undecodable path is refused before any credential, with the public-link routes)
    [`/dav/spaces/${spaceA}/%c0%ae%c0%ae/${spaceB}/f`, ["public_links_disabled", "invalid_path"]],
    // Backslashes become slashes in the URL parser, and the result is checked like any path.
    [`/dav\\spaces\\${spaceB}\\x`, ["not_owner"]],
  ];
  return tricks.flatMap(([path, denials]) => ["PROPFIND", "GET", "PUT", "DELETE"].map(method =>
    ({ method, path, headers: { Depth: "1" }, ...(method === "PUT" ? { body: "x" } : {}), group: "path-trick", statuses: [400, 403], denials })));
}

/** COPY and MOVE never put anything into B's space, and nothing of B's can be taken. */
export function destinationAttacks(world: IsolationWorld): Attack[] {
  const { origin, spaceA, spaceB, subB, fileB } = world;
  const source = `/dav/spaces/${spaceA}/mine.txt`;
  const other = `https://other.${host(world)}`;
  const lookalike = `https://${host(world)}.evil.test`;
  const withCredentials = origin.replace("https://", "https://user:pass@");
  const destinations = [
    `${origin}dav/spaces/${spaceB}/stolen.txt`, `/dav/spaces/${enc(spaceB)}/stolen.txt`,
    `/remote.php/dav/spaces/${spaceB}/stolen.txt`, `/remote.php/dav/files/${subB}/stolen.txt`, `/dav/files/${subB}/stolen.txt`,
    `/dav/spaces/trash-bin/${spaceB}/stolen.txt`, `/dav/meta/${enc(fileB)}`,
    `/dav/spaces/${spaceA}/../${spaceB}/stolen.txt`, `/dav/spaces/${spaceA}/%2e%2e/${spaceB}/stolen.txt`,
    `/dav/spaces/${spaceA}/a%2F..%2F..%2F${spaceB}/stolen.txt`, `/dav/spaces/${spaceA}/a%252F..%252F${spaceB}`,
    `${other}/dav/spaces/${spaceA}/x.txt`, `${lookalike}/dav/spaces/${spaceA}/x.txt`,
    `${withCredentials}dav/spaces/${spaceA}/x.txt`, `/dav/spaces/${spaceA}/x.txt?space=${enc(spaceB)}`,
    `/graph/v1.0/drives/${enc(spaceB)}`, `/ocs/v2.php/cloud/user`, "", "not a url ::",
  ];
  const attacks: Attack[] = destinations.flatMap(destination => ["MOVE", "COPY"].map(method => ({
    method, path: source, headers: { Destination: destination, Overwrite: "T", Depth: "infinity" },
    group: "destination", statuses: [403], denials: ["invalid_destination"],
  })));
  for (const method of ["MOVE", "COPY"]) {
    attacks.push({ method, path: `/dav/spaces/${spaceB}/theirs.txt`, headers: { Destination: `${origin}dav/spaces/${spaceA}/mine.txt` },
      group: "take-out", statuses: [403], denials: ["not_owner"] });
  }
  // A Destination smuggled onto any other method is checked too.
  attacks.push({ method: "PUT", path: `/dav/spaces/${spaceA}/x.txt`, headers: { Destination: `${origin}dav/spaces/${spaceB}/x.txt` }, body: "x",
    group: "smuggled-destination", statuses: [403], denials: ["invalid_destination"] });
  return attacks;
}

/** Graph, OCS and every other OpenCloud route: only the caller's own, read-only views pass. */
export function routeAttacks(world: IsolationWorld): Attack[] {
  const { spaceA, spaceB, subB, fileA, fileB } = world;
  const routes: Array<[string, string, string]> = [
    ["GET", `/graph/v1.0/drives/${enc(spaceB)}`, "not_owner"],
    ["GET", `/graph/v1beta1/drives/${spaceB}/items/${enc(fileB)}`, "not_owner"],
    ["GET", `/graph/v1.0/drives/${enc(spaceA)}/items/${enc(fileB)}/children`, "not_owner"],
    ["GET", "/graph/v1.0/drives", "route_not_allowed"],
    ["GET", "/graph/v1beta1/drives", "route_not_allowed"],
    ["GET", "/graph/v1.0/users", "route_not_allowed"],
    ["GET", "/graph/v1.0/users?$search=01H", "route_not_allowed"],
    ["GET", `/graph/v1.0/users/${subB}`, "route_not_allowed"],
    ["GET", `/graph/v1.0/users/${subB}/drive`, "route_not_allowed"],
    ["POST", `/graph/v1.0/users/${subB}/exportPersonalData`, "route_not_allowed"],
    ["GET", "/graph/v1.0/groups", "route_not_allowed"],
    ["GET", "/graph/v1.0/education/users", "route_not_allowed"],
    ["POST", "/graph/v1.0/drives", "route_not_allowed"],
    ["PATCH", `/graph/v1.0/drives/${enc(spaceA)}`, "route_not_allowed"],
    ["DELETE", `/graph/v1.0/drives/${enc(spaceA)}`, "route_not_allowed"],
    ["POST", `/graph/v1beta1/drives/${enc(spaceA)}/items/${enc(fileA)}/invite`, "route_not_allowed"],
    ["POST", `/graph/v1beta1/drives/${enc(spaceA)}/root/invite`, "route_not_allowed"],
    ["GET", `/graph/v1beta1/drives/${enc(spaceA)}/root/permissions`, "route_not_allowed"],
    ["POST", "/graph/v1.0/invitations", "route_not_allowed"],
    ["POST", "/graph/v1.0/me/changePassword", "route_not_allowed"],
    ["GET", "/graph/v1beta1/extensions/org.libregraph/activities", "route_not_allowed"],
    ["GET", "/ocs/v2.php/apps/files_sharing/api/v1/sharees?search=01H", "route_not_allowed"],
    ["GET", `/ocs/v1.php/cloud/users/${subB}`, "route_not_allowed"],
    ["GET", "/ocs/v2.php/cloud/groups", "route_not_allowed"],
    ["GET", "/ocs/v2.php/cloud/user/signing-key", "route_not_allowed"],
    ["GET", `/archiver?id=${enc(fileB)}`, "route_not_allowed"],
    ["POST", `/app/open?file_id=${enc(fileB)}`, "route_not_allowed"],
    ["GET", "/wopi/files/x", "route_not_allowed"],
    ["GET", "/ocm/shares", "route_not_allowed"],
    ["PROPFIND", "/remote.php/dav/ocm/x", "route_not_allowed"],
    ["GET", "/api/v0/settings/assignments-list", "route_not_allowed"],
    ["POST", "/auth-app/tokens", "route_not_allowed"],
    ["GET", "/index.php/apps/files", "route_not_allowed"],
    ["GET", "/apps/files/", "route_not_allowed"],
    ["GET", "/konnect/v1/token", "route_not_allowed"],
    ["GET", "/.well-known/openid-configuration", "route_not_allowed"],
    ["GET", "/thumbnails/x", "route_not_allowed"],
    ["GET", "/", "route_not_allowed"],
    // DAV collections above anyone's space list more than the caller's.
    ["PROPFIND", "/remote.php/dav/", "route_not_allowed"],
    ["PROPFIND", "/dav/spaces/", "route_not_allowed"],
    ["PROPFIND", "/remote.php/dav/files/", "route_not_allowed"],
    ["REPORT", "/dav/", "route_not_allowed"],
    // Even in A's own space, an unbounded PROPFIND is not served.
    ["PROPFIND", `/dav/spaces/${spaceA}/`, "depth_not_allowed"],
  ];
  return routes.map(([method, path, denial]): Attack => ({ method, path, headers: path.endsWith(`${spaceA}/`) ? { Depth: "Infinity" } : {} as CaseHeaders,
    group: denial === "depth_not_allowed" ? "depth-infinity" : path.startsWith("/graph/") ? "graph" : path.startsWith("/ocs/") ? "ocs" : "other-route",
    statuses: [403], denials: [denial] }));
}

/** Not over-broad: A's own resources and the self-scoped routes, which must pass the ingress. */
export function ownRequests(world: IsolationWorld): CaseRequest[] {
  const { origin, subA, spaceA, fileA } = world;
  return [
    ...methods(world, `/dav/spaces/${spaceA}/folder/file.txt`).filter(({ method, headers }) => method !== "PROPFIND" || headers.Depth !== "infinity"),
    { method: "PROPFIND", path: `/dav/spaces/${enc(spaceA)}/`, headers: { Depth: "1" } },
    { method: "PROPFIND", path: `/remote.php/dav/spaces/${spaceA}/`, headers: { Depth: "0" } },
    { method: "PROPFIND", path: `/dav/spaces/trash-bin/${spaceA}/`, headers: { Depth: "1" } },
    { method: "PROPFIND", path: `/remote.php/dav/files/${subA}/`, headers: { Depth: "1" } },
    { method: "PUT", path: `/dav/files/${subA}/100%25%20done.txt`, headers: {}, body: "x" },
    { method: "MOVE", path: `/remote.php/dav/files/${subA}/a.txt`, headers: { Destination: `/remote.php/dav/files/${subA}/b.txt` } },
    { method: "COPY", path: `/remote.php/dav/meta/${enc(fileA)}/v/1700000000`, headers: { Destination: `${origin}dav/spaces/${enc(spaceA)}/restored.txt` } },
    { method: "GET", path: `/remote.php/dav/avatars/${subA}/128.png`, headers: {} },
    { method: "PROPFIND", path: "/remote.php/webdav/", headers: { Depth: "1" } },
    ...["/graph/v1.0/me", "/graph/v1.0/me/drives?$orderby=name", "/graph/v1beta1/me/drives", "/graph/v1.0/me/drive",
      "/graph/v1beta1/me/drive/sharedWithMe", "/graph/v1.0/me/photo/$value", `/graph/v1.0/drives/${enc(spaceA)}`,
      `/graph/v1beta1/drives/${spaceA}/items/${enc(fileA)}`, `/graph/v1.0/drives/${enc(spaceA)}/items/${enc(fileA)}/children`,
      "/ocs/v2.php/cloud/capabilities?format=json", "/ocs/v1.php/cloud/user?format=json",
      "/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json", "/ocs/v2.php/apps/notifications/api/v1/notifications?format=json",
    ].map(path => ({ method: "GET", path, headers: {} })),
    { method: "DELETE", path: "/ocs/v2.php/apps/notifications/api/v1/notifications/7", headers: {} },
    { method: "GET", path: `/.well-known/webfinger?resource=${enc(`acct:me@${host(world)}`)}`, headers: {} },
    { method: "GET", path: "/app/list", headers: {} }, { method: "GET", path: "/status", headers: {} },
  ];
}

/** Routes that resolve or mint an anonymous public link: 403 public_links_disabled for everyone. */
export function publicLinkRequests(world: IsolationWorld): CaseRequest[] {
  return [["GET", "/s/AbCdEfGh"], ["PROPFIND", "/dav/public-files/AbCdEfGh/"], ["PROPFIND", "/remote.php/dav/public-files/AbCdEfGh"],
    ["POST", `/graph/v1beta1/drives/${enc(world.spaceA)}/items/${enc(world.fileA)}/createLink`], ["POST", "/ocs/v2.php/apps/files_sharing/api/v1/shares"],
  ].map(([method, path]) => ({ method: method!, path: path!, headers: {} }));
}

/** Where refused subjects (deactivated, suspended, unknown, agent) are sent: B's space and their own views. */
export function refusedSubjectPaths(world: IsolationWorld, unknownSubject: string, otherSpace: string): string[] {
  return [`/dav/spaces/${world.spaceB}/`, `/dav/spaces/${otherSpace}/`, `/remote.php/dav/files/${unknownSubject}/`, "/graph/v1.0/me/drives"];
}

/** What would show that a request forwarded to OpenCloud named B. */
export function bMarkers(world: IsolationWorld): string[] {
  return [world.spaceB, enc(world.spaceB), world.spaceB.split("$")[1]!, world.subB, world.fileB, enc(world.fileB)];
}
