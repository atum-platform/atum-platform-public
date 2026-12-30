#!/usr/bin/env node
// Operator provisioning & pre-enable validation contract for atum-gdrive-index@<owner>.{service,timer}.
// Ensures every instance has a matching per-owner `10-owner.conf` drop-in (`User=gb-<hash>`,
// `Group=gb-<hash>`), valid PG17 + `gdrive` config, 0600 credential files, and zero /srv/atum write paths.
import { execFileSync } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { constants as fsConstants } from 'node:fs';
import { chmod, lstat, mkdir, open, rename, unlink } from 'node:fs/promises';
import { dirname, join, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RESERVED_NATIVE_SOURCE_IDS,
  loadServiceConfig,
  validateDatabaseUrl,
  validateLoopbackBrokerBaseUrl,
} from '../../packages/drive-brain/src/index.mjs';

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export function expectedOwnerServiceUser(owner) {
  if (typeof owner !== 'string' || !UUID_RE.test(owner)) {
    throw Error('invalid_owner_uuid');
  }
  const digest = createHash('sha256').update(owner.toLowerCase()).digest('hex').slice(0, 16);
  return `gb-${digest}`;
}

export function renderOwnerDropIn(owner) {
  const user = expectedOwnerServiceUser(owner);
  return `[Service]\nUser=${user}\nGroup=${user}\n`;
}

function overlapsSrvAtum(candidate) {
  const parts = resolve(candidate).split(sep).filter(Boolean);
  const segs = parts[0] === 'private' && parts[1] === 'srv' ? parts.slice(1) : parts;
  return segs[0] === 'srv' && segs[1] === 'atum';
}

export function resolveOwnerServiceUid(owner) {
  const user = expectedOwnerServiceUser(owner);
  try {
    const raw = execFileSync('id', ['-u', user], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
      timeout: 2_000,
    }).trim();
    if (!/^[0-9]+$/.test(raw)) return null;
    const uid = Number(raw);
    return Number.isSafeInteger(uid) && uid >= 0 ? uid : null;
  } catch {
    return null;
  }
}

async function assertParentDirCustody(filePath, expectedDirUid, errorCode) {
  const parentDir = dirname(resolve(filePath));
  let handle = null;
  try {
    handle = await open(parentDir, fsConstants.O_RDONLY | fsConstants.O_DIRECTORY | fsConstants.O_NOFOLLOW);
    const st = await handle.stat();
    if (!st.isDirectory() || (st.mode & 0o022) !== 0) {
      throw Error(errorCode);
    }
    if (typeof expectedDirUid !== 'number' || !Number.isSafeInteger(expectedDirUid) || expectedDirUid < 0 || st.uid !== expectedDirUid) {
      throw Error(errorCode);
    }
  } catch (error) {
    if (error?.message === errorCode) throw error;
    throw Error(errorCode);
  } finally {
    await handle?.close().catch(() => {});
  }
}

async function assertPrivateRegularFile(filePath, errorCode, { expectedUid = undefined } = {}) {
  if (typeof filePath !== 'string' || !filePath) throw Error(errorCode);
  let handle = null;
  try {
    handle = await open(filePath, fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW);
    const st = await handle.stat();
    if (!st.isFile() || st.nlink !== 1 || (st.mode & 0o7777) !== 0o600) {
      throw Error(errorCode);
    }
    if (expectedUid !== undefined) {
      if (typeof expectedUid !== 'number' || !Number.isSafeInteger(expectedUid) || expectedUid < 0 || st.uid !== expectedUid) {
        throw Error(errorCode);
      }
    }
    return (await handle.readFile('utf8')).trim();
  } catch (error) {
    if (error?.message === errorCode) throw error;
    throw Error(errorCode);
  } finally {
    await handle?.close().catch(() => {});
  }
}

async function readRegularNoFollow(filePath, errorCode) {
  let handle = null;
  try {
    handle = await open(filePath, fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW);
    const st = await handle.stat();
    if (!st.isFile()) throw Error(errorCode);
    return await handle.readFile('utf8');
  } catch (error) {
    if (error?.message === errorCode) throw error;
    throw Error(errorCode);
  } finally {
    await handle?.close().catch(() => {});
  }
}

