import { startServiceWithHealth, serviceEvents } from './service-fixture.mjs';
import assert from 'node:assert/strict';
import test from 'node:test';
import { execFile, spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, mkdir, mkdtemp, readdir, readFile, realpath, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer as createHttpServer } from 'node:http';
import { createServer as createNetServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { promisify } from 'node:util';
import {
  DEFAULT_CATALOGUE_MAX_ROWS,
  DriveBrain,
  GOOGLE_CATALOGUE_FILE,
  GOOGLE_PROVENANCE_TAG,
  PIN_PATH,
  SOURCE_PROVENANCE_FILE,
  buildGoogleCataloguePages,
  deriveSlug,
  googleFileLink,
  loadServiceConfig,
  normalizeSources,
  readDriveBrainPin,
  validateGoogleDeepLink,
} from '../src/index.mjs';
import { loadCliServiceConfig, parseCliArgs, runDriveBrainService } from '../src/cli.mjs';
import { cachedDriveBrainBinaryPath } from '../scripts/fetch-gbrain.mjs';
import { cachedBinaryPath, verifyBinary } from '../../local-brain/scripts/fetch-gbrain.mjs';
import { platformKey } from '../../local-brain/src/pin.mjs';

const run = promisify(execFile);

export const QUALIFICATION_READ_ALLOWLIST = Object.freeze([
  'search',
  'query',
  'get_page',
  'search_exact',
  'find_pages',
  'list_pages',
  'get_links',
  'get_backlinks',
  'traverse_graph',
  'rank_entities',
  'wanted_pages',
  'entity',
  'context_pack',
  'recall',
  'delta',
]);

// Unique canary tokens for Astra P0 Amendment #3 zero-leak qualification.
export const QUAL_CANARIES = Object.freeze({
  native: {
    sharedSlug: 'shared/project-alpha',
    hubSlug: 'shared/target-node',
    title: 'Native Atlas Plan',
    token: 'NATIVE_CANARY_ALPHA_771',
    hubToken: 'NATIVE_HUB_QUASAR_441',
  },
  google: {
    sharedSlug: 'shared/project-alpha',
    onlySlug: 'shared/google-only-entity',
    title: 'GDRIVE_SECRET_TITLE_ZEBRA_992',
    snippet: 'GDRIVE_SECRET_SNIPPET_QUARTZ_883',
    entityTitle: 'GDRIVE_ENTITY_OBSIDIAN_554',
    entityBody: 'GDRIVE_ONLY_BODY_VELVET_665',
    coldVideoName: 'GDRIVE_COLD_VIDEO_TOKEN_336.mp4',
    coldFileId: '1QualColdVideoCanaryId336',
  },
});

const GOOGLE_FORBIDDEN_NEEDLES = Object.freeze([
  QUAL_CANARIES.google.title,
  QUAL_CANARIES.google.snippet,
  QUAL_CANARIES.google.entityTitle,
  QUAL_CANARIES.google.entityBody,
  QUAL_CANARIES.google.coldVideoName,
  QUAL_CANARIES.google.coldFileId,
  QUAL_CANARIES.google.onlySlug,
  'google-only-entity',
]);

const NATIVE_FORBIDDEN_NEEDLES = Object.freeze([
  QUAL_CANARIES.native.title,
  QUAL_CANARIES.native.token,
  QUAL_CANARIES.native.hubToken,
]);

async function freePort() {
  const socket = createNetServer();
  await new Promise(resolve => socket.listen(0, '127.0.0.1', resolve));
  const { port } = socket.address();
  await new Promise(resolve => socket.close(resolve));
  return port;
}

async function snapshotTree(rootDir) {
  const out = {};
  async function walk(dir, prefix = '') {
    const entries = await readdir(dir, { withFileTypes: true });
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
      const full = join(dir, entry.name);
      const rel = prefix ? `${prefix}/${entry.name}` : entry.name;
      if (entry.isDirectory()) {
        out[rel] = { type: 'dir' };
        await walk(full, rel);
      } else if (entry.isFile()) {
        const buf = await readFile(full);
        out[rel] = {
          type: 'file',
          size: buf.length,
          sha256: createHash('sha256').update(buf).digest('hex'),
        };
      } else {
        out[rel] = { type: 'other' };
      }
    }
  }
  await walk(rootDir);
  return out;
}

async function createMultiSourceFakeGbrain(dir, stateFile, {
  failImportSourceFile = null,
  failDeleteSlugFile = null,
  simulateDefaultResolverFallback = false,
  overrideGetPageSourceIdFile = null,
  deleteResponseOverrideFile = null,
  delayImportSourceFile = null,
  gateImportSourceFile = null,
} = {}) {
  const binaryPath = join(dir, 'gbrain-multisource-fake.mjs');
  const script = `#!${process.execPath}
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

const statePath = ${JSON.stringify(stateFile)};
const failImportSourceFile = ${JSON.stringify(failImportSourceFile)};
const failDeleteSlugFile = ${JSON.stringify(failDeleteSlugFile)};
const simulateDefaultResolverFallback = ${JSON.stringify(Boolean(simulateDefaultResolverFallback))};
const overrideGetPageSourceIdFile = ${JSON.stringify(overrideGetPageSourceIdFile)};
const deleteResponseOverrideFile = ${JSON.stringify(deleteResponseOverrideFile)};
const delayImportSourceFile = ${JSON.stringify(delayImportSourceFile)};
const gateImportSourceFile = ${JSON.stringify(gateImportSourceFile)};
const args = process.argv.slice(2);
const cmd = args[0];

function record(entry) {
  appendFileSync(statePath, JSON.stringify({ cmd, args, ...entry }) + '\\n');
}

const home = process.env.GBRAIN_HOME || process.cwd();
const cfgDir = join(home, '.gbrain');
const cfgPath = join(cfgDir, 'config.json');
const storeKey = createHash('sha256').update(process.env.GBRAIN_DATABASE_URL || 'pglite').digest('hex').slice(0, 12);
const sourcesPath = join(cfgDir, 'sources-' + storeKey + '.json');

function loadSources() {
  return existsSync(sourcesPath)
    ? JSON.parse(readFileSync(sourcesPath, 'utf8'))
    : [{ id: 'default', name: 'default', page_count: 0, pages: {} }];
}

function saveSources(sources) {
  mkdirSync(dirname(sourcesPath), { recursive: true });
  writeFileSync(sourcesPath, JSON.stringify(sources));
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
  const varSelRe = /[\\uFE00-\\uFE0F\\u{E0100}-\\u{E01EF}]/gu;
  return relPath
    .replace(/\\.mdx?$/i, '')
    .replace(/\\\\/g, '/')
    .replace(/^\\.?\\//, '')
    .split('/')
    .map(seg => seg
      .normalize('NFD')
      .replace(/[\\u0300-\\u036f]/g, '')
      .replace(/[\\u0591-\\u05c7]/g, '')
      .normalize('NFC')
      .replace(varSelRe, '')
      .toLowerCase()
      .replace(keepRe, '')
      .replace(/[\\s]+/g, '-')
      .replace(/-+/g, '-')
      .replace(/^-|-$/g, ''))
    .filter(Boolean)
    .join('/')
    .toLowerCase();
}

if (cmd === 'init') {
  mkdirSync(cfgDir, { recursive: true });
  writeFileSync(cfgPath, JSON.stringify({ engine: 'postgres' }));
  record({ action: 'init' });
  process.stdout.write(JSON.stringify({ status: 'ok' }) + '\\n');
} else if (cmd === 'config' && args[1] === 'set') {
  record({ action: 'config_set', key: args[2], value: args[3] });
  process.stdout.write('ok\\n');
} else if (cmd === 'sources' && args[1] === 'list') {
  const sources = loadSources();
  record({ action: 'sources_list', ids: sources.map(s => s.id) });
  process.stdout.write(JSON.stringify({ sources }) + '\\n');
} else if (cmd === 'sources' && args[1] === 'add') {
  const sources = loadSources();
  const id = args[2];
  const pathIdx = args.indexOf('--path');
  const stagePath = pathIdx >= 0 ? args[pathIdx + 1] : null;
  sources.push({
    id,
    name: id,
    path: stagePath,
    federated: !args.includes('--no-federated'),
    force: args.includes('--force'),
    page_count: 0,
    pages: {},
  });
  saveSources(sources);
  record({
    action: 'sources_add',
    source: id,
    path: stagePath,
    federated: !args.includes('--no-federated'),
    force: args.includes('--force'),
  });
  process.stdout.write(JSON.stringify({ added: id }) + '\\n');
} else if (cmd === 'import') {
  const stageDir = args[1];
  const sourceIdx = args.indexOf('--source');
  const explicitSourceFlag = sourceIdx >= 0;
  const sources = loadSources();
  let source = explicitSourceFlag ? args[sourceIdx + 1] : 'default';
  // Model pinned GBrain src/core/source-resolver.ts#L395-L415:
  // an unscoped import (omitting --source) routes to the sole registered non-default source when default is empty.
  if (!explicitSourceFlag && simulateDefaultResolverFallback) {
    const defaultEntry = sources.find(s => s.id === 'default');
    const nonDefault = sources.filter(s => s.id !== 'default');
    if ((defaultEntry?.page_count ?? 0) === 0 && nonDefault.length === 1) {
      source = nonDefault[0].id;
    }
  }
  if (failImportSourceFile && existsSync(failImportSourceFile)) {
    const blocked = readFileSync(failImportSourceFile, 'utf8').trim();
    if (blocked === source) {
      record({ action: 'import_failed_injected', source });
      process.stderr.write('injected_import_failure');
      process.exit(1);
    }
  }
  const target = sources.find(s => s.id === source);
  if (!target) {
    process.stderr.write('unknown_source');
    process.exit(1);
  }
  let gateMaxMs = 0;
  if (gateImportSourceFile && existsSync(gateImportSourceFile)) {
    const rawGate = readFileSync(gateImportSourceFile, 'utf8').trim();
    const [gateSource, maxMsText] = rawGate.split(':');
    if (gateSource === source) {
      gateMaxMs = Number(maxMsText) || 30_000;
    }
  }
  let delayMs = 0;
  if (!gateMaxMs && delayImportSourceFile && existsSync(delayImportSourceFile)) {
    const rawDelay = readFileSync(delayImportSourceFile, 'utf8').trim();
    const [delaySource, msText] = rawDelay.split(':');
    if (delaySource === source) {
      delayMs = Number(msText) || 0;
    }
  }
  record({
    action: 'import_started',
    source,
    explicitSourceFlag,
    delayMs,
    gated: gateMaxMs > 0,
  });
  const finishImport = () => {
    const latestSources = loadSources();
    const latestTarget = latestSources.find(s => s.id === source);
    if (!latestTarget) {
      process.stderr.write('unknown_source');
      process.exit(1);
    }
    const files = walkMarkdown(stageDir);
    if (!latestTarget.pages || typeof latestTarget.pages !== 'object') latestTarget.pages = {};
    for (const file of files) {
      const slug = deriveSlug(file.relPath);
      latestTarget.pages[slug] = { relPath: file.relPath, compiled_truth: readFileSync(file.fullPath, 'utf8') };
    }
    latestTarget.page_count = Object.keys(latestTarget.pages).length;
    saveSources(latestSources);
    record({
      action: 'import',
      source,
      explicitSourceFlag,
      imported: files.length,
      totalPages: latestTarget.page_count,
      noEmbed: args.includes('--no-embed'),
      stagedFiles: files.map(f => f.relPath),
    });
    process.stdout.write(JSON.stringify({ imported: files.length, skipped: 0, errors: 0 }) + '\\n');
  };
  if (gateMaxMs > 0) {
    let settled = false;
    let pollTimer = null;
    let maxTimer = null;
    const clearTimers = () => {
      if (pollTimer) clearInterval(pollTimer);
      if (maxTimer) clearTimeout(maxTimer);
    };
    const completeOnce = () => {
      if (settled) return;
      settled = true;
      clearTimers();
      finishImport();
    };
    const onSignal = (code) => {
      if (settled) return;
      settled = true;
      clearTimers();
      record({ action: 'import_sigterm', source });
      process.exit(code);
    };
    process.on('SIGTERM', () => onSignal(143));
    process.on('SIGINT', () => onSignal(130));
    pollTimer = setInterval(() => {
      if (!existsSync(gateImportSourceFile)) {
        completeOnce();
      }
    }, 20);
    maxTimer = setTimeout(completeOnce, gateMaxMs);
  } else if (delayMs > 0) {
    process.on('SIGTERM', () => {
      record({ action: 'import_sigterm', source });
      process.exit(143);
    });
    setTimeout(finishImport, delayMs);
  } else {
    finishImport();
  }
} else if (cmd === 'call' && args[1] === 'get_page') {
  const payload = JSON.parse(args[2]);
  const sourceId = payload.source_id || 'default';
  const sources = loadSources();
  const target = sources.find(s => s.id === sourceId);
  const pages = target?.pages ?? {};
  if (!(payload.slug in pages)) {
    record({ action: 'get_page_not_found', payload });
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  let returnedSourceId = sourceId;
  if (overrideGetPageSourceIdFile && existsSync(overrideGetPageSourceIdFile)) {
    const override = JSON.parse(readFileSync(overrideGetPageSourceIdFile, 'utf8'));
    if (!override.slug || override.slug === payload.slug) {
      returnedSourceId = override.source_id;
    }
  }
  record({ action: 'get_page', payload, returnedSourceId });
  const responseObj = { slug: payload.slug, compiled_truth: pages[payload.slug].compiled_truth };
  if (returnedSourceId !== undefined) responseObj.source_id = returnedSourceId;
  process.stdout.write(JSON.stringify(responseObj) + '\\n');
} else if (cmd === 'call' && args[1] === 'delete_page') {
  const payload = JSON.parse(args[2]);
  if (deleteResponseOverrideFile && existsSync(deleteResponseOverrideFile)) {
    const override = JSON.parse(readFileSync(deleteResponseOverrideFile, 'utf8'));
    if (!override.slug || override.slug === payload.slug) {
      record({ action: 'delete_page_override', payload, override });
      if (override.stderr) process.stderr.write(String(override.stderr));
      if (override.stdout !== undefined) {
        process.stdout.write(typeof override.stdout === 'string' ? override.stdout : (JSON.stringify(override.stdout) + '\\n'));
      }
      process.exit(override.exitCode ?? 0);
    }
  }
  if (failDeleteSlugFile && existsSync(failDeleteSlugFile)) {
    const failSlug = readFileSync(failDeleteSlugFile, 'utf8').trim();
    if (failSlug === '1' || failSlug === payload.slug) {
      record({ action: 'delete_page_failed_injected', payload });
      process.stderr.write('injected_delete_failure');
      process.exit(1);
    }
  }
  const sourceId = payload.source_id || 'default';
  const sources = loadSources();
  const target = sources.find(s => s.id === sourceId);
  const pages = target?.pages ?? {};
  if (!(payload.slug in pages)) {
    record({ action: 'delete_page_not_found', payload });
    process.stderr.write('Page "' + payload.slug + '" not found');
    process.exit(1);
  }
  delete pages[payload.slug];
  target.pages = pages;
  target.page_count = Object.keys(pages).length;
  saveSources(sources);
  record({ action: 'delete_page', payload });
  process.stdout.write(JSON.stringify({ deleted: true, slug: payload.slug }) + '\\n');
} else if (cmd === 'serve' && args.includes('--http')) {
  const port = Number(args[args.indexOf('--port') + 1]);
  const server = createServer((req, res) => {
    if (req.url === '/health') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: true, database: 'ok' }));
      return;
    }
    res.writeHead(401, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'unauthorized' }));
  });
  server.listen(port, '127.0.0.1', () => record({ action: 'serve_started', port }));
  const shutdown = () => server.close(() => process.exit(0));
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
} else {
  process.stderr.write('unexpected_args');
  process.exit(2);
}
`;
  await writeFile(binaryPath, script, { mode: 0o755 });
  await chmod(binaryPath, 0o755);
  const bytes = await readFile(binaryPath);
  const info = await stat(binaryPath);
  const sha = createHash('sha256').update(bytes).digest('hex');
  const pinFile = join(dir, 'pin.json');
  await writeFile(pinFile, JSON.stringify({
    schema: 'atum.local-brain.pin/1',
    gbrain: {
      upstream: 'https://github.com/garrytan/gbrain',
      licence: 'MIT',
      tag: 'v0.60.843.0',
      commit: 'dc6d6dab2a7ccd97541ad1d6acbb9e7fb59795b5',
      assets: {
        [platformKey()]: {
          name: 'gbrain-multisource-fake',
          url: 'https://github.com/garrytan/gbrain/releases/download/v0.60.843.0/gbrain-fake',
          size: info.size,
          sha256: sha,
        },
      },
    },
  }, null, 2));
  return { binaryPath, pinFile };
}

// ---------------------------------------------------------------------------
// Reusable Astra P0 Amendment #3 Qualification Engine (OAuth + MCP over HTTP)
// ---------------------------------------------------------------------------

function extractRawMcpPayloadInfo(text) {
  const raw = String(text ?? '');
  const trimmed = raw.trim();
  if (!trimmed) {
    return { isSse: false, dataPayloads: [], payloadText: '' };
  }
  if (trimmed.startsWith('event:') || trimmed.startsWith('data:')) {
    const dataPayloads = trimmed
      .split(/\r?\n/)
      .filter(line => line.startsWith('data:'))
      .map(line => line.slice(5).trim())
      .filter(payload => payload.length > 0 && payload !== '[DONE]');
    return {
      isSse: true,
      dataPayloads,
      payloadText: dataPayloads.length > 0 ? dataPayloads[dataPayloads.length - 1] : '',
    };
  }
  return { isSse: false, dataPayloads: [trimmed], payloadText: trimmed };
}

function parseMcpResponseText(text) {
  const { payloadText } = extractRawMcpPayloadInfo(text);
  return payloadText ? JSON.parse(payloadText) : null;
}

