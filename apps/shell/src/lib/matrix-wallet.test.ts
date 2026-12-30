import assert from 'node:assert/strict';
import { test } from 'node:test';
import { MatrixAuthorityError } from './matrix-authority.ts';
import { matrixWallet, walletCursor, WALLET_PAGE_DEFAULT, WALLET_PAGE_MAX } from './matrix-wallet.ts';

const owner = { issuer: 'https://mas.example/', subject: 'owner', principal: '15100000-0000-4000-8000-00000000000a' };
const P = 1_000_000;
const wallet = { unit: 'micro_proton', balances: { paid: 100 * P, earned: 0, promo: 50_000 * P, held: 3 * P, available: 50_100 * P },
  allowance: { kind: 'founding', state: 'granted', amount: 50_000 * P, granted_at: '2026-09-29T15:22:53.276123+00:00' },
  checkout_open: false };
const row = (n: number, extra: Record<string, unknown> = {}) => ({
  id: `15100000-0000-4000-8000-${String(n).padStart(12, '0')}`, at: `2026-09-29T15:${String(59 - n).padStart(2, '0')}:00.123456+00:00`,
  kind: 'usage', status: 'charged', amount: -4 * P, reference: null, closed_at: '2026-09-29T15:59:59.5+00:00', ...extra });

function fixture(answer: (name: string, args: Record<string, unknown>) => unknown) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const read = matrixWallet(async (name, args) => { calls.push({ name, args }); return answer(name, args); });
  return { read, calls };
}
async function status(promise: Promise<unknown>): Promise<number> {
  try { await promise; return 200; }
  catch (error) { assert.ok(error instanceof MatrixAuthorityError, String(error)); return error.status; }
}

test('the wallet is read for the authenticated principal only, in micro-Protons', async () => {
  const f = fixture(() => wallet);
  assert.deepEqual(await f.read(owner, 'wallet', new URLSearchParams()), {
    unit: 'micro_proton', balances: { available: 50_100 * P, paid: 100 * P, earned: 0, promo: 50_000 * P, held: 3 * P },
    allowance: { kind: 'founding', state: 'granted', amount: 50_000 * P, grantedAt: '2026-09-29T15:22:53.276123+00:00' },
    checkoutOpen: false });
  assert.deepEqual(f.calls, [{ name: 'matrix_wallet', args: { p_owner: owner.principal } }]);
});

test('a deferred allowance, no allowance, and open checkout pass through as they are', async () => {
  const deferred = { ...wallet, allowance: { kind: 'standard', state: 'deferred', amount: 10_000 * P, granted_at: null }, checkout_open: true };
  const view = await fixture(() => deferred).read(owner, 'wallet', new URLSearchParams()) as any;
  assert.deepEqual(view.allowance, { kind: 'standard', state: 'deferred', amount: 10_000 * P, grantedAt: null });
  assert.equal(view.checkoutOpen, true);
  assert.equal((await fixture(() => ({ ...wallet, allowance: null })).read(owner, 'wallet', new URLSearchParams()) as any).allowance, null);
});

test('a client can name nothing on the wallet: no principal, account or anything else', async () => {
  for (const query of ['principal=15100000-0000-4000-8000-00000000000b', 'account=x', 'limit=1', 'p_owner=x']) {
    const f = fixture(() => wallet);
    assert.equal(await status(f.read(owner, 'wallet', new URLSearchParams(query))), 400, query);
    assert.equal(f.calls.length, 0, `${query} never reaches the database`);
  }
});

test('a malformed or impossible wallet is unavailable, never a number', async () => {
  const broken: unknown[] = [null, [], {}, { ...wallet, unit: 'proton' }, { ...wallet, checkout_open: 'no' },
    { ...wallet, balances: { ...wallet.balances, promo: -1 } },
    { ...wallet, balances: { ...wallet.balances, paid: 1.5 } },
    { ...wallet, balances: { ...wallet.balances, available: 1 } },
    { ...wallet, balances: { ...wallet.balances, held: undefined } },
    { ...wallet, balances: { ...wallet.balances, paid: 2 ** 60, available: 2 ** 60 + 50_000 * P } },
    { ...wallet, allowance: { ...wallet.allowance, kind: 'vip' } },
    { ...wallet, allowance: { ...wallet.allowance, state: 'maybe' } },
    { ...wallet, allowance: { ...wallet.allowance, amount: 0 } },
    { ...wallet, allowance: { ...wallet.allowance, granted_at: null } },
    { ...wallet, allowance: { kind: 'standard', state: 'deferred', amount: 1, granted_at: '2026-09-29T00:00:00Z' } }];
  for (const value of broken) assert.equal(await status(fixture(() => value).read(owner, 'wallet', new URLSearchParams())), 503,
    JSON.stringify(value));
});

