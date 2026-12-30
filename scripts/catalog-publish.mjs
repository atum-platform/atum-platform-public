#!/usr/bin/env node
/**
 * catalog-publish.mjs — the Atum Store publish path (plan decision 9).
 *
 * catalog/store/legacy/atum-store.json is the archived desktop Store document.
 * catalog: what is for sale, at what price, featured or not, listed or
 * delisted. Publishing this document is how catalog changes reach production;
 * running apps see them on their next catalog refresh, with no release.
 *
 * The script validates the document locally, computes the canonical document
 * hash, fetches the current publication head and live rows through the
 * service-only atum.store_catalog_publication_state() RPC, prints a
 * human-readable diff, and stops. --apply is the explicit opt-in that calls
 * atum.publish_store_catalog with the head as expected_publication_id, so two
 * publishers can never interleave.
 *
 * Environment (deployment environment only, never a client distribution):
 *   SUPABASE_URL (or NEXT_PUBLIC_SUPABASE_URL)  the configured Supabase URL
 *   SUPABASE_SERVICE_ROLE_KEY                   service credential (never printed)
 *
 * Usage:
 *   node scripts/catalog-publish.mjs [--file catalog/store/legacy/atum-store.json] [--dry-run]
 *   node scripts/catalog-publish.mjs --apply --reason "why this publish"
 * Dry run is the default; --dry-run and --apply are mutually exclusive and
 * together are refused. RPC calls send Accept-Profile/Content-Profile: atum —
 * the store RPCs live in the atum schema and 404 in public.
 * Options: --publisher NAME overrides the document's publisher field;
 *          --url URL is refused unless it equals the configured Supabase URL.
 */
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';

function fail(message) {
  console.error(`catalog-publish: ${message}`);
  process.exit(1);
}

const args = process.argv.slice(2);
function option(name) {
  const index = args.indexOf(name);
  if (index === -1) return null;
  const value = args[index + 1];
  if (!value || value.startsWith('--')) fail(`${name} needs a value`);
  return value;
}
const apply = args.includes('--apply');
const dryRun = args.includes('--dry-run');
// --dry-run --apply must never publish (review finding): the two flags are
// contradictory, so refuse rather than guess which one the operator meant.
if (apply && dryRun) fail('--dry-run and --apply are mutually exclusive; a dry run never publishes');
const file = option('--file') ?? 'catalog/store/legacy/atum-store.json';
const reason = option('--reason');
const publisherOverride = option('--publisher');

const configuredUrl = (process.env.SUPABASE_URL ?? process.env.NEXT_PUBLIC_SUPABASE_URL ?? '').replace(/\/+$/, '');
if (!configuredUrl) fail('SUPABASE_URL is not set; the publish target is always the configured Supabase URL');
const requestedUrl = (option('--url') ?? configuredUrl).replace(/\/+$/, '');
if (requestedUrl !== configuredUrl) {
  fail('refusing to run: --url is not the configured Supabase URL');
}
const serviceKey = process.env.SUPABASE_SERVICE_ROLE_KEY ?? '';
if (!serviceKey) fail('SUPABASE_SERVICE_ROLE_KEY is not set; publishing needs the service credential');

let document;
try {
  document = JSON.parse(readFileSync(file, 'utf8'));
} catch (error) {
  fail(`cannot read ${file}: ${error.message}`);
}
if (publisherOverride !== null) document = { ...document, publisher: publisherOverride };

