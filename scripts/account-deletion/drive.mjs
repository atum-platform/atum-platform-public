import { createHash } from 'node:crypto';
import { execFile as execFileCb } from 'node:child_process';
import { promisify } from 'node:util';
import { graphServiceToken, machineUserToken } from '../../services/drive-ingress/src/opencloud-private.ts';
import { api, arr, obj, pages, part } from './http.mjs';
import { Pending, requireFact } from './operator.mjs';

const execFileAsync = promisify(execFileCb);
const FINALIZE_DEADLINE_MARGIN_MS = 10_000;
const RECEIPT_PREFIX = 'DRIVE_UPLOAD_PURGE_RECEIPT ';
const ERASURE_PREFIX = 'DRIVE_ERASURE_READBACK ';

export function computeDriveWritePurgeDigest({ requestId, replayGeneration, spaceId, sessionIds }) {
  const sorted = [...new Set(arr(sessionIds).filter(id => typeof id === 'string' && id.length > 0))].sort();
  const canonical = `atum.drive-write.s10-purge/v1\n${requestId}\n${replayGeneration ?? 'initial'}\n${spaceId ?? ''}\n${sorted.join('\n')}`;
  return createHash('sha256').update(canonical, 'utf8').digest('hex');
}

export function parseDriveUploadPurgeReceipt(stdout) {
  const line = String(stdout ?? '').split(/\r?\n/u).find(entry => entry.startsWith(RECEIPT_PREFIX));
  if (!line) return null;
  try {
    const parsed = JSON.parse(line.slice(RECEIPT_PREFIX.length));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    const keys = Object.keys(parsed);
    const allowed = new Set(['schemaVersion', 'purgedCount', 'remainingForScope', 'remainingForSpace', 'scopeDigest']);
    if (keys.length !== allowed.size || keys.some(key => !allowed.has(key))) return null;
    if (
      parsed.schemaVersion !== 1 ||
      !Number.isSafeInteger(parsed.purgedCount) || parsed.purgedCount < 0 ||
      !Number.isSafeInteger(parsed.remainingForScope) || parsed.remainingForScope < 0 ||
      !Number.isSafeInteger(parsed.remainingForSpace) || parsed.remainingForSpace < 0 ||
      typeof parsed.scopeDigest !== 'string' || !/^[0-9a-f]{64}$/u.test(parsed.scopeDigest)
    ) {
      return null;
    }
    return parsed;
  } catch {
    return null;
  }
}

export function createHostUploadPurger({ opsScript, execFile = execFileAsync } = {}) {
  return async ({ requestId, replayGeneration, spaceId, sessionIds }) => {
    const sorted = [...new Set(arr(sessionIds))].sort();
    let stdout;
    try {
      const result = await execFile('bash', [opsScript, 'purge-uploads'], {
        env: {
          ...process.env,
          ATUM_PURGE_REQUEST_ID: requestId,
          ATUM_PURGE_REPLAY_GENERATION: replayGeneration,
          ATUM_PURGE_SPACE_ID: spaceId,
          ATUM_PURGE_SESSION_IDS: sorted.join(','),
        },
        timeout: 120_000,
      });
      stdout = result.stdout;
    } catch {
      throw new Pending('drive_write_purge_pending');
    }
    const receipt = parseDriveUploadPurgeReceipt(stdout);
    if (!receipt || receipt.remainingForScope !== 0 || receipt.remainingForSpace !== 0) {
      throw new Pending('drive_write_purge_pending');
    }
    return receipt;
  };
}

export function computeDriveErasureDigest({ requestId, replayGeneration, userId }) {
  const canonical = `atum.drive.erasure-readback/v1\n${requestId}\n${replayGeneration ?? 'initial'}\n${userId}`;
  return createHash('sha256').update(canonical, 'utf8').digest('hex');
}

export function parseDriveErasureReceipt(stdout) {
  const line = String(stdout ?? '').split(/\r?\n/u).find(entry => entry.startsWith(ERASURE_PREFIX));
  if (!line) return null;
  try {
    const parsed = JSON.parse(line.slice(ERASURE_PREFIX.length));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    const keys = Object.keys(parsed);
    const allowed = new Set(['schemaVersion', 'homeAbsent', 'peerHomes', 'scopeDigest']);
    if (keys.length !== allowed.size || keys.some(key => !allowed.has(key))) return null;
    if (parsed.schemaVersion !== 1 || parsed.homeAbsent !== true ||
        !Number.isSafeInteger(parsed.peerHomes) || parsed.peerHomes < 1 ||
        typeof parsed.scopeDigest !== 'string' || !/^[0-9a-f]{64}$/u.test(parsed.scopeDigest)) return null;
    return parsed;
  } catch {
    return null;
  }
}