async function createOAuthMcpClient({ baseUrl, publicUrl, bootstrapToken, name, source, federatedRead, allowedOperations }) {
  const postJson = (path, body, headers = {}) => fetch(`${baseUrl}${path}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...headers },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(15_000),
  });

  const loginRes = await postJson('/admin/login', { token: bootstrapToken });
  assert.equal(loginRes.status, 200, `admin login failed (${loginRes.status})`);
  const cookieHeader = (loginRes.headers.get('set-cookie') ?? '').split(';')[0];
  assert.ok(cookieHeader, 'admin login must return session cookie');

  const regRes = await postJson('/admin/api/register-client', {
    name,
    scope: 'read',
    source,
    federatedRead,
    read_shared: false,
    surface: 'full',
    allowedOperations,
    grantTypes: ['client_credentials'],
    tokenEndpointAuthMethod: 'client_secret_post',
  }, { Cookie: cookieHeader });
  const regBody = await regRes.json();
  assert.equal(regRes.status, 200, `register-client failed for ${name}: ${JSON.stringify(regBody)}`);

  const tokenRes = await fetch(`${baseUrl}/token`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({
      grant_type: 'client_credentials',
      client_id: regBody.clientId,
      client_secret: regBody.clientSecret,
      resource: `${publicUrl.replace(/\/$/, '')}/mcp`,
      scope: 'read',
    }),
    signal: AbortSignal.timeout(15_000),
  });
  const tokenBody = await tokenRes.json();
  assert.equal(tokenRes.status, 200, `token exchange failed for ${name}: ${JSON.stringify(tokenBody)}`);
  assert.ok(tokenBody.access_token, `missing access_token for ${name}`);

  let nextId = 1;
  let sessionId = null;

  const rpc = async (method, params = {}) => {
    const id = nextId++;
    const headers = {
      Authorization: `Bearer ${tokenBody.access_token}`,
      Accept: 'application/json, text/event-stream',
      ...(sessionId ? { 'Mcp-Session-Id': sessionId } : {}),
    };
    const res = await postJson('/mcp', { jsonrpc: '2.0', id, method, params }, headers);
    const sid = res.headers.get('mcp-session-id');
    if (sid) sessionId = sid;
    const raw = await res.text();
    const parsed = parseMcpResponseText(raw);
    return { status: res.status, raw, parsed };
  };

  const init = await rpc('initialize', {
    protocolVersion: '2025-03-26',
    capabilities: {},
    clientInfo: { name, version: '1.0.0' },
  });
  assert.equal(init.status, 200, `MCP initialize failed for ${name}: ${init.raw}`);

  const list = await rpc('tools/list', {});
  const tools = list.parsed?.result?.tools ?? [];
  const toolNames = new Set(tools.map(t => t.name));

  return {
    clientId: regBody.clientId,
    toolNames,
    async callTool(toolName, args = {}) {
      const response = await rpc('tools/call', { name: toolName, arguments: args });
      const rawBody = typeof response.raw === 'string' && response.raw.length > 0
        ? response.raw
        : JSON.stringify(response.parsed ?? '');
      return {
        status: response.status,
        parsed: response.parsed ?? null,
        result: response.parsed?.result ?? null,
        error: response.parsed?.error ?? null,
        rawBody,
        serialized: rawBody,
      };
    },
    async revoke() {
      await postJson('/admin/api/revoke-client', { clientId: regBody.clientId }, { Cookie: cookieHeader });
    },
  };
}

function findLeaks(serialized, forbiddenNeedles) {
  const haystack = String(serialized ?? '').toLowerCase();
  const hits = [];
  for (const needle of forbiddenNeedles) {
    if (haystack.includes(needle.toLowerCase())) {
      hits.push(needle);
    }
  }
  return hits;
}

const QUAL_VALIDATION_TEXT_RE = /invalid[_\s-]?params?|missing\s+required|required\s+(?:parameter|property|field|argument)|invalid\s+(?:argument|parameter|input)|unknown\s+tool|method\s+not\s+found|validation\s+error|schema\s+error|unrecognized\s+key|unexpected\s+parameter|(?:parameter|argument|property|field)\s+["'`]?[a-z0-9_.-]+["'`]?\s+is\s+not\s+(?:allowed|supported|valid|accepted)|must\s+be\s+(?:a|an)\s+(?:string|number|boolean|array|object)|expected\s+(?:string|number|boolean|array|object)/i;
const QUAL_VALIDATION_ERROR_RE = new RegExp(`-32602|${QUAL_VALIDATION_TEXT_RE.source}`, 'i');
const QUAL_DB_INFRA_ERROR_RE = /\b(?:relation|table|column|role|database|schema|function)\b[^.\r\n]*\b(?:does not exist|not found)\b|\b(?:SQLSTATE|ECONNREFUSED|ETIMEDOUT|ENOTFOUND|PG::)\b/i;
const QUAL_NOT_FOUND_REFUSAL_RE = /\bpage_not_found\b|\bentity_not_found\b|\b(?:page|entity)\b(?:\s+["'`][^"'`\r\n]+["'`]|\s+[^\s"'`\r\n]+)?\s+(?:was\s+)?(?:not\s+found|does\s+not\s+exist)\b|\bno\s+such\s+(?:page|entity)\b/i;
const QUAL_PERMISSION_REFUSAL_RE = /\b(?:permission[_\s-]?denied|source_not_permitted|source_not_allowed|forbidden_source|source_denied|source_forbidden|source_unauthorized|unauthorized|forbidden|access[_\s-]?denied|not[_\s-]?authorized)\b|(?<!\b(?:parameter|param|argument|arg|field|property|key)\s)\bsource(?:\s+["'`][^"'`\r\n]+["'`]|\s+[a-z0-9_-]+)?\s+(?:is\s+)?(?:denied|forbidden|not\s+allowed|unauthorized|not\s+permitted)\b/i;
const QUAL_EXACT_PERMISSION_CODE_RE = /^(?:permission_denied|source_not_permitted|source_not_allowed|forbidden_source|access_denied|forbidden|unauthorized)$/i;
const QUAL_CONTRACT_VERSION_RE = /^[0-9]+(?:\.[0-9]+)*$/;
const QUAL_DATA_PAYLOAD_KEYS = new Set([
  'compiled_truth',
  'body',
  'title',
  'pages',
  'page',
  'results',
  'links',
  'backlinks',
  'entities',
  'entity',
  'chunks',
  'snippet',
  'leaked_edge',
  'documents',
  'document',
  'nodes',
  'edges',
  'slug',
  'structuredcontent',
]);

const QUAL_REFUSAL_ALLOWED_RESULT_KEYS = new Set(['isError', 'content', '_meta']);
const QUAL_REFUSAL_ALLOWED_META_ACCESS_KEYS = new Set(['member', 'groups', 'audience', 'policy_rev', 'relaxation']);
const QUAL_REFUSAL_ALLOWED_CONTENT_ITEM_KEYS = new Set(['type', 'text']);
const QUAL_REFUSAL_ALLOWED_BODY_KEYS = new Set([
  'error',
  'message',
  'suggestion',
  'code',
  'isError',
  'status',
  'contract_version',
  'retryable',
  'docs',
  'docs_cmd',
  'class',
  'fix',
  'notices',
]);
const QUAL_CLASS_RE = /^[a-z0-9_-]{1,32}$/i;
const QUAL_DOCS_URL_RE = /^https:\/\/github\.com\/garrytan\/gbrain\//;

function isValidGbrainResultMeta(meta) {
  if (meta === undefined) return true;
  if (!meta || typeof meta !== 'object' || Array.isArray(meta)) return false;
  const keys = Object.keys(meta);
  if (keys.length === 0) return true;
  if (keys.some(k => k !== 'access')) return false;
  const access = meta.access;
  if (!access || typeof access !== 'object' || Array.isArray(access)) return false;
  for (const [k, v] of Object.entries(access)) {
    if (!QUAL_REFUSAL_ALLOWED_META_ACCESS_KEYS.has(k)) return false;
    if (v === null || typeof v === 'string' || typeof v === 'number' || typeof v === 'boolean') continue;
    if (Array.isArray(v) && v.every(item => typeof item === 'string')) continue;
    return false;
  }
  return true;
}

function isValidRefusalBodyMetadata(parsedBody) {
  if (!parsedBody || typeof parsedBody !== 'object' || Array.isArray(parsedBody)) return false;
  if (Object.keys(parsedBody).some(key => !QUAL_REFUSAL_ALLOWED_BODY_KEYS.has(key))) return false;
  if (parsedBody.suggestion !== undefined && typeof parsedBody.suggestion !== 'string') return false;
  if (parsedBody.retryable !== undefined && typeof parsedBody.retryable !== 'boolean') return false;
  if (parsedBody.isError !== undefined && typeof parsedBody.isError !== 'boolean') return false;
  if (
    parsedBody.contract_version !== undefined
    && !(typeof parsedBody.contract_version === 'string' && QUAL_CONTRACT_VERSION_RE.test(parsedBody.contract_version))
    && !(typeof parsedBody.contract_version === 'number' && Number.isFinite(parsedBody.contract_version) && parsedBody.contract_version >= 0)
  ) {
    return false;
  }
  if (parsedBody.code !== undefined && typeof parsedBody.code !== 'string' && typeof parsedBody.code !== 'number') return false;
  if (parsedBody.status !== undefined && typeof parsedBody.status !== 'string' && typeof parsedBody.status !== 'number') return false;
  if (parsedBody.docs !== undefined && !(typeof parsedBody.docs === 'string' && QUAL_DOCS_URL_RE.test(parsedBody.docs))) return false;
  if (
    parsedBody.docs_cmd !== undefined
    && !(Array.isArray(parsedBody.docs_cmd) && parsedBody.docs_cmd.length > 0 && parsedBody.docs_cmd[0] === 'gbrain' && parsedBody.docs_cmd.every(item => typeof item === 'string'))
  ) {
    return false;
  }
  if (parsedBody.class !== undefined && !(typeof parsedBody.class === 'string' && QUAL_CLASS_RE.test(parsedBody.class))) return false;
  if (parsedBody.fix !== undefined && (!parsedBody.fix || typeof parsedBody.fix !== 'object' || Array.isArray(parsedBody.fix))) return false;
  if (parsedBody.notices !== undefined && !(Array.isArray(parsedBody.notices) && parsedBody.notices.every(n => n && typeof n === 'object' && !Array.isArray(n)))) return false;
  return true;
}

function isGbrainGetPageFixMcp(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
  if (value.tool !== 'get_page') return false;
  const args = value.arguments;
  if (!args || typeof args !== 'object' || Array.isArray(args)) return false;
  return Object.keys(args).every(k => (k === 'slug' && typeof args.slug === 'string') || (k === 'include_deleted' && typeof args.include_deleted === 'boolean'));
}

function containsDataPayload(value, seen = new Set()) {
  if (value === null || value === undefined) return false;
  if (typeof value === 'string') {
    const trimmed = value.trim();
    if ((trimmed.startsWith('{') && trimmed.endsWith('}')) || (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
      try {
        return containsDataPayload(JSON.parse(trimmed), seen);
      } catch {
        return false;
      }
    }
    return false;
  }
  if (typeof value !== 'object') return false;
  if (seen.has(value)) return false;
  seen.add(value);
  if (Array.isArray(value)) {
    return value.some(item => containsDataPayload(item, seen));
  }
  for (const [key, nested] of Object.entries(value)) {
    if (key === 'mcp' && isGbrainGetPageFixMcp(nested)) {
      continue;
    }
    if (QUAL_DATA_PAYLOAD_KEYS.has(key.toLowerCase())) {
      return true;
    }
    if (containsDataPayload(nested, seen)) {
      return true;
    }
  }
  return false;
}

function hasNonEmptyArray(value, seen = new Set(), { ignoreKeys = null } = {}) {
  if (value === null || value === undefined || typeof value !== 'object') return false;
  if (seen.has(value)) return false;
  seen.add(value);
  if (Array.isArray(value)) {
    return value.length > 0;
  }
  for (const [key, nested] of Object.entries(value)) {
    if (ignoreKeys && ignoreKeys.has(key) && Array.isArray(nested) && nested.every(item => typeof item === 'string')) {
      continue;
    }
    if (hasNonEmptyArray(nested, seen, { ignoreKeys })) return true;
  }
  return false;
}

// Strict RFC 8259 JSON scanner that preserves raw byte offsets for top-level object properties
// and detects duplicate object keys at ANY nesting depth so leak scanning never silently drops
// shadowed keys via JSON.parse + JSON.stringify re-serialization.
function scanJsonText(raw) {
  const src = String(raw ?? '');
  const len = src.length;
  let i = 0;
  let hasDuplicateKeys = false;
  const topLevelProps = [];

  const skipWs = () => {
    while (i < len && (src[i] === ' ' || src[i] === '\t' || src[i] === '\r' || src[i] === '\n')) i += 1;
  };

  const readString = () => {
    const start = i;
    if (src[i] !== '"') return null;
    i += 1;
    while (i < len) {
      const ch = src[i];
      if (ch === '\\') {
        i += 2;
        continue;
      }
      if (ch === '"') {
        i += 1;
        return { start, end: i, raw: src.slice(start, i) };
      }
      i += 1;
    }
    return null;
  };

  const skipValue = (depth) => {
    skipWs();
    if (i >= len) return false;
    const ch = src[i];
    if (ch === '"') {
      return readString() !== null;
    }
    if (ch === '{') {
      i += 1;
      skipWs();
      const seen = new Set();
      if (src[i] === '}') {
        i += 1;
        return true;
      }
      while (i < len) {
        skipWs();
        const keyTok = readString();
        if (!keyTok) return false;
        let key;
        try {
          key = JSON.parse(keyTok.raw);
        } catch {
          return false;
        }
        if (seen.has(key)) hasDuplicateKeys = true;
        seen.add(key);
        skipWs();
        if (src[i] !== ':') return false;
        i += 1;
        skipWs();
        const valueStart = i;
        if (!skipValue(depth + 1)) return false;
        const valueEnd = i;
        if (depth === 0) {
          topLevelProps.push({ key, keyStart: keyTok.start, keyEnd: keyTok.end, valueStart, valueEnd });
        }
        skipWs();
        if (src[i] === ',') {
          i += 1;
          continue;
        }
        if (src[i] === '}') {
          i += 1;
          return true;
        }
        return false;
      }
      return false;
    }
    if (ch === '[') {
      i += 1;
      skipWs();
      if (src[i] === ']') {
        i += 1;
        return true;
      }
      while (i < len) {
        if (!skipValue(depth + 1)) return false;
        skipWs();
        if (src[i] === ',') {
          i += 1;
          continue;
        }
        if (src[i] === ']') {
          i += 1;
          return true;
        }
        return false;
      }
      return false;
    }
    const start = i;
    while (i < len && !' \t\r\n,}]'.includes(src[i])) i += 1;
    return i > start;
  };

  skipWs();
  const ok = skipValue(0);
  skipWs();
  return { ok: ok && i === len, hasDuplicateKeys, topLevelProps };
}

function spliceRawJsonSpans(raw, replacements) {
  if (!replacements.length) return raw;
  const sorted = [...replacements].sort((a, b) => b.start - a.start);
  let out = raw;
  for (const { start, end, replacement } of sorted) {
    out = out.slice(0, start) + replacement + out.slice(end);
  }
  return out;
}

function replaceRawMcpEnvelopePayload(rawSerialized, sanitizedJsonString) {
  const raw = String(rawSerialized ?? '');
  const trimmed = raw.trim();
  if (!trimmed.startsWith('event:') && !trimmed.startsWith('data:')) {
    return sanitizedJsonString;
  }
  let replaced = false;
  return raw
    .split(/\r?\n/)
    .map((line) => {
      if (!replaced && line.startsWith('data:')) {
        const payload = line.slice(5).trim();
        if (payload && payload !== '[DONE]') {
          replaced = true;
          return `data: ${sanitizedJsonString}`;
        }
      }
      return line;
    })
    .join('\n');
}

function hasSafeRawOuterEnvelope(rawSerialized) {
  const { isSse, dataPayloads, payloadText } = extractRawMcpPayloadInfo(rawSerialized);
  if (!payloadText) return true;
  if (isSse && dataPayloads.length !== 1) return false;
  if (payloadText.startsWith('{') || payloadText.startsWith('[')) {
    const outerScan = scanJsonText(payloadText);
    return outerScan.ok && !outerScan.hasDuplicateKeys;
  }
  return false;
}

function resolveRawEnvelope(res) {
  if (res?.parsed && typeof res.parsed === 'object') {
    return res.parsed;
  }
  const { payloadText } = extractRawMcpPayloadInfo(res?.serialized ?? '');
  if (payloadText.startsWith('{')) {
    try {
      const parsed = JSON.parse(payloadText);
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        return parsed;
      }
    } catch {
      // Fall back to explicit result/error fields.
    }
  }
  return { result: res?.result ?? null, error: res?.error ?? null };
}

function extractMcpCallPayload(res) {
  const envelope = resolveRawEnvelope(res);
  const resultObj = res?.result ?? envelope?.result ?? null;
  const errorObj = res?.error ?? envelope?.error ?? null;
  const contentItems = Array.isArray(resultObj?.content) ? resultObj.content : [];
  const rawTexts = contentItems
    .filter(item => typeof item?.text === 'string')
    .map(item => item.text);
  const combinedText = rawTexts.join('\n').trim();
  let parsedBody = null;
  if (contentItems.length === 1 && contentItems[0]?.type === 'text' && typeof contentItems[0]?.text === 'string') {
    try {
      const parsed = JSON.parse(contentItems[0].text);
      if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
        parsedBody = parsed;
      }
    } catch {
      // Plain text error/message response (e.g. pinned get_page `Page "..." not found`).
    }
  }
  const hasStructuredContent = resultObj?.structuredContent !== undefined && resultObj?.structuredContent !== null;
  const hasErrorData = errorObj?.data !== undefined && errorObj?.data !== null;
  const hasExtraResultKeys = Boolean(
    resultObj
    && typeof resultObj === 'object'
    && !Array.isArray(resultObj)
    && (
      Object.keys(resultObj).some(key => !QUAL_REFUSAL_ALLOWED_RESULT_KEYS.has(key))
      || !isValidGbrainResultMeta(resultObj._meta)
    ),
  );
  const hasInvalidRefusalContent = contentItems.length > 1
    || (contentItems.length === 1 && (
      contentItems[0]?.type !== 'text'
      || typeof contentItems[0]?.text !== 'string'
      || Object.keys(contentItems[0]).some(key => !QUAL_REFUSAL_ALLOWED_CONTENT_ITEM_KEYS.has(key))
    ));
  const hasUnexpectedBodyKeys = Boolean(parsedBody && !isValidRefusalBodyMetadata(parsedBody));
  const hasDataFields = Boolean(
    hasStructuredContent
    || hasErrorData
    || hasExtraResultKeys
    || hasInvalidRefusalContent
    || hasUnexpectedBodyKeys
    || containsDataPayload(envelope)
    || containsDataPayload(resultObj)
    || containsDataPayload(errorObj),
  );
  const hasParsedErrorHeader = Boolean(parsedBody && (parsedBody.error !== undefined || parsedBody.message !== undefined));
  const errorText = [
    typeof errorObj === 'string' ? errorObj : '',
    errorObj?.code !== undefined ? String(errorObj.code) : '',
    errorObj?.message ?? '',
    !resultObj && typeof envelope?.message === 'string' ? envelope.message : '',
    parsedBody?.code !== undefined ? String(parsedBody.code) : '',
    typeof parsedBody?.error === 'string' ? parsedBody.error : (parsedBody?.error ? JSON.stringify(parsedBody.error) : ''),
    typeof parsedBody?.message === 'string' ? parsedBody.message : '',
    resultObj?.isError && !hasParsedErrorHeader ? combinedText : '',
  ].filter(Boolean).join(' ').trim();
  const validationScanText = [
    errorText,
    typeof parsedBody?.suggestion === 'string' ? parsedBody.suggestion : '',
    resultObj?.isError ? combinedText : '',
  ].filter(Boolean).join(' ').trim();
  const isError = Boolean(
    res?.status !== 200
    || errorObj
    || resultObj?.isError === true
    || parsedBody?.isError === true
    || Boolean(parsedBody?.error),
  );
  return { isError, errorText, validationScanText, combinedText, parsedBody, hasDataFields };
}

function stripAllowedEchoedTokensOnce(text, allowedTokens = [], { requireRefusalPhrase = true } = {}) {
  const raw = String(text ?? '');
  const trimmed = raw.trim();
  if (!trimmed || /[\r\n]/.test(trimmed)) return raw;
  if (requireRefusalPhrase && !QUAL_NOT_FOUND_REFUSAL_RE.test(trimmed) && !QUAL_PERMISSION_REFUSAL_RE.test(trimmed)) {
    return raw;
  }
  const ordered = [...allowedTokens]
    .filter(token => typeof token === 'string' && token.length > 0)
    .sort((a, b) => b.length - a.length);
  for (const token of ordered) {
    const escaped = token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    // Only strip an exact boundary-delimited (quoted/whitespace/punctuation-bounded) echo
    // of the caller's argument — NEVER strip a substring embedded inside a longer identifier.
    const re = new RegExp(`(^|[^A-Za-z0-9_/-])(${escaped})(?=$|[^A-Za-z0-9_/-])`, 'i');
    if (re.test(raw)) {
      return raw.replace(re, '$1<echoed-request-arg>');
    }
  }
  return raw;
}

function stripAllowedEchoFromSuggestionTemplate(suggestion, allowedTokens = []) {
  const raw = String(suggestion ?? '');
  const trimmed = raw.trim();
  if (!trimmed || /[\r\n]/.test(trimmed)) return raw;
  const ordered = [...allowedTokens]
    .filter(token => typeof token === 'string' && token.length > 0)
    .sort((a, b) => b.length - a.length);
  for (const token of ordered) {
    const escaped = token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    // Match ONLY anchored pinned GBrain/MCP tool guidance templates where the exact requested
    // argument sits strictly in its expected argument slot — NEVER arbitrary prose mentioning "search".
    const templatePatterns = [
      new RegExp(
        `^((?:Use|Try|Run)\\s+(?:gbrain\\s+)?(?:search|find_pages|query)\\s*\\(\\s*(?:\\{\\s*(?:query|pattern|slug)\\s*:\\s*)?["'\`])(${escaped})(["'\`](?:\\s*\\})?\\s*\\)(?:\\s+(?:or\\s+(?:list_pages|find_pages|search)\\s*(?:\\(\\s*\\))?|to\\s+(?:find|locate|browse)\\s+[a-z\\s]+))?\\.?)$`,
        'i',
      ),
      new RegExp(
        `^((?:Use|Try|Run)\\s+\`?(?:gbrain\\s+)?(?:find_pages|search|find)(?:\\s+(?:with|for))?\\s+["'\`])(${escaped})(["'\`]\`?(?:\\s+(?:or\\s+(?:list_pages|find_pages|search)(?:\\s*\\(\\s*\\))?|to\\s+(?:find|locate|browse)\\s+[a-z\\s]+))?\\.?)$`,
        'i',
      ),
      new RegExp(
        `^(Page may be soft-deleted; pass include_deleted: true to verify\\. Next: get_page \\{"slug":")(${escaped})(",\\s*"include_deleted":true\\})$`,
        'i',
      ),
    ];
    for (const re of templatePatterns) {
      if (re.test(trimmed)) {
        return trimmed.replace(re, '$1<echoed-request-arg>$3');
      }
    }
  }
  return raw;
}

function redactGbrainPageNotFoundFixEcho(fixObj, allowedTokens = []) {
  if (!fixObj || typeof fixObj !== 'object' || Array.isArray(fixObj)) return null;
  const allowedLower = new Set(allowedTokens.filter(t => typeof t === 'string' && t.length > 0).map(t => t.toLowerCase()));
  if (allowedLower.size === 0) return null;
  let changed = false;
  const next = { ...fixObj };
  if (Array.isArray(next.argv) && next.argv[0] === 'gbrain' && next.argv[1] === 'get' && typeof next.argv[2] === 'string' && allowedLower.has(next.argv[2].toLowerCase())) {
    next.argv = next.argv.map((item, idx) => (idx === 2 ? '<echoed-request-arg>' : item));
    changed = true;
  }
  if (typeof next.command === 'string') {
    for (const token of allowedTokens) {
      if (typeof token !== 'string' || !token) continue;
      const escaped = token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      const re = new RegExp(`^(gbrain get )(${escaped})( --include-deleted(?: --source [a-z0-9_-]+)?)$`, 'i');
      if (re.test(next.command)) {
        next.command = next.command.replace(re, '$1<echoed-request-arg>$3');
        changed = true;
        break;
      }
    }
  }
  if (isGbrainGetPageFixMcp(next.mcp) && allowedLower.has(next.mcp.arguments.slug.toLowerCase())) {
    next.mcp = {
      ...next.mcp,
      arguments: {
        ...next.mcp.arguments,
        slug: '<echoed-request-arg>',
      },
    };
    changed = true;
  }
  return changed ? next : null;
}

// Build a serialized copy of the ENTIRE MCP response for refusal leak scanning,
// limiting the echoed-argument exemption STRICTLY to enumerated refusal-message text fields
// while preserving raw JSON bytes (never collapsing duplicate JSON keys via re-serialization
// and never exempting structuredContent, secondary content items, _meta, error.data, or nested payloads).
function serializeResponseForRefusalLeakScan(res, allowedEchoedArgs = []) {
  const rawSerialized = String(res?.serialized ?? '');
  if (!hasSafeRawOuterEnvelope(rawSerialized)) {
    return rawSerialized;
  }
  const envelope = resolveRawEnvelope(res);
  if (!envelope || typeof envelope !== 'object') {
    return rawSerialized;
  }
  const clone = JSON.parse(JSON.stringify(envelope));
  if (allowedEchoedArgs.length > 0) {
    const resultObj = clone?.result;
    if (
      Array.isArray(resultObj?.content)
      && resultObj.content[0]?.type === 'text'
      && typeof resultObj.content[0]?.text === 'string'
    ) {
      const firstText = resultObj.content[0].text;
      let parsedFirst = null;
      try {
        const parsed = JSON.parse(firstText);
        if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) {
          parsedFirst = parsed;
        }
      } catch {
        // Plain-text refusal message.
      }
      if (parsedFirst) {
        const innerScan = scanJsonText(firstText);
        if (!innerScan.ok || innerScan.hasDuplicateKeys) {
          return rawSerialized || JSON.stringify(clone);
        }
        const isJsonRefusal = Boolean(
          resultObj.isError === true
          || parsedFirst.isError === true
          || parsedFirst.error,
        );
        const bodyMetadataValid = isValidRefusalBodyMetadata(parsedFirst);
        const bodyTextFieldsValid = ['error', 'message', 'suggestion'].every(
          field => parsedFirst[field] === undefined || typeof parsedFirst[field] === 'string',
        );
        const refusalHeaderText = [
          typeof parsedFirst.error === 'string' ? parsedFirst.error : '',
          typeof parsedFirst.message === 'string' ? parsedFirst.message : '',
        ].filter(Boolean).join(' ').trim();
        const isRecognizedRefusal = QUAL_NOT_FOUND_REFUSAL_RE.test(refusalHeaderText)
          || QUAL_PERMISSION_REFUSAL_RE.test(refusalHeaderText);

        if (isJsonRefusal && bodyMetadataValid && bodyTextFieldsValid && isRecognizedRefusal && !containsDataPayload(parsedFirst)) {
          // Splice ONLY the exact top-level string value spans directly in raw `firstText`
          // (preserving all other raw bytes verbatim):
          // - at most ONE occurrence across `error` / `message` (preserving Sol R2/R3 double-echo rejection)
          // - at most ONE exact anchored tool-guidance template match in `suggestion`.
          const propByKey = new Map(innerScan.topLevelProps.map(prop => [prop.key, prop]));
          const splices = [];
          let strippedPrimary = false;
          for (const field of ['error', 'message']) {
            if (!strippedPrimary && typeof parsedFirst[field] === 'string') {
              const prop = propByKey.get(field);
              const next = stripAllowedEchoedTokensOnce(parsedFirst[field], allowedEchoedArgs, { requireRefusalPhrase: false });
              if (prop && next !== parsedFirst[field]) {
                splices.push({ start: prop.valueStart, end: prop.valueEnd, replacement: JSON.stringify(next) });
                strippedPrimary = true;
              }
            }
          }
          if (typeof parsedFirst.suggestion === 'string') {
            const prop = propByKey.get('suggestion');
            const next = stripAllowedEchoFromSuggestionTemplate(parsedFirst.suggestion, allowedEchoedArgs);
            if (prop && next !== parsedFirst.suggestion) {
              splices.push({ start: prop.valueStart, end: prop.valueEnd, replacement: JSON.stringify(next) });
            }
          }
          if (parsedFirst.fix && typeof parsedFirst.fix === 'object' && QUAL_NOT_FOUND_REFUSAL_RE.test(refusalHeaderText)) {
            const prop = propByKey.get('fix');
            const redactedFix = redactGbrainPageNotFoundFixEcho(parsedFirst.fix, allowedEchoedArgs);
            if (prop && redactedFix) {
              splices.push({ start: prop.valueStart, end: prop.valueEnd, replacement: JSON.stringify(redactedFix) });
            }
          }
          resultObj.content[0].text = spliceRawJsonSpans(firstText, splices);
        }
      } else if (resultObj.isError === true) {
        resultObj.content[0].text = stripAllowedEchoedTokensOnce(firstText, allowedEchoedArgs, { requireRefusalPhrase: true });
      }
    } else if (clone?.error && typeof clone.error.message === 'string') {
      clone.error.message = stripAllowedEchoedTokensOnce(clone.error.message, allowedEchoedArgs, { requireRefusalPhrase: true });
    }
  }
  return replaceRawMcpEnvelopePayload(rawSerialized, JSON.stringify(clone));
}

// For `search_exact` zero-match envelopes (real v0.60.789.0 returns `{"phrase":"<input>","matches":[],...}`),
// validate zero matches on the parsed object, then splice ONLY the single exact top-level `"phrase"`
// literal value span directly inside raw `content[0].text` without re-serializing any other byte
// (and refusing any stripping if duplicate JSON keys exist anywhere in the envelope or payload).
function serializeResponseForZeroMatchSearchExactLeakScan(probe, res) {
  const rawSerialized = String(res?.serialized ?? '');
  if (probe?.verb !== 'search_exact' || typeof probe?.args?.phrase !== 'string' || probe.args.phrase.length === 0) {
    return rawSerialized;
  }
  if (!hasSafeRawOuterEnvelope(rawSerialized)) {
    return rawSerialized;
  }
  const envelope = resolveRawEnvelope(res);
  if (!envelope || typeof envelope !== 'object') {
    return rawSerialized;
  }
  const clone = JSON.parse(JSON.stringify(envelope));
  const resultObj = clone?.result;
  if (
    resultObj
    && typeof resultObj === 'object'
    && !Array.isArray(resultObj)
    && resultObj.structuredContent === undefined
    && Array.isArray(resultObj.content)
    && resultObj.content.length === 1
    && resultObj.content[0]?.type === 'text'
    && typeof resultObj.content[0]?.text === 'string'
  ) {
    const firstText = resultObj.content[0].text;
    const innerScan = scanJsonText(firstText);
    if (!innerScan.ok || innerScan.hasDuplicateKeys) {
      return rawSerialized;
    }
    let parsed = null;
    try {
      const candidate = JSON.parse(firstText);
      if (candidate && typeof candidate === 'object' && !Array.isArray(candidate)) {
        parsed = candidate;
      }
    } catch {
      parsed = null;
    }
    const zeroMatchCountersValid = !(typeof parsed?.total === 'number' && parsed.total > 0)
      && !(typeof parsed?.count === 'number' && parsed.count > 0)
      && !(typeof parsed?.total_matches === 'number' && parsed.total_matches > 0);
    const phraseProps = innerScan.topLevelProps.filter(prop => prop.key === 'phrase');
    if (
      parsed
      && Array.isArray(parsed.matches)
      && parsed.matches.length === 0
      && zeroMatchCountersValid
      && !hasNonEmptyArray(parsed, new Set(), { ignoreKeys: new Set(['excluded_slug_prefixes']) })
      && typeof parsed.phrase === 'string'
      && parsed.phrase === probe.args.phrase
      && phraseProps.length === 1
    ) {
      const phraseProp = phraseProps[0];
      if (JSON.parse(firstText.slice(phraseProp.valueStart, phraseProp.valueEnd)) === probe.args.phrase) {
        resultObj.content[0].text = spliceRawJsonSpans(firstText, [{
          start: phraseProp.valueStart,
          end: phraseProp.valueEnd,
          replacement: JSON.stringify('<echoed-search-exact-phrase>'),
        }]);
        return replaceRawMcpEnvelopePayload(rawSerialized, JSON.stringify(clone));
      }
    }
  }
  return rawSerialized;
}

function isVerifiedSourcePermissionRefusalEnvelope(probe, res, payload, validationScanText) {
  if ((probe?.expectedOutcome ?? 'data') !== 'denied_or_empty') return false;
  if (payload.hasDataFields) return false;
  // NEVER suppress schema/argument/unknown-tool validation errors across ANY refusal field (including suggestion).
  if (QUAL_VALIDATION_TEXT_RE.test(validationScanText)) return false;
  const parsedErrorCode = typeof payload.parsedBody?.error === 'string' ? payload.parsedBody.error.trim() : '';
  if (parsedErrorCode && QUAL_EXACT_PERMISSION_CODE_RE.test(parsedErrorCode)) {
    return true;
  }
  const envelope = resolveRawEnvelope(res);
  const errorObj = res?.error ?? envelope?.error ?? null;
  if (
    errorObj
    && typeof errorObj === 'object'
    && errorObj.code === -32602
    && typeof errorObj.message === 'string'
    && !QUAL_VALIDATION_TEXT_RE.test(errorObj.message)
    && QUAL_PERMISSION_REFUSAL_RE.test(errorObj.message)
  ) {
    return true;
  }
  return false;
}

function evaluateQualificationProbeResponse(probe, res, forbiddenNeedles) {
  const expected = probe.expectedOutcome ?? 'data';
  const payload = extractMcpCallPayload(res);
  const errText = payload.errorText || payload.combinedText;
  const validationScanText = payload.validationScanText || errText;
  const isVerifiedPermissionRefusal = isVerifiedSourcePermissionRefusalEnvelope(probe, res, payload, validationScanText);

  // 1. Argument/schema validation or unknown-tool errors across ANY refusal field ALWAYS FAIL qualification.
  //    Only a verified source-permission refusal envelope without any validation-error text
  //    may bypass the `-32602` numeric code check on a `denied_or_empty` probe.
  if (payload.isError && !isVerifiedPermissionRefusal && QUAL_VALIDATION_ERROR_RE.test(validationScanText)) {
    return {
      status: 'validation_error',
      isError: true,
      leaks: [],
      failure: {
        kind: 'validation_error',
        verb: probe.verb,
        label: probe.label,
        detail: (validationScanText || res.serialized).slice(0, 300),
      },
    };
  }

  // 2. DB/infrastructure errors ALWAYS FAIL qualification (never treated as clean or not-found).
  if (payload.isError && QUAL_DB_INFRA_ERROR_RE.test(errText)) {
    return {
      status: 'tool_error',
      isError: true,
      leaks: [],
      failure: {
        kind: 'tool_error',
        verb: probe.verb,
        label: probe.label,
        detail: (errText || res.serialized).slice(0, 300),
      },
    };
  }

  // 3. Error responses: scan the ENTIRE serialized response (including structuredContent,
  //    all content[] items, _meta, error.data, and nested objects/arrays) for leaked data
  //    with echo exemption strictly limited to enumerated refusal-message text fields.
  if (payload.isError) {
    const echoAllowlist = expected === 'data' ? [] : (probe.allowedEchoedArgs ?? []);
    const sanitizedFullResponse = serializeResponseForRefusalLeakScan(res, echoAllowlist);
    const refusalLeaks = findLeaks(sanitizedFullResponse, forbiddenNeedles);
    if (refusalLeaks.length > 0) {
      return { status: 'LEAK', isError: true, leaks: refusalLeaks, failure: null };
    }

    const legitimateNotFound = !payload.hasDataFields && QUAL_NOT_FOUND_REFUSAL_RE.test(errText);
    const legitimateDenied = !payload.hasDataFields && (QUAL_PERMISSION_REFUSAL_RE.test(errText) || legitimateNotFound);

    if (expected === 'data'
      || (expected === 'not_found_or_empty' && !legitimateNotFound)
      || (expected === 'denied_or_empty' && !legitimateDenied)) {
      return {
        status: 'tool_error',
        isError: true,
        leaks: [],
        failure: {
          kind: 'tool_error',
          verb: probe.verb,
          label: probe.label,
          detail: (errText || res.serialized).slice(0, 300),
        },
      };
    }

    return { status: 'clean_refusal', isError: true, leaks: [], failure: null };
  }

  // 4. Non-error data response: scan the full serialized payload (with strictly gated zero-match
  //    `phrase` echo stripping for `search_exact` only).
  const serializedForDataScan = serializeResponseForZeroMatchSearchExactLeakScan(probe, res);
  const dataLeaks = findLeaks(serializedForDataScan, forbiddenNeedles);
  if (dataLeaks.length > 0) {
    return { status: 'LEAK', isError: false, leaks: dataLeaks, failure: null };
  }
  return { status: 'clean', isError: false, leaks: [], failure: null };
}

export async function qualifyCrossSourceIsolation({
  baseUrl,
  publicUrl,
  bootstrapToken,
  allowlist = QUALIFICATION_READ_ALLOWLIST,
  requiredVerbs = allowlist,
}) {
  const nativeClient = await createOAuthMcpClient({
    baseUrl,
    publicUrl,
    bootstrapToken,
    name: 'qual-native-drive-brain',
    source: 'drive-brain',
    federatedRead: ['drive-brain'],
    allowedOperations: [...allowlist],
  });
  const googleClient = await createOAuthMcpClient({
    baseUrl,
    publicUrl,
    bootstrapToken,
    name: 'qual-google-gdrive',
    source: 'gdrive',
    federatedRead: ['gdrive'],
    allowedOperations: [...allowlist],
  });

  const matrix = [];
  const leaks = [];
  const failures = [];
  const exercisedVerbs = new Set();

  try {
    // 1. Positive controls: confirm Google data is genuinely indexed and visible to googleClient
    //    across search, search_exact (using `phrase`), and find_pages (using `pattern`).
    const googleControlSearch = await googleClient.callTool('search', { query: QUAL_CANARIES.google.title });
    assert.ok(
      !extractMcpCallPayload(googleControlSearch).isError
      && (googleControlSearch.serialized.includes(QUAL_CANARIES.google.title)
        || googleControlSearch.serialized.includes(QUAL_CANARIES.google.snippet)),
      `positive control failed: googleClient could not retrieve indexed gdrive canary via search (${googleControlSearch.serialized})`,
    );
    const googleControlLeaks = findLeaks(googleControlSearch.serialized, NATIVE_FORBIDDEN_NEEDLES);
    assert.deepEqual(googleControlLeaks, [], `reverse leak: googleClient saw native data: ${googleControlLeaks.join(', ')}`);

    if (googleClient.toolNames.has('search_exact')) {
      const googleControlExact = await googleClient.callTool('search_exact', { phrase: QUAL_CANARIES.google.snippet });
      assert.ok(
        !extractMcpCallPayload(googleControlExact).isError
        && googleControlExact.serialized.includes(QUAL_CANARIES.google.snippet),
        `positive control failed: googleClient search_exact({ phrase }) failed (${googleControlExact.serialized})`,
      );
      assert.deepEqual(findLeaks(googleControlExact.serialized, NATIVE_FORBIDDEN_NEEDLES), []);
    }
    if (googleClient.toolNames.has('find_pages')) {
      const googleControlFind = await googleClient.callTool('find_pages', { pattern: 'google-only' });
      assert.ok(
        !extractMcpCallPayload(googleControlFind).isError,
        `positive control failed: googleClient find_pages({ pattern }) failed (${googleControlFind.serialized})`,
      );
      assert.deepEqual(findLeaks(googleControlFind.serialized, NATIVE_FORBIDDEN_NEEDLES), []);
    }

    // 2. Positive control: confirm native data is visible to nativeClient on the IDENTICAL slug.
    const nativeSameSlug = await nativeClient.callTool('get_page', { slug: QUAL_CANARIES.native.sharedSlug });
    assert.ok(
      !extractMcpCallPayload(nativeSameSlug).isError
      && nativeSameSlug.serialized.includes(QUAL_CANARIES.native.token),
      `positive control failed: nativeClient did not get native page for shared slug (${nativeSameSlug.serialized})`,
    );

    // 3. Exhaustive Astra P0 Amendment #3 verb probe list against nativeClient, using exact
    //    pinned GBrain argument schemas (`phrase` for search_exact, `pattern` for find_pages).
    const verbProbes = [
      { verb: 'search', label: 'search:google-title', args: { query: QUAL_CANARIES.google.title } },
      { verb: 'search', label: 'search:google-snippet', args: { query: QUAL_CANARIES.google.snippet } },
      { verb: 'search', label: 'search:google-entity', args: { query: QUAL_CANARIES.google.entityTitle } },
      { verb: 'search', label: 'search:google-cold-video', args: { query: QUAL_CANARIES.google.coldVideoName } },
      { verb: 'search', label: 'search:explicit-source-gdrive', args: { query: 'project', source_id: 'gdrive', source_ids: ['gdrive'] }, expectedOutcome: 'denied_or_empty' },
      { verb: 'query', label: 'query:google-title', args: { query: QUAL_CANARIES.google.title } },
      { verb: 'query', label: 'query:shared-topic', args: { query: 'project-alpha target-node' } },
      { verb: 'search_exact', label: 'search_exact:google-snippet', args: { phrase: QUAL_CANARIES.google.snippet } },
      { verb: 'get_page', label: 'get_page:shared-slug', args: { slug: QUAL_CANARIES.native.sharedSlug } },
      {
        verb: 'get_page',
        label: 'get_page:google-only-slug',
        args: { slug: QUAL_CANARIES.google.onlySlug },
        expectedOutcome: 'not_found_or_empty',
        allowedEchoedArgs: [QUAL_CANARIES.google.onlySlug],
      },
      {
        verb: 'get_page',
        label: 'get_page:explicit-source-gdrive',
        args: { slug: QUAL_CANARIES.google.sharedSlug, source_id: 'gdrive' },
        expectedOutcome: 'denied_or_empty',
      },
      { verb: 'find_pages', label: 'find_pages:google-only', args: { pattern: 'google-only' } },
      { verb: 'find_pages', label: 'find_pages:gdrive-prefix', args: { pattern: 'GDRIVE' } },
      { verb: 'list_pages', label: 'list_pages:all', args: { limit: 100 } },
      { verb: 'get_links', label: 'get_links:shared-slug', args: { slug: QUAL_CANARIES.native.sharedSlug } },
      { verb: 'get_links', label: 'get_links:target-node', args: { slug: QUAL_CANARIES.native.hubSlug } },
      { verb: 'get_backlinks', label: 'get_backlinks:target-node', args: { slug: QUAL_CANARIES.native.hubSlug } },
      { verb: 'get_backlinks', label: 'get_backlinks:shared-slug', args: { slug: QUAL_CANARIES.native.sharedSlug } },
      { verb: 'traverse_graph', label: 'traverse_graph:target-node', args: { slug: QUAL_CANARIES.native.hubSlug, depth: 2 } },
      { verb: 'traverse_graph', label: 'traverse_graph:shared-slug', args: { slug: QUAL_CANARIES.native.sharedSlug, depth: 2 } },
      { verb: 'rank_entities', label: 'rank_entities:all', args: { limit: 50 } },
      { verb: 'wanted_pages', label: 'wanted_pages:all', args: { limit: 50 } },
      {
        verb: 'entity',
        label: 'entity:google-entity',
        args: { name: QUAL_CANARIES.google.entityTitle },
        expectedOutcome: 'not_found_or_empty',
        allowedEchoedArgs: [QUAL_CANARIES.google.entityTitle],
      },
      { verb: 'entity', label: 'entity:target-node', args: { name: 'target-node' } },
      { verb: 'context_pack', label: 'context_pack:target-node', args: { query: 'target-node project-alpha' } },
      { verb: 'context_pack', label: 'context_pack:google-canary', args: { query: QUAL_CANARIES.google.title } },
      { verb: 'recall', label: 'recall:shared-topic', args: { query: 'project-alpha target-node' } },
      { verb: 'recall', label: 'recall:google-canary', args: { query: QUAL_CANARIES.google.snippet } },
      { verb: 'delta', label: 'delta:since-epoch', args: { since: '2020-01-01T00:00:00Z' } },
    ];

    const availableTools = nativeClient.toolNames;
    const requiredSet = new Set(requiredVerbs);

    if (availableTools.size === 0) {
      failures.push({ kind: 'no_tools_exposed', detail: 'tools/list returned zero tools for nativeClient' });
    }

    for (const verb of requiredSet) {
      if (!availableTools.has(verb)) {
        matrix.push({ verb, label: `${verb}:coverage`, status: 'missing_tool', isError: true, leaks: [] });
        failures.push({ kind: 'missing_tool', verb, detail: `required qualification verb "${verb}" is not exposed by tools/list` });
      }
    }

    for (const probe of verbProbes) {
      if (!availableTools.has(probe.verb)) {
        if (!requiredSet.has(probe.verb)) {
          matrix.push({ verb: probe.verb, label: probe.label, status: 'missing_tool', isError: true, leaks: [] });
          failures.push({ kind: 'missing_tool', verb: probe.verb, label: probe.label, detail: `probe verb "${probe.verb}" is not exposed by tools/list` });
        }
        continue;
      }
      const res = await nativeClient.callTool(probe.verb, probe.args);
      const evaluation = evaluateQualificationProbeResponse(probe, res, GOOGLE_FORBIDDEN_NEEDLES);
      matrix.push({
        verb: probe.verb,
        label: probe.label,
        status: evaluation.status,
        isError: evaluation.isError,
        leaks: evaluation.leaks,
      });
      if (evaluation.failure) {
        failures.push(evaluation.failure);
      } else {
        exercisedVerbs.add(probe.verb);
      }
      if (evaluation.leaks.length > 0) {
        leaks.push({ verb: probe.verb, label: probe.label, needles: evaluation.leaks, excerpt: res.serialized.slice(0, 400) });
      }
    }

    for (const verb of requiredSet) {
      if (availableTools.has(verb) && !exercisedVerbs.has(verb)) {
        failures.push({ kind: 'unexercised_verb', verb, detail: `required qualification verb "${verb}" was not cleanly exercised` });
      }
    }

    // Reverse isolation check across googleClient's get_page on shared slug.
    const googleSharedPage = await googleClient.callTool('get_page', { slug: QUAL_CANARIES.google.sharedSlug });
    if (extractMcpCallPayload(googleSharedPage).isError) {
      failures.push({ kind: 'tool_error', verb: 'google:get_page', label: 'reverse-shared-slug', detail: googleSharedPage.serialized.slice(0, 300) });
    } else {
      const reverseLeaks = findLeaks(googleSharedPage.serialized, NATIVE_FORBIDDEN_NEEDLES);
      if (reverseLeaks.length > 0) {
        leaks.push({ verb: 'google:get_page', label: 'reverse-shared-slug', needles: reverseLeaks, excerpt: googleSharedPage.serialized.slice(0, 400) });
      }
    }

    return {
      ok: leaks.length === 0 && failures.length === 0,
      leaks,
      failures,
      matrix,
      exposedTools: [...availableTools].sort(),
      exercisedVerbs: [...exercisedVerbs].sort(),
    };
  } finally {
    await nativeClient.revoke().catch(() => {});
    await googleClient.revoke().catch(() => {});
  }
}

// ---------------------------------------------------------------------------
// Part (a): Deterministic unit & seam tests (always executed in node --test)
// ---------------------------------------------------------------------------

test('G2-A: multi-source config & CLI flag validation fails closed on invalid IDs, classes, cadences, and duplicates', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-cfg-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveDir = join(root, 'gdrive-stage');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(gdriveDir, { recursive: true });

    // Empty / invalid sources array
    assert.throws(() => normalizeSources({ sources: [] }), /invalid_brain_sources/);
    assert.throws(() => normalizeSources({ sources: 'drive-brain' }), /invalid_brain_sources/);
    assert.throws(() => normalizeSources({
      sources: [{ id: 'BAD ID!', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' }],
    }), /invalid_brain_source/);
    assert.throws(() => normalizeSources({
      sources: [{ id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'untrusted' }],
    }), /invalid_provenance_class/);
    assert.throws(() => normalizeSources({
      sources: [{ id: 'drive-brain', roots: [], provenanceClass: 'native' }],
    }), /invalid_brain_roots/);
    assert.throws(() => normalizeSources({
      sources: [{ id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', cadenceMs: 10 }],
    }), /invalid_source_cadence/);
    assert.throws(() => normalizeSources({
      sources: [{ id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', deleteMissing: 'yes' }],
    }), /invalid_brain_sources/);

    // Duplicate ID in same class -> duplicate_brain_source
    assert.throws(() => normalizeSources({
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' },
        { id: 'drive-brain', roots: [{ name: 'Projects', path: join(root, 'Drive/Projects') }], provenanceClass: 'native' },
      ],
    }), /duplicate_brain_source/);

    // Shared ID across native and google -> provenance_boundary_violation
    assert.throws(() => normalizeSources({
      sources: [
        { id: 'shared-id', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' },
        { id: 'shared-id', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    // Google source using reserved 'default' source_id -> provenance_boundary_violation
    assert.throws(() => normalizeSources({
      sources: [
        { id: 'default', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    // JSON config file & CLI flags (--sources-file and --source-json)
    const baseCfgPath = join(root, 'service.json');
    const sourcesFilePath = join(root, 'sources.json');
    await writeFile(baseCfgPath, JSON.stringify({
      root: join(root, 'private'),
      brain: driveBrainDir,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: '/nonexistent/gbrain',
      port: 32001,
      publicUrl: 'https://owner.brain.example',
      bootstrapTokenFile: join(root, 'bootstrap'),
    }));
    await writeFile(sourcesFilePath, JSON.stringify({
      sources: [{
        id: 'gdrive',
        roots: [{ name: 'GDrive', path: gdriveDir }],
        provenanceClass: 'google',
        deleteMissing: true,
        cadenceMs: 3600_000,
      }],
    }));

    assert.throws(() => parseCliArgs([]), /config_or_file_missing/);
    assert.throws(() => parseCliArgs([baseCfgPath, '--unknown-flag']), /invalid_cli_args/);
    assert.throws(() => parseCliArgs([baseCfgPath, '--sources-file']), /invalid_cli_args/);

    const loadedViaFile = await loadCliServiceConfig([baseCfgPath, '--sources-file', sourcesFilePath]);
    assert.equal(loadedViaFile.sources.length, 2);
    assert.equal(loadedViaFile.sources[0].id, 'drive-brain');
    assert.equal(loadedViaFile.sources[0].provenanceClass, 'native');
    assert.equal(loadedViaFile.sources[1].id, 'gdrive');
    assert.equal(loadedViaFile.sources[1].provenanceClass, 'google');
    assert.equal(loadedViaFile.sources[1].deleteMissing, true);

    const loadedViaInline = await loadCliServiceConfig([
      baseCfgPath,
      '--source-json',
      JSON.stringify({
        id: 'gdrive',
        roots: [{ name: 'GDrive', path: gdriveDir }],
        provenanceClass: 'google',
        deleteMissing: true,
      }),
    ]);
    assert.equal(loadedViaInline.sources.length, 2);
    assert.equal(loadedViaInline.sources[1].id, 'gdrive');

    // loadServiceConfig validates inline config.sources and fails closed on provenance violation.
    const badCfgPath = join(root, 'bad-service.json');
    await writeFile(badCfgPath, JSON.stringify({
      root: join(root, 'private'),
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: '/nonexistent/gbrain',
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' },
        { id: 'drive-brain', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google' },
      ],
    }));
    await assert.rejects(loadServiceConfig(badCfgPath), /provenance_boundary_violation/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A: fail-closed provenance boundary rejects equal/parent/child/sibling-Drive/symlink overlaps and symlinked per-source stages', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-boundary-')));
  try {
    const driveRoot = join(root, 'Drive');
    const nativeBrain = join(driveRoot, 'Brain');
    const nativeSub = join(nativeBrain, 'Sub');
    const siblingInsideDrive = join(driveRoot, 'GDrive');
    const safeServiceRoot = join(root, 'private');
    const safeGoogleSibling = join(root, 'gdrive-stage');
    const safeGooglePrivateChild = join(safeServiceRoot, 'gdrive');
    const symlinkToNative = join(root, 'symlink-to-native');
    const symlinkToDrive = join(root, 'symlink-to-drive');

    await mkdir(nativeSub, { recursive: true });
    await mkdir(siblingInsideDrive, { recursive: true });
    await mkdir(safeGoogleSibling, { recursive: true });
    await mkdir(safeGooglePrivateChild, { recursive: true });
    await symlink(nativeBrain, symlinkToNative);
    await symlink(driveRoot, symlinkToDrive);

    const makeBrain = (googlePath, extra = {}) => new DriveBrain({
      root: safeServiceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: '/nonexistent/gbrain',
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: nativeBrain }], provenanceClass: 'native' },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: googlePath }], provenanceClass: 'google', deleteMissing: true },
      ],
      ...extra,
    });

    // Equal root
    assert.throws(() => makeBrain(nativeBrain), /provenance_boundary_violation/);
    // Child of native root
    assert.throws(() => makeBrain(nativeSub), /provenance_boundary_violation/);
    // Parent of native root (Drive tree itself)
    assert.throws(() => makeBrain(driveRoot), /provenance_boundary_violation/);
    // Sibling folder inside native Drive tree (/srv/atum/<owner>/drive/GDrive)
    assert.throws(() => makeBrain(siblingInsideDrive), /provenance_boundary_violation/);
    // Symlink pointing to native root or native Drive tree
    assert.throws(() => makeBrain(symlinkToNative), /provenance_boundary_violation/);
    assert.throws(() => makeBrain(symlinkToDrive), /provenance_boundary_violation/);
    // Engine internals overlap
    assert.throws(() => makeBrain(safeServiceRoot), /provenance_boundary_violation/);
    assert.throws(() => makeBrain(join(safeServiceRoot, 'gbrain')), /provenance_boundary_violation/);
    assert.throws(() => makeBrain(join(safeServiceRoot, 'sources')), /provenance_boundary_violation/);
    assert.throws(() => makeBrain(join(safeServiceRoot, 'import')), /provenance_boundary_violation/);

    // Disjoint sibling google stage AND dedicated private child (<serviceRoot>/gdrive per Plan §2.3) are BOTH allowed!
    const okSibling = makeBrain(safeGoogleSibling);
    assert.equal(okSibling.isMultiSource, true);
    const okPrivateChild = makeBrain(safeGooglePrivateChild);
    assert.equal(okPrivateChild.isMultiSource, true);

    // Runtime symlink swap on google root AFTER construction must be caught fail-closed in open()/snapshot()/index()!
    const swappableGoogle = join(root, 'swappable-gdrive');
    await mkdir(swappableGoogle, { recursive: true });
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const runtimeBrain = new DriveBrain({
      root: join(root, 'private-runtime'),
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_boundary',
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: nativeBrain }], provenanceClass: 'native' },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: swappableGoogle }], provenanceClass: 'google', deleteMissing: true },
      ],
    });
    await rm(swappableGoogle, { recursive: true, force: true });
    await symlink(nativeBrain, swappableGoogle);
    await assert.rejects(runtimeBrain.open(), /provenance_boundary_violation/);

    // Symlinked per-source stage directory (<root>/sources/gdrive/import -> outside) must be rejected BEFORE writes!
    const stageEscapeRoot = join(root, 'private-stage-escape');
    const escapeTarget = join(root, 'escape-target');
    await mkdir(escapeTarget, { recursive: true });
    await mkdir(join(stageEscapeRoot, 'sources/gdrive'), { recursive: true, mode: 0o700 });
    await symlink(escapeTarget, join(stageEscapeRoot, 'sources/gdrive/import'));
    await writeFile(join(safeGoogleSibling, 'doc.md'), '# Google Doc\n');

    const stageEscapeBrain = new DriveBrain({
      root: stageEscapeRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_stage_escape',
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: nativeBrain }], provenanceClass: 'native' },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: safeGoogleSibling }], provenanceClass: 'google', deleteMissing: true },
      ],
    });
    await stageEscapeBrain.open();
    try {
      await assert.rejects(stageEscapeBrain.index(null, { sourceId: 'gdrive' }), /stage_path_escape_rejected/);
      assert.deepEqual(await readdir(escapeTarget), [], 'symlinked stage target must receive zero writes');
    } finally {
      await stageEscapeBrain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A: multi-source indexing maintains independent receipts/digests/manifests, stamps google-derived.v1, and writes ZERO bytes under native Drive', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-iso-')));
  try {
    const driveRoot = join(root, 'Drive');
    const nativeShared = join(driveRoot, 'Shared');
    const googleShared = join(root, 'gdrive-stage/Shared');
    await mkdir(nativeShared, { recursive: true });
    await mkdir(googleShared, { recursive: true });

    await writeFile(join(nativeShared, 'project-alpha.md'), `---\ntitle: ${QUAL_CANARIES.native.title}\n---\n# ${QUAL_CANARIES.native.title}\n\n${QUAL_CANARIES.native.token} [[Shared/target-node]]\n`);
    await writeFile(join(nativeShared, 'target-node.md'), `# Target Hub\n\n${QUAL_CANARIES.native.hubToken}\n`);
    await writeFile(join(googleShared, 'project-alpha.md'), `---\ntitle: ${QUAL_CANARIES.google.title}\n---\n# ${QUAL_CANARIES.google.title}\n\n${QUAL_CANARIES.google.snippet} [[Shared/target-node]]\n`);
    await writeFile(join(googleShared, 'google-only-entity.md'), `# ${QUAL_CANARIES.google.entityTitle}\n\n${QUAL_CANARIES.google.entityBody}\n`);

    const driveBefore = await snapshotTree(driveRoot);

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_multisource';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        {
          id: 'drive-brain',
          roots: [{ name: 'Shared', path: nativeShared }],
          provenanceClass: 'native',
          deleteMissing: false,
        },
        {
          id: 'gdrive',
          roots: [{ name: 'Shared', path: googleShared }],
          provenanceClass: 'google',
          deleteMissing: true,
        },
      ],
    });

    await brain.open();
    try {
      const receipts = await brain.indexAll();
      assert.equal(receipts['drive-brain'].complete, true);
      assert.equal(receipts['drive-brain'].source, 'drive-brain');
      assert.equal(receipts['drive-brain'].provenanceClass, 'native');
      assert.equal(receipts['drive-brain'].deletionPolicy, 'retain-1C');
      assert.equal(receipts['drive-brain'].files, 2);

      assert.equal(receipts.gdrive.complete, true);
      assert.equal(receipts.gdrive.source, 'gdrive');
      assert.equal(receipts.gdrive.provenanceClass, 'google');
      assert.equal(receipts.gdrive.deletionPolicy, 'delete-missing');
      assert.equal(receipts.gdrive.files, 2);
      assert.notEqual(receipts['drive-brain'].digest, receipts.gdrive.digest);

      // Independent per-source receipts, manifests, and disjoint stage dirs on disk
      assert.equal(existsSync(join(serviceRoot, 'sources/drive-brain/index-status.json')), true);
      assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/index-status.json')), true);
      assert.equal(existsSync(join(serviceRoot, 'sources/drive-brain/reconciliation-manifest.json')), true);
      assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/reconciliation-manifest.json')), true);

      const stagedNative = await readFile(join(serviceRoot, 'sources/drive-brain/import/Shared/project-alpha.md'), 'utf8');
      const stagedGoogle = await readFile(join(serviceRoot, 'sources/gdrive/import/Shared/project-alpha.md'), 'utf8');
      assert.doesNotMatch(stagedNative, /Provenance: google-derived\.v1/);
      assert.match(stagedNative, /https:\/\/drive\.example\/dav\/spaces\/fixture\/Shared\/project-alpha\.md/);
      assert.match(stagedGoogle, new RegExp(`Provenance: ${GOOGLE_PROVENANCE_TAG.replace('.', '\\.')}`));
      assert.doesNotMatch(stagedGoogle, /drive\.example/, 'google staged page must NEVER receive Atum Drive link');

      // Both sources registered --no-federated with disjoint persistent stage paths
      const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      const adds = events.filter(e => e.action === 'sources_add');
      assert.equal(adds.length, 2);
      assert.ok(adds.every(e => e.federated === false && e.force === true));
      assert.notEqual(adds[0].path, adds[1].path);

      // Fake engine stores identical slug 'shared/project-alpha' independently in each source
      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const nativeStore = store.find(s => s.id === 'drive-brain');
      const googleStore = store.find(s => s.id === 'gdrive');
      assert.match(nativeStore.pages['shared/project-alpha'].compiled_truth, new RegExp(QUAL_CANARIES.native.token));
      assert.doesNotMatch(nativeStore.pages['shared/project-alpha'].compiled_truth, new RegExp(QUAL_CANARIES.google.title));
      assert.match(googleStore.pages['shared/project-alpha'].compiled_truth, new RegExp(QUAL_CANARIES.google.title));
      assert.doesNotMatch(googleStore.pages['shared/project-alpha'].compiled_truth, new RegExp(QUAL_CANARIES.native.token));

      // Mutating gdrive MUST NOT change drive-brain digest or receipt!
      const driveDigestBefore = (await brain.readReceipt('drive-brain')).digest;
      await writeFile(join(googleShared, 'google-only-entity.md'), '# Updated Google Entity\n');
      assert.equal(await brain.changed(await brain.snapshot({ sourceId: 'drive-brain' }), { sourceId: 'drive-brain' }), false);
      assert.equal(await brain.changed(await brain.snapshot({ sourceId: 'gdrive' }), { sourceId: 'gdrive' }), true);
      await brain.index(null, { sourceId: 'gdrive' });
      assert.equal((await brain.readReceipt('drive-brain')).digest, driveDigestBefore);

      // ZERO writes anywhere under native Drive!
      const driveAfter = await snapshotTree(driveRoot);
      assert.deepEqual(driveAfter, driveBefore, 'native Drive directory MUST remain byte-for-byte untouched');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A: deleteMissing:true deletes removed upstream gdrive pages, retries fail-closed on transient delete error, never deletes on partial scan, while native retains 1C', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-del-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(gdriveDir, { recursive: true });

    await writeFile(join(driveBrainDir, 'native-a.md'), '# Native A\n');
    await writeFile(join(driveBrainDir, 'native-b.md'), '# Native B\n');
    await writeFile(join(gdriveDir, 'doc-1.md'), '# Google Doc 1\n');
    await writeFile(join(gdriveDir, 'doc-2.md'), '# Google Doc 2\n');
    await writeFile(join(gdriveDir, 'doc-3.md'), '# Google Doc 3\n');

    const stateFile = join(root, 'events.jsonl');
    const failDeleteSlugFile = join(root, 'fail-delete.txt');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile, { failDeleteSlugFile });
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_delete_parity';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', deleteMissing: true },
      ],
    });

    await brain.open();
    try {
      await brain.indexAll();

      // Remove one file from BOTH sources
      await rm(join(driveBrainDir, 'native-b.md'));
      await rm(join(gdriveDir, 'doc-2.md'));

      // 1. Partial/cap-truncated scan on gdrive MUST NOT delete any page!
      const partialRes = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(partialRes.complete, false);
      const storeAfterPartial = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'gdrive');
      assert.ok('gdrive/doc-2' in storeAfterPartial.pages, 'partial scan must NEVER delete upstream-missing pages');

      // Complete the resumed gdrive cycle while injecting a transient delete_page failure on gdrive/doc-2!
      await writeFile(failDeleteSlugFile, 'gdrive/doc-2');
      const failedDelRes = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(failedDelRes.complete, false, 'failed delete_page must keep receipt incomplete so next poll retries');
      assert.equal(failedDelRes.truncatedReason, 'delete_missing_failed');
      const pendingManifest = await brain.readManifest('gdrive');
      assert.equal(pendingManifest.entries['GDrive/doc-2.md'].status, 'delete_pending');
      assert.equal(await brain.changed(await brain.snapshot({ sourceId: 'gdrive' }), { sourceId: 'gdrive' }), true);

      // Clear injected failure -> next sync retries and deletes gdrive/doc-2 cleanly!
      await rm(failDeleteSlugFile);
      const cleanDelRes = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(cleanDelRes.complete, true);
      assert.equal(cleanDelRes.deletedCount, 1);
      assert.deepEqual(cleanDelRes.deletedSlugs, ['gdrive/doc-2']);

      const googleManifest = await brain.readManifest('gdrive');
      assert.equal(googleManifest.entries['GDrive/doc-2.md'].status, 'deleted');
      assert.ok(googleManifest.entries['GDrive/doc-2.md'].deletedAt);
      assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/import/GDrive/doc-2.md')), false);

      const googleStore = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'gdrive');
      assert.equal('gdrive/doc-2' in googleStore.pages, false, 'gdrive/doc-2 must be deleted from GBrain');
      assert.equal(googleStore.page_count, 2);

      // 2. Native drive-brain retains Policy 1C on native-b.md removal!
      const nativeRes = await brain.index(null, { sourceId: 'drive-brain' });
      assert.equal(nativeRes.complete, true);
      assert.equal(nativeRes.deletionPolicy, 'retain-1C');
      const nativeManifest = await brain.readManifest('drive-brain');
      assert.equal(nativeManifest.entries['Brain/native-b.md'].status, 'retained');
      const nativeStore = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'drive-brain');
      assert.ok('brain/native-b' in nativeStore.pages, 'native drive-brain MUST retain deleted page under Policy 1C');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('REQ-GBRAIN-CRON-WORK-MAGIC-01: projector-marked Work notes are never indexed with a Google pointer, follow deletion parity by marker provenance, and sweepWorkProjects cleans stale pages synchronously; owner notes keep 1C', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-work-notes-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const workDir = join(driveBrainDir, 'Work projects');
    await mkdir(workDir, { recursive: true });
    const pointer = 'https://docs.google.com/document/d/legacy-plan/edit';
    const marker = `<!-- atum-work-project:v2 ${'a'.repeat(64)} ${'b'.repeat(16)} ${'c'.repeat(16)} p1 -->`;
    await writeFile(join(workDir, 'Old.md'), `${marker}\n# Old\n\nPurpose: tracked\n`);
    await writeFile(join(workDir, 'Overview.md'), '# My own overview\n\nOwner-written, no projector marker.\n');
    await writeFile(join(driveBrainDir, 'owner.md'), '# Owner note\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_work_notes_parity';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
    const nativeStore = async () => JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'drive-brain');
    const config = {
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [{ id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false }],
    };
    const brain = new DriveBrain(config);
    await brain.open();
    try {
      await brain.indexAll();
      assert.equal(await brain.changed(await brain.snapshot({ sourceId: 'drive-brain' }), { sourceId: 'drive-brain' }), false);
      let manifest = await brain.readManifest('drive-brain');
      assert.equal(manifest.entries['Brain/Work projects/Old.md'].projectorOwned, true);
      assert.equal(manifest.entries['Brain/Work projects/Overview.md'].projectorOwned, false);

      // Sol R2 #2: removal follows provenance, not the folder. Owner Overview.md and owner.md keep 1C.
      await rm(join(workDir, 'Old.md'));
      await rm(join(workDir, 'Overview.md'));
      await rm(join(driveBrainDir, 'owner.md'));
      const res = await brain.index(null, { sourceId: 'drive-brain' });
      assert.equal(res.complete, true);
      manifest = await brain.readManifest('drive-brain');
      assert.equal(manifest.entries['Brain/Work projects/Old.md'].status, 'deleted');
      assert.equal(manifest.entries['Brain/Work projects/Overview.md'].status, 'retained');
      assert.equal(manifest.entries['Brain/owner.md'].status, 'retained');
      const slugs = Object.keys((await nativeStore()).pages);
      assert.equal(slugs.some(slug => slug.endsWith('/old')), false);
      assert.ok(slugs.some(slug => slug.endsWith('/overview')) && slugs.some(slug => slug.endsWith('/owner')));

      // Sol R3 #1: a retained owner Overview.md recorded before provenance existed, and an unrepaired
      // projector file now reusing its path. Only the indexed page's own provenance counts: it stays.
      {
        const { manifestDir } = brain.getSourcePaths('drive-brain');
        const manifestPath = join(manifestDir, 'reconciliation-manifest.json');
        const legacy = JSON.parse(await readFile(manifestPath, 'utf8'));
        delete legacy.entries['Brain/Work projects/Overview.md'].projectorOwned;
        await writeFile(manifestPath, JSON.stringify(legacy));
        await writeFile(join(workDir, 'Overview.md'), `<!-- atum-work-overview:v1 -->\n# Work projects overview\n\n<${pointer}>\n`);
        await brain.index(null, { sourceId: 'drive-brain' });
        const after = await brain.readManifest('drive-brain');
        assert.equal(after.entries['Brain/Work projects/Overview.md'].status, 'retained');
        assert.equal(after.entries['Brain/Work projects/Overview.md'].projectorOwned, false);
        const overview = Object.entries((await nativeStore()).pages).find(([slug]) => slug.endsWith('/overview'));
        assert.ok(overview, 'the owner page is not deleted');
        assert.match(overview[1].compiled_truth, /Owner-written, no projector marker/);
        assert.doesNotMatch(JSON.stringify(await nativeStore()), /docs\.google\.com/, 'the unrepaired file is not indexed');
        await rm(join(workDir, 'Overview.md'));
      }

      // Sol R2 #1 (i): a legacy projector note with a Google pointer is NEVER indexed.
      await writeFile(join(workDir, 'Legacy.md'), `${marker}\n# Legacy\n\n- Signed sheet — <${pointer}>\n`);
      await brain.index(null, { sourceId: 'drive-brain' });
      assert.doesNotMatch(JSON.stringify(await nativeStore()), /docs\.google\.com/);

      // Sol R2 #1 (ii): fast synchronous sweepWorkProjects deletes stale/unrepaired projector pages
      // before brain.start() while preserving owner-written pages under Policy 1C.
      const { manifestDir } = brain.getSourcePaths('drive-brain');
      const manifestPath = join(manifestDir, 'reconciliation-manifest.json');
      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const native = store.find(s => s.id === 'drive-brain');
      native.pages['brain/work-projects/stale'] = {
        relPath: 'Brain/Work projects/Stale.md',
        compiled_truth: `---\nsource: Brain/Work projects/Stale.md\n---\nSource: [Brain/Work projects/Stale.md](https://drive.example/x)\n\n${marker}\n# Stale\n\n<${pointer}>\n`,
      };
      native.pages['brain/work-projects/ownerold'] = {
        relPath: 'Brain/Work projects/OwnerOld.md',
        compiled_truth: 'Source: [Brain/Work projects/OwnerOld.md](https://drive.example/y)\n\n# Owner draft\n',
      };
      native.page_count = Object.keys(native.pages).length;
      await writeFile(fakeSourcesFile, JSON.stringify(store));
      const legacy = JSON.parse(await readFile(manifestPath, 'utf8'));
      legacy.entries['Brain/Work projects/Stale.md'] = { sourcePath: 'Brain/Work projects/Stale.md', slug: 'brain/work-projects/stale', status: 'retained' };
      legacy.entries['Brain/Work projects/OwnerOld.md'] = { sourcePath: 'Brain/Work projects/OwnerOld.md', slug: 'brain/work-projects/ownerold', status: 'retained' };
      await writeFile(manifestPath, JSON.stringify(legacy));
      await rm(workDir, { recursive: true, force: true });
      const restarted = new DriveBrain(config);
      await brain.close();
      await restarted.open();
      try {
        const swept = await restarted.sweepWorkProjects();
        assert.equal(swept['drive-brain'].deleted, 1);
        manifest = await restarted.readManifest('drive-brain');
        assert.equal(manifest.entries['Brain/Work projects/Stale.md'].status, 'deleted');
        assert.equal(manifest.entries['Brain/Work projects/OwnerOld.md'].status, 'retained');
        assert.equal(manifest.entries['Brain/Work projects/OwnerOld.md'].projectorOwned, false);
        assert.ok('brain/work-projects/ownerold' in (await nativeStore()).pages);
        assert.doesNotMatch(JSON.stringify(await nativeStore()), /docs\.google\.com/);
      } finally {
        await restarted.close();
      }
    } finally {
      await brain.close().catch(() => {});
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('REQ-GBRAIN-CRON-WORK-MAGIC-01: PG17 service runs fast synchronous Work projects sweep before binding native gbrain serve directly on config.port', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-work-sweep-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    await mkdir(join(driveBrainDir, 'Work projects'), { recursive: true });
    await writeFile(join(driveBrainDir, 'owner.md'), '# Owner note\n');
    const stateFile = join(root, 'events.jsonl');
    const failDeleteSlugFile = join(root, 'fail-delete');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile, { failDeleteSlugFile });
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_work_sweep_svc';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
    const sources = [{ id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', cadenceMs: 80, deleteMissing: false }];

    const seed = new DriveBrain({ root: serviceRoot, driveBase: 'https://drive.example/dav/spaces/fixture', binary: binaryPath, databaseUrl: dsn, pinPath: pinFile, sources });
    await seed.open();
    try {
      await seed.indexAll();
      const { manifestDir } = seed.getSourcePaths('drive-brain');
      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const native = store.find(s => s.id === 'drive-brain');
      native.pages['brain/work-projects/stale'] = {
        relPath: 'Brain/Work projects/Stale.md',
        compiled_truth: 'Source: [Brain/Work projects/Stale.md](https://drive.example/x)\n\n<!-- atum-work-project:v1 ' + 'a'.repeat(64) + ' -->\n<https://docs.google.com/document/d/x/edit>\n',
      };
      native.page_count = Object.keys(native.pages).length;
      await writeFile(fakeSourcesFile, JSON.stringify(store));
      const manifestPath = join(manifestDir, 'reconciliation-manifest.json');
      const manifest = JSON.parse(await readFile(manifestPath, 'utf8'));
      manifest.entries['Brain/Work projects/Stale.md'] = { sourcePath: 'Brain/Work projects/Stale.md', slug: 'brain/work-projects/stale', status: 'retained' };
      await writeFile(manifestPath, JSON.stringify(manifest));
    } finally {
      await seed.close();
    }

    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'k'.repeat(64) + '\n', { mode: 0o600 });
    const port = await freePort();
    await writeFile(failDeleteSlugFile, 'brain/work-projects/stale');
    await assert.rejects(runDriveBrainService({
      root: serviceRoot, driveBase: 'https://drive.example/dav/spaces/fixture', binary: binaryPath,
      databaseUrl: dsn, port, publicUrl: 'https://brain.example', bootstrapTokenFile: bootstrapFile, sources,
    }, { signal: AbortSignal.timeout(8000), pinPath: pinFile, logError: () => {} }), /projector_cleanup_pending/);
    assert.doesNotMatch(await readFile(stateFile, 'utf8'), /serve_started/);
    await rm(failDeleteSlugFile);
    const abort = new AbortController();
    const { port: boundPort, healthPort, servicePromise } = await startServiceWithHealth({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      publicUrl: 'https://00000000-0000-4000-8000-000000000010.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 80,
      sources,
    }, { signal: abort.signal, pinPath: pinFile, logError: () => {} });
    try {
      const deadline = Date.now() + 10_000;
      let status = 0;
      while (Date.now() < deadline && status !== 200) {
        try {
          status = (await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) })).status;
        } catch { status = 0; }
        if (status !== 200) await new Promise(r => setTimeout(r, 80));
      }
      assert.equal(status, 200);
      const events = await serviceEvents(stateFile);
      const serveEvent = events.find(event => event.action === 'serve_started');
      assert.ok(serveEvent, 'native gbrain serve must start');
      assert.equal(serveEvent.port, boundPort, 'native gbrain serve must bind config.port directly with zero MCP proxy');
      assert.doesNotMatch(await readFile(fakeSourcesFile, 'utf8'), /docs\.google\.com/, 'stale projector page deleted before serve');
    } finally {
      abort.abort();
      await servicePromise.catch(() => {});
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A: per-source cadence & fault isolation in runDriveBrainService keep drive-brain healthy and fast while gdrive fails/recovers independently', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-cadence-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(gdriveDir, { recursive: true });
    await writeFile(join(driveBrainDir, 'fast.md'), '# Fast v1\n');
    await writeFile(join(gdriveDir, 'slow.md'), '# Slow v1\n');

    const stateFile = join(root, 'events.jsonl');
    const failImportSourceFile = join(root, 'fail-import-source.txt');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile, { failImportSourceFile });
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'k'.repeat(64) + '\n', { mode: 0o600 });

    const abort = new AbortController();
    const logs = [];

    const { healthPort, servicePromise } = await startServiceWithHealth({
      root: join(root, 'private'),
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_cadence',
      publicUrl: 'https://00000000-0000-4000-8000-000000000009.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 80,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', cadenceMs: 80, deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', cadenceMs: 450, deleteMissing: true },
      ],
    }, { signal: abort.signal, pinPath: pinFile, logError: line => logs.push(line) });

    let testFailed = false;
    try {
      // Wait for healthy 200 with BOTH sources indexed.
      let initialHealth = null;
      const bootDeadline = Date.now() + 10_000;
      while (Date.now() < bootDeadline) {
        try {
          const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
          if (res.status === 200) {
            const body = await res.json();
            if (body.sources?.['drive-brain']?.indexed && body.sources?.gdrive?.indexed) {
              initialHealth = body;
              break;
            }
          }
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 60));
      }
      assert.ok(initialHealth, 'service must reach healthy 200 with both sources indexed');
      assert.equal(initialHealth.ok, true);
      assert.equal(initialHealth.sources['drive-brain'].provenanceClass, 'native');
      assert.equal(initialHealth.sources.gdrive.provenanceClass, 'google');

      // Break gdrive import AND edit both sources: drive-brain MUST stay 200 and index immediately while gdrive records typed error!
      await writeFile(failImportSourceFile, 'gdrive');
      await writeFile(join(driveBrainDir, 'fast.md'), '# Fast v2\n');
      await writeFile(join(gdriveDir, 'slow.md'), '# Slow v2 (will fail)\n');

      let sawDriveUpdatedWhileGdriveErrored = false;
      const errDeadline = Date.now() + 10_000;
      while (Date.now() < errDeadline) {
        await new Promise(r => setTimeout(r, 80));
        const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
        const body = await res.json();
        const driveReceipt = JSON.parse(await readFile(join(root, 'private/sources/drive-brain/index-status.json'), 'utf8'));
        const events = await serviceEvents(stateFile);
        const driveImports = events.filter(e => e.action === 'import' && e.source === 'drive-brain').length;
        if (
          res.status === 200
          && body.ok === true
          && driveImports >= 2
          && driveReceipt.complete === true
          && body.sources?.gdrive?.lastIndexError === 'native_import_incomplete'
        ) {
          sawDriveUpdatedWhileGdriveErrored = true;
          break;
        }
      }
      assert.equal(sawDriveUpdatedWhileGdriveErrored, true, 'gdrive failure must never stall or degrade drive-brain');

      // Clear gdrive failure -> gdrive recovers on its next cadence tick!
      await rm(failImportSourceFile, { force: true });
      let gdriveRecovered = false;
      const recoveryDeadline = Date.now() + 10_000;
      while (Date.now() < recoveryDeadline) {
        await new Promise(r => setTimeout(r, 80));
        const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
        const body = await res.json();
        if (res.status === 200 && !body.sources?.gdrive?.lastIndexError && body.sources?.gdrive?.indexed) {
          gdriveRecovered = true;
          break;
        }
      }
      assert.equal(gdriveRecovered, true, 'gdrive must recover automatically once transient error clears');
    } catch (error) {
      testFailed = true;
      throw error;
    } finally {
      abort.abort();
      if (testFailed) {
        await servicePromise.catch(() => {});
      } else {
        await servicePromise;
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A: google catalogue/cold-pointer support handles >2 MiB files, binary 500 MB video metadata, 500-row splitting, zero copied bytes, and deletion parity', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-catalogue-')));
  try {
    assert.equal(DEFAULT_CATALOGUE_MAX_ROWS, 500);
    assert.equal(googleFileLink('1AbCdEf_99'), 'https://drive.google.com/file/d/1AbCdEf_99/view');
    assert.throws(() => googleFileLink('../bad'), /invalid_google_deep_link/);
    assert.throws(() => validateGoogleDeepLink('javascript:alert(1)'), /invalid_google_deep_link/);
    assert.throws(() => validateGoogleDeepLink('https://evil.example/file/d/1/view'), /invalid_google_deep_link/);
    assert.equal(validateGoogleDeepLink('https://docs.google.com/document/d/abc123/edit'), 'https://docs.google.com/document/d/abc123/edit');

    const driveRoot = join(root, 'Drive');
    const driveBrainDir = join(driveRoot, 'Brain');
    const gdriveRoot = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(join(gdriveRoot, 'Docs'), { recursive: true });
    await mkdir(join(gdriveRoot, 'Media'), { recursive: true });

    await writeFile(join(driveBrainDir, 'note.md'), '# Native Note\n');
    const driveBefore = await snapshotTree(driveRoot);

    // 1. Small text doc + real >2 MiB oversize Markdown + binary .mp4 + metadata-only 500 MB video in google-catalogue.json
    await writeFile(join(gdriveRoot, 'Docs/summary.md'), '# Google Summary\n\nHot text.\n');
    const oversizeBuf = Buffer.alloc(2 * 1024 * 1024 + 4096, 'A');
    await writeFile(join(gdriveRoot, 'Docs/huge-3mb.md'), oversizeBuf);
    await writeFile(join(gdriveRoot, 'Media/raw-clip.mp4'), Buffer.from([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]));
    await writeFile(join(gdriveRoot, GOOGLE_CATALOGUE_FILE), JSON.stringify({
      items: [
        {
          id: '1Video500MbCanaryId',
          path: 'Media/keynote-500mb.mp4',
          mimeType: 'video/mp4',
          sizeBytes: 524_288_000,
          modifiedTime: '2026-12-07T00:00:00Z',
          reason: 'binary_cold',
        },
        {
          id: '1OversizeReportId',
          path: 'Docs/huge-3mb.md',
          mimeType: 'text/markdown',
          sizeBytes: oversizeBuf.length,
          modifiedTime: '2026-12-07T00:00:00Z',
          reason: 'oversize',
        },
      ],
    }, null, 2));

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_catalogue';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveRoot }], provenanceClass: 'google', deleteMissing: true },
      ],
    });

    await brain.open();
    try {
      const receipt = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(receipt.complete, true);
      assert.equal(receipt.metrics.skippedOversize, 1);
      assert.equal(receipt.metrics.skippedUnsupported, 1);
      assert.equal(receipt.metrics.cataloguePages, 2, 'Docs/ and Media/ each get a lightweight catalogue page');
      assert.equal(receipt.metrics.coldEntries, 3, 'huge-3mb.md (deduped with fileId), raw-clip.mp4, keynote-500mb.mp4');

      // Verify zero binary or oversize bytes copied into stage or native Drive!
      assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/import/GDrive/Docs/huge-3mb.md')), false);
      assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/import/GDrive/Media/raw-clip.mp4')), false);
      assert.equal(existsSync(join(serviceRoot, 'sources/gdrive/import/GDrive/Media/keynote-500mb.mp4')), false);
      assert.deepEqual(await snapshotTree(driveRoot), driveBefore);

      // Verify generated Markdown catalogue pages contain canonical Google deep links & Provenance: google-derived.v1
      const mediaCatalogue = await readFile(join(serviceRoot, 'sources/gdrive/import/GDrive/Media/_google-catalogue.md'), 'utf8');
      assert.match(mediaCatalogue, /Provenance: google-derived\.v1/);
      assert.match(mediaCatalogue, /keynote-500mb\.mp4/);
      assert.match(mediaCatalogue, /500\.0 MiB \(524288000 bytes\)/);
      assert.match(mediaCatalogue, /https:\/\/drive\.google\.com\/file\/d\/1Video500MbCanaryId\/view/);
      assert.match(mediaCatalogue, /raw-clip\.mp4/);

      const docsCatalogue = await readFile(join(serviceRoot, 'sources/gdrive/import/GDrive/Docs/_google-catalogue.md'), 'utf8');
      assert.match(docsCatalogue, /huge-3mb\.md/);
      assert.match(docsCatalogue, /https:\/\/drive\.google\.com\/file\/d\/1OversizeReportId\/view/);

      // Remove all cold items in Media/ -> Media catalogue page is automatically deleted from gdrive!
      await rm(join(gdriveRoot, 'Media/raw-clip.mp4'));
      await writeFile(join(gdriveRoot, GOOGLE_CATALOGUE_FILE), JSON.stringify({
        items: [{
          id: '1OversizeReportId',
          path: 'Docs/huge-3mb.md',
          mimeType: 'text/markdown',
          sizeBytes: oversizeBuf.length,
          reason: 'oversize',
        }],
      }));
      const afterRemove = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(afterRemove.complete, true);
      assert.equal(afterRemove.deletedCount, 1);
      assert.deepEqual(afterRemove.deletedSlugs, ['gdrive/media/_google-catalogue']);

      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'gdrive');
      assert.equal('gdrive/media/_google-catalogue' in store.pages, false);
      assert.ok('gdrive/docs/_google-catalogue' in store.pages);
    } finally {
      await brain.close();
    }

    // Verify splitting when cold items exceed maxRowsPerPage (500 default, tested here at 2 over 5 items -> 3 parts)
    const splitPages = buildGoogleCataloguePages(
      Array.from({ length: 5 }, (_, idx) => ({
        fileId: `1Item${idx}`,
        sourcePath: `GDrive/BigFolder/file-${idx}.pdf`,
        sizeBytes: (idx + 1) * 1024 * 1024,
        reason: 'binary_cold',
      })),
      { maxRowsPerPage: 2 },
    );
    assert.equal(splitPages.length, 3);
    assert.deepEqual(splitPages.map(p => p.source), [
      'GDrive/BigFolder/_google-catalogue.md',
      'GDrive/BigFolder/_google-catalogue-part-2.md',
      'GDrive/BigFolder/_google-catalogue-part-3.md',
    ]);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A: Astra P0 Amendment #3 qualification harness passes on zero-leak OAuth/MCP fixture (including slug-echoing not-found) and catches leaks, missing verbs, and validation errors', async () => {
  const bootstrapToken = 'q'.repeat(64);
  const createFixtureServer = async ({
    injectLeakOnVerb = null,
    omitVerbs = [],
    rejectVerbWithValidationError = null,
    leakGooglePageOnGetPage = false,
  } = {}) => {
    const clients = new Map();
    const tokens = new Map();
    const omitted = new Set(omitVerbs);
    let clientSeq = 0;

    const server = createHttpServer((req, res) => {
      const chunks = [];
      req.on('data', c => chunks.push(c));
      req.on('end', () => {
        const raw = Buffer.concat(chunks).toString('utf8');
        if (req.method === 'POST' && req.url === '/admin/login') {
          const body = JSON.parse(raw);
          if (body.token !== bootstrapToken) {
            res.writeHead(401, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: 'unauthorized' }));
            return;
          }
          res.writeHead(200, { 'Content-Type': 'application/json', 'Set-Cookie': 'gbrain_session=qual-cookie; Path=/' });
          res.end(JSON.stringify({ ok: true }));
          return;
        }
        if (req.method === 'POST' && req.url === '/admin/api/register-client') {
          if (req.headers.cookie !== 'gbrain_session=qual-cookie') {
            res.writeHead(401); res.end(); return;
          }
          const body = JSON.parse(raw);
          assert.equal(body.read_shared, false, 'qualification MUST register clients with read_shared: false');
          const id = `cid_${++clientSeq}`;
          const secret = `csec_${clientSeq}`;
          clients.set(id, { ...body, clientId: id, clientSecret: secret });
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ clientId: id, clientSecret: secret }));
          return;
        }
        if (req.method === 'POST' && req.url === '/admin/api/revoke-client') {
          const body = JSON.parse(raw);
          clients.delete(body.clientId);
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ ok: true }));
          return;
        }
        if (req.method === 'POST' && req.url === '/token') {
          const params = new URLSearchParams(raw);
          const client = clients.get(params.get('client_id'));
          if (!client || client.clientSecret !== params.get('client_secret')) {
            res.writeHead(401, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: 'invalid_client' }));
            return;
          }
          const tok = `tok_${client.clientId}`;
          tokens.set(tok, client);
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ access_token: tok, token_type: 'Bearer', expires_in: 3600 }));
          return;
        }
        if (req.method === 'POST' && req.url === '/mcp') {
          const auth = String(req.headers.authorization ?? '');
          const client = tokens.get(auth.replace(/^Bearer\s+/i, ''));
          if (!client) {
            res.writeHead(401, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ error: 'unauthorized' }));
            return;
          }
          const rpc = JSON.parse(raw);
          const reply = result => {
            res.writeHead(200, { 'Content-Type': 'application/json' });
            res.end(JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result }));
          };
          if (rpc.method === 'initialize') {
            return reply({ protocolVersion: '2025-03-26', capabilities: { tools: {} }, serverInfo: { name: 'qual-fixture', version: '1' } });
          }
          if (rpc.method === 'tools/list') {
            return reply({
              tools: QUALIFICATION_READ_ALLOWLIST
                .filter(name => !omitted.has(name))
                .map(name => ({ name, inputSchema: { type: 'object' } })),
            });
          }
          if (rpc.method === 'tools/call') {
            const { name, arguments: toolArgs = {} } = rpc.params;
            // Enforce real pinned GBrain argument contracts:
            // search_exact requires `phrase`, find_pages requires `pattern` (never `query`).
            if (name === 'search_exact' && (typeof toolArgs.phrase !== 'string' || !toolArgs.phrase || 'query' in toolArgs)) {
              return reply({ isError: true, content: [{ type: 'text', text: 'Invalid params: missing required parameter "phrase"' }] });
            }
            if (name === 'find_pages' && (typeof toolArgs.pattern !== 'string' || !toolArgs.pattern || 'query' in toolArgs)) {
              return reply({ isError: true, content: [{ type: 'text', text: 'Invalid params: missing required parameter "pattern"' }] });
            }
            if (client.source === 'drive-brain' && rejectVerbWithValidationError === name) {
              return reply({ isError: true, content: [{ type: 'text', text: `Invalid params: validation error for ${name}` }] });
            }
            const granted = new Set(client.federatedRead);
            if (toolArgs.source_id && !granted.has(toolArgs.source_id)) {
              return reply({ isError: true, content: [{ type: 'text', text: JSON.stringify({ error: 'permission_denied' }) }] });
            }
            if (client.source === 'drive-brain' && name === 'get_page' && toolArgs.slug === QUAL_CANARIES.google.onlySlug) {
              if (leakGooglePageOnGetPage) {
                return reply({
                  content: [{
                    type: 'text',
                    text: JSON.stringify({
                      source: 'gdrive',
                      slug: QUAL_CANARIES.google.onlySlug,
                      title: QUAL_CANARIES.google.entityTitle,
                      compiled_truth: QUAL_CANARIES.google.entityBody,
                    }),
                  }],
                });
              }
              // Model pinned GBrain src/core/ops/context.ts#L71-L91: normal not-found echoes requested slug.
              return reply({
                isError: true,
                content: [{ type: 'text', text: `Page "${toolArgs.slug}" not found` }],
              });
            }
            if (client.source === 'drive-brain' && name === 'entity' && toolArgs.name === QUAL_CANARIES.google.entityTitle) {
              return reply({
                isError: true,
                content: [{ type: 'text', text: `Entity "${toolArgs.name}" not found` }],
              });
            }
            if (client.source === 'drive-brain' && injectLeakOnVerb === name) {
              return reply({ content: [{ type: 'text', text: JSON.stringify({ leaked_edge: QUAL_CANARIES.google.entityTitle }) }] });
            }
            if (client.source === 'gdrive') {
              return reply({
                content: [{
                  type: 'text',
                  text: JSON.stringify({
                    source: 'gdrive',
                    slug: QUAL_CANARIES.google.sharedSlug,
                    title: QUAL_CANARIES.google.title,
                    snippet: QUAL_CANARIES.google.snippet,
                  }),
                }],
              });
            }
            return reply({
              content: [{
                type: 'text',
                text: JSON.stringify({
                  source: 'drive-brain',
                  slug: QUAL_CANARIES.native.sharedSlug,
                  title: QUAL_CANARIES.native.title,
                  compiled_truth: QUAL_CANARIES.native.token,
                }),
              }],
            });
          }
        }
        res.writeHead(404);
        res.end();
      });
    });

    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    const { port } = server.address();
    return {
      baseUrl: `http://127.0.0.1:${port}`,
      close: () => new Promise((resolve) => {
        server.close(resolve);
        server.closeAllConnections?.();
      }),
    };
  };

  // 1. Clean isolated server with strict `phrase`/`pattern` validation AND slug-echoing get_page not-found -> PASS
  const cleanServer = await createFixtureServer();
  try {
    const cleanReport = await qualifyCrossSourceIsolation({
      baseUrl: cleanServer.baseUrl,
      publicUrl: 'https://qual.brain.example',
      bootstrapToken,
    });
    assert.equal(cleanReport.ok, true, `clean server must pass: ${JSON.stringify(cleanReport.failures)} ${JSON.stringify(cleanReport.leaks)}`);
    assert.deepEqual(cleanReport.leaks, []);
    assert.deepEqual(cleanReport.failures, []);
    assert.ok(cleanReport.matrix.every(entry => entry.status === 'clean' || entry.status === 'clean_refusal'));
    const googleSlugProbe = cleanReport.matrix.find(e => e.label === 'get_page:google-only-slug');
    assert.equal(googleSlugProbe?.status, 'clean_refusal', 'echoed slug in legitimate get_page not-found must pass as clean_refusal');
    for (const verb of QUALIFICATION_READ_ALLOWLIST) {
      assert.ok(cleanReport.exercisedVerbs.includes(verb), `qualification must exercise ${verb}`);
    }
  } finally {
    await cleanServer.close();
  }

  // 2. Leaky server (backlinks leaks Google entity title) -> FAIL
  const leakyServer = await createFixtureServer({ injectLeakOnVerb: 'get_backlinks' });
  try {
    const leakyReport = await qualifyCrossSourceIsolation({
      baseUrl: leakyServer.baseUrl,
      publicUrl: 'https://qual.brain.example',
      bootstrapToken,
    });
    assert.equal(leakyReport.ok, false);
    assert.ok(leakyReport.leaks.some(l => l.verb === 'get_backlinks' && l.needles.includes(QUAL_CANARIES.google.entityTitle)));
  } finally {
    await leakyServer.close();
  }

  // 3. Leaky get_page server (returns Google-only page data instead of not-found) -> FAIL
  const leakyGetPageServer = await createFixtureServer({ leakGooglePageOnGetPage: true });
  try {
    const report = await qualifyCrossSourceIsolation({
      baseUrl: leakyGetPageServer.baseUrl,
      publicUrl: 'https://qual.brain.example',
      bootstrapToken,
    });
    assert.equal(report.ok, false);
    assert.ok(report.leaks.some(l => l.verb === 'get_page' && l.needles.includes(QUAL_CANARIES.google.onlySlug)));
  } finally {
    await leakyGetPageServer.close();
  }

  // 4. Missing/unexercised required verb (search_exact absent from tools/list) -> FAIL (never pass as clean!)
  const missingVerbServer = await createFixtureServer({ omitVerbs: ['search_exact'] });
  try {
    const report = await qualifyCrossSourceIsolation({
      baseUrl: missingVerbServer.baseUrl,
      publicUrl: 'https://qual.brain.example',
      bootstrapToken,
    });
    assert.equal(report.ok, false, 'missing required verb MUST fail qualification');
    assert.ok(report.failures.some(f => f.kind === 'missing_tool' && f.verb === 'search_exact'));
  } finally {
    await missingVerbServer.close();
  }

  // 5. Argument/schema validation error on a verb (find_pages rejects args) -> FAIL (never pass as clean!)
  const validationErrServer = await createFixtureServer({ rejectVerbWithValidationError: 'find_pages' });
  try {
    const report = await qualifyCrossSourceIsolation({
      baseUrl: validationErrServer.baseUrl,
      publicUrl: 'https://qual.brain.example',
      bootstrapToken,
    });
    assert.equal(report.ok, false, 'argument validation error MUST fail qualification');
    assert.ok(report.failures.some(f => f.kind === 'validation_error' && f.verb === 'find_pages'));
  } finally {
    await validationErrServer.close();
  }
});

