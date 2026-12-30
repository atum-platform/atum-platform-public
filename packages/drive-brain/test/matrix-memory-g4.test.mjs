import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, mkdir, mkdtemp, readdir, readFile, realpath, rm, symlink, unlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { createServer as createTcpServer } from 'node:net';
import { setTimeout as delay } from 'node:timers/promises';
import postgres from 'postgres';
import {
  DriveBrain,
  MATRIX_CONTROL_STATE_FILE,
  MATRIX_SOURCE_ID,
  MATRIX_STATE_FILE,
  MatrixBrainIndexer,
  MatrixControlError,
  MatrixMemoryControl,
  PIN_PATH,
  PostgresMemoryControl,
  assertMatrixStageIsolation,
  findFreeLoopbackPort,
  readDriveBrainPin,
  syncDirectoryStrict,
} from '../src/index.mjs';
import { parseCliArgs, runDriveBrainService, runMatrixCliCommand } from '../src/cli.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';

const OWNER_A = '51000000-0000-4000-8000-000000000001';
const OWNER_B = '51000000-0000-4000-8000-000000000002';
const AGENT_A = '52000000-0000-4000-8000-000000000001';
const BASE_TS = 1_795_000_000_000;
const TEST_BOOTSTRAP_TOKEN = 'a'.repeat(64);
const TEST_INGEST_TOKEN = 'm'.repeat(64);

class FakeControlPort {
  #rows = new Map();
  #listeners = new Set();
  opened = false;
  failOpen = false;
  failRead = false;
  openGate = null;

  constructor(initialRows = {}) {
    for (const [owner, row] of Object.entries(initialRows)) {
      this.#rows.set(owner, { owner, purgeDebt: false, ...row });
    }
  }

  async open() {
    if (this.openGate) await this.openGate;
    if (this.failOpen) throw new Error('control_unavailable');
    this.opened = true;
  }

  async close() {
    this.opened = false;
    this.emitDisconnect();
  }

  subscribe(listener) {
    this.#listeners.add(listener);
    return () => this.#listeners.delete(listener);
  }