function parseDropInDirectives(text) {
  const directives = new Map();
  let section = null;
  for (const rawLine of String(text).split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#') || line.startsWith(';')) continue;
    const sec = line.match(/^\[([^\]]+)\]$/);
    if (sec) {
      section = sec[1];
      continue;
    }
    const eq = line.indexOf('=');
    if (eq === -1) continue;
    const key = line.slice(0, eq).trim();
    const val = line.slice(eq + 1).trim();
    const list = directives.get(`${section}:${key}`) ?? [];
    list.push(val);
    directives.set(`${section}:${key}`, list);
  }
  return directives;
}

function assertValidDropInText(text, expectedUser, errorPrefix = 'dropin') {
  const directives = parseDropInDirectives(text);
  const users = directives.get('Service:User') ?? [];
  const groups = directives.get('Service:Group') ?? [];
  if (users.length === 0 || users[users.length - 1] !== expectedUser) {
    throw Error(`${errorPrefix}_user_mismatch`);
  }
  if (groups.length === 0 || groups[groups.length - 1] !== expectedUser) {
    throw Error(`${errorPrefix}_group_mismatch`);
  }
  if (users.includes('nobody') || groups.includes('nogroup')) {
    throw Error(`${errorPrefix}_unsafe_identity`);
  }
  for (const rw of directives.get('Service:ReadWritePaths') ?? []) {
    if (rw.includes('/srv/atum')) {
      throw Error(`${errorPrefix}_unsafe_write_path`);
    }
  }
}