test('the database decides refusals; anything else it throws is unavailable', async () => {
  assert.equal(await status(fixture(() => { throw new MatrixAuthorityError(403); }).read(owner, 'wallet', new URLSearchParams())), 403);
  assert.equal(await status(fixture(() => { throw new Error('connection refused: detail'); }).read(owner, 'wallet', new URLSearchParams())), 503);
  assert.equal(await status(fixture(() => { throw new MatrixAuthorityError(403); })
    .read(owner, 'wallet-history', new URLSearchParams())), 403);
});

test('the first page asks for one row more than it shows', async () => {
  const f = fixture(() => [row(1), row(2)]);
  assert.deepEqual(await f.read(owner, 'wallet-history', new URLSearchParams()), {
    entries: [1, 2].map(n => { const { closed_at, ...rest } = row(n); return { ...rest, closedAt: closed_at }; }), next: null });
  assert.deepEqual(f.calls, [{ name: 'matrix_wallet_history',
    args: { p_owner: owner.principal, p_limit: WALLET_PAGE_DEFAULT + 1, p_before_at: null, p_before_id: null } }]);
});

test('a full page carries a cursor that resumes exactly after its last row', async () => {
  const f = fixture((_, args) => args.p_before_id === null ? [row(1), row(2), row(3)] : [row(3)]);
  const first = await f.read(owner, 'wallet-history', new URLSearchParams('limit=2')) as any;
  assert.deepEqual(first.entries.map((e: any) => e.id), [row(1).id, row(2).id]);
  assert.equal(first.next, walletCursor(row(2)));
  const second = await f.read(owner, 'wallet-history', new URLSearchParams({ limit: '2', before: first.next })) as any;
  assert.deepEqual(second.entries.map((e: any) => e.id), [row(3).id]);
  assert.equal(second.next, null);
  // The cursor keeps the database's exact microseconds; a Date round trip would lose them.
  assert.deepEqual(f.calls[1]!.args, { p_owner: owner.principal, p_limit: 3, p_before_at: row(2).at, p_before_id: row(2).id });
});

test('a page is 1 to 100 rows, named once, and nothing else can be named', async () => {
  const bad = ['limit=0', `limit=${WALLET_PAGE_MAX + 1}`, 'limit=abc', 'limit=01', 'limit=1e2', 'limit=-1', 'limit=',
    'limit=2&limit=3', 'principal=15100000-0000-4000-8000-00000000000b', 'limit=2&account=x', 'before=',
    'before=not*base64', `before=${Buffer.from('[1,2]').toString('base64url')}`,
    `before=${Buffer.from(JSON.stringify(['2026-09-29T15:00:00Z', 'not-a-uuid'])).toString('base64url')}`,
    `before=${Buffer.from(JSON.stringify(['yesterday', row(1).id])).toString('base64url')}`,
    `before=${Buffer.from(JSON.stringify([row(1).at, row(1).id, 'x'])).toString('base64url')}`,
    `before=${'A'.repeat(257)}`,
    `before=${walletCursor(row(1))}&before=${walletCursor(row(2))}`];
  for (const query of bad) {
    const f = fixture(() => []);
    assert.equal(await status(f.read(owner, 'wallet-history', new URLSearchParams(query))), 400, query);
    assert.equal(f.calls.length, 0, `${query} never reaches the database`);
  }
  const f = fixture(() => []);
  assert.equal(await status(f.read(owner, 'wallet-history', new URLSearchParams(`limit=${WALLET_PAGE_MAX}`))), 200);
  assert.equal(f.calls[0]!.args.p_limit, WALLET_PAGE_MAX + 1);
});

test('malformed activity is unavailable, never a partial list', async () => {
  const broken: unknown[] = [null, {}, [row(1, { kind: 'gift' })], [row(1, { status: 'maybe' })], [row(1, { amount: 1.5 })],
    [row(1, { amount: '4' })], [row(1, { id: 'x' })], [row(1, { at: 'yesterday' })], [row(1, { reference: 7 })],
    [row(1, { reference: 'x'.repeat(201) })], [row(1, { closed_at: 'later' })], [row(1), row(2), row(3)]];
  for (const value of broken) assert.equal(await status(fixture(() => value)
    .read(owner, 'wallet-history', new URLSearchParams('limit=1'))), 503, JSON.stringify(value));
});

