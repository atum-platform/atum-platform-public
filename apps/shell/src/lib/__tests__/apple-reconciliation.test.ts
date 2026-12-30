// @vitest-environment node
import { generateKeyPairSync } from 'node:crypto';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { APIError, APIException, AppStoreServerAPIClient } from '@apple/app-store-server-library';
import { appleNotifications, applePurchases, appleRpcError, recordAppleNotification, type AppleEnvironment } from '@/lib/apple-purchases';
import { runAppleReconciliation, appleHistoryWindow } from '@/lib/apple-reconciliation';
import { appleServerApi, appleServerApiCredentials, type AppleServerApi } from '@/lib/apple-server-api';
import { MatrixAuthorityError, type Rpc } from '@/lib/matrix-authority';
import { SIGNED_AT, notification, signApple, testPki, testVerifier, transaction } from './apple-test-pki';

vi.mock('server-only', () => ({}));
afterEach(() => { vi.useRealTimers(); vi.unstubAllEnvs(); vi.restoreAllMocks(); });

const pki = testPki();
const verifier = testVerifier(pki);
const owner = { issuer: 'https://mas.example/', subject: 'owner', principal: '20000000-0000-4000-8000-000000000001' };
const post = (signedPayload: string) => new Request('https://api.example/api/payments/apple/notifications',
  { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ signedPayload }) });
type Call = { name: string; args: Record<string, unknown> };
function recorder(answer: (call: Call) => unknown = () => ({ recorded: true })) {
  const calls: Call[] = [];
  const rpc: Rpc = async (name, args) => { const call = { name, args }; calls.push(call); return answer(call); };
  return { calls, rpc, v12: () => calls.filter(c => c.name === 'apple_record_transaction_v12') };
}
const signedNotice = (type: string, environment: 'Sandbox' | 'Production', tx?: Record<string, unknown>,
  overrides: Record<string, unknown> = {}, data: Record<string, unknown> = {}) => {
  const body = notification(type, environment, overrides, tx ? { signedTransactionInfo: signApple(pki, transaction(tx)), ...data } : data);
  return { body, jws: signApple(pki, body) };
};
const quiet = () => vi.spyOn(console, 'warn').mockImplementation(() => {});