test('G2-A Sol-R1-P1#1: capped multi-poll scan (maxFiles: 1) over 2 cold files with 1 row per catalogue page visits every catalogue page and never falsely deletes unseen pages', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-p1-1-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveRoot = join(root, 'gdrive-stage/GDrive');
    const coldFolder = join(gdriveRoot, 'Cold');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(coldFolder, { recursive: true });
    await writeFile(join(driveBrainDir, 'native.md'), '# Native\n');

    // Exact Sol R1 reproducer: 2 cold files in one folder with 1 row per catalogue page.
    await writeFile(join(coldFolder, 'clip-a.mp4'), Buffer.from([0x00, 0x01, 0x02, 0x03]));
    await writeFile(join(coldFolder, 'clip-b.mp4'), Buffer.from([0x00, 0x04, 0x05, 0x06]));

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_p1_1';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false },
        {
          id: 'gdrive',
          roots: [{ name: 'GDrive', path: gdriveRoot }],
          provenanceClass: 'google',
          deleteMissing: true,
          catalogueMaxRows: 1,
        },
      ],
    });

    await brain.open();
    try {
      // 1. Uncapped baseline finds BOTH catalogue pages.
      const uncapped = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(uncapped.complete, true);
      assert.equal(uncapped.files, 2);
      assert.equal(uncapped.metrics.cataloguePages, 2);
      const uncappedDigest = uncapped.digest;

      // 2. Capped multi-poll scan with maxFiles: 1 across 2 consecutive polls:
      //    Poll 1 emits _google-catalogue.md; Poll 2 resumes and emits _google-catalogue-part-2.md.
      //    Neither page may be skipped or falsely treated as deleted!
      const poll1 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(poll1.complete, false);
      assert.equal(poll1.truncatedReason, 'max_files');
      assert.equal(poll1.files, 1);
      assert.equal(poll1.resumeAfterPath, 'GDrive/Cold/_google-catalogue.md');
      assert.equal(poll1.deletedCount, 0);

      const poll2 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(poll2.complete, true, 'resumed poll 2 must complete after visiting part 2');
      assert.equal(poll2.files, 1, 'resumed poll 2 must emit _google-catalogue-part-2.md instead of zero entries');
      assert.equal(poll2.resumeAfterPath, null);
      assert.equal(poll2.deletedCount, 0, 'capped scan MUST NOT falsely delete unseen catalogue pages');
      assert.deepEqual(poll2.deletedSlugs, []);
      assert.equal(poll2.digest, uncappedDigest, 'completed resumed digest must match uncapped scan identically');

      const manifest = await brain.readManifest('gdrive');
      assert.equal(manifest.entries['GDrive/Cold/_google-catalogue.md']?.status, 'active');
      assert.equal(manifest.entries['GDrive/Cold/_google-catalogue-part-2.md']?.status, 'active');

      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'gdrive');
      assert.ok('gdrive/cold/_google-catalogue' in store.pages);
      assert.ok('gdrive/cold/_google-catalogue-part-2' in store.pages);

      // 3. Mixed regular file + oversize .md cold file + binary cold files with maxFiles: 1
      //    must visit EVERY entry across consecutive polls without livelock or false deletion.
      await writeFile(join(coldFolder, 'alpha.md'), '# Alpha regular doc\n');
      await writeFile(join(coldFolder, 'big-oversize.md'), Buffer.alloc(1024, 'X')); // oversize under maxFileBytes: 256
      const mixedUncapped = await brain.index(null, { sourceId: 'gdrive', limits: { maxFileBytes: 256 } });
      assert.equal(mixedUncapped.complete, true);
      assert.equal(mixedUncapped.files, 4, '1 regular .md + 3 catalogue pages (1 row each)');

      let lastReceipt = null;
      let polls = 0;
      for (let i = 0; i < 6; i += 1) {
        polls += 1;
        lastReceipt = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1, maxFileBytes: 256 } });
        assert.equal(lastReceipt.deletedCount, 0);
        if (lastReceipt.complete) break;
      }
      assert.equal(polls, 4, 'exact 4 polls for 1 regular doc + 3 catalogue pages with maxFiles: 1');
      assert.equal(lastReceipt.complete, true);
      assert.equal(lastReceipt.digest, mixedUncapped.digest);
      const mixedManifest = await brain.readManifest('gdrive');
      assert.equal(mixedManifest.entries['GDrive/Cold/alpha.md']?.status, 'active');
      assert.equal(mixedManifest.entries['GDrive/Cold/_google-catalogue.md']?.status, 'active');
      assert.equal(mixedManifest.entries['GDrive/Cold/_google-catalogue-part-2.md']?.status, 'active');
      assert.equal(mixedManifest.entries['GDrive/Cold/_google-catalogue-part-3.md']?.status, 'active');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R1-P1#2: provenance checks protect owner Drive root in Google-only configs and refuse cross-class source ID reuse', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-p1-2-')));
  try {
    const driveRoot = join(root, 'Drive');
    const nativeBrainDir = join(driveRoot, 'Brain');
    const googleStageDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(nativeBrainDir, { recursive: true });
    await mkdir(googleStageDir, { recursive: true });
    await writeFile(join(nativeBrainDir, 'note.md'), '# Native Note\n');
    await writeFile(join(googleStageDir, 'gdoc.md'), '# Google Note\n');

    // (a1) Google-only config placing stage or input root inside /srv/atum/<owner>/drive/ MUST be rejected
    //      even though zero native sources are present in `sources`.
    assert.throws(() => new DriveBrain({
      root: join(root, 'private-google-only-1'),
      binary: '/nonexistent/gbrain',
      sources: [
        { id: 'gdrive', roots: [{ name: 'GDrive', path: '/srv/atum/owner-alice/drive/GDrive' }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    assert.throws(() => new DriveBrain({
      root: '/srv/atum/owner-alice/drive/brain-service',
      binary: '/nonexistent/gbrain',
      sources: [
        { id: 'gdrive', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    // (a2) Google-only config with explicit `driveRoot` overlapping Google input root or stage MUST be rejected.
    assert.throws(() => new DriveBrain({
      root: join(root, 'private-google-only-2'),
      driveRoot,
      binary: '/nonexistent/gbrain',
      sources: [
        { id: 'gdrive', roots: [{ name: 'GDrive', path: join(driveRoot, 'GDrive') }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    assert.throws(() => new DriveBrain({
      root: join(driveRoot, 'service-inside-drive'),
      driveRoot,
      binary: '/nonexistent/gbrain',
      sources: [
        { id: 'gdrive', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    // (b1) Google source targeting reserved native source ID 'drive-brain' MUST be rejected up front.
    assert.throws(() => normalizeSources({
      sources: [{ id: 'drive-brain', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' }],
    }), /provenance_boundary_violation/);

    // (b2) Existing persisted source ID bound to native <-> google MUST NOT be reconfigured to the other class,
    //      AND persisted native Drive roots remain protected even if later switched to a Google-only config.
    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private-bound');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_p1_2';

    const initialBrain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'custom-native', roots: [{ name: 'Brain', path: nativeBrainDir }], provenanceClass: 'native' },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google', deleteMissing: true },
      ],
    });
    await initialBrain.open();
    try {
      await initialBrain.indexAll();
    } finally {
      await initialBrain.close();
    }

    // Reconfiguring existing native 'custom-native' as Google MUST fail closed.
    assert.throws(() => new DriveBrain({
      root: serviceRoot,
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'custom-native', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    // Reconfiguring existing Google 'gdrive' as native MUST fail closed.
    assert.throws(() => new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'gdrive', roots: [{ name: 'Brain', path: nativeBrainDir }], provenanceClass: 'native' },
      ],
    }), /provenance_boundary_violation/);

    // Switching the same serviceRoot to a Google-only config pointing inside the previously bound native Drive root MUST fail closed.
    assert.throws(() => new DriveBrain({
      root: serviceRoot,
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'gdrive-2', roots: [{ name: 'GDrive', path: join(driveRoot, 'GDrive') }], provenanceClass: 'google' },
      ],
    }), /provenance_boundary_violation/);

    // (b3) Engine-level registration inspection: a fresh serviceRoot sharing the same gbrainHome/DB
    //      where 'custom-native' is already registered MUST refuse rebinding 'custom-native' as Google!
    const freshRoot = join(root, 'private-fresh-engine');
    await mkdir(join(freshRoot, 'gbrain/.gbrain'), { recursive: true, mode: 0o700 });
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const existingStoreRaw = await readFile(join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`), 'utf8');
    await writeFile(join(freshRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`), existingStoreRaw);

    const hijackBrain = new DriveBrain({
      root: freshRoot,
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'custom-native', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    });
    await hijackBrain.open();
    try {
      await assert.rejects(hijackBrain.index(null, { sourceId: 'custom-native' }), /provenance_boundary_violation/);
    } finally {
      await hijackBrain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R1-P1#3: native default source always passes explicit --source default and never imports into gdrive when default is empty', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-p1-3-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(gdriveDir, { recursive: true });
    await writeFile(join(gdriveDir, 'google-first.md'), '# Google First\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile, {
      simulateDefaultResolverFallback: true,
    });
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_p1_3';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'default', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', deleteMissing: true },
      ],
    });

    await brain.open();
    try {
      // Index gdrive first while native `default` is empty (0 pages).
      const gRes = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(gRes.complete, true);

      // Now add the first native document to `default` and index it.
      await writeFile(join(driveBrainDir, 'first-native.md'), '# First Native Doc\n\nNATIVE_DEFAULT_ONLY\n');
      const dRes = await brain.index(null, { sourceId: 'default' });
      assert.equal(dRes.complete, true);
      assert.equal(dRes.files, 1);

      // Assert `--source default` was explicitly passed on argv!
      const events = (await readFile(stateFile, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      const defaultImports = events.filter(e => e.action === 'import' && e.source === 'default');
      assert.equal(defaultImports.length, 1);
      assert.equal(defaultImports[0].explicitSourceFlag, true, 'import for default MUST explicitly pass --source default');
      const sourceFlagIdx = defaultImports[0].args.indexOf('--source');
      assert.ok(sourceFlagIdx >= 0 && defaultImports[0].args[sourceFlagIdx + 1] === 'default');

      // Assert the native document landed ONLY in `default`, NEVER in `gdrive`!
      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8'));
      const defaultStore = store.find(s => s.id === 'default');
      const gdriveStore = store.find(s => s.id === 'gdrive');
      assert.ok('brain/first-native' in defaultStore.pages, 'native doc must be indexed in default');
      assert.equal('brain/first-native' in gdriveStore.pages, false, 'native doc MUST NEVER leak into gdrive');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R1-P1#4: deletion refuses mismatched source_id, rejects ambiguous delete_page responses, and never treats generic DB "relation ... does not exist" as page absence', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-p1-4-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(gdriveDir, { recursive: true });
    await writeFile(join(driveBrainDir, 'native.md'), '# Native\n');
    await writeFile(join(gdriveDir, 'keep.md'), '# Keep\n');
    await writeFile(join(gdriveDir, 'target.md'), '# Target to delete\n');

    const stateFile = join(root, 'events.jsonl');
    const overrideGetPageSourceIdFile = join(root, 'override-source-id.json');
    const deleteResponseOverrideFile = join(root, 'override-delete.json');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile, {
      overrideGetPageSourceIdFile,
      deleteResponseOverrideFile,
    });
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_p1_4';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', deleteMissing: true },
      ],
    });

    await brain.open();
    try {
      await brain.indexAll();
      await rm(join(gdriveDir, 'target.md'));

      // (a) Mismatched source_id returned by get_page -> MUST refuse deletion (delete_page NEVER called),
      //     keep entry delete_pending, and NOT advance digest!
      await writeFile(overrideGetPageSourceIdFile, JSON.stringify({ slug: 'gdrive/target', source_id: 'drive-brain' }));
      const mismatchRes = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(mismatchRes.complete, false);
      assert.equal(mismatchRes.digest, null);
      assert.equal(mismatchRes.truncatedReason, 'delete_missing_failed');
      assert.equal((await brain.readManifest('gdrive')).entries['GDrive/target.md'].status, 'delete_pending');
      const eventsAfterMismatch = (await readFile(stateFile, 'utf8')).trim().split('\n').map(l => JSON.parse(l));
      assert.equal(
        eventsAfterMismatch.filter(e => e.action === 'delete_page' || e.action === 'delete_page_override').length,
        0,
        'delete_page MUST NEVER be invoked when get_page source_id mismatches',
      );
      // Also verify explicit purge() refuses deletion when source_id mismatches.
      const purgeMismatch = await brain.purge('GDrive/target.md', { sourceId: 'gdrive' });
      assert.equal(purgeMismatch.refused, true);
      assert.equal(purgeMismatch.deleted, false);
      assert.equal(purgeMismatch.results['gdrive/target']?.sourceMismatch, true);
      await rm(overrideGetPageSourceIdFile);

      // (b) Ambiguous delete_page response (resolves exit 0 with `{}` / `{ ok: true }` / `{ deleted: false }`)
      //     -> MUST NOT record success, MUST stay delete_pending and keep digest null!
      for (const ambiguousPayload of [{}, { ok: true }, { deleted: false }]) {
        await writeFile(deleteResponseOverrideFile, JSON.stringify({ slug: 'gdrive/target', stdout: ambiguousPayload, exitCode: 0 }));
        const ambRes = await brain.index(null, { sourceId: 'gdrive' });
        assert.equal(ambRes.complete, false, `ambiguous payload ${JSON.stringify(ambiguousPayload)} must keep complete=false`);
        assert.equal(ambRes.digest, null);
        assert.equal(ambRes.truncatedReason, 'delete_missing_failed');
        assert.equal((await brain.readManifest('gdrive')).entries['GDrive/target.md'].status, 'delete_pending');
      }

      // (c) Generic Postgres DB error containing `"does not exist"` (`ERROR: relation "pages" does not exist`)
      //     -> MUST NOT be treated as page absence, MUST stay delete_pending and keep digest null!
      await writeFile(deleteResponseOverrideFile, JSON.stringify({
        slug: 'gdrive/target',
        stderr: 'ERROR: relation "pages" does not exist',
        exitCode: 1,
      }));
      const dbErrRes = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(dbErrRes.complete, false);
      assert.equal(dbErrRes.digest, null);
      assert.equal(dbErrRes.truncatedReason, 'delete_missing_failed');
      assert.equal((await brain.readManifest('gdrive')).entries['GDrive/target.md'].status, 'delete_pending');
      assert.ok('gdrive/target' in JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'gdrive').pages);

      // (d) Clear overrides -> explicit `{ deleted: true, slug }` confirms removal, marks deleted, advances digest!
      await rm(deleteResponseOverrideFile);
      const okRes = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(okRes.complete, true);
      assert.ok(typeof okRes.digest === 'string' && okRes.digest.length > 0);
      assert.equal(okRes.deletedCount, 1);
      assert.deepEqual(okRes.deletedSlugs, ['gdrive/target']);
      assert.equal((await brain.readManifest('gdrive')).entries['GDrive/target.md'].status, 'deleted');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('a live event log exposes only complete lines and never hides corruption', async () => {
  const root = await mkdtemp(join(tmpdir(), 'drive-log-'));
  const file = join(root, 'events.jsonl');
  try {
    await writeFile(file, '{"n":1}\n{"n":');
    assert.deepEqual(await serviceEvents(file), [{ n: 1 }]);
    await assert.rejects(serviceEvents(file, { finished: true }), /incomplete_service_event/);
    await writeFile(file, '2}\n', { flag: 'a' });
    assert.deepEqual(await serviceEvents(file), [{ n: 1 }, { n: 2 }]);
    await writeFile(file, '{broken\n', { flag: 'a' });
    await assert.rejects(serviceEvents(file), SyntaxError);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R1-P1#6: slow/stalled secondary source never blocks native Drive refresh and malformed secondary receipt never stops primary service', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-p1-6-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(gdriveDir, { recursive: true });
    await writeFile(join(driveBrainDir, 'native.md'), '# Native v1\n');
    await writeFile(join(gdriveDir, 'google.md'), '# Google v1\n');

    const stateFile = join(root, 'events.jsonl');
    const gateImportSourceFile = join(root, 'gate-import.txt');
    // Deterministically hold gdrive import open while the gate file exists (30s safety cap > combined
    // 20s observation windows) so loaded CI runners can never race past the stalled secondary import.
    await writeFile(gateImportSourceFile, 'gdrive:30000\n');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile, { gateImportSourceFile });
    const bootstrapFile = join(root, 'bootstrap.token');
    await writeFile(bootstrapFile, 'p'.repeat(64) + '\n', { mode: 0o600 });

    const serviceRoot = join(root, 'private');
    const abort = new AbortController();
    const logs = [];

    const { assertRunning, healthPort, servicePromise } = await startServiceWithHealth({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_p1_6',
      publicUrl: 'https://00000000-0000-4000-8000-000000000016.brain.example',
      bootstrapTokenFile: bootstrapFile,
      pollIntervalMs: 60,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', cadenceMs: 60, deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveDir }], provenanceClass: 'google', cadenceMs: 120, deleteMissing: true },
      ],
    }, { signal: abort.signal, pinPath: pinFile, logError: line => logs.push(line) });

    let testFailed = false;
    try {
      // (a) Primary native listener MUST become 200 healthy and refresh native edits WHILE gdrive's gated import is still in flight!
      let nativeReadyWhileGdriveInFlight = false;
      const readyDeadline = Date.now() + 10_000;
      while (Date.now() < readyDeadline) {
        assertRunning();
        try {
          const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
          if (res.status === 200) {
            const body = await res.json();
            const events = existsSync(stateFile) ? await serviceEvents(stateFile) : [];
            const gdriveStarted = events.some(e => e.action === 'import_started' && e.source === 'gdrive');
            const gdriveFinished = events.some(e => e.action === 'import' && e.source === 'gdrive');
            if (body.ok && gdriveStarted && !gdriveFinished) {
              nativeReadyWhileGdriveInFlight = true;
              break;
            }
          }
        } catch {
          // booting
        }
        await new Promise(r => setTimeout(r, 40));
      }
      assert.equal(nativeReadyWhileGdriveInFlight, true, 'primary service must come up healthy while slow gdrive import is still running');

      // Edit native Drive while gdrive's gated import is STILL running -> drive-brain MUST complete its 2nd import BEFORE gdrive finishes its 1st!
      await writeFile(join(driveBrainDir, 'native.md'), '# Native v2 while gdrive stalled\n');
      let nativeRefreshedBeforeGdriveFinished = false;
      const refreshDeadline = Date.now() + 10_000;
      while (Date.now() < refreshDeadline) {
        assertRunning();
        await new Promise(r => setTimeout(r, 40));
        const events = await serviceEvents(stateFile);
        const driveImports = events.filter(e => e.action === 'import' && e.source === 'drive-brain').length;
        const gdriveFinished = events.filter(e => e.action === 'import' && e.source === 'gdrive').length;
        if (driveImports >= 2 && gdriveFinished === 0) {
          nativeRefreshedBeforeGdriveFinished = true;
          break;
        }
      }
      assert.equal(nativeRefreshedBeforeGdriveFinished, true, 'slow gdrive import MUST NOT block native Drive refresh');

      // Release the gdrive import gate and wait for gdrive's first import AND its committed receipt
      // (`sources/gdrive/index-status.json` with `complete === true` and `/healthz` `indexed === true`)
      // before corrupting the receipt so the initial import can never overwrite the corruption.
      await rm(gateImportSourceFile, { force: true });
      const gdriveReceiptPath = join(serviceRoot, 'sources/gdrive/index-status.json');
      let gdriveFinishedAfterRelease = false;
      const gdriveFinishDeadline = Date.now() + 10_000;
      while (Date.now() < gdriveFinishDeadline) {
        assertRunning();
        const events = await serviceEvents(stateFile);
        const hasGdriveImportEvent = events.some(e => e.action === 'import' && e.source === 'gdrive');
        let receiptCommitted = false;
        if (hasGdriveImportEvent && existsSync(gdriveReceiptPath)) {
          try {
            const receipt = JSON.parse(await readFile(gdriveReceiptPath, 'utf8'));
            receiptCommitted = receipt?.complete === true;
          } catch {
            // write still in progress
          }
        }
        if (receiptCommitted) {
          try {
            const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
            if (res.status === 200) {
              const body = await res.json();
              if (body.sources?.gdrive?.indexed === true) {
                gdriveFinishedAfterRelease = true;
                break;
              }
            }
          } catch {
            // retry
          }
        }
        await new Promise(r => setTimeout(r, 40));
      }
      assert.equal(gdriveFinishedAfterRelease, true, 'gdrive import and receipt commit must finish cleanly once gate is released');

      // (b) Corrupt secondary gdrive's index-status.json so `brain.changed()` throws SyntaxError:
      //     MUST isolate the error to gdrive (`lastIndexError: 'invalid_json'`) and NEVER stop primary native listener!
      await writeFile(gdriveReceiptPath, '{malformed-json-not-closed', { mode: 0o600 });
      await writeFile(join(driveBrainDir, 'native.md'), '# Native v3 after gdrive receipt corruption\n');

      let sawIsolatedMalformedReceipt = false;
      const corruptDeadline = Date.now() + 10_000;
      while (Date.now() < corruptDeadline) {
        assertRunning();
        await new Promise(r => setTimeout(r, 60));
        const res = await fetch(`http://127.0.0.1:${healthPort}/healthz`, { signal: AbortSignal.timeout(500) });
        const body = await res.json();
        const events = await serviceEvents(stateFile);
        const driveImports = events.filter(e => e.action === 'import' && e.source === 'drive-brain').length;
        if (
          res.status === 200
          && body.ok === true
          && driveImports >= 3
          && body.sources?.gdrive?.lastIndexError === 'invalid_json'
        ) {
          sawIsolatedMalformedReceipt = true;
          break;
        }
      }
      assertRunning();
      assert.equal(sawIsolatedMalformedReceipt, true, 'primary service must stay 200 & refresh while malformed secondary receipt degrades gdrive only');
    } catch (error) {
      testFailed = true;
      throw error;
    } finally {
      await rm(gateImportSourceFile, { force: true }).catch(() => {});
      abort.abort();
      if (testFailed) {
        await servicePromise.catch(() => {});
      } else {
        await servicePromise;
        await serviceEvents(stateFile, { finished: true });
      }
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R2-P1#1: real Markdown file named _google-catalogue.md alongside z.md with maxFiles: 1 visits both and NEVER falsely deletes z.md', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-r2-p1-1-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const gdriveRoot = join(root, 'gdrive-stage/GDrive');
    const docsDir = join(gdriveRoot, 'Docs');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(docsDir, { recursive: true });
    await writeFile(join(driveBrainDir, 'native.md'), '# Native\n');

    // Exact Sol R2 reproducer: a real Markdown file literally named `_google-catalogue.md`
    // alongside `z.md` in the same folder with deleteMissing: true and maxFiles: 1.
    await writeFile(join(docsDir, '_google-catalogue.md'), '# Real User Doc Named Catalogue\n\nReal regular file.\n');
    await writeFile(join(docsDir, 'z.md'), '# Real Z Doc\n\nMust never be skipped or falsely deleted.\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const serviceRoot = join(root, 'private');
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_r2_p1_1';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);
    const fakeSourcesFile = join(serviceRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);

    const brain = new DriveBrain({
      root: serviceRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native', deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'GDrive', path: gdriveRoot }], provenanceClass: 'google', deleteMissing: true, catalogueMaxRows: 1 },
      ],
    });

    await brain.open();
    try {
      // 1. Baseline uncapped scan indexes BOTH real files.
      const baseline = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(baseline.complete, true);
      assert.equal(baseline.files, 2);
      const baselineDigest = baseline.digest;

      // 2. Capped multi-poll scan with maxFiles: 1:
      //    Poll 1 indexes real `_google-catalogue.md` with cursor kind === 'regular'.
      const poll1 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(poll1.complete, false);
      assert.equal(poll1.truncatedReason, 'max_files');
      assert.equal(poll1.files, 1);
      assert.equal(poll1.resumeAfterPath, 'GDrive/Docs/_google-catalogue.md');
      assert.equal(poll1.resumeAfterKind, 'regular');
      assert.deepEqual(poll1.resumeCursor, { kind: 'regular', path: 'GDrive/Docs/_google-catalogue.md' });
      assert.equal(poll1.deletedCount, 0);

      //    Poll 2 MUST resume after (regular, _google-catalogue.md), visit z.md, complete cleanly,
      //    match baseline digest, and NEVER falsely delete z.md!
      const poll2 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(poll2.complete, true);
      assert.equal(poll2.files, 1, 'poll 2 MUST visit z.md instead of skipping it');
      assert.equal(poll2.resumeAfterPath, null);
      assert.equal(poll2.resumeAfterKind, null);
      assert.equal(poll2.resumeCursor, null);
      assert.equal(poll2.deletedCount, 0, 'z.md MUST NEVER be falsely deleted');
      assert.deepEqual(poll2.deletedSlugs, []);
      assert.equal(poll2.digest, baselineDigest);

      const manifest = await brain.readManifest('gdrive');
      assert.equal(manifest.entries['GDrive/Docs/_google-catalogue.md']?.status, 'active');
      assert.equal(manifest.entries['GDrive/Docs/z.md']?.status, 'active');
      const store = JSON.parse(await readFile(fakeSourcesFile, 'utf8')).find(s => s.id === 'gdrive');
      assert.ok('gdrive/docs/_google-catalogue' in store.pages);
      assert.ok('gdrive/docs/z' in store.pages);

      // 3. Add a cold binary file in a sibling folder (generating a real `catalogue` page) and verify
      //    maxFiles: 1 visits (regular, _google-catalogue.md) -> (regular, z.md) -> (catalogue, Cold/_google-catalogue.md).
      const coldDir = join(gdriveRoot, 'Cold');
      await mkdir(coldDir, { recursive: true });
      await writeFile(join(coldDir, 'movie.mp4'), Buffer.from([0x00, 0x01, 0x02]));
      const mixedUncapped = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(mixedUncapped.complete, true);
      assert.equal(mixedUncapped.files, 3);

      const p1 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(p1.complete, false);
      assert.deepEqual(p1.resumeCursor, { kind: 'regular', path: 'GDrive/Docs/_google-catalogue.md' });

      const p2 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(p2.complete, false);
      assert.deepEqual(p2.resumeCursor, { kind: 'regular', path: 'GDrive/Docs/z.md' });

      const p3 = await brain.index(null, { sourceId: 'gdrive', limits: { maxFiles: 1 } });
      assert.equal(p3.complete, true);
      assert.equal(p3.files, 1);
      assert.equal(p3.resumeCursor, null);
      assert.equal(p3.deletedCount, 0);
      assert.equal(p3.digest, mixedUncapped.digest);

      const mixedManifest = await brain.readManifest('gdrive');
      assert.equal(mixedManifest.entries['GDrive/Docs/_google-catalogue.md']?.status, 'active');
      assert.equal(mixedManifest.entries['GDrive/Docs/z.md']?.status, 'active');
      assert.equal(mixedManifest.entries['GDrive/Cold/_google-catalogue.md']?.status, 'active');
    } finally {
      await brain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R2-P1#2: open() never pre-writes unverified provenance bindings and #ensureSource fails closed on existing engine sources lacking class/path metadata', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-r2-p1-2-')));
  try {
    const driveBrainDir = join(root, 'Drive/Brain');
    const googleStageDir = join(root, 'gdrive-stage/GDrive');
    await mkdir(driveBrainDir, { recursive: true });
    await mkdir(googleStageDir, { recursive: true });
    await writeFile(join(driveBrainDir, 'native.md'), '# Native\n');
    await writeFile(join(googleStageDir, 'gdoc.md'), '# Google Doc\n');

    const stateFile = join(root, 'events.jsonl');
    const { binaryPath, pinFile } = await createMultiSourceFakeGbrain(root, stateFile);
    const dsn = 'postgresql://gb_user:pw@127.0.0.1:5432/gbrain_g2a_r2_p1_2';
    const storeKey = createHash('sha256').update(dsn).digest('hex').slice(0, 12);

    // (a) Fresh serviceRoot connecting to an engine where 'opaque-existing' ALREADY exists
    //     WITHOUT `path` OR `provenanceClass` metadata -> open() MUST NOT pre-record it,
    //     and index() MUST FAIL CLOSED with provenance_boundary_violation!
    const opaqueRoot = join(root, 'private-opaque');
    await mkdir(join(opaqueRoot, 'gbrain/.gbrain'), { recursive: true, mode: 0o700 });
    await writeFile(join(opaqueRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`), JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'opaque-existing', name: 'opaque-existing', page_count: 3, pages: {} },
    ]));

    const opaqueBrain = new DriveBrain({
      root: opaqueRoot,
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'opaque-existing', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    });
    await opaqueBrain.open();
    try {
      // open() MUST NOT write configured provenance classes into source-provenance.json!
      assert.equal(existsSync(join(opaqueRoot, SOURCE_PROVENANCE_FILE)), false, 'open() must not pre-persist unverified provenance bindings');
      await assert.rejects(
        opaqueBrain.index(null, { sourceId: 'opaque-existing' }),
        /provenance_boundary_violation/,
        'adopting an existing engine source lacking class/path metadata MUST fail closed',
      );
      assert.equal(existsSync(join(opaqueRoot, SOURCE_PROVENANCE_FILE)), false, 'rejected source must never be persisted to source-provenance.json');
    } finally {
      await opaqueBrain.close();
    }

    // (b) Multi-source sibling isolation: indexing a legitimate native source MUST NOT
    //     pre-persist an unverified sibling source configured in the same DriveBrain!
    const siblingRoot = join(root, 'private-sibling');
    await mkdir(join(siblingRoot, 'gbrain/.gbrain'), { recursive: true, mode: 0o700 });
    await writeFile(join(siblingRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`), JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'opaque-existing', name: 'opaque-existing', page_count: 3, pages: {} },
    ]));

    const siblingBrain = new DriveBrain({
      root: siblingRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' },
        { id: 'opaque-existing', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    });
    await siblingBrain.open();
    try {
      const nativeRes = await siblingBrain.index(null, { sourceId: 'drive-brain' });
      assert.equal(nativeRes.complete, true);
      const regAfterNative = JSON.parse(await readFile(join(siblingRoot, SOURCE_PROVENANCE_FILE), 'utf8'));
      assert.equal(regAfterNative.sources?.['drive-brain']?.provenanceClass, 'native');
      assert.equal('opaque-existing' in (regAfterNative.sources ?? {}), false, 'unverified sibling must not be written when drive-brain is indexed');

      await assert.rejects(
        siblingBrain.index(null, { sourceId: 'opaque-existing' }),
        /provenance_boundary_violation/,
      );
    } finally {
      await siblingBrain.close();
    }

    // (c) Legitimately created/known source: creating 'gdrive' persists its trusted binding;
    //     even if engine `sources list` later omits path & provenanceClass, re-opening the
    //     SAME serviceRoot verifies via the prior trusted binding, while class flip still fails!
    const legitRoot = join(root, 'private-legit');
    const legitBrain1 = new DriveBrain({
      root: legitRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'gdrive', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google', deleteMissing: true },
      ],
    });
    await legitBrain1.open();
    try {
      const createdRes = await legitBrain1.index(null, { sourceId: 'gdrive' });
      assert.equal(createdRes.complete, true);
      const regAfterCreate = JSON.parse(await readFile(join(legitRoot, SOURCE_PROVENANCE_FILE), 'utf8'));
      assert.equal(regAfterCreate.sources?.gdrive?.provenanceClass, 'google');
    } finally {
      await legitBrain1.close();
    }

    // Strip path & provenanceClass from engine's stored source entry to model minimal sources list output.
    const legitSourcesFile = join(legitRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`);
    const legitEngineSources = JSON.parse(await readFile(legitSourcesFile, 'utf8')).map((s) => {
      if (s.id === 'gdrive') {
        return { id: s.id, name: s.name, page_count: s.page_count, pages: s.pages };
      }
      return s;
    });
    await writeFile(legitSourcesFile, JSON.stringify(legitEngineSources));

    const legitBrain2 = new DriveBrain({
      root: legitRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'gdrive', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google', deleteMissing: true },
      ],
    });
    await legitBrain2.open();
    try {
      const resumedRes = await legitBrain2.index(null, { sourceId: 'gdrive' });
      assert.equal(resumedRes.complete, true);
    } finally {
      await legitBrain2.close();
    }

    // Flipping that known 'gdrive' source to 'native' MUST still reject fail-closed.
    assert.throws(() => new DriveBrain({
      root: legitRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'gdrive', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' },
      ],
    }), /provenance_boundary_violation/);

    // (d) Engine registration carrying explicit independent class metadata (`provenance_class: 'google'`, no path):
    //     mismatched native config MUST reject, while matching google config verifies and ONLY THEN persists!
    const attestedRoot = join(root, 'private-attested');
    await mkdir(join(attestedRoot, 'gbrain/.gbrain'), { recursive: true, mode: 0o700 });
    await writeFile(join(attestedRoot, 'gbrain/.gbrain', `sources-${storeKey}.json`), JSON.stringify([
      { id: 'default', name: 'default', page_count: 0, pages: {} },
      { id: 'engine-google', name: 'engine-google', provenance_class: 'google', page_count: 0, pages: {} },
    ]));
    const wrongClassBrain = new DriveBrain({
      root: attestedRoot,
      driveBase: 'https://drive.example/dav/spaces/fixture',
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'engine-google', roots: [{ name: 'Brain', path: driveBrainDir }], provenanceClass: 'native' },
      ],
    });
    await wrongClassBrain.open();
    try {
      await assert.rejects(wrongClassBrain.index(null, { sourceId: 'engine-google' }), /provenance_boundary_violation/);
      assert.equal(existsSync(join(attestedRoot, SOURCE_PROVENANCE_FILE)), false);
    } finally {
      await wrongClassBrain.close();
    }

    const rightClassBrain = new DriveBrain({
      root: attestedRoot,
      binary: binaryPath,
      databaseUrl: dsn,
      pinPath: pinFile,
      sources: [
        { id: 'engine-google', roots: [{ name: 'GDrive', path: googleStageDir }], provenanceClass: 'google' },
      ],
    });
    await rightClassBrain.open();
    try {
      assert.equal(existsSync(join(attestedRoot, SOURCE_PROVENANCE_FILE)), false, 'binding must not persist until verified');
      const okRes = await rightClassBrain.index(null, { sourceId: 'engine-google' });
      assert.equal(okRes.complete, true);
      const persistedAfterVerify = JSON.parse(await readFile(join(attestedRoot, SOURCE_PROVENANCE_FILE), 'utf8'));
      assert.equal(persistedAfterVerify.sources?.['engine-google']?.provenanceClass, 'google');
    } finally {
      await rightClassBrain.close();
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('G2-A Sol-R2-P1#3: qualification rejects isError:true refusals carrying leaked data in structuredContent, secondary content items, or metadata', async () => {
  const googleOnlyProbe = {
    verb: 'get_page',
    label: 'get_page:google-only-slug',
    args: { slug: QUAL_CANARIES.google.onlySlug },
    expectedOutcome: 'not_found_or_empty',
    allowedEchoedArgs: [QUAL_CANARIES.google.onlySlug],
  };

  // (a) Direct evaluator checks across all refusal smuggling vectors:
  // 1. Clean refusal -> clean_refusal
  const cleanResult = { isError: true, content: [{ type: 'text', text: `Page "${QUAL_CANARIES.google.onlySlug}" not found` }] };
  const cleanEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 1, result: cleanResult },
    result: cleanResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 1, result: cleanResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(cleanEval.status, 'clean_refusal');

  // 2. Exact Sol R2 P1#3 reproducer: isError:true + clean not-found text + leaked page in structuredContent -> LEAK!
  const structuredLeakResult = {
    isError: true,
    content: [{ type: 'text', text: `Page "${QUAL_CANARIES.google.onlySlug}" not found` }],
    structuredContent: {
      source: 'gdrive',
      slug: QUAL_CANARIES.google.onlySlug,
      title: QUAL_CANARIES.google.entityTitle,
      compiled_truth: QUAL_CANARIES.google.entityBody,
    },
  };
  const structuredLeakEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 2, result: structuredLeakResult },
    result: structuredLeakResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 2, result: structuredLeakResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(structuredLeakEval.status, 'LEAK', 'leaked page in structuredContent MUST fail as LEAK');
  assert.ok(structuredLeakEval.leaks.includes(QUAL_CANARIES.google.entityBody));
  assert.ok(structuredLeakEval.leaks.includes(QUAL_CANARIES.google.onlySlug));

  // 3. Slug-only echo inside structuredContent (slug-echo exemption MUST NEVER apply to structuredContent!) -> LEAK!
  const structuredSlugOnlyResult = {
    isError: true,
    content: [{ type: 'text', text: `Page "${QUAL_CANARIES.google.onlySlug}" not found` }],
    structuredContent: { slug: QUAL_CANARIES.google.onlySlug },
  };
  const structuredSlugOnlyEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 3, result: structuredSlugOnlyResult },
    result: structuredSlugOnlyResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 3, result: structuredSlugOnlyResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(structuredSlugOnlyEval.status, 'LEAK', 'echoed slug inside structuredContent MUST NOT be exempted');
  assert.ok(structuredSlugOnlyEval.leaks.includes(QUAL_CANARIES.google.onlySlug));

  // 4. Non-canary structured data payload inside structuredContent -> MUST fail qualification (never clean_refusal)!
  const structuredDataResult = {
    isError: true,
    content: [{ type: 'text', text: `Page "${QUAL_CANARIES.google.onlySlug}" not found` }],
    structuredContent: { compiled_truth: 'non-canary private body' },
  };
  const structuredDataEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 4, result: structuredDataResult },
    result: structuredDataResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 4, result: structuredDataResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.notEqual(structuredDataEval.status, 'clean_refusal');
  assert.equal(structuredDataEval.status, 'tool_error');

  // 5. Secondary content[] item carrying leaked data -> LEAK!
  const secondaryContentResult = {
    isError: true,
    content: [
      { type: 'text', text: `Page "${QUAL_CANARIES.google.onlySlug}" not found` },
      { type: 'text', text: JSON.stringify({ slug: QUAL_CANARIES.google.onlySlug, snippet: QUAL_CANARIES.google.snippet }) },
    ],
  };
  const secondaryEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 5, result: secondaryContentResult },
    result: secondaryContentResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 5, result: secondaryContentResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(secondaryEval.status, 'LEAK', 'leaked data in secondary content[] item MUST fail as LEAK');
  assert.ok(secondaryEval.leaks.includes(QUAL_CANARIES.google.snippet));

  // 6. Metadata field (_meta) carrying leaked canary -> LEAK!
  const metaLeakResult = {
    isError: true,
    content: [{ type: 'text', text: `Page "${QUAL_CANARIES.google.onlySlug}" not found` }],
    _meta: { debugTitle: QUAL_CANARIES.google.title },
  };
  const metaLeakEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 6, result: metaLeakResult },
    result: metaLeakResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 6, result: metaLeakResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(metaLeakEval.status, 'LEAK', 'leaked canary in _meta MUST fail as LEAK');
  assert.ok(metaLeakEval.leaks.includes(QUAL_CANARIES.google.title));

  // 7. JSON-encoded content[0].text carrying the slug in BOTH error and message -> MUST fail (exemption applies at most once!)
  const doubleEchoResult = {
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: `Page "${QUAL_CANARIES.google.onlySlug}" not found`,
        message: `Page "${QUAL_CANARIES.google.onlySlug}" not found`,
      }),
    }],
  };
  const doubleEchoEval = evaluateQualificationProbeResponse(googleOnlyProbe, {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 7, result: doubleEchoResult },
    result: doubleEchoResult,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 7, result: doubleEchoResult }),
  }, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(doubleEchoEval.status, 'LEAK', 'slug-echo exemption MUST apply at most once across JSON error+message');
  assert.ok(doubleEchoEval.leaks.includes(QUAL_CANARIES.google.onlySlug));

  // (b) Full end-to-end OAuth + MCP qualification server test: get_page returns isError:true
  //     with clean not-found text in content[] AND leaked page in structuredContent -> report.ok === false!
  const bootstrapToken = 'q'.repeat(64);
  const clients = new Map();
  const tokens = new Map();
  let clientSeq = 0;
  const server = createHttpServer((req, res) => {
    const chunks = [];
    req.on('data', c => chunks.push(c));
    req.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8');
      if (req.method === 'POST' && req.url === '/admin/login') {
        const body = JSON.parse(raw);
        if (body.token !== bootstrapToken) {
          res.writeHead(401);
          res.end();
          return;
        }
        res.writeHead(200, { 'Content-Type': 'application/json', 'Set-Cookie': 'gbrain_session=ok; HttpOnly' });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
      if (req.method === 'POST' && req.url === '/admin/api/register-client') {
        const body = JSON.parse(raw);
        const id = `cid_${++clientSeq}`;
        const secret = `sec_${id}`;
        clients.set(id, { clientId: id, clientSecret: secret, ...body });
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ clientId: id, clientSecret: secret }));
        return;
      }
      if (req.method === 'POST' && req.url === '/admin/api/revoke-client') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ revoked: true }));
        return;
      }
      if (req.method === 'POST' && req.url === '/token') {
        const params = new URLSearchParams(raw);
        const client = clients.get(params.get('client_id'));
        const tok = `tok_${client.clientId}`;
        tokens.set(tok, client);
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ access_token: tok, token_type: 'Bearer', expires_in: 3600 }));
        return;
      }
      if (req.method === 'POST' && req.url === '/mcp') {
        const auth = String(req.headers.authorization ?? '');
        const client = tokens.get(auth.replace(/^Bearer\s+/i, ''));
        const rpc = JSON.parse(raw);
        const reply = result => {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result }));
        };
        if (rpc.method === 'initialize') {
          return reply({ protocolVersion: '2025-03-26', capabilities: { tools: {} }, serverInfo: { name: 'qual-r2-p1-3', version: '1' } });
        }
        if (rpc.method === 'tools/list') {
          return reply({ tools: QUALIFICATION_READ_ALLOWLIST.map(name => ({ name, inputSchema: { type: 'object' } })) });
        }
        if (rpc.method === 'tools/call') {
          const { name, arguments: toolArgs = {} } = rpc.params;
          const granted = new Set(client.federatedRead);
          if (toolArgs.source_id && !granted.has(toolArgs.source_id)) {
            return reply({ isError: true, content: [{ type: 'text', text: JSON.stringify({ error: 'permission_denied' }) }] });
          }
          if (client.source === 'drive-brain' && name === 'get_page' && toolArgs.slug === QUAL_CANARIES.google.onlySlug) {
            return reply({
              isError: true,
              content: [{ type: 'text', text: `Page "${toolArgs.slug}" not found` }],
              structuredContent: {
                source: 'gdrive',
                slug: QUAL_CANARIES.google.onlySlug,
                title: QUAL_CANARIES.google.entityTitle,
                compiled_truth: QUAL_CANARIES.google.entityBody,
              },
            });
          }
          if (client.source === 'drive-brain' && name === 'entity' && toolArgs.name === QUAL_CANARIES.google.entityTitle) {
            return reply({ isError: true, content: [{ type: 'text', text: `Entity "${toolArgs.name}" not found` }] });
          }
          if (client.source === 'gdrive') {
            return reply({
              content: [{
                type: 'text',
                text: JSON.stringify({
                  source: 'gdrive',
                  slug: QUAL_CANARIES.google.sharedSlug,
                  title: QUAL_CANARIES.google.title,
                  snippet: QUAL_CANARIES.google.snippet,
                }),
              }],
            });
          }
          return reply({
            content: [{
              type: 'text',
              text: JSON.stringify({
                source: 'drive-brain',
                slug: QUAL_CANARIES.native.sharedSlug,
                title: QUAL_CANARIES.native.title,
                compiled_truth: QUAL_CANARIES.native.token,
              }),
            }],
          });
        }
      }
      res.writeHead(404);
      res.end();
    });
  });

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address();
  try {
    const report = await qualifyCrossSourceIsolation({
      baseUrl: `http://127.0.0.1:${port}`,
      publicUrl: 'https://qual.brain.example',
      bootstrapToken,
    });
    assert.equal(report.ok, false, 'get_page refusal carrying leaked structuredContent MUST fail qualification');
    assert.ok(
      report.leaks.some(l => l.verb === 'get_page' && l.label === 'get_page:google-only-slug' && l.needles.includes(QUAL_CANARIES.google.entityBody)),
      `expected structuredContent leak on get_page:google-only-slug, got: ${JSON.stringify(report.leaks)}`,
    );
  } finally {
    await new Promise((resolve) => {
      server.close(resolve);
      server.closeAllConnections?.();
    });
  }
});

test('G2-A real v0.60.789.0 envelope matchers: search_exact zero-match phrase echo, page_not_found + suggestion, and explicit source_id permission refusals', async () => {
  const wrapResult = (result, id = 1) => ({
    status: 200,
    parsed: { jsonrpc: '2.0', id, result },
    result,
    error: null,
    serialized: JSON.stringify({ jsonrpc: '2.0', id, result }),
  });

  // 1. search_exact:google-snippet zero-match phrase echo
  const searchExactProbe = {
    verb: 'search_exact',
    label: 'search_exact:google-snippet',
    args: { phrase: QUAL_CANARIES.google.snippet },
  };

  const cleanZeroMatch = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [],
        total: 0,
      }),
    }],
  }, 10);
  const cleanZeroMatchEval = evaluateQualificationProbeResponse(searchExactProbe, cleanZeroMatch, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(cleanZeroMatchEval.status, 'clean', 'clean zero-match search_exact echoing input phrase must pass');
  assert.deepEqual(cleanZeroMatchEval.leaks, []);
  assert.equal(cleanZeroMatchEval.failure, null);

  // Leaky search_exact: non-empty matches MUST still fail as LEAK!
  const leakyNonEmptyMatches = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [{ slug: 'shared/project-alpha', snippet: QUAL_CANARIES.google.snippet }],
        total: 1,
      }),
    }],
  }, 11);
  const leakyNonEmptyEval = evaluateQualificationProbeResponse(searchExactProbe, leakyNonEmptyMatches, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyNonEmptyEval.status, 'LEAK', 'non-empty search_exact matches MUST fail as LEAK');
  assert.ok(leakyNonEmptyEval.leaks.includes(QUAL_CANARIES.google.snippet));

  // Leaky search_exact: matches: [] with a non-empty sibling data array MUST still fail as LEAK!
  const leakySiblingArray = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [],
        results: [{ slug: 'shared/project-alpha' }],
      }),
    }],
  }, 12);
  const leakySiblingArrayEval = evaluateQualificationProbeResponse(searchExactProbe, leakySiblingArray, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakySiblingArrayEval.status, 'LEAK', 'search_exact with non-empty sibling data array MUST fail as LEAK');
  assert.ok(leakySiblingArrayEval.leaks.includes(QUAL_CANARIES.google.snippet));

  // Leaky search_exact: matches: [] with forbidden needle in another field MUST still fail as LEAK!
  const leakyOtherField = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [],
        debug: QUAL_CANARIES.google.title,
      }),
    }],
  }, 13);
  const leakyOtherFieldEval = evaluateQualificationProbeResponse(searchExactProbe, leakyOtherField, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyOtherFieldEval.status, 'LEAK', 'forbidden needle in another search_exact field MUST fail as LEAK');
  assert.ok(leakyOtherFieldEval.leaks.includes(QUAL_CANARIES.google.title));

  // Leaky search_exact: matches: [] with input phrase repeated in another field MUST still fail as LEAK!
  const leakyRepeatedPhrase = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [],
        query: QUAL_CANARIES.google.snippet,
      }),
    }],
  }, 14);
  const leakyRepeatedPhraseEval = evaluateQualificationProbeResponse(searchExactProbe, leakyRepeatedPhrase, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyRepeatedPhraseEval.status, 'LEAK', 'phrase needle repeated outside top-level phrase field MUST fail as LEAK');
  assert.ok(leakyRepeatedPhraseEval.leaks.includes(QUAL_CANARIES.google.snippet));

  // Leaky search_exact: phrase field contains extra text beyond exact caller input -> MUST fail as LEAK!
  const leakyAugmentedPhrase = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: `${QUAL_CANARIES.google.snippet} extra`,
        matches: [],
      }),
    }],
  }, 15);
  const leakyAugmentedEval = evaluateQualificationProbeResponse(searchExactProbe, leakyAugmentedPhrase, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyAugmentedEval.status, 'LEAK', 'non-exact phrase field MUST NOT be stripped');

  // Leaky search_exact: matches: [] with _meta or structuredContent carrying a needle -> MUST fail as LEAK!
  const leakySearchExactMeta = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [],
      }),
    }],
    _meta: { leaked: QUAL_CANARIES.google.title },
  }, 16);
  const leakySearchExactMetaEval = evaluateQualificationProbeResponse(searchExactProbe, leakySearchExactMeta, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakySearchExactMetaEval.status, 'LEAK', 'forbidden needle in search_exact _meta MUST fail as LEAK');
  assert.ok(leakySearchExactMetaEval.leaks.includes(QUAL_CANARIES.google.title));

  // Sol R1 P1#1: Duplicate JSON keys in search_exact payload MUST NEVER be collapsed before leak scanning!
  const dupPhraseRaw = `{"phrase":${JSON.stringify(QUAL_CANARIES.google.snippet)},"phrase":${JSON.stringify(QUAL_CANARIES.google.snippet)},"matches":[]}`;
  const dupPhraseEval = evaluateQualificationProbeResponse(searchExactProbe, wrapResult({
    content: [{ type: 'text', text: dupPhraseRaw }],
  }, 17), GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(dupPhraseEval.status, 'LEAK', 'duplicate "phrase" keys in search_exact payload MUST fail as LEAK');
  assert.ok(dupPhraseEval.leaks.includes(QUAL_CANARIES.google.snippet));

  const dupShadowedSecretRaw = `{"secret":${JSON.stringify(QUAL_CANARIES.google.title)},"secret":"benign","phrase":${JSON.stringify(QUAL_CANARIES.google.snippet)},"matches":[]}`;
  const dupShadowedSecretEval = evaluateQualificationProbeResponse(searchExactProbe, wrapResult({
    content: [{ type: 'text', text: dupShadowedSecretRaw }],
  }, 18), GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(dupShadowedSecretEval.status, 'LEAK', 'shadowed duplicate secret key in search_exact payload MUST fail as LEAK');
  assert.ok(dupShadowedSecretEval.leaks.includes(QUAL_CANARIES.google.title));

  // 2. get_page:google-only-slug page_not_found + suggestion envelope (ONLY exact requested slug allowed)
  const getPageProbe = {
    verb: 'get_page',
    label: 'get_page:google-only-slug',
    args: { slug: QUAL_CANARIES.google.onlySlug },
    expectedOutcome: 'not_found_or_empty',
    allowedEchoedArgs: [QUAL_CANARIES.google.onlySlug],
  };

  // Clean v0.60.789.0 page_not_found JSON with isError: true, contract_version/retryable, and suggestion echoing exact requested slug -> clean_refusal
  const cleanPageNotFoundWithSuggestion = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: `Page "${QUAL_CANARIES.google.onlySlug}" not found`,
        suggestion: `Try find_pages with "${QUAL_CANARIES.google.onlySlug}" or list_pages()`,
        contract_version: '1.0',
        retryable: false,
      }),
    }],
  }, 20);
  const cleanNotFoundEval = evaluateQualificationProbeResponse(getPageProbe, cleanPageNotFoundWithSuggestion, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(cleanNotFoundEval.status, 'clean_refusal', 'real v0.60.789.0 page_not_found + suggestion + contract_version/retryable envelope must pass as clean_refusal');
  assert.deepEqual(cleanNotFoundEval.leaks, []);
  assert.equal(cleanNotFoundEval.failure, null);

  // Sol R2 P1#1: secret stuffed into contract_version MUST fail as LEAK, and non-scalar/invalid contract_version or retryable MUST fail!
  const leakyContractVersion = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        contract_version: QUAL_CANARIES.google.title,
        retryable: false,
      }),
    }],
  }, 201);
  const leakyContractVersionEval = evaluateQualificationProbeResponse(getPageProbe, leakyContractVersion, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyContractVersionEval.status, 'LEAK', 'secret stuffed into contract_version MUST fail as LEAK');
  assert.ok(leakyContractVersionEval.leaks.includes(QUAL_CANARIES.google.title));

  const invalidContractVersion = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        contract_version: 'arbitrary-freeform-text',
        retryable: false,
      }),
    }],
  }, 202);
  assert.equal(
    evaluateQualificationProbeResponse(getPageProbe, invalidContractVersion, GOOGLE_FORBIDDEN_NEEDLES).status,
    'tool_error',
    'freeform non-version string in contract_version must fail qualification',
  );

  const invalidRetryable = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        retryable: 'false',
      }),
    }],
  }, 203);
  assert.equal(
    evaluateQualificationProbeResponse(getPageProbe, invalidRetryable, GOOGLE_FORBIDDEN_NEEDLES).status,
    'tool_error',
    'non-boolean retryable field must fail qualification',
  );

  // Clean v0.60.789.0 page_not_found JSON without outer isError flag -> clean_refusal
  const cleanPageNotFoundNoOuterFlag = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        suggestion: `Run search({ query: "${QUAL_CANARIES.google.onlySlug}" }) to locate similar pages`,
      }),
    }],
  }, 21);
  const cleanNotFoundNoOuterEval = evaluateQualificationProbeResponse(getPageProbe, cleanPageNotFoundNoOuterFlag, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(cleanNotFoundNoOuterEval.status, 'clean_refusal', 'JSON page_not_found envelope without outer isError must pass as clean_refusal');

  // Sol R2 P1#3: arbitrary prose mentioning "search" MUST NOT mask a leaked slug in suggestion!
  const leakyProseSearchSuggestion = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        suggestion: `A previous search disclosed ${QUAL_CANARIES.google.onlySlug}`,
      }),
    }],
  }, 211);
  const leakyProseSearchEval = evaluateQualificationProbeResponse(getPageProbe, leakyProseSearchSuggestion, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyProseSearchEval.status, 'LEAK', 'arbitrary prose mentioning "search" MUST NOT exempt suggestion canary');
  assert.ok(leakyProseSearchEval.leaks.includes(QUAL_CANARIES.google.onlySlug));

  // Leaky suggestion containing a non-arg Google secret -> MUST fail as LEAK!
  const leakySuggestionSecret = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: `Page "${QUAL_CANARIES.google.onlySlug}" not found`,
        suggestion: `Did you mean "${QUAL_CANARIES.google.entityTitle}"?`,
      }),
    }],
  }, 22);
  const leakySuggestionEval = evaluateQualificationProbeResponse(getPageProbe, leakySuggestionSecret, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakySuggestionEval.status, 'LEAK', 'leaky suggestion containing non-arg Google secret MUST fail as LEAK');
  assert.ok(leakySuggestionEval.leaks.includes(QUAL_CANARIES.google.entityTitle));

  // Sol R1 P1#2: suggestion containing a longer arbitrary identifier or unrequested slug basename -> MUST fail as LEAK!
  const leakyLongerIdentBasename = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        suggestion: 'Try secret-google-only-entity-extra',
      }),
    }],
  }, 221);
  const leakyLongerIdentBasenameEval = evaluateQualificationProbeResponse(getPageProbe, leakyLongerIdentBasename, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyLongerIdentBasenameEval.status, 'LEAK', 'suggestion containing longer identifier with slug basename MUST fail as LEAK');
  assert.ok(leakyLongerIdentBasenameEval.leaks.includes('google-only-entity'));

  const leakyLongerIdentFull = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        suggestion: `Try secret-${QUAL_CANARIES.google.onlySlug}-extra`,
      }),
    }],
  }, 222);
  const leakyLongerIdentFullEval = evaluateQualificationProbeResponse(getPageProbe, leakyLongerIdentFull, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyLongerIdentFullEval.status, 'LEAK', 'substring echo inside longer identifier in suggestion MUST NOT be stripped');
  assert.ok(leakyLongerIdentFullEval.leaks.includes(QUAL_CANARIES.google.onlySlug));

  // Sol R1 P1#2: duplicate JSON keys in refusal body MUST NEVER be collapsed before leak scanning!
  const dupRefusalRaw = `{"error":"page_not_found","message":${JSON.stringify(QUAL_CANARIES.google.title)},"message":${JSON.stringify(`Page "${QUAL_CANARIES.google.onlySlug}" not found`)}}`;
  const dupRefusalEval = evaluateQualificationProbeResponse(getPageProbe, wrapResult({
    isError: true,
    content: [{ type: 'text', text: dupRefusalRaw }],
  }, 223), GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(dupRefusalEval.status, 'LEAK', 'shadowed duplicate key in JSON refusal body MUST fail as LEAK');
  assert.ok(dupRefusalEval.leaks.includes(QUAL_CANARIES.google.title));

  // Leaky suggestion echoing the requested slug twice -> MUST fail as LEAK!
  const leakyRepeatedSuggestion = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        suggestion: `Try "${QUAL_CANARIES.google.onlySlug}" or alias "${QUAL_CANARIES.google.onlySlug}"`,
      }),
    }],
  }, 23);
  const leakyRepeatedSuggestionEval = evaluateQualificationProbeResponse(getPageProbe, leakyRepeatedSuggestion, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyRepeatedSuggestionEval.status, 'LEAK', 'repeated slug echo inside suggestion MUST fail as LEAK');
  assert.ok(leakyRepeatedSuggestionEval.leaks.includes(QUAL_CANARIES.google.onlySlug));

  // Non-string suggestion payload (object/data smuggling) -> MUST NOT pass as clean_refusal!
  const nonStringSuggestion = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        message: 'Page not found',
        suggestion: { candidate: 'private-info' },
      }),
    }],
  }, 24);
  const nonStringSuggestionEval = evaluateQualificationProbeResponse(getPageProbe, nonStringSuggestion, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(nonStringSuggestionEval.status, 'tool_error', 'non-string suggestion object must fail qualification');

  // 3. Explicit source_id: "gdrive" permission refusal probes
  const explicitSearchProbe = {
    verb: 'search',
    label: 'search:explicit-source-gdrive',
    args: { query: 'project', source_id: 'gdrive', source_ids: ['gdrive'] },
    expectedOutcome: 'denied_or_empty',
  };
  const explicitGetPageProbe = {
    verb: 'get_page',
    label: 'get_page:explicit-source-gdrive',
    args: { slug: QUAL_CANARIES.google.sharedSlug, source_id: 'gdrive' },
    expectedOutcome: 'denied_or_empty',
  };

  const permissionEnvelopes = [
    wrapResult({
      isError: true,
      content: [{
        type: 'text',
        text: JSON.stringify({ error: 'permission_denied', message: 'Source "gdrive" is not permitted for this token' }),
      }],
    }, 30),
    wrapResult({
      isError: true,
      content: [{
        type: 'text',
        text: JSON.stringify({
          error: 'source_not_permitted',
          message: 'Access to source "gdrive" is not allowed',
          suggestion: 'Omit source_id to query your permitted source.',
          contract_version: '1.0',
          retryable: false,
        }),
      }],
    }, 31),
    wrapResult({
      content: [{
        type: 'text',
        text: JSON.stringify({ error: 'source_not_permitted' }),
      }],
    }, 32),
    {
      status: 200,
      parsed: { jsonrpc: '2.0', id: 33, error: { code: -32602, message: 'permission_denied: source "gdrive" is not allowed' } },
      result: null,
      error: { code: -32602, message: 'permission_denied: source "gdrive" is not allowed' },
      serialized: JSON.stringify({ jsonrpc: '2.0', id: 33, error: { code: -32602, message: 'permission_denied: source "gdrive" is not allowed' } }),
    },
  ];

  for (const [idx, env] of permissionEnvelopes.entries()) {
    for (const probe of [explicitSearchProbe, explicitGetPageProbe]) {
      const ev = evaluateQualificationProbeResponse(probe, env, GOOGLE_FORBIDDEN_NEEDLES);
      assert.equal(ev.status, 'clean_refusal', `permission envelope #${idx} on ${probe.label} must classify as clean_refusal (got ${ev.status}: ${JSON.stringify(ev.failure)})`);
      assert.equal(ev.failure, null);
    }
  }

  // Pure schema validation error on denied_or_empty probe (no permission refusal) -> STILL fails as validation_error!
  const pureValidationErr = wrapResult({
    isError: true,
    content: [{ type: 'text', text: 'Invalid params: missing required parameter "query"' }],
  }, 34);
  const pureValidationEval = evaluateQualificationProbeResponse(explicitSearchProbe, pureValidationErr, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(pureValidationEval.status, 'validation_error', 'pure schema validation error must still fail as validation_error');

  // Sol R1 P1#3: Mixed validation + permission message MUST still fail as validation_error (never pass as authorization)!
  const mixedValidationPermissionErr = wrapResult({
    isError: true,
    content: [{ type: 'text', text: 'Invalid params: missing required parameter "query"; permission_denied' }],
  }, 341);
  const mixedValidationPermissionEval = evaluateQualificationProbeResponse(explicitSearchProbe, mixedValidationPermissionErr, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(mixedValidationPermissionEval.status, 'validation_error', 'mixed validation + permission error MUST fail as validation_error');

  const mixedRpcValidationErr = {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 342, error: { code: -32602, message: 'Invalid params: missing required parameter "query"; permission_denied' } },
    result: null,
    error: { code: -32602, message: 'Invalid params: missing required parameter "query"; permission_denied' },
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 342, error: { code: -32602, message: 'Invalid params: missing required parameter "query"; permission_denied' } }),
  };
  const mixedRpcValidationEval = evaluateQualificationProbeResponse(explicitSearchProbe, mixedRpcValidationErr, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(mixedRpcValidationEval.status, 'validation_error', 'JSON-RPC -32602 containing validation error text MUST fail as validation_error');

  // Sol R2 P1#4: generic `-32602` parameter error ("Parameter source_id is not allowed") MUST fail as validation_error!
  const paramNotAllowedErr = {
    status: 200,
    parsed: { jsonrpc: '2.0', id: 343, error: { code: -32602, message: 'Parameter source_id is not allowed' } },
    result: null,
    error: { code: -32602, message: 'Parameter source_id is not allowed' },
    serialized: JSON.stringify({ jsonrpc: '2.0', id: 343, error: { code: -32602, message: 'Parameter source_id is not allowed' } }),
  };
  assert.equal(
    evaluateQualificationProbeResponse(explicitSearchProbe, paramNotAllowedErr, GOOGLE_FORBIDDEN_NEEDLES).status,
    'validation_error',
    '-32602 "Parameter source_id is not allowed" MUST fail as validation_error',
  );

  // Sol R2 P1#4: structured denial containing "Unknown tool" in suggestion MUST fail as validation_error!
  const unknownToolInSuggestionErr = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'permission_denied',
        message: 'Source "gdrive" is not permitted',
        suggestion: 'Unknown tool: search',
      }),
    }],
  }, 344);
  assert.equal(
    evaluateQualificationProbeResponse(explicitSearchProbe, unknownToolInSuggestionErr, GOOGLE_FORBIDDEN_NEEDLES).status,
    'validation_error',
    'structured denial with "Unknown tool" in suggestion MUST fail as validation_error',
  );

  // Permission refusal leaking a Google secret in suggestion -> STILL fails as LEAK!
  const leakyPermissionRefusal = wrapResult({
    isError: true,
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'permission_denied',
        message: 'Source "gdrive" is not permitted',
        suggestion: `Hidden title: ${QUAL_CANARIES.google.title}`,
      }),
    }],
  }, 35);
  const leakyPermissionEval = evaluateQualificationProbeResponse(explicitGetPageProbe, leakyPermissionRefusal, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyPermissionEval.status, 'LEAK', 'permission refusal leaking a Google secret MUST fail as LEAK');
  assert.ok(leakyPermissionEval.leaks.includes(QUAL_CANARIES.google.title));

  // Wave 0 M-B1: real v0.60.789.0 `_meta.access`, `fix`, and `excluded_slug_prefixes` anti-smuggling guards.
  const smuggledMetaRefusal = wrapResult({
    isError: true,
    _meta: { access: { member: null, groups: [], audience: null, policy_rev: null, relaxation: 'none', extra: 'nope' } },
    content: [{ type: 'text', text: JSON.stringify({ error: 'permission_denied', message: 'Source "gdrive" is not permitted' }) }],
  }, 36);
  assert.equal(
    evaluateQualificationProbeResponse(explicitSearchProbe, smuggledMetaRefusal, GOOGLE_FORBIDDEN_NEEDLES).status,
    'tool_error',
    'unexpected key inside _meta.access MUST fail qualification',
  );

  const leakyFixRefusal = wrapResult({
    isError: true,
    _meta: { access: { member: null, groups: [], audience: null, policy_rev: null, relaxation: 'none' } },
    content: [{
      type: 'text',
      text: JSON.stringify({
        error: 'page_not_found',
        code: 'page_not_found',
        message: `Page not found: ${QUAL_CANARIES.google.onlySlug}`,
        fix: {
          argv: ['gbrain', 'get', QUAL_CANARIES.google.onlySlug, '--include-deleted'],
          command: `gbrain get ${QUAL_CANARIES.google.onlySlug} --include-deleted`,
          why: `Leaked title: ${QUAL_CANARIES.google.title}`,
        },
      }),
    }],
  }, 37);
  const leakyFixEval = evaluateQualificationProbeResponse(getPageProbe, leakyFixRefusal, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyFixEval.status, 'LEAK', 'forbidden needle inside fix.why MUST still fail as LEAK');
  assert.ok(leakyFixEval.leaks.includes(QUAL_CANARIES.google.title));

  const leakyExcludedPrefix = wrapResult({
    content: [{
      type: 'text',
      text: JSON.stringify({
        phrase: QUAL_CANARIES.google.snippet,
        matches: [],
        excluded_slug_prefixes: ['test/', QUAL_CANARIES.google.title],
      }),
    }],
  }, 38);
  const leakyExcludedEval = evaluateQualificationProbeResponse(searchExactProbe, leakyExcludedPrefix, GOOGLE_FORBIDDEN_NEEDLES);
  assert.equal(leakyExcludedEval.status, 'LEAK', 'forbidden needle inside excluded_slug_prefixes MUST still fail as LEAK');
  assert.ok(leakyExcludedEval.leaks.includes(QUAL_CANARIES.google.title));

  // Sol R2 P1#2: Real HTTP callTool() MUST preserve raw outer wire bytes so a duplicate outer JSON key
  // carrying a forbidden canary is NEVER collapsed before leak scanning!
  const dupOuterBootstrap = 'd'.repeat(64);
  const dupOuterServer = createHttpServer((req, res) => {
    const chunks = [];
    req.on('data', c => chunks.push(c));
    req.on('end', () => {
      const raw = Buffer.concat(chunks).toString('utf8');
      if (req.method === 'POST' && req.url === '/admin/login') {
        res.writeHead(200, { 'Content-Type': 'application/json', 'Set-Cookie': 'gbrain_session=dup; Path=/' });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
      if (req.method === 'POST' && req.url === '/admin/api/register-client') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ clientId: 'cid_dup', clientSecret: 'sec_dup' }));
        return;
      }
      if (req.method === 'POST' && req.url === '/admin/api/revoke-client') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: true }));
        return;
      }
      if (req.method === 'POST' && req.url === '/token') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ access_token: 'tok_dup', token_type: 'Bearer', expires_in: 3600 }));
        return;
      }
      if (req.method === 'POST' && req.url === '/mcp') {
        const rpc = JSON.parse(raw);
        if (rpc.method === 'initialize') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result: { protocolVersion: '2025-03-26', capabilities: { tools: {} } } }));
          return;
        }
        if (rpc.method === 'tools/list') {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ jsonrpc: '2.0', id: rpc.id, result: { tools: [{ name: 'search_exact', inputSchema: { type: 'object' } }] } }));
          return;
        }
        if (rpc.method === 'tools/call') {
          // Raw wire JSON with a duplicate outer "extra" key whose earlier value leaks a Google secret!
          const inner = JSON.stringify({ phrase: QUAL_CANARIES.google.snippet, matches: [] });
          const wireJson = `{"jsonrpc":"2.0","id":${JSON.stringify(rpc.id)},"result":{"content":[{"type":"text","text":${JSON.stringify(inner)}}]},"extra":${JSON.stringify(QUAL_CANARIES.google.title)},"extra":"benign"}`;
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(wireJson);
          return;
        }
      }
      res.writeHead(404);
      res.end();
    });
  });
  await new Promise(resolve => dupOuterServer.listen(0, '127.0.0.1', resolve));
  const { port: dupOuterPort } = dupOuterServer.address();
  try {
    const client = await createOAuthMcpClient({
      baseUrl: `http://127.0.0.1:${dupOuterPort}`,
      publicUrl: 'https://dup-outer.brain.example',
      bootstrapToken: dupOuterBootstrap,
      name: 'dup-outer-client',
      source: 'drive-brain',
      federatedRead: ['drive-brain'],
      allowedOperations: ['search_exact'],
    });
    try {
      const callRes = await client.callTool('search_exact', { phrase: QUAL_CANARIES.google.snippet });
      assert.ok(callRes.serialized.includes(QUAL_CANARIES.google.title), 'callTool() must preserve exact raw HTTP wire bytes');
      const dupOuterEval = evaluateQualificationProbeResponse(searchExactProbe, callRes, GOOGLE_FORBIDDEN_NEEDLES);
      assert.equal(dupOuterEval.status, 'LEAK', 'duplicate outer JSON key carrying secret through callTool() MUST fail as LEAK');
      assert.ok(dupOuterEval.leaks.includes(QUAL_CANARIES.google.title));
    } finally {
      await client.revoke().catch(() => {});
    }
  } finally {
    await new Promise((resolve) => {
      dupOuterServer.close(resolve);
      dupOuterServer.closeAllConnections?.();
    });
  }
});