  emit(event) {
    for (const listener of [...this.#listeners]) listener(event);
  }

  emitDisconnect() {
    this.emit(null);
  }

  async read(owner) {
    if (this.failRead) throw new Error('control_unavailable');
    const row = this.#rows.get(owner);
    return row ? structuredClone(row) : null;
  }

  setRowDirect(owner, row) {
    if (row === null) this.#rows.delete(owner);
    else this.#rows.set(owner, { owner, purgeDebt: false, ...row });
  }

  async set(owner, action) {
    const prior = this.#rows.get(owner) ?? { owner, state: 'off', revision: 0, withdrawalId: null, forgottenAt: null, purgeDebt: false };
    if (prior.state === 'forgotten' && action === 'on') {
      throw new Error('brain_control_forgotten');
    }
    const nextState = action === 'forget' ? 'forgotten' : action;
    const next = {
      owner,
      state: nextState,
      revision: prior.revision + 1,
      withdrawalId: nextState === 'forgotten' ? (prior.withdrawalId ?? '99000000-0000-4000-8000-000000000001') : null,
      forgottenAt: nextState === 'forgotten' ? (prior.forgottenAt ?? BASE_TS + 9999) : null,
      purgeDebt: prior.purgeDebt ?? false,
    };
    this.#rows.set(owner, next);
    this.emit({ owner, revision: next.revision });
    return structuredClone(next);
  }
}

// Fake GBrain strictly enforcing pinned c7a94f6e schemas:
// - `gbrain call [--source <id>] <tool> <json>`
// - `delete_page` with `purge: true` hard-deletes page + versions ONLY in `source_id` and returns `{ status: 'purged', purged: true, slug, source_id }`
// - `purge_deleted_pages` requires `yes: true` (and is NEVER called by Matrix code)
// - `get_versions` REJECTS `source_id` without `known_as_of` (matching upstream admin.ts:241) and returns a raw JSON Array `[...]`
// - `serve --http` runs a real loopback HTTP MCP + /health server for dynamic 0259 gate tests
async function createFakeGbrainWithVersions(dir, {
  failRemoveSourceFile = null,
  keepDeletedVersionsFile = null,
  purgeHeldFile = null,
  malformedVersionsFile = null,
  alwaysPurgedContentFile = null,
  bogusPurgedPathFile = null,
} = {}) {
  const binaryPath = join(dir, 'gbrain-matrix-fake.mjs');
  const logPath = join(dir, 'gbrain-matrix-events.jsonl');
  const script = `#!${process.execPath}
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

const logPath = ${JSON.stringify(logPath)};
const failRemoveSourceFile = ${JSON.stringify(failRemoveSourceFile)};
const keepDeletedVersionsFile = ${JSON.stringify(keepDeletedVersionsFile)};
const purgeHeldFile = ${JSON.stringify(purgeHeldFile)};
const malformedVersionsFile = ${JSON.stringify(malformedVersionsFile)};
const alwaysPurgedContentFile = ${JSON.stringify(alwaysPurgedContentFile)};
const bogusPurgedPathFile = ${JSON.stringify(bogusPurgedPathFile)};
const args = process.argv.slice(2);
const cmd = args[0];
const home = process.env.GBRAIN_HOME || process.cwd();
const cfgDir = join(home, '.gbrain');
const cfgPath = join(cfgDir, 'config.json');
const storeKey = createHash('sha256').update(process.env.GBRAIN_DATABASE_URL || 'pglite').digest('hex').slice(0, 12);
const sourcesPath = join(cfgDir, 'sources-' + storeKey + '.json');

function contentHash(text) {
  return createHash('sha256').update(String(text ?? '')).digest('hex');
}
function record(entry) {
  appendFileSync(logPath, JSON.stringify({ cmd, args, ...entry }) + '\\n');
}
function loadSources() {
  return existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {}, deleted_pages: {}, versions: {}, page_purges: {} }];
}
function saveSources(sources) {
  mkdirSync(dirname(sourcesPath), { recursive: true });
  writeFileSync(sourcesPath, JSON.stringify(sources, null, 2));
}
function walkMarkdown(rootDir, parts = []) {
  const found = [];
  if (!existsSync(rootDir)) return found;
  for (const entry of readdirSync(rootDir, { withFileTypes: true })) {
    const rel = [...parts, entry.name];
    const full = join(rootDir, entry.name);
    if (entry.isDirectory()) found.push(...walkMarkdown(full, rel));
    else if (entry.isFile() && /\\.(?:md|mdx)$/.test(entry.name)) {
      found.push({ relPath: rel.join('/'), fullPath: full });
    }
  }
  return found;
}
function deriveSlug(relPath) {
  const wordChars = '\\\\p{Ll}\\\\p{Lm}\\\\p{Lo}\\\\p{M}\\\\p{N}';
  const keepRe = new RegExp('[^' + wordChars + '.\\\\s_\\\\-]', 'gu');
  return relPath
    .replace(/\\.mdx?$/i, '')
    .split('/')
    .map(seg => seg.normalize('NFD').replace(/[\\u0300-\\u036f]/g, '').normalize('NFC').toLowerCase().replace(keepRe, '').replace(/[\\s]+/g, '-').replace(/-+/g, '-').replace(/^-|-$/g, ''))
    .filter(Boolean)
    .join('/');
}
function parseCallTokens(rest) {
  let cliSource = null;
  const positional = [];
  for (let i = 0; i < rest.length; i += 1) {
    if (rest[i] === '--source') {
      cliSource = rest[i + 1];
      i += 1;
      continue;
    }
    if (rest[i].startsWith('--source=')) {
      cliSource = rest[i].slice('--source='.length);
      continue;
    }
    positional.push(rest[i]);
  }
  return { cliSource, tool: positional[0], payload: positional[1] ? JSON.parse(positional[1]) : {} };
}
function searchSources(query, sourceFilterIds) {
  const q = String(query || '').toLowerCase();
  const sources = loadSources();
  const allowed = Array.isArray(sourceFilterIds) && sourceFilterIds.length > 0 ? new Set(sourceFilterIds) : null;
  const results = [];
  for (const src of sources) {
    if (allowed && !allowed.has(src.id)) continue;
    for (const [slug, page] of Object.entries(src.pages || {})) {
      const body = String(page.compiled_truth || '');
      if (!q || body.toLowerCase().includes(q)) {
        results.push({ slug, source_id: src.id, compiled_truth: body });
      }
    }
  }
  return results;
}

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(cfgPath, JSON.stringify({ engine: 'postgres' }));
  record({ action: 'init' });
  process.stdout.write(JSON.stringify({ status: 'ok' }) + '\\n');
} else if (cmd === 'config' && args[1] === 'set') {
  record({ action: 'config_set', key: args[2], value: args[3] });
  process.stdout.write('ok\\n');
} else if (cmd === 'serve' && args.includes('--http')) {
  const portIdx = args.indexOf('--port');
  const port = Number(args[portIdx + 1]);
  const server = createServer(async (req, res) => {
    const pathname = (req.url || '/').split('?')[0];
    if (req.method === 'GET' && pathname === '/health') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true }) + '\\n');
      return;
    }
    if (req.method === 'POST' && pathname === '/mcp') {
      const chunks = [];
      for await (const c of req) chunks.push(c);
      const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      const wantsSse = String(req.headers.accept || '').includes('text/event-stream') || req.headers['x-test-sse'] === '1';
      const malformedSse = req.headers['x-test-malformed-sse'] === '1';
      const driveOnlyGrant = req.headers['x-test-drive-only-grant'] === '1';
      const handleOne = (msg) => {
        if (msg.method === 'tools/call') {
          const name = msg.params?.name;
          const a = msg.params?.arguments || {};
          if (name === 'search') {
            const filterIds = a.source_id ? [a.source_id] : (Array.isArray(a.source_ids) ? a.source_ids : null);
            if (driveOnlyGrant && Array.isArray(filterIds) && filterIds.some(id => id !== 'drive-brain' && id !== 'default')) {
              return {
                jsonrpc: '2.0',
                id: msg.id ?? null,
                result: { isError: true, content: [{ type: 'text', text: JSON.stringify({ error: 'permission_denied', denied_sources: filterIds }) }] },
              };
            }
            const effectiveFilter = driveOnlyGrant && !filterIds ? ['drive-brain', 'default'] : filterIds;
            const results = searchSources(a.query || '', effectiveFilter);
            record({ action: 'mcp_search', query: a.query || '', sourceFilter: filterIds, hits: results.length, wantsSse });
            return {
              jsonrpc: '2.0',
              id: msg.id ?? null,
              result: {
                content: [{ type: 'text', text: JSON.stringify({ results }) }],
              },
            };
          }
          if (name === 'get_page') {
            const src = loadSources().find(s => s.id === (a.source_id || 'default'));
            const page = src?.pages?.[a.slug];
            if (!page) {
              return { jsonrpc: '2.0', id: msg.id ?? null, result: { isError: true, content: [{ type: 'text', text: JSON.stringify({ error: 'page_not_found' }) }] } };
            }
            return { jsonrpc: '2.0', id: msg.id ?? null, result: { content: [{ type: 'text', text: JSON.stringify({ slug: a.slug, source_id: src.id, compiled_truth: page.compiled_truth }) }] } };
          }
        }
        return { jsonrpc: '2.0', id: msg.id ?? null, result: { ok: true } };
      };
      const out = Array.isArray(body) ? body.map(handleOne) : handleOne(body);
      if (wantsSse) {
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        if (malformedSse) {
          res.end('event: message\\ndata: {not-valid-json\\n\\n');
        } else {
          res.end('event: message\\ndata: ' + JSON.stringify(out) + '\\n\\n');
        }
        return;
      }
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify(out) + '\\n');
      return;
    }
    res.writeHead(404, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: 'not_found' }) + '\\n');
  });
  server.listen(port, '127.0.0.1', () => {
    record({ action: 'serve_http_listening', port });
  });
  const shutdown = () => server.close(() => process.exit(0));
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
} else if (cmd === 'sources' && args[1] === 'list') {
  const sources = loadSources();
  record({ action: 'sources_list', ids: sources.map(s => s.id) });
  process.stdout.write(JSON.stringify({ sources }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'add') {
  const sources = loadSources();
  const id = args[2];
  const pathIdx = args.indexOf('--path');
  const stagePath = pathIdx >= 0 ? args[pathIdx + 1] : null;
  if (!sources.some(s => s.id === id)) {
    sources.push({ id, name: id, local_path: stagePath, path: stagePath, page_count: 0, pages: {}, deleted_pages: {}, versions: {}, page_purges: {} });
    saveSources(sources);
  }
  record({ action: 'sources_add', source: id, path: stagePath });
  process.stdout.write(JSON.stringify({ added: id }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'remove') {
  const id = args[2];
  const yes = args.includes('--yes');
  const confirmDestructive = args.includes('--confirm-destructive');
  const sources = loadSources();
  const exists = sources.some(s => s.id === id);
  if (!exists) {
    record({ action: 'sources_remove_not_found', source: id, yes, confirmDestructive });
    process.stderr.write('Source "' + id + '" not found.\\n');
    process.exit(4);
  }
  if (!yes || !confirmDestructive) {
    record({ action: 'sources_remove_unconfirmed', source: id, yes, confirmDestructive });
    process.stderr.write('Refusing to remove without --yes and --confirm-destructive.\\n');
    process.exit(5);
  }
  if (failRemoveSourceFile && existsSync(failRemoveSourceFile)) {
    const blocked = readFileSync(failRemoveSourceFile, 'utf8').trim();
    if (blocked === 'ALL' || blocked === id) {
      record({ action: 'sources_remove_failed_injected', source: id, yes, confirmDestructive });
      process.stderr.write('injected_sources_remove_failure\\n');
      process.exit(5);
    }
  }
  saveSources(sources.filter(s => s.id !== id));
  record({ action: 'sources_remove', source: id, yes, confirmDestructive });
  process.stdout.write(JSON.stringify({ removed: id }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const sourceIdx = args.indexOf('--source');
  const source = sourceIdx >= 0 ? args[sourceIdx + 1] : 'default';
  const sources = loadSources();
  const target = sources.find(s => s.id === source);
  if (!target) {
    process.stderr.write('unknown_source');
    process.exit(1);
  }
  const files = walkMarkdown(stageDir);
  target.pages = target.pages || {};
  target.deleted_pages = target.deleted_pages || {};
  target.versions = target.versions || {};
  target.page_purges = target.page_purges || {};
  const fault = alwaysPurgedContentFile && existsSync(alwaysPurgedContentFile)
    ? readFileSync(alwaysPurgedContentFile, 'utf8') : '';
  const alwaysBlocked = Boolean(fault);
  const bogusPath = bogusPurgedPathFile && existsSync(bogusPurgedPathFile)
    ? readFileSync(bogusPurgedPathFile, 'utf8').trim()
    : null;
  const failures = [];
  let imported = 0;
  let unchanged = 0;
  let skipped = 0;
  for (const file of files) {
    const slug = deriveSlug(file.relPath);
    const content = readFileSync(file.fullPath, 'utf8');
    const cHash = contentHash(content);
    const existingPage = target.pages[slug];
    if (existingPage && existingPage.content_hash === cHash && !alwaysBlocked) {
      unchanged += 1;
      skipped += 1;
      continue;
    }
    if (alwaysBlocked || target.page_purges[cHash]) {
      failures.push({
        path: bogusPath || file.relPath,
        error: 'purged_content: this page content was purged from this source and cannot be saved again',
      });
      skipped += 1;
      continue;
    }
    target.pages[slug] = { relPath: file.relPath, compiled_truth: content, content_hash: cHash };
    delete target.deleted_pages[slug];
    const history = Array.isArray(target.versions[slug]) ? target.versions[slug] : [];
    const last = history[history.length - 1];
    if (!last || last.compiled_truth !== content) {
      history.push({ id: history.length + 1, snapshot_at: new Date().toISOString(), compiled_truth: content, content_hash: cHash });
      target.versions[slug] = history;
    }
    imported += 1;
  }
  target.page_count = Object.keys(target.pages).length;
  saveSources(sources);
  if (fault === 'mixed') {
    failures.push({ path: 'other.md', error: 'disk full PRIVATE-ERR' });
  }
  const out = {
    status: failures.length > 0 ? 'partial' : 'success',
    duration_s: 0.5,
    imported,
    skipped,
    errors: failures.length,
    chunks: 0,
    total_files: files.length,
    unchanged,
    malformed_skipped: 0,
    ...(failures.length > 0 ? { failures } : {}),
    source_id: source,
  };
  record({ action: 'import', source, imported, unchanged, errors: failures.length, totalPages: target.page_count });
  if (source === 'matrix') {
    process.stdout.write('[gbrain phase] import\\n[gbrain] content-sanity warn: PRIVATE-OUT\\n');
    process.stderr.write('PRIVATE-STDERR\\n');
    if (fault.startsWith('{')) {
      process.stdout.write(fault + '\\n');
      process.exit(1);
    }
    if (fault === 'malformed') {
      process.stdout.write('{"status":PRIVATE-JSON}\\n');
      process.exit(0);
    }
  }
  process.stdout.write(JSON.stringify(out) + '\\n');
  if (failures.length > 0) process.exit(1);
} else if (cmd === 'call') {
  const { cliSource, tool, payload } = parseCallTokens(args.slice(1));
  if (tool === 'list_pages') {
    const sourceId = payload.source_id || cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    const pages = Object.keys(target?.pages ?? {}).map(slug => ({ slug, source_id: sourceId }));
    record({ action: 'list_pages', sourceId, count: pages.length });
    process.stdout.write(JSON.stringify({ pages }) + '\\n');
  } else if (tool === 'get_page') {
    const sourceId = payload.source_id || cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    const page = target?.pages?.[payload.slug] ?? (payload.include_deleted ? target?.deleted_pages?.[payload.slug] : null);
    if (!page) {
      process.stderr.write('Page "' + payload.slug + '" not found');
      process.exit(1);
    }
    process.stdout.write(JSON.stringify({ slug: payload.slug, source_id: sourceId, compiled_truth: page.compiled_truth }) + '\\n');
  } else if (tool === 'delete_page') {
    const sourceId = payload.source_id || cliSource || 'default';
    const sources = loadSources();
    const target = sources.find(s => s.id === sourceId);
    const live = target?.pages?.[payload.slug];
    const tombstone = target?.deleted_pages?.[payload.slug];
    if (!live && !tombstone) {
      process.stderr.write('Page "' + payload.slug + '" not found');
      process.exit(1);
    }
    if (payload.purge === true) {
      if (purgeHeldFile && existsSync(purgeHeldFile)) {
        record({ action: 'delete_page_purge_held', sourceId, slug: payload.slug });
        process.stdout.write(JSON.stringify({ status: 'purge_held', purge_held: true, slug: payload.slug }) + '\\n');
        process.exit(0);
      }
      target.page_purges = target.page_purges || {};
      const recordPurgeHash = (entry) => {
        if (!entry) return;
        const h = entry.content_hash || contentHash(entry.compiled_truth);
        if (h) target.page_purges[h] = { slug: payload.slug, purged_at: new Date().toISOString() };
      };
      recordPurgeHash(live);
      recordPurgeHash(tombstone);
      for (const ver of (Array.isArray(target.versions?.[payload.slug]) ? target.versions[payload.slug] : [])) {
        recordPurgeHash(ver);
      }
      delete target.pages[payload.slug];
      if (target.deleted_pages) delete target.deleted_pages[payload.slug];
      const keepDeleted = Boolean(keepDeletedVersionsFile && existsSync(keepDeletedVersionsFile));
      if (!keepDeleted && target.versions) delete target.versions[payload.slug];
      target.page_count = Object.keys(target.pages).length;
      saveSources(sources);
      record({ action: 'delete_page', sourceId, slug: payload.slug, purge: true, tombstones: Object.keys(target.page_purges).length });
      process.stdout.write(JSON.stringify({ status: 'purged', purged: true, slug: payload.slug, source_id: sourceId }) + '\\n');
    } else {
      target.deleted_pages = target.deleted_pages || {};
      if (live) {
        target.deleted_pages[payload.slug] = live;
        delete target.pages[payload.slug];
      }
      target.page_count = Object.keys(target.pages).length;
      saveSources(sources);
      record({ action: 'delete_page', sourceId, slug: payload.slug, purge: false });
      process.stdout.write(JSON.stringify({ status: 'deleted', deleted: true, slug: payload.slug }) + '\\n');
    }
  } else if (tool === 'purge_deleted_pages') {
    record({ action: 'purge_deleted_pages', yes: payload.yes === true });
    if (payload.yes !== true) {
      process.stderr.write('invalid_params: purge_deleted_pages requires yes: true consent\\n');
      process.exit(1);
    }
    process.stdout.write(JSON.stringify({ purged: 0 }) + '\\n');
  } else if (tool === 'get_versions') {
    // Enforce pinned c7a94f6e admin.ts:241 contract!
    if ((payload.source_id !== undefined || payload.diff !== undefined) && payload.known_as_of === undefined) {
      record({ action: 'get_versions_invalid_params', payload });
      process.stderr.write('invalid_params: get_versions: diff and source_id need known_as_of.\\n');
      process.exit(1);
    }
    if (malformedVersionsFile && existsSync(malformedVersionsFile)) {
      record({ action: 'get_versions_malformed', cliSource, slug: payload.slug });
      process.stdout.write(JSON.stringify({ unexpected: 'wrapper_not_array' }) + '\\n');
      process.exit(0);
    }
    const sourceId = cliSource || 'default';
    const target = loadSources().find(s => s.id === sourceId);
    const versions = target?.versions?.[payload.slug] ?? [];
    const out = payload.include_body === true
      ? versions
      : versions.map(({ compiled_truth: _ct, ...meta }) => meta);
    record({ action: 'get_versions', sourceId, slug: payload.slug, count: out.length });
    process.stdout.write(JSON.stringify(out) + '\\n');
  } else if (tool === 'search') {
    const sourceId = payload.source_id || cliSource || 'default';
    const results = searchSources(payload.query || '', [sourceId]);
    record({ action: 'search', sourceId, query: payload.query, hits: results.length });
    process.stdout.write(JSON.stringify({ results }) + '\\n');
  } else {
    process.stderr.write('unsupported_tool:' + tool);
    process.exit(1);
  }
} else {
  process.stderr.write('unsupported_cmd:' + args.join(' '));
  process.exit(1);
}
`;
  await writeFile(binaryPath, script, { mode: 0o755 });
  await chmod(binaryPath, 0o755);
  const binaryBuf = await readFile(binaryPath);
  const sha = createHash('sha256').update(binaryBuf).digest('hex');
  const pin = structuredClone(await readDriveBrainPin(PIN_PATH));
  pin.gbrain.assets[platformKey()].sha256 = sha;
  pin.gbrain.assets[platformKey()].size = binaryBuf.byteLength;
  const pinPath = join(dir, 'pin.json');
  await writeFile(pinPath, JSON.stringify(pin, null, 2));
  return { binaryPath, pinPath, logPath };
}

async function readEvents(logPath) {
  if (!existsSync(logPath)) return [];
  const raw = await readFile(logPath, 'utf8');
  return raw.split('\n').filter(Boolean).map(line => JSON.parse(line));
}

async function readFakeSources(serviceRoot, dbUrl) {
  const storeKey = createHash('sha256').update(dbUrl).digest('hex').slice(0, 12);
  const p = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
  return JSON.parse(await readFile(p, 'utf8'));
}

async function listFiles(rootDir, prefix = '') {
  if (!existsSync(rootDir)) return [];
  const out = [];
  for (const entry of await readdir(rootDir, { withFileTypes: true })) {
    const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
    const full = join(rootDir, entry.name);
    if (entry.isDirectory()) out.push(...await listFiles(full, rel));
    else if (entry.isFile()) out.push(rel);
  }
  return out.sort();
}

function makeMessageItem({
  roomId,
  roomKind,
  roomLabel,
  eventId,
  sender,
  authorKind,
  body,
  ts,
  revision = 1,
  policyEpoch = 1,
  agentPrincipal,
  googleMarked = false,
  googleDerived = false,
  encrypted = false,
}) {
  return {
    roomLabel,
    record: {
      event: {
        event_id: eventId,
        type: 'm.room.message',
        sender,
        origin_server_ts: ts,
        content: {
          msgtype: 'm.text',
          body,
          ...(googleMarked ? { 'io.atum.provenance': { google: true } } : {}),
        },
      },
    },
    decision: {
      action: 'ingest',
      roomId,
      roomKind,
      revision,
      observedTime: ts + 10,
      authorKind,
      policyEpoch,
      visibility: roomKind === 'group' ? 'shared' : 'joined',
      accountFence: false,
      googleDerived,
      ...(encrypted ? { encrypted: true } : {}),
      ...(roomKind === 'agent' && agentPrincipal ? { agentPrincipal } : {}),
    },
  };
}

function makeEditItem({
  roomId,
  roomKind,
  roomLabel,
  eventId,
  replaces,
  sender,
  authorKind,
  body,
  ts,
  revision = 2,
  policyEpoch = 1,
  agentPrincipal,
}) {
  return {
    roomLabel,
    record: {
      event: {
        event_id: eventId,
        type: 'm.room.message',
        sender,
        origin_server_ts: ts,
        content: {
          msgtype: 'm.text',
          body: `* ${body}`,
          'm.new_content': { msgtype: 'm.text', body },
          'm.relates_to': { rel_type: 'm.replace', event_id: replaces },
        },
      },
    },
    decision: {
      action: 'ingest',
      roomId,
      roomKind,
      revision,
      observedTime: ts + 10,
      authorKind,
      policyEpoch,
      visibility: roomKind === 'group' ? 'shared' : 'joined',
      accountFence: false,
      googleDerived: false,
      ...(roomKind === 'agent' && agentPrincipal ? { agentPrincipal } : {}),
    },
  };
}

function makeRedactionItem({ roomId, roomKind, eventId, redacts, sender, authorKind, ts, revision = 2, policyEpoch = 1, agentPrincipal }) {
  return {
    record: {
      event: {
        event_id: eventId,
        type: 'm.room.redaction',
        sender,
        origin_server_ts: ts,
        content: {},
        redacts,
      },
    },
    decision: {
      action: 'ingest',
      roomId,
      roomKind,
      revision,
      observedTime: ts + 10,
      authorKind,
      policyEpoch,
      visibility: roomKind === 'group' ? 'shared' : 'joined',
      accountFence: false,
      googleDerived: false,
      ...(roomKind === 'agent' && agentPrincipal ? { agentPrincipal } : {}),
    },
  };
}

async function waitForHealthzOk(healthPort, timeoutMs = 10_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`);
      const body = await res.json();
      if (res.status === 200 && body.ok === true) return body;
    } catch { /* booting */ }
    await new Promise(r => setTimeout(r, 50));
  }
  throw new Error('healthz_timeout');
}

async function callMcpSearch(port, {
  query,
  source_id = undefined,
  source_ids = undefined,
  id = 1,
  sse = false,
  extraHeaders = {},
} = {}) {
  const args = { query };
  if (source_id !== undefined) args.source_id = source_id;
  if (source_ids !== undefined) args.source_ids = source_ids;
  const res = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: 'POST',
    headers: {
      'content-type': 'application/json',
      ...(sse ? { accept: 'text/event-stream', 'x-test-sse': '1' } : {}),
      ...extraHeaders,
    },
    body: JSON.stringify({
      jsonrpc: '2.0',
      id,
      method: 'tools/call',
      params: { name: 'search', arguments: args },
    }),
  });
  assert.equal(res.status, 200);
  const ct = String(res.headers.get('content-type') || '');
  let rpc;
  if (ct.includes('text/event-stream')) {
    const raw = await res.text();
    const dataLine = raw.split('\n').find(l => l.startsWith('data:'));
    assert.ok(dataLine, `expected SSE data line, got: ${raw}`);
    rpc = JSON.parse(dataLine.slice(5).trim());
  } else {
    rpc = await res.json();
  }
  const text = rpc?.result?.content?.[0]?.text ?? '{}';
  return { rpc, contentType: ct, isError: rpc?.result?.isError === true, payload: JSON.parse(text) };
}

test('PGLite Matrix redaction and Forget use the source-scoped CLI for hard purge', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-matrix-pglite-')));
  const driveRoot = join(work, 'drive');
  const native = join(driveRoot, 'Brain');
  const root = join(work, 'service');
  const stageDir = join(root, 'matrix-stage');
  await mkdir(native, { recursive: true });
  const { binaryPath, pinPath, logPath } = await createFakeGbrainWithVersions(work);
  const brain = new DriveBrain({ root, brain: native, driveRoot, driveBase: 'https://drive.atum.test/files', binary: binaryPath, pinPath });
  try {
    await brain.open();
    assert.equal(brain.mode, 'pglite');
    await brain.ensureMatrixStageOwnership(stageDir);
    const activeEntries = ['first', 'second'].map(slug => ({ slug, stagedPath: slug + '.md' }));
    for (const entry of activeEntries) await writeFile(join(stageDir, entry.stagedPath), '# ' + entry.slug);
    await brain.importStagedMatrixSource({ stageDir, activeEntries });
    await unlink(join(stageDir, 'first.md'));
    const redacted = await brain.importStagedMatrixSource({ stageDir, redactedSlugs: ['first'], activeEntries: activeEntries.slice(1) });
    assert.deepEqual(redacted.purgedHistorySlugs, ['first']);
    assert.deepEqual((await brain.purgeMatrixSource({ stageDir })).deletedSlugs, ['second']);
    const events = await readEvents(logPath);
    const calls = events.filter(e => e.action === 'delete_page' || e.action === 'get_versions');
    assert.deepEqual(calls.map(e => [e.action, e.slug]), [['delete_page', 'first'], ['get_versions', 'first'], ['delete_page', 'second']]);
    for (const event of calls) {
      assert.deepEqual(event.args.slice(0, 4), ['call', '--source', 'matrix', event.action]);
      if (event.action === 'delete_page') assert.equal(event.purge, true);
    }
  } finally {
    await brain.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('G4 end-to-end + Sol R1 P1 #1: pinned c7a94f6e source-scoped delete_page(purge:true), strict get_versions array check, zero brain-wide purge_deleted_pages', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g4-e2e-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const keepDeletedVersionsFile = join(work, 'keep-deleted-versions.flag');
  const purgeHeldFile = join(work, 'purge-held.flag');
  const malformedVersionsFile = join(work, 'malformed-versions.flag');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_e2e';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'project-alpha.md'), '# Project Alpha\nDRIVE-ALPHA-TRUTH: Q4 launch is December 15.\n');

  const { binaryPath, pinPath, logPath } = await createFakeGbrainWithVersions(work, {
    keepDeletedVersionsFile,
    purgeHeldFile,
    malformedVersionsFile,
  });

  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix();
  let clock = BASE_TS;
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
    now: () => clock,
  });
  await control.open();

  const optedOut = new Set(['!opted-out-room:matrix.test']);
  const indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control,
    gbrain: brain,
    optedOutRooms: roomId => optedOut.has(roomId),
    now: () => (clock += 100),
  });

  const batch1 = await indexer.applyBatch([
    makeMessageItem({
      roomId: '!assistant:matrix.test',
      roomKind: 'agent',
      roomLabel: 'Atum Assistant',
      eventId: '$evt-agent-1',
      sender: '@assistant:matrix.test',
      authorKind: 'agent',
      body: 'ASSISTANT-CHAT-CANARY: Drafted the architecture memo.',
      ts: BASE_TS + 1000,
      agentPrincipal: AGENT_A,
    }),
    makeMessageItem({
      roomId: '!team-group:matrix.test',
      roomKind: 'group',
      roomLabel: 'Product Team',
      eventId: '$evt-group-keep',
      sender: '@minh:matrix.test',
      authorKind: 'human',
      body: 'GROUP-CHAT-KEEP-CANARY: Design review moved to Thursday.',
      ts: BASE_TS + 2000,
    }),
    makeMessageItem({
      roomId: '!team-group:matrix.test',
      roomKind: 'group',
      roomLabel: 'Product Team',
      eventId: '$evt-group-redact',
      sender: '@minh:matrix.test',
      authorKind: 'human',
      body: 'REDACTED-SECRET-TOKEN-991122: temporary password never keep',
      ts: BASE_TS + 2500,
    }),
    makeMessageItem({
      roomId: '!team-group:matrix.test',
      roomKind: 'group',
      roomLabel: 'Product Team',
      eventId: '$evt-google-marked',
      sender: '@owner:matrix.test',
      authorKind: 'owner',
      body: 'GOOGLE-MARKED-EVENT-FORBIDDEN-8877',
      ts: BASE_TS + 2600,
      googleMarked: true,
    }),
    makeMessageItem({
      roomId: '!opted-out-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Private OptOut',
      eventId: '$evt-optout-1',
      sender: '@friend:matrix.test',
      authorKind: 'human',
      body: 'OPTED-OUT-ROOM-FORBIDDEN-4455',
      ts: BASE_TS + 2700,
    }),
    makeMessageItem({
      roomId: '!encrypted-room:matrix.test',
      roomKind: 'person',
      roomLabel: 'Encrypted DM',
      eventId: '$evt-enc-1',
      sender: '@friend:matrix.test',
      authorKind: 'human',
      body: 'ENCRYPTED-ROOM-FORBIDDEN-6677',
      ts: BASE_TS + 2800,
      encrypted: true,
    }),
    makeMessageItem({
      roomId: '!leaving-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Temp Room',
      eventId: '$evt-leave-1',
      sender: '@peer:matrix.test',
      authorKind: 'human',
      body: 'LEFT-ROOM-TEMP-CANARY-3322',
      ts: BASE_TS + 2900,
    }),
  ], { expectedRevision: 1 });

  assert.equal(batch1.ok, true);
  assert.equal(batch1.counts.skippedGoogle, 1);
  assert.equal(batch1.activePages, 3);

  const driveHits = await brain.searchSource('drive-brain', 'DRIVE-ALPHA-TRUTH');
  assert.equal(driveHits.results.length, 1);

  const assistantHits = await indexer.query('ASSISTANT-CHAT-CANARY');
  assert.equal(assistantHits.results.length, 1);
  assert.ok(assistantHits.results[0].compiled_truth.includes('[event:$evt-agent-1]'));
  assert.ok(assistantHits.results[0].compiled_truth.includes('Room-ID: !assistant:matrix.test'));

  const groupHits = await indexer.query('GROUP-CHAT-KEEP-CANARY');
  assert.equal(groupHits.results.length, 1);
  const groupSlug = groupHits.results[0].slug;

  assert.equal((await indexer.query('GOOGLE-MARKED-EVENT-FORBIDDEN-8877')).results.length, 0);
  assert.equal((await indexer.query('OPTED-OUT-ROOM-FORBIDDEN-4455')).results.length, 0);
  assert.equal((await indexer.query('ENCRYPTED-ROOM-FORBIDDEN-6677')).results.length, 0);

  const versionsBefore = await brain.getPageVersions(MATRIX_SOURCE_ID, groupSlug);
  assert.equal(versionsBefore.length, 1);
  assert.ok(versionsBefore[0].compiled_truth.includes('REDACTED-SECRET-TOKEN-991122'));

  // Apply redaction + room suppression -> source-scoped delete_page({ purge: true }), NEVER purge_deleted_pages!
  const leaveSlug = (await indexer.query('LEFT-ROOM-TEMP-CANARY-3322')).results[0].slug;
  const batch2 = await indexer.applyBatch([
    makeRedactionItem({
      roomId: '!team-group:matrix.test',
      roomKind: 'group',
      eventId: '$evt-redaction-1',
      redacts: '$evt-group-redact',
      sender: '@minh:matrix.test',
      authorKind: 'human',
      ts: BASE_TS + 4000,
      revision: 2,
    }),
    {
      decision: {
        action: 'suppress',
        roomId: '!leaving-room:matrix.test',
        roomKind: 'group',
        cause: 'left',
        policyEpoch: 2,
        occurredAt: BASE_TS + 4100,
      },
    },
  ], { expectedRevision: 1 });

  assert.equal(batch2.counts.redacted, 1);
  assert.equal(batch2.counts.suppressed, 1);
  assert.equal((await indexer.query('REDACTED-SECRET-TOKEN-991122')).results.length, 0);
  assert.equal((await indexer.query('LEFT-ROOM-TEMP-CANARY-3322')).results.length, 0);

  const groupVersionsAfter = await brain.getPageVersions(MATRIX_SOURCE_ID, groupSlug);
  assert.equal(groupVersionsAfter.length, 1);
  for (const v of groupVersionsAfter) {
    assert.ok(!String(v.compiled_truth).includes('REDACTED-SECRET-TOKEN-991122'));
  }
  assert.equal((await brain.getPageVersions(MATRIX_SOURCE_ID, leaveSlug)).length, 0);

  // Sol R1 P1 #1: Malformed non-array get_versions MUST fail closed (never treated as empty!).
  await writeFile(malformedVersionsFile, '1');
  await assert.rejects(brain.getPageVersions(MATRIX_SOURCE_ID, groupSlug), /matrix_redaction_purge_failed/);
  await unlink(malformedVersionsFile);

  // Sol R1 P1 #1: `purge_held` receipt MUST fail closed, and clearing it allows clean retry!
  await writeFile(purgeHeldFile, '1');
  await assert.rejects(
    indexer.applyBatch([
      makeRedactionItem({
        roomId: '!team-group:matrix.test',
        roomKind: 'group',
        eventId: '$evt-redaction-held',
        redacts: '$evt-group-keep',
        sender: '@minh:matrix.test',
        authorKind: 'human',
        ts: BASE_TS + 4500,
        revision: 3,
      }),
    ], { expectedRevision: 1 }),
    /matrix_redaction_purge_failed/,
  );
  await unlink(purgeHeldFile);
  await indexer.applyBatch([], { expectedRevision: 1 });
  assert.equal((await brain.getPageVersions(MATRIX_SOURCE_ID, groupSlug)).length, 0);

  // Sol R1 P1 #1: Surviving version history after purge MUST fail closed!
  await writeFile(keepDeletedVersionsFile, '1');
  await assert.rejects(
    indexer.applyBatch([
      makeRedactionItem({
        roomId: '!assistant:matrix.test',
        roomKind: 'agent',
        eventId: '$evt-redaction-orphan',
        redacts: '$evt-agent-1',
        sender: '@assistant:matrix.test',
        authorKind: 'agent',
        ts: BASE_TS + 4600,
        revision: 2,
        agentPrincipal: AGENT_A,
      }),
    ], { expectedRevision: 1 }),
    /matrix_redaction_purge_failed/,
  );
  await unlink(keepDeletedVersionsFile);

  const events = await readEvents(logPath);
  assert.equal(events.filter(e => e.action === 'purge_deleted_pages').length, 0,
    'MUST NEVER call brain-wide purge_deleted_pages');
  assert.equal(events.filter(e => e.action === 'get_versions_invalid_params').length, 0,
    'get_versions must obey pinned c7a94f6e schema');
  assert.ok(events.some(e => e.action === 'delete_page' && e.purge === true && e.sourceId === 'matrix'));

  await control.close();
  await brain.close();
  await rm(work, { recursive: true, force: true });
});

test('Sol R1 P1 #5: redacting an edit event_id wipes replacement text, and pre-engine durable state + pendingPurges prevents plaintext resurrection after purge failure', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g4-p1-5-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const purgeHeldFile = join(work, 'purge-held.flag');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_p1_5';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'n.md'), '# N\nbody\n');

  const { binaryPath, pinPath } = await createFakeGbrainWithVersions(work, { purgeHeldFile });
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix();
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
  });
  await control.open();

  const indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control,
    gbrain: brain,
  });

  // Ingest original message + surviving anchor message + edit replacing original.
  await indexer.applyBatch([
    makeMessageItem({
      roomId: '!edit-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Edit Test',
      eventId: '$evt-anchor',
      sender: '@alice:matrix.test',
      authorKind: 'human',
      body: 'ANCHOR-KEEP-TEXT',
      ts: BASE_TS + 100,
    }),
    makeMessageItem({
      roomId: '!edit-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Edit Test',
      eventId: '$evt-orig',
      sender: '@bob:matrix.test',
      authorKind: 'human',
      body: 'ORIGINAL-PRE-EDIT-TEXT',
      ts: BASE_TS + 200,
      revision: 1,
    }),
    makeEditItem({
      roomId: '!edit-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Edit Test',
      eventId: '$evt-edit-1',
      replaces: '$evt-orig',
      sender: '@bob:matrix.test',
      authorKind: 'human',
      body: 'SECRET-EDITED-TEXT-MUST-DIE',
      ts: BASE_TS + 300,
      revision: 2,
    }),
  ], { expectedRevision: 1 });
  const hitBefore = await indexer.query('SECRET-EDITED-TEXT-MUST-DIE');
  assert.equal(hitBefore.results.length, 1);
  const slug = hitBefore.results[0].slug;

  // Now inject GBrain purge failure AND redact the EDIT's own event_id (`$evt-edit-1`, NOT `$evt-orig`)!
  await writeFile(purgeHeldFile, '1');
  await assert.rejects(
    indexer.applyBatch([
      makeRedactionItem({
        roomId: '!edit-room:matrix.test',
        roomKind: 'group',
        eventId: '$evt-redact-edit-id',
        redacts: '$evt-edit-1',
        sender: '@bob:matrix.test',
        authorKind: 'human',
        ts: BASE_TS + 400,
        revision: 3,
      }),
    ], { expectedRevision: 1 }),
    /matrix_redaction_purge_failed/,
  );

  // Even though GBrain purge failed, local state AND stage MUST ALREADY be wiped of the edit plaintext
  // AND `pendingPurges` MUST be durably recorded on disk!
  const rawStateDuringFailure = await readFile(join(matrixState, MATRIX_STATE_FILE), 'utf8');
  assert.ok(!rawStateDuringFailure.includes('SECRET-EDITED-TEXT-MUST-DIE'),
    'redacted edit plaintext must be wiped from durable state BEFORE GBrain call');
  const parsedState = JSON.parse(rawStateDuringFailure);
  assert.ok(parsedState.pendingPurges.includes(slug), 'pendingPurges must record the slug durably');

  const stageFiles = await listFiles(matrixStage);
  for (const rel of stageFiles) {
    const body = await readFile(join(matrixStage, rel), 'utf8');
    assert.ok(!body.includes('SECRET-EDITED-TEXT-MUST-DIE'), 'stage must not contain redacted edit text');
  }

  // Clear purge failure and apply a brand-new unrelated message: pendingPurges retries and wipes
  // GBrain history cleanly, and redacted edit plaintext NEVER returns!
  await unlink(purgeHeldFile);
  await indexer.applyBatch([
    makeMessageItem({
      roomId: '!edit-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Edit Test',
      eventId: '$evt-after',
      sender: '@alice:matrix.test',
      authorKind: 'human',
      body: 'AFTER-RECOVERY-TEXT',
      ts: BASE_TS + 500,
    }),
  ], { expectedRevision: 1 });

  assert.equal((await indexer.query('SECRET-EDITED-TEXT-MUST-DIE')).results.length, 0);
  assert.equal((await indexer.query('AFTER-RECOVERY-TEXT')).results.length, 1);
  const versionsAfter = await brain.getPageVersions(MATRIX_SOURCE_ID, slug);
  assert.equal(versionsAfter.length, 1);
  assert.ok(!versionsAfter[0].compiled_truth.includes('SECRET-EDITED-TEXT-MUST-DIE'));
  const finalState = JSON.parse(await readFile(join(matrixState, MATRIX_STATE_FILE), 'utf8'));
  assert.deepEqual(finalState.pendingPurges, []);

  await control.close();
  await brain.close();
  await rm(work, { recursive: true, force: true });
});

test('Astra P0 Amendment #5 + Sol R1 P1 #6: terminal forgotten purges ONLY matrix, fails closed on directory fsync failure BEFORE purge, preserves Drive & Google, and stays closed after restart/restore', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g4-forget-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const failRemoveSourceFile = join(work, 'fail-remove-source.flag');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_forget';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(join(gdriveStage, 'GoogleDrive'), { recursive: true });
  await writeFile(join(nativeBrainDir, 'keep-drive.md'), '# Keep Drive\nDRIVE-MUST-SURVIVE-FORGET\n');
  await writeFile(join(gdriveStage, 'GoogleDrive', 'keep-google.md'), 'Source: Google Drive\nGOOGLE-MUST-SURVIVE-FORGET\n');

  const { binaryPath, pinPath, logPath } = await createFakeGbrainWithVersions(work, { failRemoveSourceFile });
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();
  await brain.importStagedGoogleSource({
    sourceId: 'gdrive',
    stageDir: gdriveStage,
    activeEntries: [{ sourcePath: 'GoogleDrive/keep-google.md', stagedPath: 'GoogleDrive/keep-google.md', slug: 'googledrive/keep-google' }],
  });

  // Sol R1 P1 #6: Verify newly created stateDir syncs BOTH stateDir AND parent dir,
  // and injected directory fsync failure aborts Forget BEFORE calling onForget!
  const syncedDirs = [];
  let failSyncDir = false;
  const trackingSyncDir = async (dirPath) => {
    syncedDirs.push(dirPath);
    if (failSyncDir) {
      const err = new Error('EIO_dir_fsync');
      err.code = 'EIO';
      throw err;
    }
  };

  const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix({ gdriveStageRoot: gdriveStage });
  let forgetCalls = 0;
  let indexer = null;
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
    syncDir: trackingSyncDir,
    onForget: async ({ signal }) => {
      forgetCalls += 1;
      await indexer.purge({ reason: 'forgotten', signal });
    },
  });
  indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    gdriveStageRoot: gdriveStage,
    protectedPaths,
    control,
    gbrain: brain,
    syncDir: trackingSyncDir,
  });
  await control.open();
  assert.ok(syncedDirs.includes(matrixState), 'new stateDir must be fsynced');
  assert.ok(syncedDirs.includes(dirname(matrixState)), 'parent dir of new stateDir must be fsynced');

  await indexer.applyBatch([
    makeMessageItem({
      roomId: '!forget-room:matrix.test',
      roomKind: 'group',
      roomLabel: 'Forget Group',
      eventId: '$evt-forget-1',
      sender: '@peer:matrix.test',
      authorKind: 'human',
      body: 'MATRIX-FORGET-PURGE-TARGET',
      ts: BASE_TS + 100,
    }),
  ], { expectedRevision: 1 });
  assert.ok((await listFiles(matrixStage)).length > 0);

  // Inject directory fsync failure BEFORE Forget -> MUST abort before calling onForget!
  failSyncDir = true;
  await assert.rejects(control.setState('forget'), /EIO_dir_fsync/);
  assert.equal(forgetCalls, 0, 'Forget MUST NOT invoke destructive purge when tombstone dir fsync fails');
  failSyncDir = false;

  // Now inject GBrain `sources remove matrix` failure: tombstone persists durably, purge fails closed!
  await writeFile(failRemoveSourceFile, 'matrix');
  await assert.rejects(control.refresh(), /matrix_source_purge_failed/);
  const failedState = control.getState();
  assert.equal(failedState.state, 'forgotten');
  assert.equal(failedState.terminalForgotten, true);
  assert.equal(failedState.purgePending, true);
  assert.equal(failedState.purgedAt, null);
  assert.ok((await listFiles(matrixStage)).length > 0);
  await assert.rejects(
    indexer.query('MATRIX-FORGET-PURGE-TARGET'),
    err => err instanceof MatrixControlError && err.code === 'memory_forgotten',
  );
  await control.close();

  // Clear remove failure and restart: startup finishes pending purge!
  await unlink(failRemoveSourceFile);
  let indexer2 = null;
  const control2 = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
    onForget: async ({ signal }) => {
      await indexer2.purge({ reason: 'forgotten', signal });
    },
  });
  indexer2 = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    gdriveStageRoot: gdriveStage,
    protectedPaths,
    control: control2,
    gbrain: brain,
  });
  const stateAfterRetry = await control2.open();
  assert.equal(stateAfterRetry.state, 'forgotten');
  assert.equal(stateAfterRetry.terminalForgotten, true);
  assert.equal(stateAfterRetry.purgePending, false);
  assert.ok(typeof stateAfterRetry.purgedAt === 'string');

  const events = await readEvents(logPath);
  const removeEvents = events.filter(e => e.action === 'sources_remove');
  assert.equal(removeEvents.length, 1);
  assert.equal(removeEvents[0].source, 'matrix');
  assert.equal(removeEvents[0].yes, true);
  assert.equal(removeEvents[0].confirmDestructive, true);
  assert.equal(events.filter(e => e.action === 'purge_deleted_pages').length, 0);

  const sourcesAfter = await readFakeSources(serviceRoot, dbUrl);
  const sourceIds = sourcesAfter.map(s => s.id).sort();
  assert.ok(!sourceIds.includes('matrix'));
  assert.ok(sourceIds.includes('default'));
  assert.ok(sourceIds.includes('drive-brain'));
  assert.ok(sourceIds.includes('gdrive'));
  assert.equal((await brain.searchSource('drive-brain', 'DRIVE-MUST-SURVIVE-FORGET')).results.length, 1);
  assert.equal((await brain.searchSource('gdrive', 'GOOGLE-MUST-SURVIVE-FORGET')).results.length, 1);
  assert.equal((await listFiles(matrixStage)).length, 0);
  assert.equal(existsSync(join(matrixState, MATRIX_STATE_FILE)), false);
  assert.equal(existsSync(join(matrixState, MATRIX_CONTROL_STATE_FILE)), true);
  assert.equal(existsSync(join(nativeBrainDir, 'keep-drive.md')), true);
  await control2.close();

  // Restart against restored DB claiming state='on', revision=1 -> stays permanently forgotten!
  const restoredDbPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const control3 = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: restoredDbPort,
  });
  const restoredState = await control3.open();
  assert.equal(restoredState.state, 'forgotten');
  assert.equal(restoredState.terminalForgotten, true);
  await assert.rejects(control3.setState('on'), err => err instanceof MatrixControlError && err.code === 'memory_forgotten');
  await control3.close();
  await brain.close();
  await rm(work, { recursive: true, force: true });
});

test('Sol R1 P1 #4 & #3 security boundaries: persisted stage ownership before cleanup, no trusting engine matrix_source flag alone, cross-account CLI rejection, symlink escape', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g4-sec-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const gdriveStage = join(serviceRoot, 'gdrive-stage');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_sec';

  await mkdir(nativeBrainDir, { recursive: true });
  await mkdir(gdriveStage, { recursive: true });
  await writeFile(join(nativeBrainDir, 'note.md'), '# Note\nhello\n');

  const { binaryPath, pinPath } = await createFakeGbrainWithVersions(work);
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  // Sol R1 P1 #4: Forget/purge MUST refuse pruning an unowned directory when Matrix has no persisted binding!
  const unownedDir = join(serviceRoot, 'innocent-dir');
  await mkdir(unownedDir, { recursive: true });
  await writeFile(join(unownedDir, 'precious.md'), 'DO NOT DELETE');
  await assert.rejects(brain.purgeMatrixSource({ stageDir: unownedDir }), /provenance_boundary_violation/);
  assert.equal(existsSync(join(unownedDir, 'precious.md')), true, 'unowned dir must never be pruned');

  // Sol R1 P1 #4: Engine source with `matrix_source: true` flag but NO persisted Matrix provenance MUST be refused!
  const storeKey = createHash('sha256').update(dbUrl).digest('hex').slice(0, 12);
  const sourcesJsonPath = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
  const fakeSources = JSON.parse(await readFile(sourcesJsonPath, 'utf8'));
  fakeSources.push({ id: 'matrix', name: 'matrix', matrix_source: true, local_path: unownedDir, page_count: 0, pages: {}, versions: {} });
  await writeFile(sourcesJsonPath, JSON.stringify(fakeSources, null, 2));
  await assert.rejects(brain.purgeMatrixSource({ stageDir: unownedDir }), /provenance_boundary_violation/);
  assert.equal(existsSync(join(unownedDir, 'precious.md')), true);
  // Restore clean sources list for subsequent checks.
  await writeFile(sourcesJsonPath, JSON.stringify(fakeSources.filter(s => s.id !== 'matrix'), null, 2));

  // Path isolation & symlink escape checks.
  await assert.rejects(assertMatrixStageIsolation(join(nativeBrainDir, 'matrix'), { nativeDriveRoot: driveRoot }), /provenance_boundary_violation/);
  await assert.rejects(assertMatrixStageIsolation(join(gdriveStage, 'sub'), { gdriveStageRoot: gdriveStage }), /provenance_boundary_violation/);
  await assert.rejects(assertMatrixStageIsolation('/srv/atum/owner-1/drive/matrix'), /provenance_boundary_violation/);

  const outsideDir = join(work, 'outside-target');
  await mkdir(outsideDir, { recursive: true });
  const symlinkStage = join(serviceRoot, 'matrix-symlink-stage');
  await symlink(outsideDir, symlinkStage);

  const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix({ gdriveStageRoot: gdriveStage });
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
  });
  await control.open();

  const symlinkIndexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: symlinkStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    gdriveStageRoot: gdriveStage,
    protectedPaths,
    control,
    gbrain: brain,
  });
  await assert.rejects(symlinkIndexer.applyBatch([], { expectedRevision: 1 }), /stage_path_escape_rejected/);

  // Real matrix stage bound -> supplying a DIFFERENT stageDir to purgeMatrixSource MUST fail closed!
  const realIndexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    gdriveStageRoot: gdriveStage,
    protectedPaths,
    control,
    gbrain: brain,
  });
  await realIndexer.applyBatch([
    makeMessageItem({
      roomId: '!sec:matrix.test',
      roomKind: 'person',
      roomLabel: 'Sec',
      eventId: '$evt-sec-1',
      sender: '@peer:matrix.test',
      authorKind: 'human',
      body: 'SEC-CANARY',
      ts: BASE_TS + 100,
    }),
  ], { expectedRevision: 1 });
  await assert.rejects(brain.purgeMatrixSource({ stageDir: unownedDir }), /provenance_boundary_violation/);
  assert.equal(existsSync(join(unownedDir, 'precious.md')), true);

  await control.close();
  await brain.close();

  // Sol R1 P1 #3: CLI `matrix-sync` rejects batch files lacking owner OR carrying another account's owner!
  assert.equal(parseCliArgs(['matrix-control', '/tmp/cfg.json', '--action', 'status']).command, 'matrix-control');
  const cliConfig = {
    root: join(work, 'cli-service'),
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_cli',
    matrix: { enabled: true, owner: OWNER_A },
  };
  const missingOwnerBatch = join(work, 'batch-no-owner.json');
  await writeFile(missingOwnerBatch, JSON.stringify({ items: [] }));
  await assert.rejects(
    runMatrixCliCommand('matrix-sync', cliConfig, { pinPath, control: new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } }), batchFile: missingOwnerBatch }),
    err => err instanceof MatrixControlError && err.code === 'account_mismatch',
  );
  const wrongOwnerBatch = join(work, 'batch-wrong-owner.json');
  await writeFile(wrongOwnerBatch, JSON.stringify({ accountId: OWNER_B, principalId: OWNER_B, owner: OWNER_B, items: [] }));
  await assert.rejects(
    runMatrixCliCommand('matrix-sync', cliConfig, { pinPath, control: new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } }), batchFile: wrongOwnerBatch }),
    err => err instanceof MatrixControlError && err.code === 'account_mismatch',
  );

  // Valid owner-bound batch file succeeds cleanly.
  const validOwnerBatch = join(work, 'batch-valid-owner.json');
  await writeFile(validOwnerBatch, JSON.stringify({
    accountId: OWNER_A,
    principalId: OWNER_A,
    owner: OWNER_A,
    expectedRevision: 1,
    items: [
      makeMessageItem({
        roomId: '!cli-room:matrix.test',
        roomKind: 'group',
        roomLabel: 'CLI Group',
        eventId: '$evt-cli-1',
        sender: '@peer:matrix.test',
        authorKind: 'human',
        body: 'CLI-SYNC-CANARY',
        ts: BASE_TS + 200,
      }),
    ],
  }));
  const cliControl = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const syncOut = await runMatrixCliCommand('matrix-sync', cliConfig, {
    pinPath,
    control: cliControl,
    batchFile: validOwnerBatch,
    writeOut: () => {},
  });
  assert.equal(syncOut.activePages, 1);

  await rm(work, { recursive: true, force: true });
});

test('Sol R2 P1 #4, #6, #7: no applyBatch/Forget deadlock, interrupted first batch stage cleanly purged by Forget, and failed parent dir fsync is NEVER skipped on retry', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g4-r2-p1-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_r2_p1';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'note.md'), '# Note\nkeep\n');

  const { binaryPath, pinPath } = await createFakeGbrainWithVersions(work);
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  // --- Sol R2 P1 #6: Interrupted first batch leaves provably Matrix-owned stage that Forget cleanly removes ---
  const controlPort6 = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix();
  let indexer6 = null;
  const control6 = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort6,
    onForget: async ({ signal }) => {
      await indexer6.purge({ reason: 'forgotten', signal });
    },
  });
  const interruptedBrainProxy = {
    ensureMatrixStageOwnership: (...a) => brain.ensureMatrixStageOwnership(...a),
    importStagedMatrixSource: async () => { throw new Error('simulated_crash_after_first_stage_write'); },
    purgeMatrixSource: (...a) => brain.purgeMatrixSource(...a),
  };
  indexer6 = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: control6,
    gbrain: interruptedBrainProxy,
  });
  await control6.open();

  await assert.rejects(
    indexer6.applyBatch([
      makeMessageItem({
        roomId: '!crash-first:matrix.test',
        roomKind: 'group',
        roomLabel: 'Crash First',
        eventId: '$evt-crash-1',
        sender: '@peer:matrix.test',
        authorKind: 'human',
        body: 'FIRST-BATCH-STAGED-PLAINTEXT',
        ts: BASE_TS + 100,
      }),
    ], { expectedRevision: 1 }),
    /simulated_crash_after_first_stage_write/,
  );
  // Staged Markdown exists on disk even though GBrain import never succeeded!
  assert.ok((await listFiles(matrixStage)).length > 0);

  // --- Sol R2 P1 #4: Concurrent applyBatch + forgotten transition MUST NOT deadlock and MUST finish with purgePending === false! ---
  controlPort6.setRowDirect(OWNER_A, {
    state: 'forgotten',
    revision: 2,
    withdrawalId: '88000000-0000-4000-8000-000000000001',
    forgottenAt: BASE_TS + 500,
  });
  await assert.rejects(
    indexer6.applyBatch([
      makeMessageItem({
        roomId: '!crash-first:matrix.test',
        roomKind: 'group',
        roomLabel: 'Crash First',
        eventId: '$evt-after-forget',
        sender: '@peer:matrix.test',
        authorKind: 'human',
        body: 'MUST-BE-REJECTED-NO-DEADLOCK',
        ts: BASE_TS + 600,
      }),
    ], { verifyFresh: true, expectedRevision: 1 }),
    err => err instanceof MatrixControlError && err.code === 'memory_forgotten',
  );
  await control6.waitForPending();
  const afterForget6 = control6.getState();
  assert.equal(afterForget6.state, 'forgotten');
  assert.equal(afterForget6.terminalForgotten, true);
  assert.equal(afterForget6.purgePending, false, 'Forget must complete cleanly without deadlocking');
  assert.equal((await listFiles(matrixStage)).length, 0, 'interrupted first-batch stage must be completely purged by Forget');
  await control6.close();

  // --- Sol R2 P1 #7: Failed parent dir fsync is NEVER skipped on retry even after stateDir already exists! ---
  const freshStateDir = join(work, 'p1-7-parent', 'matrix-state');
  const freshParentDir = dirname(freshStateDir);
  await mkdir(freshParentDir, { recursive: true });
  let failParentFsync = true;
  let parentFsyncAttempts = 0;
  let forgetCalled = 0;
  const faultSyncDir = async (dirPath) => {
    const target = await realpath(dirPath).catch(() => dirPath);
    const parentReal = await realpath(freshParentDir);
    if (target === parentReal) {
      parentFsyncAttempts += 1;
      if (failParentFsync) {
        const err = new Error('EIO_parent_fsync');
        err.code = 'EIO';
        throw err;
      }
    }
  };
  const controlPort7 = new FakeControlPort({ [OWNER_A]: { state: 'forgotten', revision: 1, withdrawalId: '77000000-0000-4000-8000-000000000001', forgottenAt: BASE_TS } });
  const control7 = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: freshStateDir,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort7,
    syncDir: faultSyncDir,
    onForget: async () => { forgetCalled += 1; },
  });

  // Attempt 1: creates freshStateDir, then parent fsync fails -> aborts BEFORE onForget!
  await assert.rejects(control7.open(), /EIO_parent_fsync/);
  assert.equal(existsSync(freshStateDir), true, 'stateDir was created before parent fsync failed');
  assert.equal(forgetCalled, 0, 'onForget must NOT run when parent dir fsync fails on attempt 1');
  const attemptsAfterFirst = parentFsyncAttempts;
  assert.ok(attemptsAfterFirst >= 1);

  // Attempt 2: freshStateDir ALREADY EXISTS on disk -> retry MUST STILL fsync parent and STILL fail closed!
  await assert.rejects(control7.refresh(), /EIO_parent_fsync/);
  assert.ok(parentFsyncAttempts > attemptsAfterFirst, 'retry MUST NOT skip parent dir fsync when stateDir exists');
  assert.equal(forgetCalled, 0, 'onForget must NOT run when parent dir fsync still fails on retry');

  // Attempt 3: parent fsync succeeds -> tombstone persists durably and onForget executes cleanly!
  failParentFsync = false;
  const final7 = await control7.refresh();
  assert.equal(final7.state, 'forgotten');
  assert.equal(final7.purgePending, false);
  assert.equal(forgetCalled, 1);

  await control7.close();
  await brain.close();
  await rm(work, { recursive: true, force: true });
});

test('P0-GB-PURGED-CONTENT (prevention): redaction reverting to prior version hash, edit round-trip, and pendingPurges crash-retry never deadlock against GBrain page_purges tombstones', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gbrain-purged-prevent-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_purged_prevent';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'drive.md'), '# Drive\nDRIVE-KEEP\n');

  const { binaryPath, pinPath, logPath } = await createFakeGbrainWithVersions(work);
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix();
  let clock = BASE_TS;
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
    now: () => clock,
  });
  await control.open();

  const indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control,
    gbrain: brain,
    now: () => (clock += 100),
  });

  try {
    // 1) Ingest M1 into agent room + untouched sibling room (v1 hash H1 recorded in page_versions).
    await indexer.applyBatch([
      makeMessageItem({
        roomId: '!mdqavxglkbvkdlmgua:matrix.test',
        roomKind: 'agent',
        roomLabel: 'Atum Agent',
        eventId: '$evt-m1',
        sender: '@owner:matrix.test',
        authorKind: 'owner',
        body: 'KEEP-MESSAGE-ALPHA',
        ts: BASE_TS + 1000,
        agentPrincipal: AGENT_A,
      }),
      makeMessageItem({
        roomId: '!untouched-room:matrix.test',
        roomKind: 'group',
        roomLabel: 'Untouched Room',
        eventId: '$evt-sibling-1',
        sender: '@peer:matrix.test',
        authorKind: 'human',
        body: 'SIBLING-UNCHANGED-TEXT',
        ts: BASE_TS + 1100,
      }),
    ], { expectedRevision: 1 });

    // 2) Ingest M2 into same agent room (v2 hash H2; page_versions now holds [H1, H2]).
    await indexer.applyBatch([
      makeMessageItem({
        roomId: '!mdqavxglkbvkdlmgua:matrix.test',
        roomKind: 'agent',
        roomLabel: 'Atum Agent',
        eventId: '$evt-m2',
        sender: '@owner:matrix.test',
        authorKind: 'owner',
        body: 'SECRET-TO-REDACT-BETA',
        ts: BASE_TS + 2000,
        agentPrincipal: AGENT_A,
      }),
    ], { expectedRevision: 1 });

    const hitsBefore = await indexer.query('KEEP-MESSAGE-ALPHA');
    assert.equal(hitsBefore.results.length, 1);
    const agentSlug = hitsBefore.results[0].slug;
    assert.ok(!hitsBefore.results[0].compiled_truth.includes('Projection-Revision:'));

    // 3) Redact M2 -> surviving message set is `[M1]` again!
    // GBrain `delete_page({ purge: true })` tombstones BOTH H2 and H1 in `page_purges`.
    // Prevention MUST bump `Projection-Revision: 1` so surviving `[M1]` gets a fresh hash
    // without EVER clearing `page_purges` tombstones or resurrecting M2.
    const redactRes = await indexer.applyBatch([
      makeRedactionItem({
        roomId: '!mdqavxglkbvkdlmgua:matrix.test',
        roomKind: 'agent',
        eventId: '$evt-redact-m2',
        redacts: '$evt-m2',
        sender: '@owner:matrix.test',
        authorKind: 'owner',
        ts: BASE_TS + 3000,
        revision: 2,
        agentPrincipal: AGENT_A,
      }),
    ], { expectedRevision: 1 });
    assert.equal(redactRes.ok, true);
    assert.equal(redactRes.counts.redacted, 1);
    assert.equal((await indexer.query('SECRET-TO-REDACT-BETA')).results.length, 0);
    const hitsAfterRedact = await indexer.query('KEEP-MESSAGE-ALPHA');
    assert.equal(hitsAfterRedact.results.length, 1);
    assert.ok(hitsAfterRedact.results[0].compiled_truth.includes('Projection-Revision: 1'));

    // Untouched sibling room MUST remain at projectionRevision 0 (no unnecessary header churn).
    const siblingHit = await indexer.query('SIBLING-UNCHANGED-TEXT');
    assert.equal(siblingHit.results.length, 1);
    assert.ok(!siblingHit.results[0].compiled_truth.includes('Projection-Revision:'));

    // 4) Edit M1 -> "EDITED-TEMP" -> edit back to "KEEP-MESSAGE-ALPHA" (exact earlier text).
    await indexer.applyBatch([
      makeEditItem({
        roomId: '!mdqavxglkbvkdlmgua:matrix.test',
        roomKind: 'agent',
        eventId: '$evt-m1-edit-1',
        replaces: '$evt-m1',
        sender: '@owner:matrix.test',
        authorKind: 'owner',
        body: 'EDITED-TEMP-TEXT',
        ts: BASE_TS + 4000,
        revision: 2,
        agentPrincipal: AGENT_A,
      }),
    ], { expectedRevision: 1 });
    assert.equal((await indexer.query('EDITED-TEMP-TEXT')).results.length, 1);
    assert.equal((await indexer.query('KEEP-MESSAGE-ALPHA')).results.length, 0);

    await indexer.applyBatch([
      makeEditItem({
        roomId: '!mdqavxglkbvkdlmgua:matrix.test',
        roomKind: 'agent',
        eventId: '$evt-m1-edit-2',
        replaces: '$evt-m1',
        sender: '@owner:matrix.test',
        authorKind: 'owner',
        body: 'KEEP-MESSAGE-ALPHA',
        ts: BASE_TS + 5000,
        revision: 3,
        agentPrincipal: AGENT_A,
      }),
    ], { expectedRevision: 1 });
    assert.equal((await indexer.query('EDITED-TEMP-TEXT')).results.length, 0);
    const hitsAfterRoundTrip = await indexer.query('KEEP-MESSAGE-ALPHA');
    assert.equal(hitsAfterRoundTrip.results.length, 1);
    assert.ok(hitsAfterRoundTrip.results[0].compiled_truth.includes('Projection-Revision: 3'));

    // 5) Crash-retry scenario: simulate a crash AFTER import succeeded and BEFORE finalState
    // cleared `pendingPurges` (so `pendingPurges` still contains `agentSlug` while GBrain holds rev 3).
    const stateFile = join(matrixState, MATRIX_STATE_FILE);
    const stateDoc = JSON.parse(await readFile(stateFile, 'utf8'));
    stateDoc.pendingPurges = [agentSlug];
    await writeFile(stateFile, JSON.stringify(stateDoc, null, 2));

    // Next batch (even empty!) must bump projectionRevision 3 -> 4 BEFORE purging rev 3,
    // preventing self-collision with `page_purges`!
    const retryRes = await indexer.applyBatch([], { expectedRevision: 1 });
    assert.equal(retryRes.ok, true);
    const hitsAfterCrashRetry = await indexer.query('KEEP-MESSAGE-ALPHA');
    assert.equal(hitsAfterCrashRetry.results.length, 1);
    assert.ok(hitsAfterCrashRetry.results[0].compiled_truth.includes('Projection-Revision: 4'));
    const finalState = JSON.parse(await readFile(stateFile, 'utf8'));
    assert.deepEqual(finalState.pendingPurges, []);

    // Confirm zero `purged_content` import errors occurred across all prevention flows.
    const events = await readEvents(logPath);
    assert.equal(events.filter(e => e.action === 'import' && e.errors > 0).length, 0);
  } finally {
    await control.close();
    await brain.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('P0-GB-PURGED-CONTENT (fail-closed & privacy negative tests): bounded retries, closed secret-free error code, path traversal rejection, and refusal to recover suppressed/unknown/forgotten rooms', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-gbrain-purged-neg-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const alwaysPurgedContentFile = join(work, 'always-purged.flag');
  const bogusPurgedPathFile = join(work, 'bogus-path.flag');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_purged_neg';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'drive.md'), '# Drive\nDRIVE-OK\n');

  const { binaryPath, pinPath } = await createFakeGbrainWithVersions(work, {
    alwaysPurgedContentFile,
    bogusPurgedPathFile,
  });
  const brain = new DriveBrain({
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    pinPath,
  });
  await brain.open();
  await brain.index();

  const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
  const protectedPaths = await brain.getProtectedPathsForMatrix();
  const control = new MatrixMemoryControl({
    owner: OWNER_A,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control: controlPort,
  });
  await control.open();

  const indexer = new MatrixBrainIndexer({
    owner: OWNER_A,
    stageRoot: matrixStage,
    stateDir: matrixState,
    nativeDriveRoot: driveRoot,
    protectedPaths,
    control,
    gbrain: brain,
  });

  try {
    // 1) Persistent `purged_content` fails closed after bounded attempts with closed secret-free code.
    await writeFile(alwaysPurgedContentFile, '1');
    const secretCanary = 'PRIVATE-USER-CHAT-NEVER-IN-ERROR-773311';
    let caught = null;
    try {
      await indexer.applyBatch([
        makeMessageItem({
          roomId: '!bounded-room:matrix.test',
          roomKind: 'agent',
          roomLabel: 'Bounded',
          eventId: '$evt-bounded-1',
          sender: '@owner:matrix.test',
          authorKind: 'owner',
          body: secretCanary,
          ts: BASE_TS + 1000,
          agentPrincipal: AGENT_A,
        }),
      ], { expectedRevision: 1 });
    } catch (error) {
      caught = error;
    }
    assert.ok(caught, 'expected bounded failure');
    assert.equal(caught.message, 'native_import_purged_content');
    assert.equal(caught.code, 'native_import_purged_content');
    assert.ok(!JSON.stringify(caught).includes(secretCanary), 'error must never leak user chat text');
    assert.doesNotMatch(JSON.stringify(caught), /PRIVATE-/);

    // Replay the exact exit-1 report through execFile with bracketed stdout.
    const livePath = 'Matrix/agent/mdqavxglkbvkdlmgua-81df398ece6d/window-0001.md';
    await writeFile(alwaysPurgedContentFile, JSON.stringify({
      status: 'partial', duration_s: 0.5, imported: 0, skipped: 16, errors: 1, chunks: 0,
      total_files: 16, unchanged: 15, malformed_skipped: 0,
      failures: [{ path: livePath, error: 'purged_content: this page content was purged from this source and cannot be saved again' }],
      source_id: 'matrix',
    }));
    await assert.rejects(
      brain.importStagedMatrixSource({ stageDir: matrixStage, activeEntries: [{ stagedPath: livePath }] }),
      err => {
        assert.equal(err.code, 'native_import_purged_content');
        assert.deepEqual(err.purgedContentPaths, [livePath]);
        assert.doesNotMatch(JSON.stringify(err), /PRIVATE-/);
        return true;
      },
    );

    // Mixed failures, malformed exit-0 output and slug-equivalent paths cannot authorize a retry.
    const boundedRoom = async () => (await indexer.readState()).rooms['!bounded-room:matrix.test'];
    assert.equal((await boundedRoom()).projectionRevision, 8);
    for (const fault of ['mixed', 'malformed', 'alias']) {
      await writeFile(alwaysPurgedContentFile, fault);
      if (fault === 'alias') {
        await writeFile(bogusPurgedPathFile, (await boundedRoom()).activeWindows[0].stagedPath + 'x');
      }
      await assert.rejects(indexer.applyBatch([], { expectedRevision: 1 }), err => {
        assert.equal(err.message, 'native_import_incomplete');
        assert.equal(err.purgedContentPaths, undefined);
        assert.doesNotMatch(JSON.stringify(err), /PRIVATE-/);
        return true;
      });
      assert.equal((await boundedRoom()).projectionRevision, 8);
    }

    // 2) Path traversal or absolute path in GBrain failure JSON is rejected and fails closed as `native_import_incomplete`.
    await writeFile(bogusPurgedPathFile, '../escape/window-0001.md');
    await assert.rejects(
      indexer.applyBatch([], { expectedRevision: 1 }),
      err => err.message === 'native_import_incomplete',
    );
    await writeFile(bogusPurgedPathFile, '/etc/passwd');
    await assert.rejects(
      indexer.applyBatch([], { expectedRevision: 1 }),
      err => err.message === 'native_import_incomplete',
    );

    // 3) Failure naming a suppressed/unknown room path is NOT recovered and fails closed.
    await writeFile(bogusPurgedPathFile, 'Matrix/group/unknown-room-000000000000/window-0001.md');
    await assert.rejects(
      indexer.applyBatch([], { expectedRevision: 1 }),
      err => err.message === 'native_import_incomplete',
    );
    await unlink(bogusPurgedPathFile);
    await unlink(alwaysPurgedContentFile);

    // 4) Clear fault -> room ingests cleanly; then delete-tombstone it and verify it stays gone forever!
    await indexer.applyBatch([], { expectedRevision: 1 });
    assert.equal((await indexer.query(secretCanary)).results.length, 1);
    const deleted = await indexer.applyBatch([
      {
        decision: {
          action: 'suppress',
          roomId: '!bounded-room:matrix.test',
          roomKind: 'agent',
          cause: 'tombstoned',
          occurredAt: BASE_TS + 2000,
          agentPrincipal: AGENT_A,
        },
      },
    ], { expectedRevision: 1 });
    assert.equal(deleted.purgeVerified, true);
    assert.equal((await indexer.query(secretCanary)).results.length, 0);

    // Replay at higher epoch MUST NOT resurrect a tombstoned/deleted room!
    await indexer.applyBatch([
      makeMessageItem({
        roomId: '!bounded-room:matrix.test',
        roomKind: 'agent',
        roomLabel: 'Bounded',
        eventId: '$evt-bounded-replay',
        sender: '@owner:matrix.test',
        authorKind: 'owner',
        body: 'RESURRECTION-ATTEMPT-FORBIDDEN',
        ts: BASE_TS + 3000,
        policyEpoch: 99,
        agentPrincipal: AGENT_A,
      }),
    ], { expectedRevision: 1 });
    assert.equal((await indexer.query('RESURRECTION-ATTEMPT-FORBIDDEN')).results.length, 0);

    // 5) 0259 withdrawal mid-recovery aborts immediately before rewriting staged files or retrying.
    await indexer.applyBatch([
      makeMessageItem({
        roomId: '!mid-withdraw-room:matrix.test',
        roomKind: 'group',
        roomLabel: 'Mid Withdraw',
        eventId: '$evt-mid-1',
        sender: '@peer:matrix.test',
        authorKind: 'human',
        body: 'MID-WITHDRAW-TEXT',
        ts: BASE_TS + 3500,
      }),
    ], { expectedRevision: 1 });
    let importCallsDuringMidWithdraw = 0;
    const origImport = brain.importStagedMatrixSource.bind(brain);
    brain.importStagedMatrixSource = async (params) => {
      importCallsDuringMidWithdraw += 1;
      await controlPort.set(OWNER_A, 'off');
      await control.refresh();
      const err = Error('native_import_purged_content');
      err.code = 'native_import_purged_content';
      err.purgedContentPaths = [params.activeEntries[0].stagedPath];
      throw err;
    };
    try {
      await assert.rejects(
        indexer.applyBatch([], { expectedRevision: 1 }),
        err => err instanceof MatrixControlError && (err.code === 'memory_off' || err.code === 'stale_control_revision'),
      );
      assert.equal(importCallsDuringMidWithdraw, 1, 'recovery must abort immediately when 0259 flips off mid-recovery');
    } finally {
      brain.importStagedMatrixSource = origImport;
    }

    // 6) Terminal 0259 Forget closes ingest permanently and never triggers recovery.
    await controlPort.set(OWNER_A, 'forget');
    await control.refresh();
    await indexer.purge({ reason: 'forgotten' });
    await assert.rejects(
      indexer.applyBatch([], { expectedRevision: 3 }),
      err => err instanceof MatrixControlError && err.code === 'memory_forgotten',
    );
  } finally {
    await control.close();
    await brain.close();
    await rm(work, { recursive: true, force: true });
  }
});

test('P0-GB-PURGED-CONTENT: withdrawal during recovery state sync prevents another full-stage import', async t => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-matrix-retry-fence-')));
  t.after(() => rm(work, { recursive: true, force: true }));
  for (const [fault, expected] of [
    ['abort', /matrix_ingest_aborted/],
    ['sibling', /native_import_purged_content/],
    ['revision', /stale_control_revision/],
    ['forget', /memory_forgotten/],
  ]) {
    const stateDir = join(work, fault, 'state');
    const port = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
    const control = new MatrixMemoryControl({ owner: OWNER_A, stateDir, control: port });
    await control.open();
    const abort = new AbortController();
    const optedOutRooms = new Set();
    let attempts = 0;
    const indexer = new MatrixBrainIndexer({
      owner: OWNER_A, stateDir, stageRoot: join(work, fault, 'stage'), control, optedOutRooms,
      gbrain: {
        async importStagedMatrixSource({ activeEntries }) {
          attempts++;
          const err = Error('native_import_purged_content');
          err.code = err.message;
          err.purgedContentPaths = [activeEntries.find(e => e.roomId === '!a:matrix.test').stagedPath];
          throw err;
        },
      },
      async syncDir(dir) {
        await syncDirectoryStrict(dir);
        if (attempts !== 1 || dir !== stateDir) return;
        if (fault === 'abort') abort.abort();
        if (fault === 'sibling') optedOutRooms.add('!b:matrix.test');
        // No notification. Only a new authoritative read will see this change.
        if (fault === 'revision' || fault === 'forget') {
          port.setRowDirect(OWNER_A, { state: fault === 'forget' ? 'forgotten' : 'on', revision: 2 });
        }
      },
    });
    try {
      const items = ['a', 'b'].map(id => makeMessageItem({
        roomId: '!' + id + ':matrix.test', roomKind: 'group', eventId: '$' + id,
        sender: '@peer:matrix.test', authorKind: 'human', body: 'Chat', ts: BASE_TS,
      }));
      await assert.rejects(indexer.applyBatch(items, { expectedRevision: 1, signal: abort.signal }), expected);
      assert.equal(attempts, 1, fault);
    } finally {
      await control.close();
    }
  }
});

test('Wave 1A: PostgresMemoryControl single-shot readGate/set enforces bounded queryTimeoutMs and destroys half-open TCP transports with zero LISTEN', async t => {
  const ready = Buffer.from('5200000008000000005a0000000549', 'hex');
  const peers = [];
  const clients = [];
  const receivedQueries = [];
  const server = createTcpServer({ allowHalfOpen: true }, socket => {
    peers.push(socket);
    socket.on('error', () => {});
    socket.once('data', () => {
      socket.on('data', data => {
        receivedQueries.push(data.toString('utf8'));
        // Intentionally stall without replying so queryTimeoutMs triggers socket destruction.
      });
      socket.write(ready);
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const control = new PostgresMemoryControl({
    databaseUrl: `postgresql://test@127.0.0.1:${server.address().port}/test?sslmode=disable`,
    queryTimeoutMs: 180,
    postgresImpl: (url, options) => postgres(url, {
      ...options,
      socket(optionsForSocket) {
        const socket = options.socket(optionsForSocket);
        clients.push(socket);
        return socket;
      },
    }),
  });
  t.after(async () => {
    for (const peer of peers) peer.destroy();
    server.close();
    await control.close();
  });