test('every kind and status the ledger reports passes through', async () => {
  const rows = [row(1, { kind: 'reversal', status: 'completed', amount: 4 * P, reference: '15100000-0000-4000-8000-0000000000aa',
    closed_at: null }), row(2, { kind: 'purchase', status: 'charged', amount: -20 * P, reference: 'order-151' }),
  row(3, { status: 'pending', amount: -3 * P, closed_at: null }), row(4, { status: 'released', amount: 0 }),
  row(5, { kind: 'topup', status: 'completed', amount: 100 * P, reference: 'payos-151', closed_at: null }),
  row(6, { kind: 'grant', status: 'completed', amount: 50_000 * P, reference: 'founding', closed_at: null }),
  row(7, { kind: 'sale', status: 'completed', amount: 14 * P, reference: 'order-151', closed_at: null }),
  row(8, { kind: 'agent_hire', status: 'completed', amount: -60_000 * P, reference: 'agent-seat:1', closed_at: null }),
  row(9, { kind: 'agent_hire_renewal', status: 'completed', amount: -60_000 * P, reference: 'agent-seat:2', closed_at: null }),
  row(10, { kind: 'company_transfer', status: 'completed', amount: -5 * P, reference: 'company-id', closed_at: null }),
  row(11, { reference: 'a'.repeat(64), closed_at: null })];
  const page = await fixture(() => rows).read(owner, 'wallet-history', new URLSearchParams('limit=11')) as any;
  assert.deepEqual(page.entries.map((e: any) => e.reference), rows.map(r => r.kind === 'usage' ? null : r.reference));
  assert.deepEqual(page.entries.map((e: any) => [e.kind, e.status, e.amount]), rows.map(r => [r.kind, r.status, r.amount]));
});

// Aggregation occurs in the database BEFORE its limit/cursor; this tests the public projection.
test('Apple history exposes whole purchases without bucket splits or internal references across pages', async () => {
  const entries = [row(1,{kind:'topup',status:'completed',amount:500_000*P,reference:null,closed_at:null}),
    row(2,{kind:'topup',status:'completed',amount:100_000*P,reference:null,closed_at:null})];
  const f = fixture((_,args) => args.p_before_id === null ? entries : entries.slice(1));
  const first = await f.read(owner,'wallet-history',new URLSearchParams('limit=1')) as any;
  const second = await f.read(owner,'wallet-history',new URLSearchParams({limit:'1',before:first.next})) as any;
  assert.deepEqual([...first.entries,...second.entries].map(e=>[e.kind,e.amount,e.reference]),
    [['topup',500_000*P,null],['topup',100_000*P,null]]);
  assert.equal(second.next,null);
});

test('wallet exposes a negative total without the internal bucket split', async () => {
  const answer={...wallet,balances:{paid:20,earned:0,promo:-100,available:-80,held:0}};
  const result=await fixture(()=>answer).read(owner,'wallet',new URLSearchParams(),new Headers({'X-Atum-Wallet-Projection':'1.3'})) as any;
  assert.deepEqual(result.balances,{available:-80,held:0});
  assert.doesNotMatch(JSON.stringify(result.balances),/paid|earned|promo|bonus|rate/i);
});

test('wallet reconciles mixed-sign buckets exactly across a large intermediate sum', async () => {
  for (const sign of [1, -1]) {
    const paid = sign * Number.MAX_SAFE_INTEGER;
    const available = sign * 2;
    const balances = { paid, earned: available, promo: -paid, available, held: 17 };
    const read = (total: number, header?: string) => fixture(() => ({
      ...wallet, balances: { ...balances, available: total },
    })).read(owner, 'wallet', new URLSearchParams(),
      header ? new Headers({ 'X-Atum-Wallet-Projection': header }) : undefined);
    for (const header of [undefined, '1.3', '1.4']) {
      const actual = await read(available, header) as { balances: unknown };
      assert.deepEqual(actual.balances, header === '1.3' ? { available, held: 17 }
        : { available: Math.max(0, available), paid: 0, earned: Math.max(0, available), promo: 0, held: 17 });
      assert.equal(await status(read(sign, header)), 503);
    }
  }
});