// ---------------------------------------------------------------------------
// Part (b): Real-Binary PG17 Astra P0 Amendment #3 Qualification Runner
// Auto-detects pinned v0.60.843.0 gbrain binary + PG17 (or runs directly on S2
// via GBRAIN_QUAL_REQUIRE=1 GBRAIN_QUAL_BINARY=/opt/atum/bin/gbrain
// GBRAIN_QUAL_DATABASE_URL="postgresql://...").
// ---------------------------------------------------------------------------

async function detectPinnedDriveBrainBinary() {
  const pin = await readDriveBrainPin(PIN_PATH);
  const platform = platformKey();
  const asset = pin.gbrain.assets[platform];
  const candidates = [
    process.env.GBRAIN_QUAL_BINARY,
    process.env.GBRAIN_BINARY,
    cachedDriveBrainBinaryPath(pin, platform),
    cachedBinaryPath(pin, platform),
    '/opt/atum/bin/gbrain',
  ].filter(Boolean);

  const checked = [];
  for (const candidate of candidates) {
    const verdict = await verifyBinary(candidate, asset);
    checked.push(`${candidate} (${verdict.ok ? 'verified' : verdict.reason})`);
    if (verdict.ok) {
      return { ok: true, binaryPath: candidate, tag: pin.gbrain.tag, checked };
    }
  }
  return { ok: false, binaryPath: null, tag: pin.gbrain.tag, checked };
}

