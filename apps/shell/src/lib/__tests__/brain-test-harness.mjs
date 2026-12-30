// Test-only in-memory brain & control-pool harness backed by @atum/local-brain's
// pure BrainState state machine. Used by recall and matrix-collector unit tests.
import { randomUUID, createHash } from 'node:crypto';
import {
  BrainState,
  audiencePlan,
  coverageEntry,
  decideIngest,
  decideWithdrawal,
  evidenceFromHits,
} from '../../../../../packages/local-brain/src/state.mjs';
import { LIMITS, violations } from '../../../../../packages/local-brain/src/contract.mjs';
import { scopeType, sourceKey, windowSlug } from '../../../../../packages/local-brain/src/keys.mjs';
import { parseWindow, segmentId, windowPage } from '../../../../../packages/local-brain/src/window.mjs';
import { ProviderError, principalId } from '../../../../../packages/drive-brain/src/privacy.mjs';

export { ProviderError };

const missing = (error) => ['not_found', 'page_not_found', 'NOT_FOUND'].includes(error?.code);
const validate = (name, body) => { if (violations(name, body).length) throw new ProviderError('invalid_request'); };

export class TestBrain {
  #journal; #engine; #principal; #tail = Promise.resolve(); #ready = false; #reported = new Map();
  state = new BrainState();
  constructor({ principal, journal, engine }) { this.#principal = principal; this.#journal = journal; this.#engine = engine; }
  #serial(work) { const result = this.#tail.then(work); this.#tail = result.catch(() => {}); return result; }
  async #append(records) {
    try { await this.#journal.append(records); }
    catch (error) { this.#ready = false; throw error; }
    for (const record of records) this.state.apply(record);
  }
  #checkJournal() {
    try { this.#journal.assertAvailable(); }
    catch (error) { this.#ready = false; throw error; }
  }
  async start() {
    try {
      const records = await this.#journal.open();
      this.state = new BrainState();
      for (const record of records) this.state.apply(record);
      await this.#engine.start();
      const historicalSlugs = new Set(records.flatMap((record) => [record.slug, ...(record.slugs ?? [])]).filter(Boolean));
      await this.#repair({ audit: true, historicalSlugs });
      this.#checkJournal();
      this.#ready = true;
    } catch (error) { await this.stop(); throw error; }
  }
  async stop() { this.#ready = false; await this.#tail; await this.#engine.stop(); await this.#journal.close(); }
  fenceNotice(notice) {
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      if (violations('fence.notice', notice).length) throw new ProviderError('invalid_request');
      if (!this.state.fence.active || notice.since < this.state.fence.since) {
        await this.#append([{ type: 'fence', since: notice.since }]);
      }
      const ack = { active: true, since: this.state.fence.since };
      if (violations('fence.ack', ack).length) throw new ProviderError('unavailable');
      return ack;
    });
  }
  #checkpointSource(source) {
    if (typeof source !== 'string' || !/^[A-Za-z0-9._:-]{1,128}$/.test(source)) throw new ProviderError('invalid_request');
    return source;
  }
  readCollectionCheckpoint(source) {
    const key = this.#checkpointSource(source);
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      const result = await this.#journal.readCollectionCheckpoint(key);
      this.#checkJournal();
      return result;
    });
  }
  compareAndSetCollectionCheckpoint({ source, expectedCursor, expectedRevision, nextCursor }) {
    const key = this.#checkpointSource(source);
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      const result = await this.#journal.compareAndSetCollectionCheckpoint({ source: key, expectedCursor, expectedRevision, nextCursor });
      this.#checkJournal();
      if (!result) throw new ProviderError('checkpoint_conflict');
      return result;
    });
  }
  #authorize(context, method, payload) {
    if (!context || context.principal !== this.#principal) throw new ProviderError('unauthorized');
    if (method === 'withdraw' && context.kind !== 'owner') throw new ProviderError('forbidden');
    if (method === 'ingest' && context.kind !== 'reader') throw new ProviderError('forbidden');
    const allowed = new Set(context.sources?.map(sourceKey));
    if (method === 'ingest' && (!payload?.source || !allowed.has(sourceKey(payload.source)))) throw new ProviderError('forbidden');
    if (method === 'retrieve') {
      if (!['owner', 'agent'].includes(context.kind) || context.agentPrincipal !== payload?.agentPrincipal
        || JSON.stringify(context.audience) !== JSON.stringify(payload?.audience)) throw new ProviderError('forbidden');
    }
    if (!['ingest', 'retrieve', 'withdraw'].includes(method)) throw new ProviderError('unsupported_method');
  }
  handle(context, method, payload) {
    context = structuredClone(context);
    payload = structuredClone(payload);
    this.#authorize(context, method, payload);
    return this.#serial(async () => {
      if (!this.#ready) throw new ProviderError('unavailable');
      this.#checkJournal();
      if (method === 'ingest') { await this.#repair(); return this.#ingest(payload); }
      if (method === 'withdraw') return this.#withdraw(payload);
      return this.#retrieve(payload);
    });
  }
  async #page(slug) {
    try { return await this.#engine.call('get_page', { slug }); }
    catch (error) { if (missing(error)) return null; throw error; }
  }
  async #settle(slug) {
    const window = this.state.windows.get(slug);
    const page = await this.#page(slug);
    const stored = new Map(parseWindow(String(page?.compiled_truth ?? '')).filter((s) => s.complete).map((s) => [s.id, s.text]));
    const members = window ? [...window.members.keys()].map((key) => this.state.objects.get(key)).filter((obj) => obj?.slug === slug) : [];
    const live = members.filter((obj) => {
      const text = stored.get(segmentId(obj.objectKey, obj.object.revision));
      return text !== undefined && createHash('sha256').update(text).digest('hex') === obj.digest;
    });
    if (live.length) {
      const content = windowPage({ slug, type: window.type, segments: live.map((obj) => ({ id: segmentId(obj.objectKey, obj.object.revision), text: stored.get(segmentId(obj.objectKey, obj.object.revision)) })) });
      if (content !== page?.compiled_truth) await this.#engine.call('put_page', { slug, content, force: true, request_id: randomUUID() });
    } else if (page) {
      await this.#engine.call('delete_page', { slug, force: true, request_id: randomUUID() });
      await this.#engine.call('purge_deleted_pages', { older_than_hours: 0 });
    }
    return members.filter((obj) => !live.includes(obj)).map((obj) => obj.objectKey);
  }
  async #repair({ audit = false, historicalSlugs = new Set() } = {}) {
    for (const [ref, slugs] of [...this.state.pendingPurges]) {
      const lost = [];
      for (const slug of slugs) lost.push(...await this.#settle(slug));
      if (lost.length) await this.#append([{ type: 'reindex', objectKeys: lost }]);
      await this.#append([{ type: 'purged', ref, slugs }]);
    }
    if (!audit) return;
    const lost = [];
    for (const slug of new Set([...historicalSlugs, ...this.state.windows.keys()])) lost.push(...await this.#settle(slug));
    if (lost.length) await this.#append([{ type: 'reindex', objectKeys: lost }]);
  }
  async #write(record, text) {
    record.slug = text ? (this.state.objects.get(record.objectKey)?.slug ?? windowSlug(record.scope, record.objectKey.slice(-32))) : null;
    if (record.slug) await this.#engine.call('put_page', {
      slug: record.slug, content: windowPage({ slug: record.slug, type: scopeType(record.scope), segments: [{ id: segmentId(record.objectKey, record.object.revision), text }] }),
      force: true, request_id: randomUUID(),
    });
  }
  async #ingest(envelope) {
    const decision = decideIngest(this.state, envelope, { contractMessage: 'envelope.managed' });
    if (decision.fence) await this.#append([{ type: 'fence', since: decision.fence.since }]);
    if (decision.kind === 'invalid') throw new ProviderError('invalid_request');
    if (decision.refused) this.state.noteRefusal(decision.refused.operationId, decision.refused.dedup);
    if (decision.kind === 'receipt') return decision.receipt;
    if (decision.kind === 'redact') {
      await this.#append([decision.record]);
      try { await this.#repair(); } catch { /* durable suppression wins */ }
      return decision.receipt;
    }
    await this.#write(decision.record, decision.text);
    await this.#append([decision.record]);
    return decision.receipt;
  }
  async #withdraw(body) {
    const decision = decideWithdrawal(this.state, body);
    if (decision.kind === 'invalid') throw new ProviderError('invalid_request');
    if (decision.kind === 'replay') return decision.receipt;
    await this.#append([decision.record]);
    try { await this.#repair(); } catch { /* retry later */ }
    return decision.receipt;
  }
  async #retrieve(request) {
    validate('retrieval.request', request);
    const plan = audiencePlan(request.audience);
    const unavailable = () => ({ requestId: request.requestId, audience: request.audience, status: 'unavailable', items: [], coverage: [], contentBytes: 0, errors: ['index_unavailable'] });
    let hits;
    try {
      await this.#repair();
      const args = { query: request.query, limit: Math.min(100, Math.max(20, request.limits.maxItems * 5)), snippet_chars: LIMITS.item_content_chars, ...(plan.types ? { types: plan.types } : {}) };
      hits = await this.#engine.call('search', args);
      this.#checkJournal();
    } catch { return unavailable(); }
    if (!Array.isArray(hits)) return unavailable();
    const { items, contentBytes } = evidenceFromHits(this.state, hits, plan, request);
    const coverage = [...this.state.sources.values()].filter((src) => !plan.shared || src.source.id === plan.roomId).slice(0, LIMITS.coverage_entries)
      .map((src) => coverageEntry(this.state, src, this.#reported.get(src.source.id), Date.now()));
    const response = { requestId: request.requestId, audience: request.audience, status: coverage.some((entry) => !['ready', 'excluded'].includes(entry.state)) ? 'degraded' : 'ok', items: items.map(({ item }) => item), coverage, contentBytes };
    return violations('retrieval.response', response).length ? unavailable() : response;
  }
}

