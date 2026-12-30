// Host-owned allocation, outside account mounts. The existing ownership lock
// serializes all allocations; GBrain's separate root lock owns the service.
import { mkdir, readdir, readFile, rename, realpath, open } from 'node:fs/promises';
import { isAbsolute, join, resolve } from 'node:path';
import { hostname } from 'node:os';
import { acquireOwnerLock, processAlive } from '../../local-brain/src/owner-lock.mjs';

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
const validModes = new Set(['pglite', 'postgres']);
const allowedOptionKeys = new Set(['mode', 'databaseUrlFile']);
const forbiddenRowKeys = new Set(['databaseUrl', 'database_url', 'password', 'dsn', 'credentials']);

function validateDatabaseUrlFile(filePath) {
  if (typeof filePath !== 'string' || !filePath || /[\x00-\x1f]/.test(filePath)
      || /^[a-z][a-z0-9+.-]*:\/\//i.test(filePath) || !isAbsolute(filePath)
      || filePath.split('/').includes('..')) {
    throw Error('brain_allocation_config_invalid');
  }
  return resolve(filePath);
}

function validateMetadata(options = {}) {
  if (!options || typeof options !== 'object' || Array.isArray(options)) {
    throw Error('brain_allocation_config_invalid');
  }
  for (const key of Object.keys(options)) {
    if (!allowedOptionKeys.has(key)) throw Error('brain_allocation_config_invalid');
  }
  const { mode, databaseUrlFile } = options;
  if (mode !== undefined && !validModes.has(mode)) throw Error('brain_allocation_config_invalid');
  const validatedFile = databaseUrlFile !== undefined ? validateDatabaseUrlFile(databaseUrlFile) : undefined;
  const resolvedMode = mode ?? (validatedFile ? 'postgres' : undefined);
  if (resolvedMode === 'pglite' && validatedFile !== undefined) throw Error('brain_allocation_config_invalid');
  return { mode: resolvedMode, databaseUrlFile: validatedFile };
}

export class BrainAccounts {
  constructor({ directory, domain, firstPort = 32000, lastPort = 32999 }) {
    if (!/^[a-z0-9]+(?:[.-][a-z0-9]+)+$/.test(domain) ||
        !Number.isInteger(firstPort) || !Number.isInteger(lastPort) ||
        firstPort < 1024 || lastPort > 65535 || firstPort > lastPort) throw Error('brain_allocation_config_invalid');
    this.directory = resolve(directory); this.domain = domain;
    this.firstPort = firstPort; this.lastPort = lastPort;
  }
  async transaction(action) {
    await mkdir(this.directory, { recursive: true, mode: 0o700 });
    if (await realpath(this.directory) !== this.directory) throw Error('real_registry_required');
    const lock = acquireOwnerLock(join(this.directory, 'allocation.lock'), { live: h => h.hostname !== hostname() || processAlive(h.pid) });
    try { return await action(); } finally { lock.release(); }
  }
  validate(row, owner) {
    if (!row || typeof row !== 'object' || Array.isArray(row)
        || !uuid.test(owner) || row.owner !== owner || row.endpoint !== `https://${owner}.${this.domain}/mcp`
        || row.publicUrl !== `https://${owner}.${this.domain}` || !Number.isInteger(row.port)
        || row.port < this.firstPort || row.port > this.lastPort) throw Error('brain_binding_conflict');
    for (const key of Object.keys(row)) {
      if (forbiddenRowKeys.has(key)) throw Error('brain_binding_conflict');
    }
    if (row.mode !== undefined && !validModes.has(row.mode)) throw Error('brain_binding_conflict');
    if (row.databaseUrlFile !== undefined) {
      if (row.mode === 'pglite') throw Error('brain_binding_conflict');
      try {
        if (validateDatabaseUrlFile(row.databaseUrlFile) !== row.databaseUrlFile) throw Error('brain_binding_conflict');
      } catch {
        throw Error('brain_binding_conflict');
      }
    }
    return row;
  }
  async validateCompany(stem) {
    const company = stem.slice('company-'.length);
    const host = stem + '.' + this.domain;
    const file = join(this.directory, stem + '.json');
    try {
      if (!uuid.test(company) || await realpath(file) !== file) throw Error();
      const row = JSON.parse(await readFile(file, 'utf8'));
      if (row.company !== company || row.hostname !== host || row.publicUrl !== 'https://' + host
          || Object.keys(row).length !== 4 || !Number.isInteger(row.port)
          || row.port < 33000 || row.port > 33999
          || (row.port >= this.firstPort && row.port <= this.lastPort)) throw Error();
    } catch {
      throw Error('brain_binding_conflict');
    }
  }
  async read(owner) {
    if (!uuid.test(owner)) throw Error('brain_owner_uuid_required');
    try { return this.validate(JSON.parse(await readFile(join(this.directory, owner + '.json'), 'utf8')), owner); }
    catch (error) { if (error.code === 'ENOENT') return null; throw error; }
  }
  async lookup(owner) { return this.transaction(() => this.read(owner)); }
  async allocate(owner, options = {}) {
    const metadata = validateMetadata(options);
    return this.transaction(async () => {
      const previous = await this.read(owner);
      if (previous) {
        if (metadata.mode !== undefined && previous.mode !== metadata.mode) throw Error('brain_binding_conflict');
        if (metadata.databaseUrlFile !== undefined && previous.databaseUrlFile !== metadata.databaseUrlFile) {
          throw Error('brain_binding_conflict');
        }
        return previous;
      }
      const ports = new Set();
      for (const file of await readdir(this.directory)) {
        if (!file.endsWith('.json')) continue;
        const stem = file.slice(0, -5);
        if (stem.startsWith('company-')) {
          await this.validateCompany(stem);
          continue;
        }
        ports.add((await this.read(stem)).port);
      }
      let port = this.firstPort;
      while (ports.has(port) && port <= this.lastPort) port++;
      if (port > this.lastPort) throw Error('brain_endpoint_capacity');
      const publicUrl = `https://${owner}.${this.domain}`;
      const row = {
        owner,
        publicUrl,
        endpoint: publicUrl + '/mcp',
        port,
        ...(metadata.mode !== undefined ? { mode: metadata.mode } : {}),
        ...(metadata.databaseUrlFile !== undefined ? { databaseUrlFile: metadata.databaseUrlFile } : {}),
      };
      const temporary = join(this.directory, owner + '.tmp');
      const file = await open(temporary, 'w', 0o600);
      try { await file.writeFile(JSON.stringify(row) + '\n'); await file.sync(); } finally { await file.close(); }
      await rename(temporary, join(this.directory, owner + '.json'));
      const directory = await open(this.directory, 'r');
      try { await directory.sync(); } finally { await directory.close(); }
      return row;
    });
  }
}