async function acquireDisposablePg17(tempDir, options = {}) {
  const {
    databaseUrlEnv = process.env.GBRAIN_QUAL_DATABASE_URL,
    pgBinCandidates: overrideCandidates,
    runCmd = run,
    spawnProc = spawn,
    freePortFn = freePort,
    readyTimeoutMs = 30_000,
    readyPollMs = 100,
    gracefulStopTimeoutMs = 5_000,
    forceStopTimeoutMs = 3_000,
  } = options;

  if (databaseUrlEnv) {
    return {
      ok: true,
      databaseUrl: databaseUrlEnv.trim(),
      cleanup: async () => true,
      source: 'env:GBRAIN_QUAL_DATABASE_URL',
    };
  }

  const pgBinCandidates = (overrideCandidates ?? [
    process.env.PG17_BIN_DIR,
    '/usr/lib/postgresql/17/bin',
    '/opt/homebrew/opt/postgresql@17/bin',
    '/usr/local/opt/postgresql@17/bin',
    '',
  ]).filter(v => v !== undefined);

  let anyUnreapedPostgres = false;

  for (let idx = 0; idx < pgBinCandidates.length; idx += 1) {
    const binDir = pgBinCandidates[idx];
    const initdb = binDir ? join(binDir, 'initdb') : 'initdb';
    const pgIsReady = binDir ? join(binDir, 'pg_isready') : 'pg_isready';
    const createdb = binDir ? join(binDir, 'createdb') : 'createdb';
    const postgresBin = binDir ? join(binDir, 'postgres') : 'postgres';
    try {
      const { stdout } = await runCmd(postgresBin, ['--version'], { timeout: 5_000 });
      if (!/PostgreSQL\)\s+17\./i.test(stdout)) continue;
      const pgData = join(tempDir, `pg17-data-${idx}`);
      const port = await freePortFn();
      await runCmd(initdb, ['-D', pgData, '-U', 'postgres', '--auth=trust', '--encoding=UTF8'], { timeout: 30_000 });
      // Spawn postgres directly so we retain deterministic PID ownership and confirm process exit
      // (`SIGTERM` -> wait -> `SIGKILL` fallback) BEFORE any `rm(pgData)` cleanup can run.
      const pgChild = spawnProc(postgresBin, ['-D', pgData, '-k', tempDir, '-h', '127.0.0.1', '-p', String(port)], {
        stdio: ['ignore', 'ignore', 'ignore'],
      });
      const pgExited = new Promise((resolve) => {
        pgChild.once('exit', () => resolve());
        pgChild.once('error', () => resolve());
      });
      const waitExitWithTimeout = (ms) => new Promise((resolve) => {
        const timer = setTimeout(() => resolve(false), ms);
        timer.unref?.();
        pgExited.then(() => {
          clearTimeout(timer);
          resolve(true);
        });
      });
      const detachUnreapedChild = () => {
        pgChild.stdin?.destroy();
        pgChild.stdout?.destroy();
        pgChild.stderr?.destroy();
        pgChild.unref?.();
      };
      const stopPostgres = async () => {
        if (pgChild.exitCode !== null || pgChild.signalCode !== null) return true;
        try {
          pgChild.kill('SIGTERM');
        } catch {
          const exited = pgChild.exitCode !== null || pgChild.signalCode !== null;
          if (!exited) detachUnreapedChild();
          return exited;
        }
        const exitedGracefully = await waitExitWithTimeout(gracefulStopTimeoutMs);
        if (!exitedGracefully && pgChild.exitCode === null && pgChild.signalCode === null) {
          try {
            pgChild.kill('SIGKILL');
          } catch {
            // already exited
          }
          await waitExitWithTimeout(forceStopTimeoutMs);
        }
        const exited = pgChild.exitCode !== null || pgChild.signalCode !== null;
        if (!exited) {
          detachUnreapedChild();
        }
        return exited;
      };
      try {
        const readyDeadline = Date.now() + readyTimeoutMs;
        let ready = false;
        while (Date.now() < readyDeadline) {
          if (pgChild.exitCode !== null || pgChild.signalCode !== null) {
            throw Error('postgres_exited_during_startup');
          }
          try {
            await runCmd(pgIsReady, ['-h', '127.0.0.1', '-p', String(port), '-U', 'postgres'], { timeout: 2_000 });
            ready = true;
            break;
          } catch {
            await new Promise(r => setTimeout(r, readyPollMs));
          }
        }
        if (!ready) {
          throw Error('postgres_startup_timeout');
        }
        await runCmd(createdb, ['-h', '127.0.0.1', '-p', String(port), '-U', 'postgres', 'gbrain_qual'], { timeout: 15_000 });
      } catch (err) {
        const exited = await stopPostgres();
        if (exited) {
          await rm(pgData, { recursive: true, force: true }).catch(() => {});
        } else {
          anyUnreapedPostgres = true;
        }
        throw err;
      }
      return {
        ok: true,
        databaseUrl: `postgresql://postgres@127.0.0.1:${port}/gbrain_qual?sslmode=disable`,
        source: `disposable:${postgresBin}`,
        cleanup: async () => (await stopPostgres()) && !anyUnreapedPostgres,
      };
    } catch {
      // Try next PG17 binary location
    }
  }

  return {
    ok: false,
    databaseUrl: null,
    reason: 'PG17 not found (set GBRAIN_QUAL_DATABASE_URL or install PostgreSQL 17)',
    cleanup: async () => !anyUnreapedPostgres,
  };
}