const denied = () => new ProviderError('memory_unavailable');
const checkSignal = (signal) => { if (signal?.aborted) throw denied(); };

export class TestBrainPool {
  #control; #factory; #forget; #max; #entries = new Map(); #unsubscribe; #closed = false;
  constructor({ control, createAccount, forgetAccount, maxAccounts = 2 }) {
    this.#control = control; this.#factory = createAccount; this.#forget = forgetAccount; this.#max = maxAccounts;
    this.#unsubscribe = control.subscribe((event) => {
      for (const [owner, entry] of this.#entries) {
        if (!event || (event.owner === owner && event.revision !== entry.revision)) void this.#retire(owner, entry);
      }
    });
  }
  async #allowed(owner, revision, signal) {
    checkSignal(signal);
    if (this.#closed) throw denied();
    const state = await this.#control.read(owner);
    checkSignal(signal);
    if (!state || state.state !== 'on' || (revision !== undefined && state.revision !== revision)) throw denied();
    return state;
  }
  #retire(owner, entry) {
    if (entry.closing) return entry.closing;
    entry.controller.abort();
    entry.engine?.cancel?.();
    entry.closing = (async () => {
      try { await entry.ready.catch(() => {}); await entry.brain?.stop(); }
      finally { if (this.#entries.get(owner) === entry) this.#entries.delete(owner); }
    })();
    entry.closing.catch(() => {});
    return entry.closing;
  }
  async #entry(owner, revision, signal) {
    checkSignal(signal);
    let entry = this.#entries.get(owner);
    if (entry && (entry.revision !== revision || entry.controller.signal.aborted)) {
      await this.#retire(owner, entry); entry = null;
    }
    if (!entry) {
      await this.#allowed(owner, revision, signal);
      entry = this.#entries.get(owner);
      if (!entry) {
        if (this.#entries.size >= this.#max) {
          const idle = [...this.#entries].filter(([, value]) => value.users === 0 && !value.closing)
            .sort((a, b) => a[1].touched - b[1].touched)[0];
          if (!idle) throw new ProviderError('memory_capacity');
          await this.#retire(...idle);
          return this.#entry(owner, revision, signal);
        }
        entry = { users: 0, touched: Date.now(), revision, controller: new AbortController(), ready: null, closing: null, brain: null, engine: null };
        this.#entries.set(owner, entry);
        entry.ready = (async () => {
          await this.#allowed(owner, revision, entry.controller.signal);
          const binding = await this.#factory(owner, entry.controller.signal, revision);
          entry.brain = binding.brain; entry.engine = binding.engine;
          checkSignal(entry.controller.signal);
          await binding.brain.start();
          await this.#allowed(owner, revision, entry.controller.signal);
        })();
        entry.ready.catch(() => { void this.#retire(owner, entry); });
      }
    }
    if (entry.revision !== revision || entry.controller.signal.aborted) throw denied();
    entry.users += 1;
    return entry;
  }
  async use(owner, work, { signal, revision } = {}) {
    principalId(owner);
    const state = await this.#allowed(owner, revision, signal);
    const entry = await this.#entry(owner, state.revision, signal);
    const cancel = () => { void this.#retire(owner, entry); };
    signal?.addEventListener('abort', cancel, { once: true });
    if (signal?.aborted) cancel();
    try {
      await entry.ready;
      await this.#allowed(owner, state.revision, signal);
      checkSignal(entry.controller.signal);
      const result = await work(entry.brain, entry.controller.signal);
      checkSignal(entry.controller.signal);
      await this.#allowed(owner, state.revision, signal);
      checkSignal(entry.controller.signal);
      return result;
    } finally {
      signal?.removeEventListener('abort', cancel);
      entry.users -= 1; entry.touched = Date.now();
    }
  }
  async setMemory(owner, action) {
    principalId(owner);
    const state = await this.#control.set(owner, action);
    const entry = this.#entries.get(owner);
    if (entry && (state.state !== 'on' || state.revision !== entry.revision)) await this.#retire(owner, entry);
    if (state.state !== 'forgotten') return state;
    try {
      const cleanup = await this.#forget(owner, state);
      return { ...state, cleanup, physicalPurge: 'not_proven' };
    } catch {
      return { ...state, cleanup: { status: 'pending' }, physicalPurge: 'not_proven' };
    }
  }
  async close() {
    this.#closed = true; this.#unsubscribe();
    await Promise.all([...this.#entries].map(([owner, entry]) => this.#retire(owner, entry)));
  }
}