describe('official SignedDataVerifier over an Apple-shaped test chain', () => {
  it.each([['production', 'Production'], ['production', 'Sandbox'], ['sandbox', 'Sandbox']] as const)(
    'records a %s-server V2 TEST delivery signed for %s as metadata only', async (server, environment) => {
      const { body, jws } = signedNotice('TEST', environment);
      const f = recorder();
      const response = await appleNotifications(post(jws), f.rpc, () => server, verifier);
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ recorded: true });
      expect(f.calls).toEqual([{ name: 'apple_record_transaction_v12', args: { p_server_environment: server,
        p_environment: environment.toLowerCase(), p_caller: null, p_transaction: null,
        p_notification: { notificationUUID: body.notificationUUID, notificationType: 'TEST', signedDate: SIGNED_AT,
          subtype: null, version: '2.0' } } }]);
    });

  it('verifies a Sandbox purchase JWS end to end for an allowlisted owner on the production server', async () => {
    const f = recorder(call => call.name === 'apple_sandbox_eligible' ? true : { transactionId: '2000000123456789',
      state: 'credited', finish: true, credited: { paidMicroProtons: 0, bonusMicroProtons: 100 },
      balances: { paid: 0, earned: 0, promo: 100, available: 100, held: 0 } });
    const request = new Request('https://api.example/api/matrix/v1/store/apple/transactions', { method: 'POST',
      headers: { 'content-type': 'application/json' }, body: JSON.stringify({ signedTransaction: signApple(pki, transaction()) }) });
    const response = await applePurchases(f.rpc, () => 'production', verifier)(owner, request, { kind: 'apple-purchases', action: 'transactions' });
    expect(response).toMatchObject({ state: 'credited' });
    expect(f.v12()[0]?.args).toMatchObject({ p_environment: 'sandbox', p_transaction: { environment: 'Sandbox', storefront: 'VNM' } });
  });

  it.each([
    ['wrong bundle', () => signedNotice('TEST', 'Sandbox', undefined, {}, { bundleId: 'com.example.other' }).jws, 'sandbox', 422, 'wrong_bundle'],
    ['wrong production app id', () => signedNotice('TEST', 'Production', undefined, {}, { appAppleId: 1234 }).jws, 'production', 422, 'wrong_bundle'],
    ['Production notice on a Sandbox server', () => signedNotice('TEST', 'Production').jws, 'sandbox', 409, 'environment_mismatch'],
    ['untrusted chain', () => signApple(testPki('Impostor'), notification('TEST', 'Sandbox')), 'sandbox', 422, 'invalid_signature'],
    ['tampered payload', () => { const [h, , s] = signedNotice('TEST', 'Sandbox').jws.split('.');
      return [h, Buffer.from(JSON.stringify(notification('TEST', 'Sandbox'))).toString('base64url'), s].join('.'); }, 'sandbox', 422, 'invalid_signature'],
  ] as const)('refuses %s before any ledger RPC', async (_label, jws, server, status, reason) => {
    quiet();
    const f = recorder();
    const response = await appleNotifications(post(jws()), f.rpc, () => server as AppleEnvironment, verifier);
    expect(response.status).toBe(status);
    expect(await response.json()).toEqual({ error: `matrix_${status}`, details: { reason } });
    expect(f.calls).toEqual([]);
  });

  it('refuses a signed transaction for another bundle inside a verified envelope', async () => {
    quiet();
    const notice = notification('ONE_TIME_CHARGE', 'Sandbox', {},
      { signedTransactionInfo: signApple(pki, transaction({ bundleId: 'com.example.other' })) });
    const f = recorder();
    const response = await appleNotifications(post(signApple(pki, notice)), f.rpc, () => 'sandbox', verifier);
    expect(response.status).toBe(422);
    expect(f.calls).toEqual([]);
  });
});

describe('durable acknowledgement', () => {
  it('retries the same notice after a failed DB commit and acknowledges only the durable record', async () => {
    const warn = quiet();
    const { body, jws } = signedNotice('ONE_TIME_CHARGE', 'Sandbox', {});
    let attempt = 0;
    const f = recorder(() => { attempt += 1; if (attempt === 1) throw appleRpcError({ message: 'commit failed', code: '40001' }); return { recorded: true }; });
    const first = await appleNotifications(post(jws), f.rpc, () => 'sandbox', verifier);
    expect(first.status).toBe(503);
    expect(warn).toHaveBeenCalledOnce();
    const retry = await appleNotifications(post(jws), f.rpc, () => 'sandbox', verifier);
    expect(retry.status).toBe(200);
    // Apple's retry carries the same UUID; SQL deduplicates on it.
    expect(f.v12().map(c => (c.args.p_notification as { notificationUUID: string }).notificationUUID))
      .toEqual([body.notificationUUID, body.notificationUUID]);
  });

  it('never acknowledges an RPC result that is not a durable record', async () => {
    quiet();
    const f = recorder(() => ({ recorded: false }));
    expect((await appleNotifications(post(signedNotice('ONE_TIME_CHARGE', 'Sandbox', {}).jws), f.rpc, () => 'sandbox', verifier)).status).toBe(503);
  });
});