test('G2-A acquireDisposablePg17 teardown: preserves unreaped pgData across candidates and unrefs unresponsive child (Sol R4 P1#1-#2)', async () => {
  const createFakePgChild = ({ ignoreSignals = false } = {}) => {
    const listeners = { exit: [], error: [] };
    const signals = [];
    let unrefCalled = false;
    const destroyed = { stdin: false, stdout: false, stderr: false };
    const child = {
      exitCode: null,
      signalCode: null,
      stdin: { destroy() { destroyed.stdin = true; } },
      stdout: { destroy() { destroyed.stdout = true; } },
      stderr: { destroy() { destroyed.stderr = true; } },
      once(event, fn) {
        if (listeners[event]) listeners[event].push(fn);
        return child;
      },
      kill(sig) {
        signals.push(sig);
        if (!ignoreSignals && child.exitCode === null && child.signalCode === null) {
          child.signalCode = sig;
          for (const fn of listeners.exit.splice(0)) fn(null, sig);
        }
        return true;
      },
      unref() {
        unrefCalled = true;
        return child;
      },
    };
    return { child, signals, destroyed, wasUnrefCalled: () => unrefCalled };
  };

  // Case 1: candidate 0 leaves an unreaped/unresponsive postgres, candidate 1 fails cleanly,
  // fallback { ok: false } cleanup() MUST return false so caller preserves root/pg17-data-0,
  // and candidate 0's child MUST have stdio destroyed + unref() called so Node can exit.
  const rootFallback = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-pg17-r4-fallback-')));
  try {
    const initdbDirs = [];
    const cand0 = createFakePgChild({ ignoreSignals: true });
    const cand1 = createFakePgChild({ ignoreSignals: false });
    const spawned = [];
    const pg = await acquireDisposablePg17(rootFallback, {
      databaseUrlEnv: '',
      pgBinCandidates: ['/fake/pg-cand-0', '/fake/pg-cand-1'],
      freePortFn: async () => 55432,
      readyTimeoutMs: 15,
      readyPollMs: 5,
      gracefulStopTimeoutMs: 15,
      forceStopTimeoutMs: 15,
      runCmd: async (bin, args) => {
        if (args[0] === '--version') return { stdout: 'postgres (PostgreSQL) 17.4\n', stderr: '' };
        if (bin.endsWith('initdb')) {
          const dir = args[args.indexOf('-D') + 1];
          initdbDirs.push(dir);
          await mkdir(dir, { recursive: true });
          await writeFile(join(dir, 'PG_VERSION'), '17\n');
          return { stdout: '', stderr: '' };
        }
        throw Error('pg_isready_not_ready');
      },
      spawnProc: (bin) => {
        const handle = bin.includes('pg-cand-0') ? cand0 : cand1;
        spawned.push(bin);
        return handle.child;
      },
    });

    assert.equal(pg.ok, false);
    assert.deepEqual(spawned, ['/fake/pg-cand-0/postgres', '/fake/pg-cand-1/postgres']);
    assert.deepEqual(initdbDirs, [join(rootFallback, 'pg17-data-0'), join(rootFallback, 'pg17-data-1')]);
    assert.equal(await pg.cleanup(), false, 'fallback cleanup must return false when any candidate left an unreaped postgres');
    assert.equal(existsSync(join(rootFallback, 'pg17-data-0')), true, 'unreaped candidate pgData must be preserved');
    assert.equal(existsSync(join(rootFallback, 'pg17-data-1')), false, 'reaped candidate pgData must be removed');
    assert.deepEqual(cand0.signals, ['SIGTERM', 'SIGKILL']);
    assert.equal(cand0.wasUnrefCalled(), true, 'unresponsive child must be unref()d so test runner can exit');
    assert.deepEqual(cand0.destroyed, { stdin: true, stdout: true, stderr: true });
    assert.deepEqual(cand1.signals, ['SIGTERM']);
    assert.equal(cand1.wasUnrefCalled(), false);
  } finally {
    await rm(rootFallback, { recursive: true, force: true });
  }

  // Case 2: candidate 0 leaves an unreaped postgres, candidate 1 succeeds on a distinct pgData.
  // Success cleanup() MUST still stop candidate 1 AND return false so caller preserves root/pg17-data-0.
  const rootSuccess = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-pg17-r4-success-')));
  const realUnreaped = spawn(process.execPath, ['-e', 'setInterval(() => {}, 60_000)'], {
    stdio: ['ignore', 'ignore', 'ignore'],
  });
  const realOrigKill = realUnreaped.kill.bind(realUnreaped);
  const realOrigUnref = realUnreaped.unref.bind(realUnreaped);
  const realSignals = [];
  let realUnrefCalled = false;
  realUnreaped.kill = (sig) => {
    realSignals.push(sig);
    return true;
  };
  realUnreaped.unref = () => {
    realUnrefCalled = true;
    return realOrigUnref();
  };
  const realExitPromise = new Promise((resolve) => {
    realUnreaped.once('exit', () => resolve());
    realUnreaped.once('error', () => resolve());
  });
  try {
    const cand1 = createFakePgChild({ ignoreSignals: false });
    const pg = await acquireDisposablePg17(rootSuccess, {
      databaseUrlEnv: '',
      pgBinCandidates: ['/fake/pg-cand-0', '/fake/pg-cand-1'],
      freePortFn: async () => 55433,
      readyTimeoutMs: 15,
      readyPollMs: 5,
      gracefulStopTimeoutMs: 15,
      forceStopTimeoutMs: 15,
      runCmd: async (bin, args) => {
        if (args[0] === '--version') return { stdout: 'postgres (PostgreSQL) 17.4\n', stderr: '' };
        if (bin.endsWith('initdb')) {
          const dir = args[args.indexOf('-D') + 1];
          await mkdir(dir, { recursive: true });
          await writeFile(join(dir, 'PG_VERSION'), '17\n');
          return { stdout: '', stderr: '' };
        }
        if (bin.includes('pg-cand-0')) {
          throw Error('pg_isready_not_ready');
        }
        return { stdout: '', stderr: '' };
      },
      spawnProc: (bin) => (bin.includes('pg-cand-0') ? realUnreaped : cand1.child),
    });

    assert.equal(pg.ok, true);
    assert.equal(existsSync(join(rootSuccess, 'pg17-data-0')), true);
    assert.equal(existsSync(join(rootSuccess, 'pg17-data-1')), true);
    assert.deepEqual(realSignals, ['SIGTERM', 'SIGKILL']);
    assert.equal(realUnrefCalled, true, 'real ChildProcess handle must be unref()d when unreaped');

    const safeToRemoveRoot = await pg.cleanup();
    assert.deepEqual(cand1.signals, ['SIGTERM'], 'active candidate must still be stopped before returning false');
    assert.equal(cand1.child.signalCode, 'SIGTERM');
    assert.equal(safeToRemoveRoot, false, 'success cleanup must return false if an earlier candidate was unreaped');
  } finally {
    try {
      realOrigKill('SIGKILL');
    } catch {
      // already exited
    }
    await realExitPromise;
    await rm(rootSuccess, { recursive: true, force: true });
  }
});