// --- Local validation: mirrors publish_store_catalog's checks so authoring
// errors fail before any network call. The RPC remains the final authority. ---
const copyShape = (value, label) => {
  if (!value || typeof value !== 'object' || Array.isArray(value)) fail(`${label} must be a locale map`);
  if (typeof value.vi !== 'string' || !value.vi.trim()) fail(`${label} requires a non-blank vi string`);
  for (const [locale, entry] of Object.entries(value)) {
    // A locale is a two-letter language optionally followed by a four-letter
    // script subtag, all lowercase (the desktop's Traditional Chinese locale
    // id is zh-hant). Must match atum_private.valid_store_copy exactly.
    if (!/^[a-z]{2}(-[a-z]{4})?$/.test(locale))
      fail(`${label} locale "${locale}" is not a lowercase language or language-script tag`);
    if (typeof entry !== 'string' || entry.length > 2000) fail(`${label}.${locale} must be a string of at most 2000 characters`);
  }
};
const knownNeed = new Set(['internet', 'runs-scripts']);
const exactKeys = (value, keys, label) => {
  const actual = Object.keys(value).sort();
  const expected = [...keys].sort();
  if (actual.length !== expected.length || actual.some((key, i) => key !== expected[i]))
    fail(`${label} must carry exactly: ${expected.join(', ')}`);
};
function validateDocument(doc) {
  if (!doc || typeof doc !== 'object' || Array.isArray(doc)) fail('the document must be an object');
  exactKeys(doc, ['version', 'publisher', 'items', 'offers'], 'document');
  if (doc.version !== 1) fail('document version must be 1');
  if (typeof doc.publisher !== 'string' || !doc.publisher.trim() || doc.publisher.length > 128)
    fail('document publisher must be a non-blank string of at most 128 characters');
  if (!Array.isArray(doc.items) || !Array.isArray(doc.offers)) fail('items and offers must be arrays');
  const itemKeys = ['kind', 'id', 'title', 'summary', 'detail', 'glyph', 'accent', 'source',
    'featured', 'sort_order', 'state', 'hashes'];
  const seenItems = new Set();
  const seenHashes = new Set();
  const seenIdentifiers = new Set();
  for (const item of doc.items) {
    const label = `item ${item?.kind ?? '?'}/${item?.id ?? '?'}`;
    if (!item || typeof item !== 'object' || Array.isArray(item)) fail('each item must be an object');
    exactKeys(item, itemKeys, label);
    if (!['skill', 'pet', 'agent'].includes(item.kind)) fail(`${label} kind must be skill, pet or agent`);
    if (typeof item.id !== 'string' || !item.id.trim() || item.id.length > 128) fail(`${label} id is invalid`);
    if (seenItems.has(`${item.kind}/${item.id}`)) fail(`${label} appears twice in the document`);
    seenItems.add(`${item.kind}/${item.id}`);
    copyShape(item.title, `${label} title`);
    copyShape(item.summary, `${label} summary`);
    exactKeys(item.detail ?? {}, ['description', 'try_prompt', 'needs'], `${label} detail`);
    copyShape(item.detail.description, `${label} detail.description`);
    copyShape(item.detail.try_prompt, `${label} detail.try_prompt`);
    if (!Array.isArray(item.detail.needs) || item.detail.needs.length > 8
      || item.detail.needs.some(need => !knownNeed.has(need))) fail(`${label} detail.needs is invalid`);
    if (typeof item.glyph !== 'string' || !item.glyph.trim() || item.glyph.length > 16) fail(`${label} glyph is invalid`);
    if (typeof item.accent !== 'string' || !item.accent.trim() || item.accent.length > 128) fail(`${label} accent is invalid`);
    validateSource(item, label);
    // Enforcement matches on the install identifier: a hermes_optional skill's
    // id IS its identifier, and an identifier is unique per kind (0120 refuses
    // both; fail here first so authoring errors never reach the network).
    if (item.kind === 'skill' && item.source.type === 'hermes_optional' && item.id !== item.source.identifier)
      fail(`${label} id must equal its install identifier (enforcement matches on it)`);
    const identifierKey = `${item.kind}/${installIdentifier(item)}`;
    if (seenIdentifiers.has(identifierKey))
      fail(`${label} shares install identifier "${installIdentifier(item)}" with another item of its kind`);
    seenIdentifiers.add(identifierKey);
    if (typeof item.featured !== 'boolean') fail(`${label} featured must be a boolean`);
    if (!Number.isInteger(item.sort_order)) fail(`${label} sort_order must be an integer`);
    if (!['draft', 'listed', 'delisted'].includes(item.state)) fail(`${label} state is invalid`);
    if (!Array.isArray(item.hashes)) fail(`${label} hashes must be an array`);
    for (const hash of item.hashes) {
      if (!hash || typeof hash !== 'object' || !/^[a-f0-9]{64}$/.test(hash.sha256 ?? ''))
        fail(`${label} hash entries need a lowercase sha256`);
      const extra = Object.keys(hash).filter(key => !['sha256', 'hermes_release'].includes(key));
      if (extra.length) fail(`${label} hash entry has unknown fields: ${extra.join(', ')}`);
      if (seenHashes.has(hash.sha256)) fail(`hash ${hash.sha256.slice(0, 12)} appears twice in the document`);
      seenHashes.add(hash.sha256);
    }
  }
  for (const offer of doc.offers) {
    if (!offer || typeof offer !== 'object' || Array.isArray(offer)) fail('each offer must be an object');
    if ('operation' in offer) {
      exactKeys(offer, ['operation', 'price_protons'], `offer ${offer.operation}`);
      if (!['hatch_voxel', 'hatch_illustrated', 'remix'].includes(offer.operation))
        fail(`operation offer ${offer.operation} is invalid`);
    } else {
      exactKeys(offer, ['kind', 'item_id', 'price_protons'], `offer ${offer?.kind ?? '?'}/${offer?.item_id ?? '?'}`);
      // The item reference itself is checked after the live-state fetch: the
      // RPC accepts items already in the catalog as well as in the document.
    }
    if (!Number.isInteger(offer.price_protons) || offer.price_protons < 0 || offer.price_protons > 1_000_000_000_000)
      fail(`offer price_protons must be a non-negative integer within bounds`);
  }
}
function validateSource(item, label) {
  if (item.kind === 'agent') {
    if (item.source !== null) fail(`${label} agent source stays reserved null`);
    return;
  }
  if (!item.source || typeof item.source !== 'object' || Array.isArray(item.source)) fail(`${label} source is invalid`);
  const type = item.source.type;
  if (item.kind === 'skill' && type === 'cloud_skill')
    return exactKeys(item.source, ['type'], `${label} source`);
  if (item.kind === 'skill' && type === 'hermes_optional')
    return exactKeys(item.source, ['type', 'identifier'], `${label} source`);
  if (item.kind === 'skill' && type === 'catalog_bundle')
    return exactKeys(item.source, ['type', 'sha256'], `${label} source`);
  if (item.kind === 'pet' && type === 'bundled')
    return exactKeys(item.source, ['type', 'slug'], `${label} source`);
  if (item.kind === 'pet' && type === 'catalog_asset')
    return exactKeys(item.source, ['type', 'sha256'], `${label} source`);
  fail(`${label} source is incompatible with its kind`);
}
// What the gateway installs the item as — the value enforcement matches on.
// Mirrors 0120 atum_private.catalog_item_identifier: a hermes_optional skill
// installs as its hub identifier, a bundled pet as its slug; everything else
// installs as the catalog id.
function installIdentifier(item) {
  if (item.kind === 'skill' && item.source?.type === 'hermes_optional') return item.source.identifier;
  if (item.kind === 'pet' && item.source?.type === 'bundled') return item.source.slug;
  return item.id;
}
validateDocument(document);