// Read-only host readback (host-ops.sh verify-erasure) through the same
// ops.sh/SSM channel as the upload purge. Any failure is Pending.
export function createHostErasureVerifier({ opsScript, execFile = execFileAsync } = {}) {
  return async ({ requestId, replayGeneration, userId }) => {
    let stdout;
    try {
      ({ stdout } = await execFile('bash', [opsScript, 'verify-erasure'], {
        env: {
          ...process.env,
          ATUM_ERASURE_REQUEST_ID: requestId,
          ATUM_ERASURE_REPLAY_GENERATION: replayGeneration,
          ATUM_ERASURE_USER_ID: userId,
        },
        timeout: 120_000,
      }));
    } catch {
      throw new Pending('drive_storage_residue_pending');
    }
    const receipt = parseDriveErasureReceipt(stdout);
    if (!receipt) throw new Pending('drive_storage_residue_pending');
    return receipt;
  };
}

const v1 = '/graph/v1.0';
const beta = '/graph/v1beta1';
const refused = [401, 403, 404, 410];
const missing = ({ status, data }) => status === 404 && ['itemNotFound', 'resourceNotFound'].includes(data?.error?.code);
const itemPermissions = (spaceId, itemId) => `${beta}/drives/${part(spaceId)}/items/${part(itemId)}/permissions`;

export async function openCloudDeletionClients({ config, graphOrigin, proxyOrigin, check, fetcher }) {
  // Reva credentials belong to the private Graph listener. The proxy on the
  // same host authenticates user-facing Graph requests with OIDC instead.
  const graphUrl = new URL(graphOrigin);
  requireFact(['127.0.0.1', '[::1]', 'localhost'].includes(graphUrl.hostname) &&
    graphUrl.origin !== new URL(proxyOrigin).origin, 'drive_graph_origin_unverified');
  const graphApi = (token, code) => api({ origin: graphOrigin, headers: { 'x-access-token': token }, code, check, fetcher });
  const anonymous = api({ origin: proxyOrigin, code: 'drive_private_link', fetcher });
  await check?.();
  const graph = graphApi(await graphServiceToken(config), 'drive_graph_service');
  return { graph, anonymous, ownerClient: async user => {
    await check?.();
    return graphApi(await machineUserToken(config, user), 'drive_graph_owner');
  } };
}

const deletePermission = async (client, path, id) => {
  await client(`${path}/${part(id)}`, { method: 'DELETE', accept: [204, 404], json: false });
};

async function collection(client, path, { emptyValueOmitted = false } = {}) {
  return pages(path, async cursor => {
    requireFact(new URL(cursor, 'https://graph.invalid').pathname === path, 'drive_page_mismatch');
    const { data } = await client(cursor);
    const { value } = obj(data);
    return { items: emptyValueOmitted && value === undefined ? [] : value, next: data['@odata.nextLink'] };
  });
}

function linkToken(permission, origin) {
  if (!permission.link) return null;
  const url = new URL(permission.link.webUrl);
  const match = /^\/s\/([A-Za-z0-9_-]+)\/?$/u.exec(url.pathname);
  requireFact(url.origin === new URL(origin).origin && !url.search && !url.hash && !url.username && !url.password && match,
    'drive_link_scope_unverified');
  return match[1];
}

async function personalShares(owner, mapping, rootItemId, linkOrigin) {
  const { spaceId } = mapping;
  const listed = await collection(owner, `${beta}/me/drive/sharedByMe`);
  const resources = [itemPermissions(spaceId, rootItemId)];
  for (const item of listed) {
    if (item.id === spaceId || item.id === rootItemId) continue;
    requireFact(item.parentReference?.driveId === spaceId && typeof item.id === 'string', 'drive_shared_resource_outside_home');
    resources.push(itemPermissions(spaceId, item.id));
  }
  const result = [];
  for (const path of new Set(resources)) {
    // OpenCloud omits value from an empty permission collection.
    for (const permission of await collection(owner, path, { emptyValueOmitted: true })) {
      if (permission.inheritedFrom) continue;
      if (permission.grantedToV2?.user?.id === mapping.userId && !permission.link) continue;
      const link = linkToken(permission, linkOrigin);
      requireFact(typeof permission.id === 'string', 'drive_permission_scope_unverified');
      result.push({ path, id: permission.id, link });
    }
  }
  return result;
}

