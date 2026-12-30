// @vitest-environment node
// Work edge reconcile (self-work slice A, decision D20) against a fake Cloudflare and a fake of the 0513/0523/0528 SQL.
import { beforeEach, afterEach, describe, expect, it, vi } from 'vitest';
import { macProvisioner, mergeIngress, ingressHas, workIngressRule, workSocketValid, CfFailure, cloudflare, CF_REQUEST_TIMEOUT_MS, WORK_MAC_BUDGET_MS, ROUTE_LEASE_MS, type Cloudflare, type CfObject, type IngressRule } from '../mac-cloudflare';

const device = 'b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c', owner = '18000000-0000-4000-8000-000000000001';
const device2 = 'b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b2d';
const tid = '18000000-0000-4000-8000-000000000002', tid2 = '18000000-0000-4000-8000-000000000012';
const fence = '18000000-0000-4000-8000-000000000003';
const label = 'a'.repeat(32), label2 = 'c'.repeat(32);
const aud = 'f'.repeat(64);
const socket = '/Users/nm/.atum/w/0123456789ab/g';
const sshRule = (l: string): IngressRule => ({ hostname: 'mac-' + l + '.atumplatform.com', service: 'ssh://localhost:22' });
const catchAll = { service: 'http_status:404' };

interface Mac { device: string; owner: string; label: string; tunnel: string; dnsId: string; state: string; lease: number; fence: string;
  socket: string | null; consent: boolean; epochOk: boolean; tag: string | null; routeEpoch: number; edge: 'none' | 'dirty' }

function world(opts: { macs?: Partial<Mac>[]; audience?: string | null } = {}) {
  const macs: Mac[] = (opts.macs ?? [{}]).map((m, i) => ({
    device: i === 0 ? device : device2, owner, label: i === 0 ? label : label2, tunnel: i === 0 ? tid : tid2, dnsId: (i === 0 ? 'b' : 'd').repeat(32),
    state: 'prepared', lease: 0, fence, socket, consent: true, epochOk: true, tag: null, routeEpoch: 1, edge: 'none', ...m }));
  const configs = new Map<string, { ingress: IngressRule[] }>(macs.map(m => [m.tunnel, { ingress: [sshRule(m.label), catchAll] }]));
  const dns: CfObject[] = macs.map(m => ({ id: m.dnsId, name: 'mac-' + m.label + '.atumplatform.com', type: 'CNAME', content: m.tunnel + '.cfargotunnel.com', comment: 'atum-mac-test-' + m.device, created_on: '2000-01-01' }));
  const calls: { method: string; path: string; body?: any }[] = [], rpcs: { name: string; args: any }[] = [];
  const failures = new Map<string, () => Error>();
  // Every external operation in order (Cloudflare reads and writes, the tag write), and hooks that run right AFTER an operation returned: "the response arrived after the lease lapsed".
  const ops: { key: string; write: boolean }[] = [];
  const afterHooks: { match: (key: string) => boolean; fn: () => Promise<void> | void }[] = [];
  const after = (match: string | ((key: string) => boolean), fn: () => Promise<void> | void) => afterHooks.push({ match: typeof match === 'string' ? (k => k === match) : match, fn });
  const tap = async <T,>(key: string, write: boolean, run: () => Promise<T>): Promise<T> => {
    ops.push({ key, write });
    const out = await run();
    const hit = afterHooks.findIndex(h => h.match(key));
    if (hit >= 0) { const [hook] = afterHooks.splice(hit, 1); await hook!.fn(); }
    return out;
  };
  let counter = 0, fenceSeq = 10;
  const failOn = (key: string, make: () => Error = () => new CfFailure()) => failures.set(key, make);
  const cf: Cloudflare = {
    tunnels: '/tunnels', dns: '/dns',
    list: async path => tap('LIST ' + path.split('?')[0], false, async () => path.startsWith('/dns') ? dns.map(o => ({ ...o })) : []),
    call: async (method, path, input) => tap(method + ' ' + path, method !== 'GET', async () => {
      const body = input as any;
      calls.push({ method, path, body });
      const hit = failures.get(`${method} ${path}`); if (hit) { failures.delete(`${method} ${path}`); throw hit(); }
      const config = path.match(/^\/tunnels\/([^/]+)\/configurations$/);
      if (config) {
        if (method === 'GET') return { tunnel_id: config[1], config: configs.get(config[1]!) ?? null };
        configs.set(config[1]!, { ...body.config }); return {};
      }
      if (method === 'POST' && path === '/dns') { const id = String(++counter).padStart(32, '0'); dns.push({ id, name: body.name, type: 'CNAME', content: body.content, comment: body.comment, created_on: '2000-01-01' }); return { id }; }
      if (method === 'PUT' && path.startsWith('/dns/')) { Object.assign(dns.find(o => path.endsWith(o.id))!, { content: body.content, comment: body.comment }); return {}; }
      if (method === 'DELETE' && path.startsWith('/dns/')) { const at = dns.findIndex(o => path.endsWith(o.id)); if (at >= 0) dns.splice(at, 1); return null; }
      if (path.endsWith('/token')) return 'run-token';
      return {};
    }),
  };
  const host = (m: Mac) => 'work-' + m.label + '.atumplatform.com';
  const row = (m: Mac) => ({ device: m.device, owner: m.owner, label: m.label, tunnel_id: m.tunnel, environment: 'test', host: host(m), socket_path: m.socket, route_epoch: m.routeEpoch,
    audience_tag: m.tag, edge_state: m.edge, qualifies: m.consent && m.epochOk && m.socket !== null && workSocketValid(m.socket), lease_until: new Date(m.lease).toISOString() });
  const macRow = (m: Mac) => ({ device: m.device, owner: m.owner, environment: 'test', label: m.label, tunnel_id: m.tunnel, dns_id: m.dnsId, state: m.state, fence: m.fence, lease_until: new Date(m.lease).toISOString(), updated_at: '2000-01-01' });
  const rpc = async (name: string, args: any): Promise<any> => {
    rpcs.push({ name, args });
    const m = macs.find(x => x.device === (args.p_device ?? args.p_owner_device));
    switch (name) {
      case 'work_route_scan': return macs.filter(x => x.state === 'prepared').map(row).filter(r => r.qualifies || r.edge_state === 'dirty'); // mirrors 0528: qualifies or edge_state dirty
      case 'work_route_claim': {
        if (!m || m.state !== 'prepared' || m.lease > Date.now()) return null;
        m.fence = '18000000-0000-4000-8000-' + String(++fenceSeq).padStart(12, '0'); m.lease = Date.now() + 300000;
        return { ...row(m), fence: m.fence };
      }
      case 'work_route_lease': {
        if (!m || m.fence !== args.p_fence || m.lease <= Date.now()) return false;
        if (args.p_release) { m.lease = Date.now() - 1; return true; }
        m.lease = Date.now() + 300000; return true;
      }
      case 'work_route_edge_mark': {
        if (!m || m.fence !== args.p_fence || m.lease <= Date.now() || m.state !== 'prepared') return false;
        m.edge = args.p_state; return true;
      }
      case 'work_route_provision': return tap('RPC work_route_provision', true, async () => {
        if (!m) throw new Error('not found');
        if (m.tag !== null && m.tag !== args.p_audience_tag) throw new Error('audience_conflict');
        m.tag = args.p_audience_tag; return { deviceServiceId: m.device };
      });
      case 'mac_route_scan': return macs.map(macRow);
      case 'mac_route_cleanup_claim': {
        if (!m || ['prepared', 'deleted'].includes(m.state) || m.lease > Date.now()) return null;
        m.state = 'teardown_pending'; m.fence = fence; m.lease = Date.now() + 300000; return macRow(m);
      }
      case 'mac_route_step': {
        if (!m) throw new Error('not found');
        // mirrors 0513: tunnel/dns/prepared are fenced (a changed fence is a conflict)
        if (['tunnel', 'dns', 'prepared'].includes(args.p_action) && args.p_fence !== m.fence) throw new Error('matrix_conflict');
        if (args.p_action === 'deleted') { m.state = 'deleted'; macs.splice(macs.indexOf(m), 1); }
        if (args.p_action === 'failed') { m.state = 'failed'; m.lease = Date.now() - 1; }
        return macRow(m);
      }
      case 'mac_route_begin': return macRow(m ?? macs[0]!);
      default: throw new Error('unexpected rpc ' + name);
    }
  };
  const provisioner = () => macProvisioner(rpc, cf, 150, 'test', '.atumplatform.com', 'mac-', opts.audience === undefined ? aud : opts.audience);
  const writes = () => calls.filter(c => c.method !== 'GET');
  /** The lease lapsed and another holder took the Mac over (a new fence); `then` is what that holder did meanwhile. */
  const takeover = (m: Mac, then?: () => void | Promise<void>) => async () => { m.lease = Date.now() - 1; m.fence = '18000000-0000-4000-8000-' + String(++fenceSeq).padStart(12, '0'); await then?.(); };
  return { macs, configs, dns, calls, rpcs, ops, after, takeover, cf, rpc, provisioner, failOn, writes, host };
}