  await control.open();
  assert.equal(clients.length, 0, 'open() must NOT establish a persistent LISTEN connection');
  await assert.rejects(control.readGate(OWNER_A), err => err?.code === 'control_unavailable' && err?.reason === 'query_timeout');
  await assert.rejects(control.set(OWNER_A, 'off'), err => err?.code === 'control_unavailable' && err?.reason === 'query_timeout');
  for (const client of clients) {
    for (let i = 0; i < 50 && !client.destroyed; i++) await delay(5);
    assert.equal(client.destroyed, true, 'timed-out single-shot TCP transport must be destroyed');
  }
  assert.equal(clients.length, 2);
  assert.equal(receivedQueries.some(q => q.toLowerCase().includes('listen')), false, 'zero LISTEN SQL ever emitted');
});

test('Wave 1A: CLI matrix-ingest and matrix-purge run concurrently via flock (matrix.lock) alongside live PG17 runDriveBrainService on config.port', async () => {
  const work = await realpath(await mkdtemp(join(tmpdir(), 'atum-g4-cli-flock-')));
  const driveRoot = join(work, 'native-drive');
  const nativeBrainDir = join(driveRoot, 'Brain');
  const serviceRoot = join(work, 'service');
  const matrixStage = join(serviceRoot, 'matrix-stage');
  const matrixState = join(serviceRoot, 'matrix-state');
  const tokenFile = join(work, 'bootstrap.token');
  const dbUrl = 'postgresql://atum:secret@127.0.0.1:5432/atum_g4_cli_flock';

  await mkdir(nativeBrainDir, { recursive: true });
  await writeFile(join(nativeBrainDir, 'drive-doc.md'), '# Drive Doc\nDRIVE-STAYS-INTACT\n');
  await writeFile(tokenFile, TEST_BOOTSTRAP_TOKEN, { mode: 0o600 });

  const { binaryPath, pinPath } = await createFakeGbrainWithVersions(work);
  const servicePort = await findFreeLoopbackPort();
  const healthPort = await findFreeLoopbackPort();

  assert.equal(parseCliArgs(['matrix-ingest', '--batch-file', '/tmp/b.json', '/etc/cfg.json']).command, 'matrix-ingest');
  assert.equal(parseCliArgs(['matrix-purge', '/etc/cfg.json']).command, 'matrix-purge');

  const config = {
    root: serviceRoot,
    brain: nativeBrainDir,
    driveRoot,
    driveBase: 'https://drive.atum.test/files',
    binary: binaryPath,
    databaseUrl: dbUrl,
    port: servicePort,
    healthPort,
    publicUrl: 'https://brain.atum.test',
    bootstrapTokenFile: tokenFile,
    pollIntervalMs: 60_000,
    matrix: {
      enabled: true,
      owner: OWNER_A,
      stageRoot: matrixStage,
      stateDir: matrixState,
    },
  };

  const svcAbort = new AbortController();
  const svcPromise = runDriveBrainService(config, {
    signal: svcAbort.signal,
    pinPath,
    logError: () => {},
  });

  try {
    const health = await waitForHealthzOk(healthPort);
    assert.equal(health.ok, true);

    // Concurrent PG17 matrix-ingest via matrix.lock succeeds while daemon holds owner.lock!
    const controlPort = new FakeControlPort({ [OWNER_A]: { state: 'on', revision: 1 } });
    const batch = {
      owner: OWNER_A,
      accountId: OWNER_A,
      principalId: OWNER_A,
      expectedRevision: 1,
      items: [
        makeMessageItem({
          roomId: '!flock:matrix.test',
          roomKind: 'person',
          eventId: '$flock-1',
          sender: '@peer:matrix.test',
          authorKind: 'human',
          body: 'MATRIX-CONCURRENT-FLOCK-CANARY',
          ts: BASE_TS + 100,
        }),
      ],
    };
    const oversized = join(work, 'oversized.json');
    await writeFile(oversized, ' '.repeat(16 * 1024 * 1024 + 1), { mode: 0o600 });
    await assert.rejects(runMatrixCliCommand('matrix-ingest', config, { batchFile: oversized }), /invalid_cli_args/);
    await assert.rejects(runMatrixCliCommand('matrix-ingest', config, { batch: { ...batch, items: [null] } }), /invalid_cli_args/);
    await assert.rejects(runMatrixCliCommand('matrix-ingest', config, { batch: { ...batch, expectedRevision: 0 } }), /invalid_expected_revision/);
    const ingestRes = await runMatrixCliCommand('matrix-ingest', config, {
      pinPath,
      control: controlPort,
      batch,
      writeOut: () => {},
    });
    assert.equal(ingestRes.ok, true);
    assert.equal(ingestRes.activePages, 1);

    // Concurrent PG17 matrix-purge removes ONLY matrix without touching Drive!
    const purgeRes = await runMatrixCliCommand('matrix-purge', config, {
      pinPath,
      fetchImpl: async url => url.endsWith('/admin/login')
        ? Response.json({ ok: true }, { headers: { 'set-cookie': 'gbrain_admin=fixture; HttpOnly' } })
        : Response.json({ clients: [] }),
      control: controlPort,
      writeOut: () => {},
    });
    assert.equal(purgeRes.purged, true);
    assert.equal((await callMcpSearch(servicePort, { query: 'MATRIX-CONCURRENT-FLOCK-CANARY', source_id: 'matrix' })).payload.results.length, 0);
    assert.equal((await callMcpSearch(servicePort, { query: 'DRIVE-STAYS-INTACT', source_id: 'drive-brain' })).payload.results.length, 1);
  } finally {
    svcAbort.abort();
    await svcPromise.catch(() => {});
    await rm(work, { recursive: true, force: true });
  }
});