async function probeLinks(anonymous, ingress, links) {
  for (const token of new Set(links)) {
    for (const path of [`/dav/public-files/${part(token)}`, `/remote.php/dav/public-files/${part(token)}`]) {
      for (const client of [anonymous, ingress]) {
        await client(path, { method: 'PROPFIND', extra: { depth: '0' }, accept: refused, anonymous: true, json: false });
      }
    }
  }
}

export function driveEffect({ graph, ownerClient, anonymous, ingress, linkOrigin, purgeUploads, verifyErasure, now = Date.now }) {
  return async ({ requestId, scope, saved, save, queue, replay }) => {
    const { drive } = scope;
    requireFact(drive?.ingressFenced === true && drive.mountsRevoked === true && drive.grantsRevoked === true,
      'drive_ingress_or_grants_unverified');
    if (drive.state === 'never_provisioned') return (await queue.finishDrive(requestId))?.state === 'deleted';
    requireFact(['deleting', 'deleted'].includes(drive.state) && /^[0-9A-HJKMNP-TV-Z]{26}$/u.test(drive.username) &&
      /^[A-Za-z0-9-]{1,255}$/u.test(drive.userId) && typeof drive.spaceId === 'string', 'drive_mapping_unverified');
    const { userId, spaceId } = drive;
    // RD-9 §6 & Binding Amendment E: targeted staged-upload purge + canonical digest attestation
    // MUST complete before user/space purge and Drive tombstone.
    if (!queue.driveWriteScope || !queue.driveWriteAttest || !purgeUploads) {
      throw new Pending('drive_write_purge_unavailable');
    }
    if (!verifyErasure) throw new Pending('drive_storage_readback_unavailable');
    const writeScope = await queue.driveWriteScope(requestId);
    if (writeScope?.requestId !== requestId || writeScope.spaceId !== spaceId ||
        typeof writeScope.replayGeneration !== 'string' || !Array.isArray(writeScope.sessionIds)) {
      throw new Pending('drive_write_scope_unverified');
    }
    const { replayGeneration, sessionIds, latestFinalizeDeadlineMs } = writeScope;
    if (writeScope.readyForPurge !== true || (latestFinalizeDeadlineMs !== null &&
        (!Number.isSafeInteger(latestFinalizeDeadlineMs) || now() <= latestFinalizeDeadlineMs + FINALIZE_DEADLINE_MARGIN_MS))) {
      throw new Pending('drive_write_finalizer_pending');
    }
    // Even an empty SQL set needs the host's space-wide readback. Journal
    // the exact scope by digest before acting, without recording session IDs.
    const target = { requestId, replayGeneration, spaceId, sessionIds };
    const scopeDigest = computeDriveWritePurgeDigest(target);
    saved.driveWritePurge = { replayGeneration, spaceId, sessionCount: sessionIds.length, scopeDigest, attested: false };
    save();
    try {
      const receipt = await purgeUploads(target);
      if (receipt?.scopeDigest !== scopeDigest || receipt.purgedCount !== sessionIds.length ||
          receipt.remainingForScope !== 0 || receipt.remainingForSpace !== 0) {
        throw new Pending('drive_write_purge_pending');
      }
      const attested = await queue.driveWriteAttest(requestId, receipt);
      if (attested?.verified !== true || attested.remainingUnverified !== 0 ||
          attested.replayGeneration !== replayGeneration || attested.scopeDigest !== scopeDigest) {
        throw new Pending('drive_write_purge_pending');
      }
    } catch {
      throw new Pending('drive_write_purge_pending');
    }
    saved.driveWritePurge.attested = true;
    save();
    const userPath = `${v1}/users/${part(userId)}`;
    const spacePath = `${v1}/drives/${part(spaceId)}`;
    const identity = [drive.username, userId, spaceId];
    const getUser = () => graph(userPath, { accept: [200, 404] });
    const user = await getUser();
    if (user.status === 200) {
      requireFact(user.data.id === userId && user.data.onPremisesSamAccountName === drive.username, 'drive_user_mismatch');
    } else requireFact(missing(user), 'drive_user_readback_unverified');

    if (saved.identity !== undefined) {
      requireFact(JSON.stringify(identity) === JSON.stringify(saved.identity), 'drive_scope_changed');
    }
    if (user.status === 200 && (saved.identity === undefined || replay || !saved.sharesRevoked)) {
      const { data } = await graph(`${userPath}/drive`);
      requireFact(data.id === spaceId && data.driveType === 'personal' && data.owner?.user?.id === userId,
        'drive_space_mismatch');
      requireFact(data.root?.id === spaceId, 'drive_root_mismatch');
      // Graph's drive response omits the root's opaque ID. The item permission
      // routes require it, and DELETE /root/permissions is project-only.
      const space = /^[^$!]+\$([^$!]+)$/u.exec(spaceId)?.[1];
      requireFact(space, 'drive_root_mismatch');
      const rootItemId = `${spaceId}!${space}`;
      const rootPath = itemPermissions(spaceId, rootItemId);
      const owner = await ownerClient(userId);
      const shares = await personalShares(owner, drive, rootItemId, linkOrigin);
      const oldRootPaths = [`${beta}/drives/${part(spaceId)}/root/permissions`, itemPermissions(spaceId, spaceId)];
      const previous = arr(saved.shares ?? []).map(share => oldRootPaths.includes(share.path)
        ? { ...share, path: rootPath } : share);
      saved.shares = [...new Map([...shares, ...previous].map(share => [JSON.stringify(share), share])).values()];
      saved.identity = identity;
      saved.sharesRevoked = false;
      save();
      for (const share of arr(saved.shares)) await deletePermission(owner, share.path, share.id);
      requireFact((await personalShares(owner, drive, rootItemId, linkOrigin)).length === 0, 'drive_shares_remaining');
      await probeLinks(anonymous, ingress, saved.shares.map(share => share.link).filter(Boolean));
      saved.sharesRevoked = true;
      save();
    }
    requireFact(saved.identity !== undefined || drive.state === 'deleted', 'drive_capture_missing');
    if (user.status === 200) {
      // On 7.2.5 with retention configured, the normal DELETE first disables
      // the identity and home. Prefer: purge then deletes both permanently.
      if (user.data.accountEnabled === true) await graph(userPath, { method: 'DELETE', accept: [204], json: false });
      const current = await getUser();
      if (current.status === 200) {
        requireFact(current.data.id === userId && current.data.accountEnabled === false, 'drive_user_disable_unverified');
        await graph(userPath, { method: 'DELETE', extra: { prefer: 'purge' }, accept: [204], json: false });
      }
    }
    requireFact(missing(await getUser()), 'drive_user_remaining');
    requireFact(missing(await graph(spacePath, { accept: [200, 404] })), 'drive_space_remaining');
    requireFact(saved.sharesRevoked || drive.state === 'deleted', 'drive_share_capture_unverified');
    await probeLinks(anonymous, ingress, arr(saved.shares ?? []).map(share => share.link).filter(Boolean));
    // Graph 404 is not physical erasure: storage-users can drop the user and
    // space yet fail to remove a non-empty home. Read the volume before the
    // irreversible tombstone, on every run and replay. A resumed run reaches
    // here without repeating any Graph DELETE (the user already reads 404).
    const erasureDigest = computeDriveErasureDigest({ requestId, replayGeneration, userId });
    let readback;
    try { readback = await verifyErasure({ requestId, replayGeneration, userId }); }
    catch { throw new Pending('drive_storage_residue_pending'); }
    if (readback?.homeAbsent !== true || !Number.isSafeInteger(readback.peerHomes) || readback.peerHomes < 1 ||
        readback.scopeDigest !== erasureDigest) {
      throw new Pending('drive_storage_residue_pending');
    }
    // Atomically clear the platform's private projections and mark 0160's
    // immutable mapping deleted. Readback is separate from the native effects.
    const projection = await queue.finishDrive(requestId);
    if (projection?.state !== 'deleted' || projection?.projectionsEmpty !== true || projection?.mountsRevoked !== true) {
      throw new Pending('drive_tombstone_pending');
    }
    // The runner removes the private link probes after S3 attestation.
    return true;
  };
}