describe('refund edges forward verified facts', () => {
  it.each([
    ['full', 'REFUND', { revocationDate: SIGNED_AT - 1000, revocationReason: 0, revocationType: 'REFUND_FULL', revocationPercentage: 100000 }],
    ['partial', 'REFUND', { revocationDate: SIGNED_AT - 1000, revocationReason: 1, revocationType: 'REFUND_PRORATED', revocationPercentage: 40000 }],
    ['legacy full without type', 'REFUND', { revocationDate: SIGNED_AT - 1000, revocationReason: 0 }],
    ['reversed', 'REFUND_REVERSED', {}],
  ] as const)('%s refund reaches the ledger RPC with Apple\'s exact revocation facts', async (_label, type, facts) => {
    const { body, jws } = signedNotice(type, 'Sandbox', facts);
    const f = recorder();
    expect((await appleNotifications(post(jws), f.rpc, () => 'production', verifier)).status).toBe(200);
    const call = f.v12()[0]!.args;
    expect(call).toMatchObject({ p_environment: 'sandbox', p_caller: null,
      p_notification: { notificationUUID: body.notificationUUID, notificationType: type } });
    const sent = call.p_transaction as Record<string, unknown>;
    for (const key of ['revocationDate', 'revocationReason', 'revocationType', 'revocationPercentage'] as const)
      expect(sent[key]).toBe((facts as Record<string, unknown>)[key]);
    expect(JSON.stringify(call)).not.toContain(jws);
  });

  it('duplicate refund deliveries are acknowledged each time and keep one notification identity', async () => {
    const { body, jws } = signedNotice('REFUND', 'Sandbox', { revocationDate: SIGNED_AT - 1000, revocationType: 'REFUND_FULL', revocationPercentage: 100000 });
    const seen = new Set<string>();
    const f = recorder(call => { seen.add((call.args.p_notification as { notificationUUID: string }).notificationUUID); return { recorded: true }; });
    for (let i = 0; i < 3; i += 1) expect((await appleNotifications(post(jws), f.rpc, () => 'sandbox', verifier)).status).toBe(200);
    expect([...seen]).toEqual([body.notificationUUID]);
  });

  it('a refund notice without signed transaction facts is retried, never guessed', async () => {
    quiet();
    const f = recorder();
    const response = await appleNotifications(post(signedNotice('REFUND', 'Sandbox').jws), f.rpc, () => 'sandbox', verifier);
    expect(response.status).toBe(503);
    expect(f.calls).toEqual([]);
  });
});

function fakeApi(pages: { notificationHistory?: { signedPayload?: string }[]; hasMore?: boolean; paginationToken?: string }[] = [],
  info: (id: string) => Promise<{ signedTransactionInfo?: string }> = async () => ({})) {
  const history = vi.fn(async (token: string | null) => pages[token === null ? 0 : Number(token)] ?? { notificationHistory: [], hasMore: false });
  const api = { getNotificationHistory: history, getTransactionInfo: vi.fn(info) } satisfies AppleServerApi;
  return { api, history, info: api.getTransactionInfo as unknown as ReturnType<typeof vi.fn> };
}
const now = () => SIGNED_AT + 3_600_000;