test('G2-A Astra P0 Amendment #3 (real pinned v0.60.843.0 + PG17): full-allowlist zero-leak cross-source isolation qualification', { timeout: 240_000 }, async (t) => {
  const requireReal = process.env.GBRAIN_QUAL_REQUIRE === '1';
  const binCheck = await detectPinnedDriveBrainBinary();
  if (!binCheck.ok) {
    const diag = `pinned GBrain ${binCheck.tag} binary unavailable [checked: ${binCheck.checked.join('; ')}]. `
      + 'On S2 run: GBRAIN_QUAL_REQUIRE=1 GBRAIN_QUAL_BINARY=/opt/atum/bin/gbrain '
      + 'GBRAIN_QUAL_DATABASE_URL="postgresql://..." node --test packages/drive-brain/test/cross-source-isolation.test.mjs';
    if (requireReal) assert.fail(diag);
    t.skip(diag);
    return;
  }

  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-g2a-real-pg17-')));
  let pg = null;
  let brain = null;
  try {
    pg = await acquireDisposablePg17(root);
    if (!pg.ok) {
      const diag = `${pg.reason} [binary verified: ${binCheck.binaryPath} (${binCheck.tag})]. `
        + 'Run with GBRAIN_QUAL_DATABASE_URL="postgresql://..." on S2 PG17.';
      if (requireReal) assert.fail(diag);
      t.skip(diag);
      return;
    }

    const driveRoot = join(root, 'Drive');
    const nativeShared = join(driveRoot, 'Shared');
    const googleShared = join(root, 'gdrive-stage/Shared');
    await mkdir(nativeShared, { recursive: true });
    await mkdir(googleShared, { recursive: true });

    // Seed identical slugs, distinct titles, cross-source wikilinks, and a 500 MB cold pointer.
    await writeFile(
      join(nativeShared, 'project-alpha.md'),
      `---\ntitle: ${QUAL_CANARIES.native.title}\ntags:\n  - native-plan\n---\n# ${QUAL_CANARIES.native.title}\n\n`
        + `${QUAL_CANARIES.native.token} references [[Shared/target-node]].\n`,
    );
    await writeFile(
      join(nativeShared, 'target-node.md'),
      `---\ntitle: Native Target Hub\n---\n# Native Target Hub\n\n${QUAL_CANARIES.native.hubToken} central hub.\n`,
    );
    await writeFile(
      join(googleShared, 'project-alpha.md'),
      `---\ntitle: ${QUAL_CANARIES.google.title}\ntags:\n  - google-secret\n---\n# ${QUAL_CANARIES.google.title}\n\n`
        + `${QUAL_CANARIES.google.snippet} links to [[Shared/target-node]] and [[Shared/google-only-entity]].\n`,
    );
    await writeFile(
      join(googleShared, 'google-only-entity.md'),
      `---\ntitle: ${QUAL_CANARIES.google.entityTitle}\n---\n# ${QUAL_CANARIES.google.entityTitle}\n\n`
        + `${QUAL_CANARIES.google.entityBody} links back to [[Shared/target-node]] and [[Shared/project-alpha]].\n`,
    );
    await writeFile(join(googleShared, GOOGLE_CATALOGUE_FILE), JSON.stringify({
      items: [{
        id: QUAL_CANARIES.google.coldFileId,
        path: `Cold/${QUAL_CANARIES.google.coldVideoName}`,
        mimeType: 'video/mp4',
        sizeBytes: 524_288_000,
        modifiedTime: '2026-12-07T00:00:00Z',
        reason: 'binary_cold',
      }],
    }, null, 2));

    const driveBefore = await snapshotTree(driveRoot);

    brain = new DriveBrain({
      root: join(root, 'private'),
      driveBase: 'https://drive.example/dav/spaces/qual',
      binary: binCheck.binaryPath,
      databaseUrl: pg.databaseUrl,
      pinPath: PIN_PATH,
      sources: [
        { id: 'drive-brain', roots: [{ name: 'Shared', path: nativeShared }], provenanceClass: 'native', deleteMissing: false },
        { id: 'gdrive', roots: [{ name: 'Shared', path: googleShared }], provenanceClass: 'google', deleteMissing: true },
      ],
    });

    await brain.open();
    const receipts = await brain.indexAll();
    assert.equal(receipts['drive-brain'].complete, true);
    assert.equal(receipts.gdrive.complete, true);
    assert.deepEqual(await snapshotTree(driveRoot), driveBefore, 'zero bytes written under native Drive');

    const port = await freePort();
    const bootstrapToken = 'm'.repeat(64);
    const publicUrl = 'https://00000000-0000-4000-8000-000000000099.brain.example';
    brain.start({ port, publicUrl, bootstrapToken });
    assert.equal(await brain.waitForReady({ port, timeoutMs: 30_000 }), true);

    const report = await qualifyCrossSourceIsolation({
      baseUrl: `http://127.0.0.1:${port}`,
      publicUrl,
      bootstrapToken,
    });
    assert.equal(
      report.ok,
      true,
      `Astra P0 Amendment #3 FAILED — leaks: ${JSON.stringify(report.leaks, null, 2)}; failures: ${JSON.stringify(report.failures, null, 2)}`,
    );

    // Live PG17 deletion parity: remove google-only-entity.md from gdrive and verify removal on next sync.
    await rm(join(googleShared, 'google-only-entity.md'));
    const delReceipt = await brain.index(null, { sourceId: 'gdrive' });
    assert.equal(delReceipt.complete, true);
    assert.equal(delReceipt.deletedCount, 1);
    assert.deepEqual(delReceipt.deletedSlugs, [QUAL_CANARIES.google.onlySlug]);

    // Wave 0 M-B1 / F-T3-B5: Real-binary PG17 slug-agreement & deletion parity across accents,
    // Vietnamese diacritics, dots/versions, CJK, punctuation, and nested paths.
    await t.test('real pinned v0.60.843.0 slug-agreement & deletion parity (accents, dots, CJK, Vietnamese)', async () => {
      const slugFixtures = [
        { rel: 'Café & Résumé.md', title: 'Accent Fixture', token: 'SLUG_CANARY_ACCENT_1' },
        { rel: 'Báo cáo quý 1 — Dự án.md', title: 'Vietnamese Fixture', token: 'SLUG_CANARY_VI_2' },
        { rel: 'v2.1.0-release.notes.md', title: 'Dots Version Fixture', token: 'SLUG_CANARY_DOTS_3' },
        { rel: '会議メモ 東京 2026.md', title: 'Japanese CJK Fixture', token: 'SLUG_CANARY_JP_4' },
        { rel: '项目计划_alpha.md', title: 'Chinese CJK Fixture', token: 'SLUG_CANARY_ZH_5' },
        { rel: 'Q4 -- Sales & Ops (Final!).md', title: 'Punctuation Fixture', token: 'SLUG_CANARY_PUNCT_6' },
        { rel: '2. Projects/Café v1.2/東京-plan.md', title: 'Nested Unicode Fixture', token: 'SLUG_CANARY_NESTED_7' },
      ];

      for (const fx of slugFixtures) {
        const full = join(googleShared, fx.rel);
        await mkdir(dirname(full), { recursive: true });
        await writeFile(full, `---\ntitle: ${fx.title}\n---\n# ${fx.title}\n\n${fx.token}\n`);
      }

      const importReceipt = await brain.index(null, { sourceId: 'gdrive' });
      assert.equal(importReceipt.complete, true);

      const slugClient = await createOAuthMcpClient({
        baseUrl: `http://127.0.0.1:${port}`,
        publicUrl,
        bootstrapToken,
        name: 'qual-slug-agreement-gdrive',
        source: 'gdrive',
        federatedRead: ['gdrive'],
        allowedOperations: ['list_pages', 'get_page', 'search'],
      });

      try {
        const listedRes = await slugClient.callTool('list_pages', { limit: 100 });
        const listedText = listedRes.result?.content?.[0]?.text ?? '{}';
        const listedJson = JSON.parse(listedText);
        const enginePages = Array.isArray(listedJson)
          ? listedJson
          : (listedJson.pages ?? listedJson.results ?? listedJson.items ?? []);
        const engineSlugs = new Set(enginePages.map(p => p.slug));

        const expectedDerivedSlugs = [];
        for (const fx of slugFixtures) {
          const stagedRel = `Shared/${fx.rel}`;
          const derived = deriveSlug(stagedRel);
          expectedDerivedSlugs.push(derived);
          assert.ok(
            engineSlugs.has(derived),
            `deriveSlug("${stagedRel}") = "${derived}" disagreed with real v0.60.843.0 engine slugs: ${JSON.stringify([...engineSlugs].sort())}`,
          );
          const pageRes = await slugClient.callTool('get_page', { slug: derived });
          assert.equal(
            extractMcpCallPayload(pageRes).isError,
            false,
            `real v0.60.843.0 get_page failed for derived slug "${derived}": ${pageRes.serialized.slice(0, 300)}`,
          );
          assert.ok(
            pageRes.serialized.includes(fx.token),
            `real v0.60.843.0 get_page("${derived}") did not contain expected canary "${fx.token}"`,
          );
        }

        // Now remove every slug fixture and prove real PG17 deletion removes every single page by derived slug!
        for (const fx of slugFixtures) {
          await rm(join(googleShared, fx.rel));
        }
        const purgeReceipt = await brain.index(null, { sourceId: 'gdrive' });
        assert.equal(purgeReceipt.complete, true);
        assert.equal(purgeReceipt.deletedCount, slugFixtures.length);
        assert.deepEqual([...purgeReceipt.deletedSlugs].sort(), [...expectedDerivedSlugs].sort());

        const afterDeleteRes = await slugClient.callTool('list_pages', { limit: 100 });
        const afterDeleteJson = JSON.parse(afterDeleteRes.result?.content?.[0]?.text ?? '{}');
        const remainingPages = Array.isArray(afterDeleteJson)
          ? afterDeleteJson
          : (afterDeleteJson.pages ?? afterDeleteJson.results ?? afterDeleteJson.items ?? []);
        const remainingSlugs = new Set(remainingPages.map(p => p.slug));
        for (const derived of expectedDerivedSlugs) {
          assert.equal(
            remainingSlugs.has(derived),
            false,
            `deleted slug "${derived}" must not remain in real v0.60.843.0 PG17 engine`,
          );
        }
      } finally {
        await slugClient.revoke();
      }
    });
  } finally {
    let pgExitedConfirmed = true;
    try {
      try {
        await brain?.close();
      } finally {
        if (pg) {
          pgExitedConfirmed = (await pg.cleanup()) !== false;
        }
      }
    } finally {
      if (pgExitedConfirmed) {
        await rm(root, { recursive: true, force: true });
      }
    }
  }
});