describe('Work ingress merge (pure)', () => {
  it('adds the Work rule beside the SSH rule, keeps one catch-all last, and is idempotent', () => {
    const rule = workIngressRule('work-x.atumplatform.com', socket);
    expect(rule).toEqual({ hostname: 'work-x.atumplatform.com', path: '^/agent/mcp$', service: 'unix:' + socket });
    const merged = mergeIngress([sshRule('a'), catchAll], 'work-x.atumplatform.com', rule);
    expect(merged).toEqual([sshRule('a'), rule, catchAll]);
    expect(ingressHas(merged, 'work-x.atumplatform.com', rule)).toBe(true);
    expect(mergeIngress(merged, 'work-x.atumplatform.com', rule)).toEqual(merged);
    expect(mergeIngress(merged, 'work-x.atumplatform.com', null)).toEqual([sshRule('a'), catchAll]);
    expect(ingressHas(mergeIngress(merged, 'work-x.atumplatform.com', null), 'work-x.atumplatform.com', null)).toBe(true);
  });
  it('adds a catch-all when the current configuration has none, and never duplicates it', () => {
    expect(mergeIngress([], 'h', null)).toEqual([catchAll]);
    expect(mergeIngress([catchAll, catchAll], 'h', null)).toEqual([catchAll]);
  });
  it('a stale rule for the same hostname is replaced, not duplicated', () => {
    const stale = { hostname: 'w', path: '^/agent/mcp$', service: 'unix:/old.sock' };
    const rule = workIngressRule('w', socket);
    expect(ingressHas([stale, catchAll], 'w', rule)).toBe(false);
    expect(mergeIngress([stale, catchAll], 'w', rule)).toEqual([rule, catchAll]);
  });
  it('socket paths: the contract shape, no traversal', () => {
    expect(workSocketValid(socket)).toBe(true);
    expect(workSocketValid('/Users/nm.smith_2/.atum/w/0123456789ab/g')).toBe(true);
    expect(workSocketValid('/Users/Sharedx/.atum/w/0123456789ab/g')).toBe(true); // only the folder named Shared (any case) is excluded
    for (const bad of ['', 'relative.sock', '/a/../b', '/a//b', '/' + 'a'.repeat(100), '/a b', '/a;b', '/é',
      '/var/run/docker.sock', '/var/run/docker.sock/.atum/w/0123456789ab/g', '/tmp/atum-work/gate.sock', '/Users/nm/.atum/work/gate.sock', '/Users/nm/.atum/w/g.sock',
      '/Users/nm/.atum/w/0123456789ab/gate.sock', '/Users/nm/.atum/w/0123456789AB/g', '/Users/nm/.atum/w/0123456789a/g', '/Users/nm/.atum/w/0123456789abc/g',
      '/Users/nm/.atum/w/0123456789ab/g/', '/Users/nm/.atum/w/0123456789ab/g/x', '/Users/nm/.atum/w/0123456789ab/../g', '/Users/../.atum/w/0123456789ab/g',
      '/Users/./.atum/w/0123456789ab/g', '/Users/a..b/.atum/w/0123456789ab/g', '/Users//.atum/w/0123456789ab/g', '/Users/nm//.atum/w/0123456789ab/g',
      '/Users/Shared/.atum/w/0123456789ab/g', '/Users/shared/.atum/w/0123456789ab/g', '/Users/SHARED/.atum/w/0123456789ab/g', '/Users/nm/sub/.atum/w/0123456789ab/g', '/private/Users/nm/.atum/w/0123456789ab/g', 'x/Users/nm/.atum/w/0123456789ab/g',
      '/Users/nm/.atum/w/0123456789ab/g\n', '\n/Users/nm/.atum/w/0123456789ab/g', '/Users/-nm/.atum/w/0123456789ab/g', '/Users/' + 'n'.repeat(32) + '/.atum/w/0123456789ab/g',
      '/Users/nm /.atum/w/0123456789ab/g', '/Users/nm/.atum/w/0123456789ab/g\u0000'])expect(workSocketValid(bad)).toBe(false);
  });
});