describe('missed-notice recovery through Get Notification History', () => {
  it('feeds every page through the same verified handler and ledger RPC', async () => {
    const refund = signedNotice('REFUND', 'Sandbox', { revocationDate: SIGNED_AT - 1000, revocationType: 'REFUND_PRORATED', revocationPercentage: 40000 });
    const charge = signedNotice('ONE_TIME_CHARGE', 'Sandbox', { transactionId: '2000000000000002', originalTransactionId: '2000000000000002' });
    const test = signedNotice('TEST', 'Sandbox');
    const { api, history } = fakeApi([
      { notificationHistory: [{ signedPayload: refund.jws }, { signedPayload: test.jws }], hasMore: true, paginationToken: '1' },
      { notificationHistory: [{ signedPayload: charge.jws }], hasMore: false },
    ]);
    const f = recorder(call => call.name === 'apple_sandbox_eligible' ? true : { recorded: true });
    const report = await runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api, verifier, now, transactions: false });
    expect(report).toEqual({ ok: true, serverEnvironment: 'sandbox', transactions: null, history: { sandbox:
      { complete: true, pages: 2, fetched: 3, recorded: 3, refused: 0, failed: 0, apiError: null } } });
    expect(history.mock.calls).toEqual([
      [null, { startDate: now() - 4 * 86_400_000, endDate: now() }],
      ['1', { startDate: now() - 4 * 86_400_000, endDate: now() }],
    ]);
    expect(f.v12().map(c => (c.args.p_notification as { notificationUUID: string }).notificationUUID))
      .toEqual([refund.body.notificationUUID, test.body.notificationUUID, charge.body.notificationUUID]);
    expect(f.v12()[0]!.args.p_transaction).toMatchObject({ revocationType: 'REFUND_PRORATED', revocationPercentage: 40000 });
  });

  it('a second run over the same window replays identical notice identities (SQL dedupes by UUID)', async () => {
    const charge = signedNotice('ONE_TIME_CHARGE', 'Sandbox', {});
    const { api } = fakeApi([{ notificationHistory: [{ signedPayload: charge.jws }], hasMore: false }]);
    const recorded = new Map<string, number>();
    const f = recorder(call => {
      const id = (call.args.p_notification as { notificationUUID: string }).notificationUUID;
      recorded.set(id, (recorded.get(id) ?? 0) + 1); return { recorded: true };
    });
    for (let i = 0; i < 2; i += 1)
      expect((await runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api, verifier, now, transactions: false })).ok).toBe(true);
    expect([...recorded.entries()]).toEqual([[charge.body.notificationUUID, 2]]);
  });

  it('counts refusals without stopping, and reports RPC/API failures for retry', async () => {
    quiet();
    const good = signedNotice('TEST', 'Sandbox');
    const wrongBundle = signedNotice('TEST', 'Sandbox', undefined, {}, { bundleId: 'com.example.other' });
    const failing = signedNotice('ONE_TIME_CHARGE', 'Sandbox', {});
    const { api } = fakeApi([{ notificationHistory: [{ signedPayload: wrongBundle.jws }, {}, { signedPayload: good.jws },
      { signedPayload: failing.jws }], hasMore: true, paginationToken: '1' }]);
    vi.mocked(api.getNotificationHistory).mockImplementation(async token => {
      if (token === null) return { notificationHistory: [{ signedPayload: wrongBundle.jws }, {}, { signedPayload: good.jws }, { signedPayload: failing.jws }], hasMore: true, paginationToken: '1' };
      throw new APIException(429, APIError.RATE_LIMIT_EXCEEDED, 'slow down');
    });
    const f = recorder(call => { if ((call.args.p_notification as { notificationType: string }).notificationType === 'ONE_TIME_CHARGE') throw appleRpcError({ message: 'x', code: '40001' }); return { recorded: true }; });
    const report = await runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api, verifier, now, transactions: false });
    expect(report.ok).toBe(false);
    expect(report.history.sandbox).toEqual({ complete: false, pages: 1, fetched: 4, recorded: 1, refused: 2, failed: 2, apiError: 4290000 });
  });

  it('a Production-configured server recovers only signed Sandbox notices', async () => {
    const sandboxNotice = signedNotice('TEST', 'Sandbox');
    const productionNotice = signedNotice('TEST', 'Production');
    const { api } = fakeApi([{ notificationHistory: [{ signedPayload: productionNotice.jws }, { signedPayload: sandboxNotice.jws }] }]);
    const f = recorder();
    const report = await runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'production', api: () => api, verifier, now, transactions: false });
    expect(report.history).toEqual({ sandbox: { complete: true, pages: 1, fetched: 2, recorded: 1, refused: 1, failed: 0, apiError: null } });
    expect(f.v12().map(call => call.args.p_environment)).toEqual(['sandbox']);
  });

  it('validates the operator window against Apple\'s 30-day Sandbox limit', () => {
    expect(appleHistoryWindow(now(), now() - 1000, now())).toEqual({ startDate: now() - 1000, endDate: now() });
    expect(appleHistoryWindow(now(), now() - 30 * 86_400_000).endDate).toBe(now());
    for (const [start, end] of [[now() - 31 * 86_400_000, now()], [now(), now() - 1], [now() - 1, now() + 1], [1.5, now()]])
      expect(() => appleHistoryWindow(now(), start, end)).toThrow(MatrixAuthorityError);
  });

  it('rejects the entire plan before replay when the candidate limit is invalid', async () => {
    const { api, history } = fakeApi();
    const f = recorder();
    await expect(runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox',
      api: () => api, now, transactions: { limit: 501 } })).rejects.toMatchObject({ status: 400 });
    expect(history).not.toHaveBeenCalled();
    expect(f.calls).toEqual([]);
  });

  it('reports a stalled Apple read as retryable without settling any notice', async () => {
    vi.useFakeTimers();
    const { api, history } = fakeApi();
    history.mockImplementation(() => new Promise(() => {}));
    const f = recorder();
    const run = runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api,
      now, deadline: now() + 2000, transactions: false });
    await vi.advanceTimersByTimeAsync(2000);
    expect((await run).history.sandbox).toMatchObject({ complete: false, pages: 0, failed: 1 });
    expect(f.calls).toEqual([]);
  });

  it.each(['verifyAndDecodeNotification', 'verifyAndDecodeTransaction'] as const)(
    'reports incomplete history when %s runs out of job time and ignores its late result', async method => {
      vi.useFakeTimers();
      vi.setSystemTime(now());
      const { jws } = signedNotice('ONE_TIME_CHARGE', 'Sandbox', {});
      const { api } = fakeApi([{ notificationHistory: [{ signedPayload: jws }] }]);
      const sdk = verifier('sandbox');
      const verify = sdk[method].bind(sdk);
      vi.spyOn(sdk, method).mockImplementation(async signed => {
        await new Promise(resolve => setTimeout(resolve, 3000));
        return verify(signed);
      });
      const f = recorder();
      const run = runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api,
        verifier, deadline: now() + 2000, transactions: false });

      await vi.advanceTimersByTimeAsync(2000);
      expect((await run).history.sandbox).toMatchObject({ complete: false, fetched: 1, recorded: 0, failed: 1 });
      await vi.advanceTimersByTimeAsync(1000);
      expect(f.calls).toEqual([]);
    });
});