export async function validateGdriveIndexProvisioning({
  owner,
  configPath = `/etc/atum/brain/${owner}.json`,
  dropInDir = `/etc/systemd/system/atum-gdrive-index@${owner}.service.d`,
  brainDropInDir = `/etc/systemd/system/atum-drive-brain@${owner}.service.d`,
  writeDropIn = false,
  resolveOwnerUid = resolveOwnerServiceUid,
  expectedTokenDirUid = 0,
} = {}) {
  const expectedUser = expectedOwnerServiceUser(owner);
  const normalizedOwner = owner.toLowerCase();

  // 1. Validate per-owner service JSON config via exact runtime loader + DSN validator.
  await readRegularNoFollow(configPath, 'config_file_invalid');
  let config;
  try {
    config = await loadServiceConfig(configPath);
  } catch (error) {
    if (error instanceof SyntaxError) throw Error('config_json_invalid');
    throw error;
  }
  if (!config || typeof config !== 'object' || Array.isArray(config)) {
    throw Error('config_json_invalid');
  }
  if (typeof config.databaseUrlFile !== 'string' || !config.databaseUrlFile) {
    throw Error('pg17_database_url_file_required');
  }
  validateDatabaseUrl(config.databaseUrl);

  const gdrive = config.gdrive;
  if (!gdrive || typeof gdrive !== 'object' || Array.isArray(gdrive)) {
    throw Error('gdrive_not_configured');
  }
  if (typeof gdrive.sourceId === 'string' && RESERVED_NATIVE_SOURCE_IDS.includes(gdrive.sourceId)) {
    throw Error('provenance_boundary_violation');
  }
  if (typeof gdrive.owner !== 'string' || gdrive.owner.toLowerCase() !== normalizedOwner) {
    throw Error('gdrive_owner_mismatch');
  }
  if (gdrive.brokerProxyUrl !== undefined || gdrive.brokerTokenFile !== undefined) {
    // Preferred S2 mode: owner-scoped loopback broker proxy on host-authority using a per-owner
    // 0600 bearer token owned by gb-<hash>. Never allow host.credential or runtime credentials here.
    if (gdrive.hostSecretFile !== undefined || gdrive.runtimeCredentialFile !== undefined) {
      throw Error('gdrive_unsafe_host_credentials');
    }
    validateLoopbackBrokerBaseUrl(gdrive.brokerProxyUrl);
    const expectedUid = typeof resolveOwnerUid === 'function' ? resolveOwnerUid(owner) : null;
    if (typeof expectedUid !== 'number' || !Number.isSafeInteger(expectedUid) || expectedUid < 0) {
      throw Error('gdrive_broker_token_file_unsafe');
    }
    await assertParentDirCustody(gdrive.brokerTokenFile, expectedTokenDirUid, 'gdrive_broker_token_file_unsafe');
    const brokerToken = await assertPrivateRegularFile(
      gdrive.brokerTokenFile,
      'gdrive_broker_token_file_unsafe',
      { expectedUid },
    );
    if (!brokerToken) {
      throw Error('gdrive_credentials_empty');
    }
  } else {
    let brokerUrl;
    try {
      brokerUrl = new URL(gdrive.brokerBaseUrl);
    } catch {
      throw Error('gdrive_broker_url_invalid');
    }
    if (brokerUrl.protocol !== 'https:') {
      throw Error('gdrive_broker_https_required');
    }
    if (typeof gdrive.hostSecretFile === 'string' && resolve(gdrive.hostSecretFile) === '/etc/atum-host/host.credential') {
      throw Error('gdrive_unsafe_host_credentials');
    }
    const hostSecret = await assertPrivateRegularFile(gdrive.hostSecretFile, 'gdrive_host_secret_file_unsafe');
    const runtimeCred = await assertPrivateRegularFile(gdrive.runtimeCredentialFile, 'gdrive_runtime_cred_file_unsafe');
    if (!hostSecret || !runtimeCred) {
      throw Error('gdrive_credentials_empty');
    }
  }

  const stageRoot = gdrive.stageRoot ?? join(config.root ?? '', 'gdrive-stage');
  const stateDir = gdrive.stateDir ?? join(config.root ?? '', 'gdrive-state');
  if (!stageRoot || !stateDir || overlapsSrvAtum(stageRoot) || overlapsSrvAtum(stateDir)) {
    throw Error('provenance_boundary_violation');
  }

  // 2. Write (optional) and validate 10-owner.conf drop-in.
  const dropInPath = join(dropInDir, '10-owner.conf');
  if (writeDropIn) {
    await mkdir(dropInDir, { recursive: true, mode: 0o755 });
    const dirStat = await lstat(dropInDir);
    if (dirStat.isSymbolicLink() || !dirStat.isDirectory()) {
      throw Error('dropin_dir_unsafe');
    }
    const tmp = `${dropInPath}.${process.pid}.${randomUUID().slice(0, 8)}.tmp`;
    const body = renderOwnerDropIn(owner);
    let handle = null;
    try {
      handle = await open(tmp, 'wx', 0o644);
      await handle.writeFile(body, 'utf8');
      await handle.sync();
    } catch (error) {
      await handle?.close().catch(() => {});
      await unlink(tmp).catch(() => {});
      throw error;
    }
    await handle.close();
    await chmod(tmp, 0o644);
    await rename(tmp, dropInPath);
  }

  const dropInText = await readRegularNoFollow(dropInPath, 'dropin_missing_or_unsafe');
  assertValidDropInText(dropInText, expectedUser, 'dropin');

  // 3. Cross-check atum-drive-brain@<owner>.service.d/10-owner.conf if present on host.
  if (brainDropInDir) {
    const brainDropInPath = join(brainDropInDir, '10-owner.conf');
    let hasBrainDropIn = true;
    try {
      await lstat(brainDropInPath);
    } catch (error) {
      if (error?.code === 'ENOENT') hasBrainDropIn = false;
      else throw error;
    }
    if (hasBrainDropIn) {
      const brainText = await readRegularNoFollow(brainDropInPath, 'brain_dropin_unsafe');
      assertValidDropInText(brainText, expectedUser, 'brain_dropin');
    }
  }

  return {
    ok: true,
    owner: normalizedOwner,
    user: expectedUser,
    group: expectedUser,
    configPath,
    dropInPath,
    unit: `atum-gdrive-index@${normalizedOwner}.service`,
    timer: `atum-gdrive-index@${normalizedOwner}.timer`,
  };
}

function parseArgs(argv) {
  const opts = { writeDropIn: false };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--owner') opts.owner = argv[++i];
    else if (arg === '--config') opts.configPath = argv[++i];
    else if (arg === '--dropin-dir') opts.dropInDir = argv[++i];
    else if (arg === '--brain-dropin-dir') opts.brainDropInDir = argv[++i];
    else if (arg === '--write-dropin') opts.writeDropIn = true;
    else if (arg === '--check') opts.writeDropIn = false;
    else throw Error('invalid_cli_args');
  }
  return opts;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  try {
    const opts = parseArgs(process.argv.slice(2));
    const result = await validateGdriveIndexProvisioning(opts);
    process.stdout.write(`${JSON.stringify(result)}\n`);
  } catch (error) {
    process.stderr.write(`${JSON.stringify({ ok: false, error: error?.message || 'unexpected_error' })}\n`);
    process.exitCode = 1;
  }
}