// --- Canonical document hash. publish_store_catalog records
// encode(digest(document::text, 'sha256'), 'hex'): PostgreSQL's jsonb text
// serialization, reproduced here exactly so the local hash is comparable to a
// head's document_sha256: object keys ordered by UTF-8 byte length then
// bytewise; entries joined with ", " and ": "; strings escape quote and
// backslash, use the \b \t \n \f \r short forms and \u00xx (lowercase) for
// other control characters; non-ASCII is emitted raw; numbers are integers
// by validation, printed plainly. ---
const pgEscapes = new Map([
  [0x22, '\\"'], [0x5c, '\\\\'], [0x08, '\\b'], [0x09, '\\t'],
  [0x0a, '\\n'], [0x0c, '\\f'], [0x0d, '\\r'],
]);
function pgString(value) {
  let out = '"';
  for (const char of value) {
    const code = char.codePointAt(0);
    const escaped = pgEscapes.get(code);
    if (escaped !== undefined) out += escaped;
    else if (code < 0x20) out += `\\u${code.toString(16).padStart(4, '0')}`;
    else out += char;
  }
  return `${out}"`;
}
function pgJsonb(value) {
  if (value === null) return 'null';
  if (typeof value === 'boolean') return value ? 'true' : 'false';
  if (typeof value === 'number') return String(value);
  if (typeof value === 'string') return pgString(value);
  if (Array.isArray(value)) return `[${value.map(pgJsonb).join(', ')}]`;
  const keys = Object.keys(value).sort((a, b) => {
    const length = Buffer.byteLength(a, 'utf8') - Buffer.byteLength(b, 'utf8');
    return length !== 0 ? length : Buffer.compare(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8'));
  });
  return `{${keys.map(key => `${pgString(key)}: ${pgJsonb(value[key])}`).join(', ')}}`;
}
const documentHash = createHash('sha256').update(pgJsonb(document), 'utf8').digest('hex');

async function rpc(name, body) {
  // The store RPCs live in the `atum` schema: without the profile headers
  // PostgREST resolves them in `public` and answers 404 (review B8).
  // Content-Profile routes the write; Accept-Profile routes the read.
  const response = await fetch(`${configuredUrl}/rest/v1/rpc/${name}`, {
    method: 'POST',
    headers: {
      apikey: serviceKey, authorization: `Bearer ${serviceKey}`, 'content-type': 'application/json',
      'accept-profile': 'atum', 'content-profile': 'atum',
    },
    body: JSON.stringify(body),
  });
  const text = await response.text();
  let payload = null;
  try { payload = text ? JSON.parse(text) : null; } catch { /* opaque body */ }
  if (!response.ok) {
    const reason = payload?.message ?? payload?.code ?? `HTTP ${response.status}`;
    fail(`${name} failed: ${typeof reason === 'string' ? reason : 'unknown error'}`);
  }
  return payload;
}

console.log(`catalog-publish: target ${configuredUrl}`);
console.log(`catalog-publish: document ${file} — ${document.items.length} items, ${document.offers.length} offers`);
console.log(`catalog-publish: document sha256 ${documentHash}`);

const state = await rpc('store_catalog_publication_state', {});
const head = state?.head ?? null;
console.log(head
  ? `catalog-publish: head publication ${head.publication_id} (${head.published_at}, sha256 ${head.document_sha256})`
  : 'catalog-publish: no publication head yet — this would be the first publish');
if (head && head.document_sha256 === documentHash) {
  console.log('catalog-publish: document hash equals the head — no content change');
}

// --- Human-readable diff of the document against the live rows. ---
const liveItems = new Map((state?.items ?? []).map(item => [`${item.kind}/${item.id}`, item]));
const docItems = new Map(document.items.map(item => [`${item.kind}/${item.id}`, item]));
const lines = [];
const itemFields = ['title', 'summary', 'detail', 'glyph', 'accent', 'source', 'featured', 'sort_order', 'state'];
for (const offer of document.offers) {
  if (!offer.operation && !docItems.has(`${offer.kind}/${offer.item_id}`) && !liveItems.has(`${offer.kind}/${offer.item_id}`))
    fail(`offer ${offer.kind}/${offer.item_id} references an unknown item (not in the document, not in the live catalog)`);
}
// A document item may not take the install identifier of a different live
// item — delisted and draft rows included, since enforcement matches on it.
const liveIdentifierOwners = new Map();
for (const live of liveItems.values()) liveIdentifierOwners.set(`${live.kind}/${installIdentifier(live)}`, live.id);
for (const item of document.items) {
  const owner = liveIdentifierOwners.get(`${item.kind}/${installIdentifier(item)}`);
  if (owner !== undefined && owner !== item.id)
    fail(`item ${item.kind}/${item.id} install identifier "${installIdentifier(item)}" belongs to live item ${item.kind}/${owner}`);
}
for (const [key, docItem] of docItems) {
  const live = liveItems.get(key);
  if (!live) {
    lines.push(`+ ${key} (${docItem.state}) — new item`);
    continue;
  }
  const changed = itemFields.filter(field => pgJsonb(docItem[field]) !== pgJsonb(live[field]));
  const liveHashes = new Set((live.hashes ?? []).map(hash => hash.sha256));
  const addedHashes = docItem.hashes.filter(hash => !liveHashes.has(hash.sha256));
  if (changed.length === 0 && addedHashes.length === 0) continue;
  const parts = [];
  if (changed.length) parts.push(`changed: ${changed.join(', ')}`);
  if (addedHashes.length) parts.push(`${addedHashes.length} hash(es) registered`);
  lines.push(`~ ${key} — ${parts.join('; ')}`);
}
for (const [key, live] of liveItems) {
  if (!docItems.has(key) && live.state !== 'delisted') lines.push(`- ${key} — absent from the document, will be delisted (never deleted)`);
}
const offerKey = offer => (offer.operation ? `operation/${offer.operation}` : `${offer.kind}/${offer.item_id}`);
const liveOffers = new Map();
for (const offer of state?.offers ?? []) {
  const key = offerKey(offer);
  const current = liveOffers.get(key);
  if (!current || offer.version > current.version) liveOffers.set(key, offer);
}
for (const docOffer of document.offers) {
  const key = offerKey(docOffer);
  const live = liveOffers.get(key);
  if (!live) lines.push(`+ offer ${key} @ ${docOffer.price_protons} Protons — new (version 1)`);
  else if (live.price_protons !== docOffer.price_protons)
    lines.push(`~ offer ${key} price ${live.price_protons} → ${docOffer.price_protons} Protons (version ${live.version} → ${live.version + 1})`);
  else if (!live.active) lines.push(`+ offer ${key} reactivated @ ${docOffer.price_protons} Protons (version ${live.version + 1})`);
}
// An offer absent from the document is withdrawn on apply: show it in the
// dry run, or the diff would claim "no change" while the offer stays live.
const docOfferKeys = new Set(document.offers.map(offerKey));
for (const [key, live] of liveOffers) {
  if (live.active && !docOfferKeys.has(key))
    lines.push(`- offer ${key} — absent from the document, will be withdrawn (deactivated, open version closes)`);
}
console.log(lines.length
  ? `catalog-publish: diff\n${lines.map(line => `  ${line}`).join('\n')}`
  : 'catalog-publish: no diff — the live catalog already matches the document');

if (!apply) {
  console.log('catalog-publish: dry run (default). Re-run with --apply --reason "…" to publish.');
  process.exit(0);
}
if (!reason || reason.trim().length < 3 || reason.trim().length > 500) {
  fail('--apply requires --reason of 3 to 500 characters (recorded in the publish audit)');
}
const applied = await rpc('publish_store_catalog', {
  document, reason: reason.trim(), expected_publication_id: head?.publication_id ?? null,
});
console.log(`catalog-publish: applied — publication ${applied.publication_id}`);
console.log(`catalog-publish: changed ${JSON.stringify(applied.changed)}`);