describe('stuck-purchase reconciliation through Get Transaction Info', () => {
  const candidate = (state: string, supportReason: string | null, transactionId = '2000000123456789', environment = 'sandbox') =>
    ({ environment, transactionId, state, supportReason });
  const run = (rows: unknown[], info: (id: string) => Promise<{ signedTransactionInfo?: string }>, answer: (call: Call) => unknown) => {
    const { api, info: infoCalls } = fakeApi([], info);
    const pending = [...rows];
    const f = recorder(call => call.name === 'apple_reconciliation_candidates'
      ? pending.splice(0, Number(call.args.p_limit)) : answer(call));
    return { f, infoCalls, report: runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'production', api: () => api, verifier, now, history: false }) };
  };

  it('reopened-after-reversal purchase is redelivered and credited exactly once through the existing RPC', async () => {
    const { f, infoCalls, report } = run([candidate('received', 'reversal_redelivery_required')],
      async () => ({ signedTransactionInfo: signApple(pki, transaction()) }),
      () => ({ transactionId: '2000000123456789', state: 'credited_to_other_account', creditApplied: true,
        finish: true, credited: null, balances: null }));
    expect((await report).transactions).toEqual({ complete: true, checked: 1, credited: 1, alreadyCredited: 0, revoked: 0,
      flagged: 0, notFound: 0, refused: 0, failed: 0 });
    expect(infoCalls).toHaveBeenCalledExactlyOnceWith('2000000123456789');
    expect(f.calls.map(({ name }) => name)).toEqual([
      'apple_reconciliation_candidates', 'apple_record_transaction_v12', 'apple_reconciliation_candidates',
    ]);
    expect(f.calls[0]).toEqual({ name: 'apple_reconciliation_candidates', args: { p_limit: 1 } });
    expect(f.v12()).toHaveLength(1);
    expect(f.v12()[0]!.args).toMatchObject({ p_server_environment: 'production', p_environment: 'sandbox', p_caller: null,
      p_notification: null, p_transaction: { transactionId: '2000000123456789', environment: 'Sandbox' } });
    expect(f.v12()[0]!.args.p_transaction).not.toHaveProperty('revocationDate');
  });

  it.each([
    { state: 'credited_to_other_account', creditApplied: false },
    { state: 'already_credited' },
  ])('counts an existing credit from settlement even when the candidate was still received', async outcome => {
    const { report } = run([candidate('received', 'reversal_redelivery_required')],
      async () => ({ signedTransactionInfo: signApple(pki, transaction()) }), () => outcome);
    expect((await report).transactions).toMatchObject({ credited: 0, alreadyCredited: 1, failed: 0 });
  });

  it('reports an ambiguous credit response from a pre-0581 database as a failure', async () => {
    const { report } = run([candidate('received', null)],
      async () => ({ signedTransactionInfo: signApple(pki, transaction()) }),
      () => ({ state: 'credited_to_other_account' }));
    expect(await report).toMatchObject({ ok: false, transactions: { credited: 0, alreadyCredited: 0, failed: 1 } });
  });

  it('zero-debit refund needing reconciliation submits Apple\'s current verified revocation facts', async () => {
    const facts = { revocationDate: SIGNED_AT - 5000, revocationReason: 0, revocationType: 'REFUND_PRORATED', revocationPercentage: 25000 };
    const { f, report } = run([candidate('revoked', 'refund_reconciliation_required')],
      async () => ({ signedTransactionInfo: signApple(pki, transaction(facts)) }),
      () => ({ transactionId: '2000000123456789', state: 'revoked', finish: true, credited: null, balances: null }));
    expect((await report).transactions).toMatchObject({ checked: 1, revoked: 1, failed: 0 });
    expect(f.v12()[0]!.args).toMatchObject({ p_notification: null, p_transaction: facts });
  });

  it.each([
    ['Apple does not know the transaction', async () => { throw new APIException(404, APIError.TRANSACTION_ID_NOT_FOUND, 'nope'); }, 'notFound'],
    ['Apple returns no signed info', async () => ({}), 'notFound'],
    ['Apple answers for another transaction', async () => ({ signedTransactionInfo: signApple(pki, transaction({ transactionId: '2000000000000999' })) }), 'refused'],
    ['the signed info does not verify', async () => ({ signedTransactionInfo: signApple(testPki('Impostor'), transaction()) }), 'refused'],
    ['the API is unavailable', async () => { throw new APIException(503, APIError.GENERAL_INTERNAL_RETRYABLE, 'later'); }, 'failed'],
  ] as const)('unknown stays flagged when %s: no ledger RPC', async (_label, info, bucket) => {
    const { f, report } = run([candidate('needs_support', 'purchase_check_failed')], info, () => { throw new Error('unexpected'); });
    const result = await report;
    expect(result.transactions![bucket]).toBe(1);
    expect(result.ok).toBe(bucket !== 'failed');
    expect(f.v12()).toEqual([]);
  });

  it('refuses a Production candidate before any Apple lookup', async () => {
    const { infoCalls, report } = run([candidate('needs_support', 'purchase_check_failed', '2000000000000777', 'production')],
      async () => ({}), () => { throw new Error('unexpected'); });
    await expect(report).rejects.toMatchObject({ status: 503 });
    expect(infoCalls).not.toHaveBeenCalled();
  });

  it('a Sandbox purchase whose owner left the allowlist is refused, not credited', async () => {
    const { report } = run([candidate('received', 'reversal_redelivery_required')],
      async () => ({ signedTransactionInfo: signApple(pki, transaction()) }),
      () => { throw appleRpcError({ message: 'apple_environment_mismatch', code: 'P0001' }); });
    expect((await report).transactions).toMatchObject({ refused: 1, credited: 0, failed: 0 });
  });

  it('a malformed candidate queue fails closed before any Apple call', async () => {
    const { infoCalls, report } = run([{ environment: 'sandbox', transactionId: 'not-a-number', state: 'received', supportReason: null }],
      async () => ({}), () => ({}));
    await expect(report).rejects.toMatchObject({ status: 503 });
    expect(infoCalls).not.toHaveBeenCalled();
  });

  it('reports incomplete work when a settlement commits after the deadline', async () => {
    let clock = now();
    const { api } = fakeApi([], async () => ({ signedTransactionInfo: signApple(pki, transaction()) }));
    const f = recorder(call => call.name === 'apple_reconciliation_candidates'
      ? [candidate('received', null)]
      : (clock += 10_000, { state: 'credited_to_other_account', creditApplied: true }));
    const report = await runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api, verifier,
      now: () => clock, deadline: now() + 5_000, history: false });
    expect(report.ok).toBe(false);
    expect(report.transactions).toMatchObject({ complete: false, checked: 1, credited: 1 });
    expect(f.calls.filter(c => c.name === 'apple_reconciliation_candidates')).toHaveLength(1);
  });

  it('leaves untouched support rows claimable on an immediate rerun after a lookup times out', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(now());
    const ids = ['2000000000000001', '2000000000000002', '2000000000000003'];
    const pending = ids.map(id => candidate('needs_support', 'purchase_check_failed', id));
    const { api, info } = fakeApi([], async id => {
      if (id === ids[0]) await new Promise(resolve => setTimeout(resolve, 10_000));
      return {};
    });
    // A claim removes each returned row from the queue for both runs.
    const f = recorder(call => {
      expect(call.name).toBe('apple_reconciliation_candidates');
      return pending.splice(0, Number(call.args.p_limit));
    });
    const options = { rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api, verifier, history: false } as const;
    const first = runAppleReconciliation({ ...options, deadline: Date.now() + 2_000 });

    await vi.advanceTimersByTimeAsync(2_000);
    expect(await first).toMatchObject({ ok: false, transactions: { complete: false, checked: 1, failed: 1 } });
    expect(info).toHaveBeenCalledExactlyOnceWith(ids[0]);
    expect(f.calls).toEqual([{ name: 'apple_reconciliation_candidates', args: { p_limit: 1 } }]);

    const retry = await runAppleReconciliation({ ...options, deadline: Date.now() + 2_000 });
    expect(retry).toMatchObject({ ok: true, transactions: { complete: true, checked: 2, notFound: 2 } });
    expect(info.mock.calls).toEqual(ids.map(id => [id]));
  });

  it('stops claiming after the requested number of lookups', async () => {
    const pending = [candidate('received', null), candidate('needs_support', 'purchase_check_failed', '2000000000000002')];
    const { api, info } = fakeApi([], async () => ({}));
    const f = recorder(call => pending.splice(0, Number(call.args.p_limit)));
    const report = await runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api,
      history: false, transactions: { limit: 1 } });
    expect(report.transactions).toMatchObject({ complete: true, checked: 1, notFound: 1 });
    expect(info).toHaveBeenCalledExactlyOnceWith('2000000123456789');
    expect(f.calls).toHaveLength(1);
  });

  it('reports incomplete transactions when verification runs out of job time and ignores its late result', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(now());
    const signedTransactionInfo = signApple(pki, transaction());
    const { api } = fakeApi([], async () => ({ signedTransactionInfo }));
    const sdk = verifier('sandbox');
    const verify = sdk.verifyAndDecodeTransaction.bind(sdk);
    vi.spyOn(sdk, 'verifyAndDecodeTransaction').mockImplementation(async signed => {
      await new Promise(resolve => setTimeout(resolve, 3000));
      return verify(signed);
    });
    const f = recorder(call => call.name === 'apple_reconciliation_candidates' ? [candidate('received', null)] : {});
    const run = runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'sandbox', api: () => api,
      verifier, deadline: now() + 2000, history: false });

    await vi.advanceTimersByTimeAsync(2000);
    expect((await run).transactions).toMatchObject({ complete: false, checked: 1, credited: 0, failed: 1 });
    await vi.advanceTimersByTimeAsync(1000);
    expect(f.v12()).toEqual([]);
  });
});