describe('Work edge reconcile', () => {
  beforeEach(() => { vi.stubEnv('ATUM_MAC_ENV', 'test'); });
  afterEach(() => { vi.unstubAllEnvs(); });

  it('creates the ingress rule, the DNS record and the tag, in that order, and releases its lease', async () => {
    const w = world();
    const result = await w.provisioner().work(true);
    expect(result.actions.map(a => a.kind)).toEqual(['work-ingress', 'work-dns', 'work-tag']);
    expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), workIngressRule(w.host(w.macs[0]!), socket), catchAll]);
    const record = w.dns.find(o => o.name === w.host(w.macs[0]!))!;
    expect(record).toMatchObject({ type: 'CNAME', content: tid + '.cfargotunnel.com', comment: 'atum-work-test-' + device });
    const post = w.calls.find(c => c.method === 'POST' && c.path === '/dns' && c.body.name.startsWith('work-'))!;
    expect(post.body).toMatchObject({ proxied: true, ttl: 1 });
    expect(w.macs[0]!.tag).toBe(aud);
    // order on the wire: ingress PUT, then DNS POST, then the tag
    const order = w.calls.map(c => c.method + ' ' + c.path);
    expect(order.indexOf(`PUT /tunnels/${tid}/configurations`)).toBeLessThan(order.indexOf('POST /dns'));
    expect(w.rpcs.at(-1)).toMatchObject({ name: 'work_route_lease', args: { p_release: true } });
    expect(w.rpcs.find(r => r.name === 'work_route_provision')!.args).toEqual({ p_device: device, p_audience_tag: aud });
    expect(w.macs[0]!.lease).toBeLessThanOrEqual(Date.now());
  });

  it('a re-run is a no-op: no Cloudflare write, no tag call', async () => {
    const w = world(); const p = w.provisioner();
    await p.work(true);
    const before = w.calls.length, rpcBefore = w.rpcs.length;
    const again = await p.work(true);
    expect(again.actions).toEqual([]);
    expect(w.calls.slice(before).filter(c => c.method !== 'GET')).toEqual([]);
    expect(w.rpcs.slice(rpcBefore).some(r => r.name === 'work_route_provision')).toBe(false);
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toHaveLength(1);
  });

  it('preserves the SSH ingress, and a later SSH reissue (prepare) keeps the Work rule', async () => {
    const w = world();
    await w.provisioner().work(true);
    const config = w.configs.get(tid)!.ingress;
    expect(config[0]).toEqual(sshRule(label));
    w.macs[0]!.state = 'prepared'; w.macs[0]!.lease = 0;
    await w.provisioner().prepare(owner, device);
    expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), workIngressRule(w.host(w.macs[0]!), socket), catchAll]);
    // and the reconcile after the reissue has nothing left to do
    expect((await w.provisioner().work(true)).actions).toEqual([]);
  });

  it('a reissue with an unreadable configuration falls back to SSH alone and the next reconcile restores the Work rule', async () => {
    const w = world();
    await w.provisioner().work(true);
    w.failOn(`GET /tunnels/${tid}/configurations`);
    await w.provisioner().prepare(owner, device);
    expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
    w.macs[0]!.lease = 0;
    const again = await w.provisioner().work(true);
    expect(again.actions.map(a => a.kind)).toEqual(['work-ingress']);
    expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), workIngressRule(w.host(w.macs[0]!), socket), catchAll]);
  });

  it('does nothing for a Mac that has not reported the socket or accepted the Work screen', async () => {
    for (const patch of [{ socket: null }, { consent: false }] as Partial<Mac>[]) {
      const w = world({ macs: [patch] });
      const result = await w.provisioner().work(true);
      expect(result.actions).toEqual([]);
      expect(w.writes()).toEqual([]);
      expect(w.rpcs.some(r => r.name === 'work_route_claim')).toBe(false);
    }
  });

  it('dry run reads only: no claim, no write, and reports what it would do', async () => {
    const w = world();
    const result = await w.provisioner().work();
    expect(result.dryRun).toBe(true);
    expect(result.actions.map(a => a.kind)).toEqual(['work-ingress', 'work-dns', 'work-tag']);
    expect(w.writes()).toEqual([]);
    expect(w.rpcs.map(r => r.name)).toEqual(['work_route_scan']);
  });

  it('teardown of the Mac removes its Work DNS record before the tunnel, and the ingress goes with the tunnel', async () => {
    const w = world();
    await w.provisioner().work(true);
    w.macs[0]!.state = 'teardown_pending'; w.macs[0]!.lease = 0;
    await w.provisioner().teardown(device);
    const deletes = w.calls.filter(c => c.method === 'DELETE').map(c => c.path);
    const workRecordDeleted = deletes.findIndex(p => p.startsWith('/dns/') && p !== '/dns/' + 'b'.repeat(32));
    expect(workRecordDeleted).toBeGreaterThan(-1);
    expect(deletes.indexOf('/tunnels/' + tid)).toBeGreaterThan(workRecordDeleted);
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
    expect(w.macs).toHaveLength(0);
  });

  it('a failed teardown leaves the row for retry, and the retry finishes the Work record', async () => {
    const w = world();
    await w.provisioner().work(true);
    const workId = w.dns.find(o => o.name.startsWith('work-'))!.id;
    w.macs[0]!.state = 'teardown_pending'; w.macs[0]!.lease = 0;
    w.failOn('DELETE /dns/' + workId);
    await expect(w.provisioner().teardown(device)).rejects.toMatchObject({ status: 503 });
    expect(w.macs[0]!.state).toBe('failed');
    w.macs[0]!.lease = 0;
    await w.provisioner().sweep(true);
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
  });

  it('a Mac that stops qualifying (key rotation) loses its Work record and rule, keeps SSH, keeps the tag', async () => {
    const w = world();
    await w.provisioner().work(true);
    w.macs[0]!.epochOk = false;
    const result = await w.provisioner().work(true);
    expect(result.actions.map(a => a.kind).sort()).toEqual(['work-dns-remove', 'work-ingress-remove']);
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
    expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
    expect(w.macs[0]!.tag).toBe(aud);
    // enrolling again restores it with the same tag and no tag call
    w.macs[0]!.epochOk = true;
    const rpcBefore = w.rpcs.length;
    expect((await w.provisioner().work(true)).actions.map(a => a.kind)).toEqual(['work-ingress', 'work-dns']);
    expect(w.rpcs.slice(rpcBefore).some(r => r.name === 'work_route_provision')).toBe(false);
  });

  it('without the Work gate (create false) it still withdraws, and never creates', async () => {
    const w = world();
    await w.provisioner().work(true);
    w.macs[0]!.epochOk = false;
    await w.provisioner().work(true, { create: false });
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
    w.macs[0]!.epochOk = true;
    const calls = w.calls.length;
    await w.provisioner().work(true, { create: false });
    expect(w.calls.slice(calls).filter(c => c.method !== 'GET')).toEqual([]);
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
  });

  it('READY not true (create false) withdraws an already-installed QUALIFYING route: record and ingress rule both gone, no create, mark cleared', async () => {
    const w = world();
    await w.provisioner().work(true);
    expect(w.dns.some(o => o.name.startsWith('work-'))).toBe(true);
    expect(w.macs[0]!.edge).toBe('dirty');
    const result = await w.provisioner().work(true, { create: false });
    expect(result.actions.map(a => a.kind).sort()).toEqual(['work-dns-remove', 'work-ingress-remove']);
    expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
    expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
    expect(w.macs[0]!.tag).toBe(aud);
    expect(w.macs[0]!.edge).toBe('none');
    // a later pass with READY still false writes nothing, and READY true again restores it
    const before = w.calls.length;
    await w.provisioner().work(true, { create: false });
    expect(w.calls.slice(before).filter(c => c.method !== 'GET')).toEqual([]);
    expect((await w.provisioner().work(true)).actions.map(a => a.kind)).toEqual(['work-ingress', 'work-dns']);
  });

  it('a missing or malformed audience tag configuration also withdraws an installed qualifying route', async () => {
    for (const audience of [null, 'not-a-tag']) {
      const w = world({ audience: 'f'.repeat(64) });
      await w.provisioner().work(true);
      const p = macProvisioner(w.rpc, w.cf, 150, 'test', '.atumplatform.com', 'mac-', audience);
      await p.work(true);
      expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
      expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
    }
  });

  it('dry run under create false reports the withdrawal and writes nothing', async () => {
    const w = world();
    await w.provisioner().work(true);
    const before = w.calls.length, rpcBefore = w.rpcs.length;
    const result = await w.provisioner().work(false, { create: false });
    expect(result.actions.map(a => a.kind).sort()).toEqual(['work-dns-remove', 'work-ingress-remove']);
    expect(w.calls.slice(before).filter(c => c.method !== 'GET')).toEqual([]);
    expect(w.rpcs.slice(rpcBefore).map(r => r.name)).toEqual(['work_route_scan']);
    expect(w.macs[0]!.edge).toBe('dirty');
  });

  it('without an audience tag configured it never creates', async () => {
    const w = world({ audience: null });
    expect((await w.provisioner().work(true)).actions).toEqual([]);
    expect(w.writes()).toEqual([]);
  });

  describe('partial failure and retry', () => {
    it('ingress write failure: no DNS, no tag, lease released, error is typed, retry completes', async () => {
      const w = world();
      w.failOn(`PUT /tunnels/${tid}/configurations`);
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503, reason: 'mac_route_unavailable' });
      expect(w.dns.some(o => o.name.startsWith('work-'))).toBe(false);
      expect(w.macs[0]!.tag).toBeNull();
      expect(w.rpcs.at(-1)).toMatchObject({ name: 'work_route_lease', args: { p_release: true } });
      expect(w.macs[0]!.lease).toBeLessThanOrEqual(Date.now());
      await w.provisioner().work(true);
      expect(w.macs[0]!.tag).toBe(aud);
    });
    it('DNS failure after the ingress write: the retry makes the record and tag without writing the ingress again', async () => {
      const w = world();
      w.failOn('POST /dns');
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.configs.get(tid)!.ingress).toHaveLength(3);
      expect(w.macs[0]!.tag).toBeNull();
      const before = w.calls.length;
      await w.provisioner().work(true);
      expect(w.calls.slice(before).filter(c => c.method === 'PUT' && c.path.includes('configurations'))).toEqual([]);
      expect(w.macs[0]!.tag).toBe(aud);
      expect(w.dns.filter(o => o.name.startsWith('work-'))).toHaveLength(1);
    });
    it('tag failure after DNS: the retry only records the tag', async () => {
      const w = world(); const rpc = w.rpc; let fail = true;
      const p = macProvisioner(async (name, args) => { if (name === 'work_route_provision' && fail) { fail = false; throw new Error('db down'); } return rpc(name, args); }, w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud);
      await expect(p.work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.macs[0]!.tag).toBeNull();
      const before = w.calls.length;
      expect((await p.work(true)).actions.map(a => a.kind)).toEqual(['work-tag']);
      expect(w.calls.slice(before).filter(c => c.method !== 'GET')).toEqual([]);
      expect(w.macs[0]!.tag).toBe(aud);
    });
    it('a failing Mac does not block the next one; the run still reports the failure', async () => {
      const w = world({ macs: [{}, {}] });
      w.failOn(`PUT /tunnels/${tid}/configurations`);
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.macs[0]!.tag).toBeNull();
      expect(w.macs[1]!.tag).toBe(aud);
    });
  });

  describe('durable edge state (partial provisioning is never invisible to withdrawal)', () => {
    it('the dirty mark is written BEFORE the first Cloudflare write, under the claim fence', async () => {
      const w = world();
      await w.provisioner().work(true);
      const markAt = w.rpcs.findIndex(r => r.name === 'work_route_edge_mark' && r.args.p_state === 'dirty');
      expect(markAt).toBeGreaterThan(-1);
      expect(w.rpcs[markAt]!.args.p_fence).toBe(w.rpcs.find(r => r.name === 'work_route_claim') ? w.macs[0]!.fence : '');
      // no Cloudflare write was issued before the mark: replay the interleaving of rpc and cf writes
      const w2 = world(); const order: string[] = [];
      const rpc = w2.rpc, call = w2.cf.call;
      w2.cf.call = async (m, path, body) => { if (m !== 'GET') order.push(m + ' ' + path); return call(m, path, body); };
      await macProvisioner(async (name, args) => { if (name === 'work_route_edge_mark') order.push('mark ' + args.p_state); return rpc(name, args); }, w2.cf, 150, 'test', '.atumplatform.com', 'mac-', aud).work(true);
      expect(order[0]).toBe('mark dirty');
      expect(order.slice(1).every(x => !x.startsWith('mark'))).toBe(true);
    });

    it('a lost lease at the mark stops the run before any write', async () => {
      const w = world(); const rpc = w.rpc;
      const p = macProvisioner(async (name, args) => name === 'work_route_edge_mark' ? false : rpc(name, args), w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud);
      expect((await p.work(true)).skipped).toEqual([{ device, reason: 'lease_lost' }]);
      expect(w.writes()).toEqual([]);
    });

    it('ingress and DNS succeed, the tag fails, the key rotates, and the next pass removes both', async () => {
      const w = world(); const rpc = w.rpc; let fail = true;
      const p = macProvisioner(async (name, args) => { if (name === 'work_route_provision' && fail) { fail = false; throw new Error('db down'); } return rpc(name, args); }, w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud);
      await expect(p.work(true)).rejects.toMatchObject({ status: 503 });
      // the half-made edge: rule and record exist, no tag was recorded
      expect(w.macs[0]!.tag).toBeNull();
      expect(w.dns.some(o => o.name.startsWith('work-'))).toBe(true);
      expect(w.configs.get(tid)!.ingress).toHaveLength(3);
      expect(w.macs[0]!.edge).toBe('dirty');
      // the native key rotates: the Mac no longer qualifies and carries no tag
      w.macs[0]!.epochOk = false;
      const scan = await w.rpc('work_route_scan', { p_env: 'test' });
      expect(scan.map((r: any) => r.device)).toEqual([device]);
      const result = await p.work(true);
      expect(result.actions.map(a => a.kind).sort()).toEqual(['work-dns-remove', 'work-ingress-remove']);
      expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
      expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
      expect(w.macs[0]!.edge).toBe('none');
      // and a Mac with nothing installed and no mark is no longer scanned
      expect(await w.rpc('work_route_scan', { p_env: 'test' })).toEqual([]);
    });

    it('ingress succeeds, DNS fails, the key rotates: the orphan rule is removed too (no DNS record to find it by)', async () => {
      const w = world();
      w.failOn('POST /dns');
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.configs.get(tid)!.ingress).toHaveLength(3);
      expect(w.dns.some(o => o.name.startsWith('work-'))).toBe(false);
      w.macs[0]!.epochOk = false;
      await w.provisioner().work(true);
      expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
      expect(w.macs[0]!.edge).toBe('none');
    });

    it('a withdrawal that fails keeps the mark, so the Mac stays in the scan until it succeeds', async () => {
      const w = world();
      await w.provisioner().work(true);
      w.macs[0]!.epochOk = false;
      w.failOn(`PUT /tunnels/${tid}/configurations`);
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.macs[0]!.edge).toBe('dirty');
      expect((await w.rpc('work_route_scan', { p_env: 'test' })).map((r: any) => r.device)).toEqual([device]);
      await w.provisioner().work(true);
      expect(w.macs[0]!.edge).toBe('none');
      expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]);
    });

    it('a Mac with no mark that never qualified is not scanned and nothing is claimed', async () => {
      const w = world({ macs: [{ consent: false }] });
      await w.provisioner().work(true);
      expect(w.rpcs.map(r => r.name)).toEqual(['work_route_scan']);
    });
  });

  describe('write-once audience tag', () => {
    it('a route already tagged with a different application is refused before any Cloudflare write', async () => {
      const w = world({ macs: [{ tag: 'e'.repeat(64) }] });
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.writes()).toEqual([]);
      expect(w.macs[0]!.tag).toBe('e'.repeat(64));
      expect(w.rpcs.some(r => r.name === 'work_route_provision')).toBe(false);
    });
    it('the same tag is accepted again without a tag call', async () => {
      const w = world({ macs: [{ tag: aud }] });
      const result = await w.provisioner().work(true);
      expect(result.actions.map(a => a.kind)).toEqual(['work-ingress', 'work-dns']);
      expect(w.rpcs.some(r => r.name === 'work_route_provision')).toBe(false);
    });
    it('SQL refuses a swapped tag even if the Shell asked (the fake mirrors the hook)', async () => {
      const w = world({ macs: [{ tag: 'e'.repeat(64) }] });
      await expect(w.rpc('work_route_provision', { p_device: device, p_audience_tag: aud })).rejects.toThrow('audience_conflict');
    });
  });

  describe('lease fencing', () => {
    it('a Mac with a live lease (prepare or cleanup in flight) is skipped and untouched', async () => {
      const w = world({ macs: [{ lease: Date.now() + 120000 }] });
      const result = await w.provisioner().work(true);
      expect(result.skipped).toEqual([{ device, reason: 'busy' }]);
      expect(w.writes()).toEqual([]);
      expect(w.rpcs.some(r => r.name === 'work_route_provision')).toBe(false);
    });
    it('a lapsed lease stops the run before the DNS write and the tag', async () => {
      const w = world(); const rpc = w.rpc;
      const p = macProvisioner(async (name, args) => name === 'work_route_lease' && !args.p_release ? false : rpc(name, args), w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud);
      const result = await p.work(true);
      expect(result.skipped).toEqual([{ device, reason: 'lease_lost' }]);
      expect(w.dns.some(o => o.name.startsWith('work-'))).toBe(false);
      expect(w.macs[0]!.tag).toBeNull();
    });
    it('a hostname the SQL settings and the Shell environment disagree on is never served', async () => {
      const w = world(); const rpc = w.rpc;
      const p = macProvisioner(async (name, args) => { const out = await rpc(name, args); return out && typeof out === 'object' && 'host' in out ? { ...out, host: 'work-' + label + '.other.example.com' } : Array.isArray(out) ? out.map((r: any) => ({ ...r, host: 'work-' + label + '.other.example.com' })) : out; }, w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud);
      await expect(p.work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.writes()).toEqual([]);
    });
    it('an unsafe reported socket path is never written into the tunnel', async () => {
      const w = world({ macs: [{ socket: '/a/../etc/x.sock' }] });
      expect((await w.provisioner().work(true)).actions).toEqual([]);
      expect(w.writes()).toEqual([]);
    });
    it('a socket outside the gate shape (docker.sock, another prefix, traversal) is never written into a tunnel, even if the SQL said it qualifies', async () => {
      for (const bad of ['/var/run/docker.sock', '/Users/nm/.atum/w/g.sock', '/Users/nm/.atum/w/0123456789ab/../../../../var/run/docker.sock', '/Users/Shared/.atum/w/0123456789ab/g', '/Users/shared/.atum/w/0123456789ab/g', '/private/var/run/docker.sock']) {
        const w = world({ macs: [{ socket: bad, edge: 'dirty' }] }); const rpc = w.rpc;
        // a SQL that wrongly says it qualifies (an older migration, a drift): the Shell's own anchored check is the second gate
        const p = macProvisioner(async (name, args) => { const out = await rpc(name, args); const force = (r: any) => ({ ...r, qualifies: true }); return name === 'work_route_scan' ? out.map(force) : name === 'work_route_claim' && out ? force(out) : out; }, w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud);
        await expect(p.work(true)).rejects.toMatchObject({ status: 503 });
        expect(w.writes()).toEqual([]);
        expect(JSON.stringify(w.calls)).not.toContain('unix:');
        expect(w.macs[0]!.tag).toBeNull();
      }
    });
    it('a foreign record on the Work name is never adopted or overwritten', async () => {
      const w = world();
      w.dns.push({ id: '9'.repeat(32), name: w.host(w.macs[0]!), type: 'CNAME', content: 'evil.example.com', comment: 'someone-else' });
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503 });
      expect(w.calls.filter(c => c.path.startsWith('/dns') && c.method !== 'GET')).toEqual([]);
      expect(w.macs[0]!.tag).toBeNull();
    });
    it('an own record that points at another tunnel is corrected in place', async () => {
      const w = world();
      w.dns.push({ id: '8'.repeat(32), name: w.host(w.macs[0]!), type: 'CNAME', content: 'stale.cfargotunnel.com', comment: 'atum-work-test-' + device });
      await w.provisioner().work(true);
      expect(w.dns.find(o => o.id === '8'.repeat(32))!.content).toBe(tid + '.cfargotunnel.com');
      expect(w.calls.some(c => c.method === 'POST' && c.path === '/dns' && c.body.name.startsWith('work-'))).toBe(false);
    });
  });

  describe('a stale holder never writes after its lease is lost (round 2)', () => {
    const newerSsh: IngressRule = { hostname: 'mac-' + label + '.atumplatform.com', service: 'ssh://localhost:2222' };
    const lastRead = (w: ReturnType<typeof world>) => w.ops.length;
    const writesAfter = (w: ReturnType<typeof world>, at: number) => w.ops.slice(at).filter(o => o.write).map(o => o.key);

    it("the reviewer's scenario: a dirty Mac, the ingress read outlives the lease, a newer holder withdraws and clears the mark: the stale holder does not put the Work rule back", async () => {
      const w = world({ macs: [{ edge: 'dirty' }] });
      const rotated = async () => { w.macs[0]!.epochOk = false; await w.provisioner().work(true); }; // worker B: sees the key rotation, withdraws, clears edge_state
      w.after(`GET /tunnels/${tid}/configurations`, w.takeover(w.macs[0]!, rotated));
      const result = await w.provisioner().work(true); // worker A
      expect(w.macs[0]!.epochOk).toBe(false);
      expect(w.configs.get(tid)!.ingress).toEqual([sshRule(label), catchAll]); // no Work rule came back
      expect(w.dns.filter(o => o.name.startsWith('work-'))).toEqual([]);
      expect(w.macs[0]!.edge).toBe('none');
      expect(w.macs[0]!.tag).toBeNull();
      expect(result.skipped).toEqual([{ device, reason: 'lease_lost' }]);
      expect(w.calls.filter(c => c.method === 'PUT' && c.path.includes('configurations'))).toEqual([]);
    });

    it('the dirty mark is a fenced call made even when the scan snapshot already said dirty, before the first write', async () => {
      const w = world({ macs: [{ edge: 'dirty' }] });
      const order: string[] = []; const rpc = w.rpc, call = w.cf.call;
      w.cf.call = async (m, path, body) => { if (m !== 'GET') order.push(m + ' ' + path); return call(m, path, body); };
      await macProvisioner(async (name, args) => { if (name === 'work_route_edge_mark') order.push('mark ' + args.p_state + ' ' + args.p_fence); return rpc(name, args); }, w.cf, 150, 'test', '.atumplatform.com', 'mac-', aud).work(true);
      expect(order[0]).toBe('mark dirty ' + w.macs[0]!.fence); // the claim's own fence, first, before PUT/POST
    });

    it('withdrawal: the configuration read outlives the lease and a newer SSH configuration exists: the stale whole-config PUT is not sent', async () => {
      const w = world();
      await w.provisioner().work(true);
      w.macs[0]!.epochOk = false;
      const workRule = workIngressRule(w.host(w.macs[0]!), socket);
      // the SSH holder (a reissue) writes a newer SSH rule while the withdrawal's read is still in flight
      w.after(`GET /tunnels/${tid}/configurations`, w.takeover(w.macs[0]!, () => { w.configs.set(tid, { ingress: [newerSsh, workRule, catchAll] }); }));
      const result = await w.provisioner().work(true);
      expect(w.configs.get(tid)!.ingress).toEqual([newerSsh, workRule, catchAll]); // the newer SSH configuration is intact
      expect(w.macs[0]!.edge).toBe('dirty'); // the mark was not cleared by a stale holder
      expect(result.skipped).toEqual([{ device, reason: 'lease_lost' }]);
    });

    it('withdrawal: a lease lost right after the DNS delete: the configuration is not written', async () => {
      const w = world();
      await w.provisioner().work(true);
      w.macs[0]!.epochOk = false;
      const workId = w.dns.find(o => o.name.startsWith('work-'))!.id;
      w.after('DELETE /dns/' + workId, w.takeover(w.macs[0]!));
      const at = lastRead(w);
      await w.provisioner().work(true);
      expect(writesAfter(w, at)).toEqual(['DELETE /dns/' + workId]);
      expect(w.configs.get(tid)!.ingress).toHaveLength(3); // left to the new holder
      expect(w.macs[0]!.edge).toBe('dirty');
    });

    // The invariant, for EVERY point where the lease can lapse: no Cloudflare write and no tag write follows the operation that was in flight when it lapsed.
    for (const branch of ['provision', 'withdraw'] as const) it(`no external write follows a lost lease, whichever operation was in flight (${branch})`, async () => {
      const setup = async () => {
        const w = world();
        if (branch === 'withdraw') { await w.provisioner().work(true); w.macs[0]!.epochOk = false; }
        return w;
      };
      const reference = await setup(); const start = reference.ops.length;
      await reference.provisioner().work(true);
      const count = reference.ops.length - start;
      expect(count).toBeGreaterThanOrEqual(4);
      for (let k = 1; k <= count; k++) {
        const w = await setup(); const at = w.ops.length; let lostAt = -1;
        w.after(() => w.ops.length - at === k, w.takeover(w.macs[0]!, () => { lostAt = w.ops.length; }));
        await w.provisioner().work(true).catch(() => undefined);
        expect(lostAt, 'operation ' + k + ' of ' + count).toBeGreaterThan(-1);
        expect(writesAfter(w, lostAt), 'lease lost during operation ' + k + ' of ' + count).toEqual([]);
      }
    });

    it('the per-Mac budget: a pass that outlived it writes nothing more, reports it and is retried whole', async () => {
      vi.useFakeTimers({ toFake: ['Date'] });
      try {
        const w = world();
        w.after(`GET /tunnels/${tid}/configurations`, () => { vi.setSystemTime(Date.now() + WORK_MAC_BUDGET_MS + 1); }); // the lease (5 minutes) is still live
        await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503, reason: 'mac_route_unavailable', result: { skipped: [{ device, reason: 'budget_exceeded' }] } });
        expect(w.writes()).toEqual([]);
        expect(w.macs[0]!.lease).toBeLessThanOrEqual(Date.now()); // released
        await w.provisioner().work(true); // the retry has a fresh budget
        expect(w.macs[0]!.tag).toBe(aud);
      } finally { vi.useRealTimers(); }
    });

    it('a Work DNS record is read AFTER the claim, by exact name: a record made since the run started is still withdrawn', async () => {
      const w = world({ macs: [{}, { epochOk: false, edge: 'dirty' }] });
      // while Mac 1 is being provisioned, a previous holder of Mac 2 leaves its Work record behind (the run's first list could not have seen it)
      w.after(`PUT /tunnels/${tid}/configurations`, () => { w.dns.push({ id: '4'.repeat(32), name: 'work-' + label2 + '.atumplatform.com', type: 'CNAME', content: tid2 + '.cfargotunnel.com', comment: 'atum-work-test-' + device2, created_on: '2000-01-01' }); });
      await w.provisioner().work(true);
      expect(w.dns.filter(o => o.name === 'work-' + label2 + '.atumplatform.com')).toEqual([]);
      expect(w.macs[1]!.edge).toBe('none');
      expect(w.ops.some(o => o.key === 'LIST /dns')).toBe(true);
    });

    it('prepare (SSH): a configuration read that outlived the route lease does not write its stale snapshot', async () => {
      const w = world();
      await w.provisioner().work(true);
      const workRule = workIngressRule(w.host(w.macs[0]!), socket);
      w.macs[0]!.lease = 0;
      // a newer holder (the sweep's cleanup or a newer begin) owns the route while prepare's read is in flight, and the configuration changed under it
      w.after(`GET /tunnels/${tid}/configurations`, w.takeover(w.macs[0]!, () => { w.configs.set(tid, { ingress: [newerSsh, workRule, catchAll] }); }));
      await expect(w.provisioner().prepare(owner, device)).rejects.toMatchObject({ status: 503 });
      expect(w.configs.get(tid)!.ingress).toEqual([newerSsh, workRule, catchAll]);
      expect(w.calls.filter(c => c.method === 'PUT' && c.path.includes('configurations') && c.body.config.ingress.some((r: IngressRule) => r.service === 'ssh://localhost:22'))).toHaveLength(1); // only the Work pass's own earlier write
    });
  });

  describe('Cloudflare request bound', () => {
    it('a request that never answers is aborted at the configured timeout and fails typed', async () => {
      const env = { ATUM_MAC_CLOUDFLARE_API_TOKEN: 't', ATUM_MAC_CLOUDFLARE_ACCOUNT_ID: 'a'.repeat(32), ATUM_MAC_CLOUDFLARE_ZONE_ID: 'b'.repeat(32) } as unknown as NodeJS.ProcessEnv;
      const seen: AbortSignal[] = [];
      const hang = (async (_url: unknown, init?: RequestInit) => { const signal = init!.signal as AbortSignal; seen.push(signal); return new Promise((_resolve, reject) => { signal.addEventListener('abort', () => reject(signal.reason)); }); }) as unknown as typeof fetch;
      await expect(cloudflare(env, hang, 20).call('GET', '/x')).rejects.toBeInstanceOf(CfFailure);
      expect(seen).toHaveLength(1);
      expect(seen[0]!.aborted).toBe(true);
    });
    it('the request timeout plus one Mac budget stays far below the route lease', () => {
      expect(CF_REQUEST_TIMEOUT_MS + WORK_MAC_BUDGET_MS).toBeLessThanOrEqual(ROUTE_LEASE_MS / 2);
      expect(CF_REQUEST_TIMEOUT_MS).toBeLessThan(WORK_MAC_BUDGET_MS);
    });
  });

  describe('429 and quota', () => {
    it('a 429 ends the run: the next Mac is not touched, the lease is released, the failure is typed', async () => {
      const w = world({ macs: [{}, {}] });
      w.failOn(`PUT /tunnels/${tid}/configurations`, () => new CfFailure(false, 429));
      await expect(w.provisioner().work(true)).rejects.toMatchObject({ status: 503, reason: 'mac_route_unavailable' });
      expect(w.calls.some(c => c.path.includes(tid2))).toBe(false);
      expect(w.rpcs.filter(r => r.name === 'work_route_claim')).toHaveLength(1);
      expect(w.macs[0]!.lease).toBeLessThanOrEqual(Date.now());
      const result = await w.provisioner().work(true);
      expect(result.stopped).toBeNull();
      expect(w.macs.every(m => m.tag === aud)).toBe(true);
    });
    it('a DNS quota error raises the shared capacity alert with the claim fence, stops the run and reports capacity', async () => {
      const w = world({ macs: [{}, {}] });
      w.failOn('POST /dns', () => new CfFailure(true, 400));
      let thrown: any;
      try { await w.provisioner().work(true); } catch (error) { thrown = error; }
      expect(thrown).toMatchObject({ status: 503, reason: 'mac_route_capacity' });
      expect(thrown.result.stopped).toBe('quota');
      const step = w.rpcs.find(r => r.name === 'mac_route_step')!;
      expect(step.args).toMatchObject({ p_device: device, p_action: 'quota' });
      expect(step.args.p_fence).toBe(w.macs[0]!.fence);
      expect(w.rpcs.filter(r => r.name === 'work_route_claim')).toHaveLength(1);
      expect(w.macs[0]!.tag).toBeNull();
    });
  });

  describe('orphan sweep', () => {
    const old = (o: Partial<CfObject>): CfObject => ({ id: 'e'.repeat(32), name: 'work-' + 'd'.repeat(32) + '.atumplatform.com', type: 'CNAME', content: tid2 + '.cfargotunnel.com', comment: 'atum-work-test-' + device2, created_on: '2000-01-01', ...o });
    it('removes an old Work record whose Mac route is gone, keeps live, young, foreign and other-environment records', async () => {
      const w = world();
      await w.provisioner().work(true);
      const live = w.dns.find(o => o.name === w.host(w.macs[0]!))!.id;
      w.dns.push(old({}), old({ id: '7'.repeat(32), name: 'work-' + 'e'.repeat(32) + '.atumplatform.com', created_on: new Date().toISOString() }),
        old({ id: '6'.repeat(32), name: 'work-' + 'f'.repeat(32) + '.atumplatform.com', comment: 'atum-work-staging-' + device2 }),
        old({ id: '5'.repeat(32), name: 'work-' + '1'.repeat(32) + '.atumplatform.com', comment: 'handmade' }));
      expect((await w.provisioner().sweep()).actions).toEqual([{ kind: 'dns', id: 'e'.repeat(32) }]);
      const before = w.calls.length;
      await w.provisioner().sweep(true);
      expect(w.calls.slice(before).filter(c => c.method === 'DELETE').map(c => c.path)).toEqual(['/dns/' + 'e'.repeat(32)]);
      expect(w.dns.some(o => o.id === live)).toBe(true);
      expect(w.dns.map(o => o.id)).toEqual(expect.arrayContaining(['7'.repeat(32), '6'.repeat(32), '5'.repeat(32)]));
    });
  });
});