const testKey = () => generateKeyPairSync('ec', { namedCurve: 'prime256v1' }).privateKey.export({ type: 'pkcs8', format: 'pem' }).toString();
const keyEnv = (overrides: Record<string, string | undefined> = {}) => ({ ATUM_APPLE_IAP_KEY_ID: 'ABCDE12345',
  ATUM_APPLE_IAP_ISSUER_ID: '57246542-96fe-1a63-e053-0824d011072a', ATUM_APPLE_IAP_PRIVATE_KEY: testKey(), ...overrides });

describe('official App Store Server API client', () => {
  it('builds a Sandbox AppStoreServerAPIClient that signs its own ES256 bearer token', async () => {
      const client = appleServerApi(keyEnv());
      expect(client).toBeInstanceOf(AppStoreServerAPIClient);
      const fetch = vi.spyOn(client as unknown as { makeFetchRequest: (...args: unknown[]) => Promise<unknown> }, 'makeFetchRequest')
        .mockResolvedValue({ ok: true, json: async () => ({ notificationHistory: [], hasMore: false }) });
      await client.getNotificationHistory(null, { startDate: 1, endDate: 2 });
      const [path, , method, body, headers] = fetch.mock.calls[0] as [string, URLSearchParams, string, string, Record<string, string>];
      expect([path, method, JSON.parse(body)]).toEqual(['/inApps/v1/notifications/history', 'POST', { startDate: 1, endDate: 2 }]);
      expect((client as unknown as { urlBase: string }).urlBase).toBe('https://api.storekit-sandbox.apple.com');
      const [header, payload] = headers.Authorization!.replace(/^Bearer /u, '').split('.').slice(0, 2)
        .map(part => JSON.parse(Buffer.from(part, 'base64url').toString('utf8')));
      expect(header).toMatchObject({ alg: 'ES256', kid: 'ABCDE12345' });
      expect(payload).toMatchObject({ iss: '57246542-96fe-1a63-e053-0824d011072a', aud: 'appstoreconnect-v1', bid: 'com.atum.mobile' });
    });

  it('accepts a single-line escaped PEM from the secret store', () => {
    const env = keyEnv();
    expect(() => appleServerApiCredentials({ ...env, ATUM_APPLE_IAP_PRIVATE_KEY: env.ATUM_APPLE_IAP_PRIVATE_KEY.replace(/\n/gu, '\\n') })).not.toThrow();
  });

  it.each([
    ['all unset', {}],
    ['missing key id', keyEnv({ ATUM_APPLE_IAP_KEY_ID: undefined })],
    ['missing issuer', keyEnv({ ATUM_APPLE_IAP_ISSUER_ID: '' })],
    ['missing key', keyEnv({ ATUM_APPLE_IAP_PRIVATE_KEY: undefined })],
    ['garbage key', keyEnv({ ATUM_APPLE_IAP_PRIVATE_KEY: '-----BEGIN PRIVATE KEY-----\nnot-a-key\n-----END PRIVATE KEY-----' })],
    ['RSA key', keyEnv({ ATUM_APPLE_IAP_PRIVATE_KEY: generateKeyPairSync('rsa', { modulusLength: 2048 }).privateKey.export({ type: 'pkcs8', format: 'pem' }).toString() })],
  ])('unset or malformed keys fail closed: %s', (_label, env) => {
    let thrown: unknown;
    try { appleServerApi(env); } catch (error) { thrown = error; }
    expect(thrown).toBeInstanceOf(MatrixAuthorityError);
    expect(thrown).toMatchObject({ status: 503, reason: 'unavailable' });
    expect(JSON.stringify(thrown) + String(thrown)).not.toContain('PRIVATE KEY');
  });

  it('reconciliation refuses before any RPC when the server has no key, while Phase 1 webhooks still verify', async () => {
    for (const name of ['ATUM_APPLE_IAP_KEY_ID', 'ATUM_APPLE_IAP_ISSUER_ID', 'ATUM_APPLE_IAP_PRIVATE_KEY']) vi.stubEnv(name, '');
    const f = recorder();
    await expect(runAppleReconciliation({ rpc: f.rpc, serverEnvironment: 'production', verifier, now }))
      .rejects.toMatchObject({ status: 503, reason: 'unavailable' });
    expect(f.calls).toEqual([]);
    const outcome = await recordAppleNotification(signedNotice('TEST', 'Production').jws, f.rpc, 'production', verifier);
    expect(outcome).toEqual({ ok: true, notificationType: 'TEST' });
  });
});
