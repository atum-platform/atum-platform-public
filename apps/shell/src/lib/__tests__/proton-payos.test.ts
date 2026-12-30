// @vitest-environment node
import { createHmac } from 'node:crypto';
import { PayOS, UnauthorizedError, NotFoundError } from '@payos/node';
import { describe, expect, it, vi } from 'vitest';
vi.mock('server-only', () => ({}));
import { createProtonCheckout, reconcileProtonOrder, verifiedPayment, verifiedPaymentDetails, verifyProtonWebhook, type ProtonOrder, type ProtonPayOS } from '../proton-payos';
const order: ProtonOrder = { id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', package_id: 'protons-100k',
  amount_vnd: 95000, paid_protons: 95000, bonus_protons: 5000, total_protons: 100000,
  order_code: 9000000000, status: 'creating', checkout_url: null, created_at: '2026-09-08T00:00:00Z', paid_at: null };
const payment = () => ({ id: 'payosfixture', orderCode: order.order_code, amount: 95000, amountPaid: 95000,
  amountRemaining: 0, status: 'PAID' as const, createdAt: order.created_at, transactions: [], canceledAt: null, cancellationReason: null });
describe('PayOS Proton order boundary', () => {
  it('uses a durable creation claim, reconciles an ambiguous POST and never creates twice', async () => {
    let claimed = false;
    const rpc = vi.fn(async (name: string) => name === 'claim_proton_order_creation'
      ? { data: { claimed: !claimed && (claimed = true), order: { ...order, checkout_origin: 'https://atum.test', creation_expires_at: new Date(Date.now() + 1800000).toISOString() } }, error: null }
      : { data: { ...order, status: 'paid' }, error: null });
    const create = vi.fn().mockRejectedValue(new Error('timeout after provider commit'));
    const get = vi.fn().mockResolvedValue(payment());
    const payos = { paymentRequests: { create, get } } as unknown as ProtonPayOS;
    expect((await createProtonCheckout({ rpc }, payos, order)).order.status).toBe('paid');
    await createProtonCheckout({ rpc }, payos, order);
    expect(create).toHaveBeenCalledTimes(1);
    expect(create).toHaveBeenCalledWith(expect.objectContaining({ orderCode: order.order_code, amount: 95000,
      returnUrl: 'https://atum.test/payments/return', cancelUrl: 'https://atum.test/payments/return' }));
    expect(get).toHaveBeenCalledWith(order.order_code);
    expect(rpc).toHaveBeenCalledWith('record_proton_payment', expect.objectContaining({ target_status: 'paid', target_amount_vnd: 95000 }));
  });
  it('retains the unresolved order when provider outcome is unknown', async () => {
    const rpc = vi.fn();
    const get = vi.fn().mockRejectedValue(new Error('network unavailable'));
    expect(await reconcileProtonOrder({ rpc }, { paymentRequests: { get } } as unknown as ProtonPayOS, order))
      .toEqual({ order, reconciliation_pending: true });
    expect(rpc).not.toHaveBeenCalled();
  });
  it('never guesses a credit from mismatched, partial, overpaid or processing data', () => {
    for (const change of [{ orderCode: 11 }, { amount: 100000 }, { amountPaid: 94000 }, { amountPaid: 96000 },
      { amountRemaining: 1 }, { status: 'UNDERPAID' }, { status: 'PROCESSING' }, { id: '../../arbitrary' }]) {
      expect(() => verifiedPayment(order, { ...payment(), ...change } as ReturnType<typeof payment>)).toThrow();
    }
    expect(verifiedPayment(order, payment())).toMatchObject({ target_status: 'paid', target_provider_id: 'payosfixture' });
  });
  it('uses the persisted expiration and releases a definitely rejected POST', async () => {
    const expiry = new Date(Date.now() + 1800000).toISOString();
    const rpc = vi.fn(async (name: string) => name === 'claim_proton_order_creation'
      ? { data: { claimed: true, order: { ...order, checkout_origin: 'https://atum.test', creation_expires_at: expiry } }, error: null }
      : { data: { ...order, status: 'cancelled' }, error: null });
    const create = vi.fn().mockRejectedValue(new UnauthorizedError(401, {}, 'unauthorized', new Headers()));
    const get = vi.fn();
    expect(await createProtonCheckout({ rpc }, { paymentRequests: { create, get } } as unknown as ProtonPayOS, order))
      .toEqual({ order: { ...order, status: 'cancelled' }, reconciliation_pending: false });
    expect(create).toHaveBeenCalledWith(expect.objectContaining({ expiredAt: Math.floor(Date.parse(expiry) / 1000) }));
    expect(rpc).toHaveBeenCalledWith('record_proton_creation_rejection', {
      target_order_id: order.id, target_reason: 'provider_unauthorized',
    });
    expect(get).not.toHaveBeenCalled();
  });
  it('does not send a late POST after the durable expiration', async () => {
    const rpc = vi.fn(async (name: string) => name === 'claim_proton_order_creation'
      ? { data: { claimed: true, order: { ...order, checkout_origin: 'https://atum.test', creation_expires_at: '2020-01-01T00:00:00Z' } }, error: null }
      : { data: { ...order, status: 'cancelled' }, error: null });
    const create = vi.fn();
    await createProtonCheckout({ rpc }, { paymentRequests: { create } } as unknown as ProtonPayOS, order);
    expect(create).not.toHaveBeenCalled();
    expect(rpc).toHaveBeenCalledWith('record_proton_creation_rejection', {
      target_order_id: order.id, target_reason: 'deadline_elapsed_before_post',
    });
  });
  it('never retires or re-POSTs an ambiguous creation on a later 404', async () => {
    const rpc = vi.fn().mockResolvedValue({ data: { claimed: false, order }, error: null });
    const create = vi.fn();
    const get = vi.fn().mockRejectedValue(new NotFoundError(404, {}, 'not found', new Headers()));
    const result = await createProtonCheckout({ rpc }, { paymentRequests: { create, get } } as unknown as ProtonPayOS, order);
    expect(result).toEqual({ order, reconciliation_pending: true });
    expect(create).not.toHaveBeenCalled();
    expect(rpc).toHaveBeenCalledTimes(1);
  });
  it('retains the order when a rejection cannot be durably recorded', async () => {
    const rpc = vi.fn(async (name: string) => name === 'claim_proton_order_creation'
      ? { data: { claimed: true, order: { ...order, checkout_origin: 'https://atum.test', creation_expires_at: new Date(Date.now() + 1800000).toISOString() } }, error: null }
      : { data: null, error: { message: 'database unavailable' } });
    const create = vi.fn().mockRejectedValue(new UnauthorizedError(401, {}, 'unauthorized', new Headers()));
    expect(await createProtonCheckout({ rpc }, { paymentRequests: { create } } as unknown as ProtonPayOS, order))
      .toEqual({ order, reconciliation_pending: true });
  });
  const link = () => ({ bin: '970422', accountNumber: 'VQRQ00012345', accountName: 'NGUYEN VAN A', amount: 95000,
    description: 'CS1234 ATUM', orderCode: order.order_code, currency: 'VND', paymentLinkId: 'payosfixture',
    status: 'PENDING' as const, expiredAt: 1789000000, checkoutUrl: 'https://pay.payos.vn/web/payosfixture',
    qrCode: '00020101021238570010A000000727012700069704220113VQRQ000123450208QRIBFTTA5303704540495000' });
  type RpcResult = { data: any; error: { message: string } | null };
  const claimedRpc = (onDetails?: () => RpcResult) => vi.fn(async (name: string): Promise<RpcResult> => name === 'claim_proton_order_creation'
    ? { data: { claimed: true, order: { ...order, checkout_origin: 'https://atum.test', creation_expires_at: new Date(Date.now() + 1800000).toISOString() } }, error: null }
    : name === 'record_proton_payment_details' ? (onDetails?.() ?? { data: { ...order }, error: null })
    : { data: { ...order, status: 'pending' }, error: null });
  it('keeps the signed create response as the in-place QR card details, then reconciles', async () => {
    const rpc = claimedRpc();
    const create = vi.fn().mockResolvedValue(link());
    const get = vi.fn().mockResolvedValue({ ...payment(), amountPaid: 0, amountRemaining: 95000, status: 'PENDING' });
    await createProtonCheckout({ rpc }, { paymentRequests: { create, get } } as unknown as ProtonPayOS, order);
    expect(rpc).toHaveBeenCalledWith('record_proton_payment_details', {
      target_order_id: order.id, target_order_code: order.order_code, target_amount_vnd: 95000,
      target_qr_code: link().qrCode, target_bank_bin: '970422', target_account_number: 'VQRQ00012345',
      target_account_name: 'NGUYEN VAN A', target_description: 'CS1234 ATUM',
    });
    const names = rpc.mock.calls.map(call => call[0]);
    expect(names.indexOf('record_proton_payment_details')).toBeLessThan(names.indexOf('record_proton_payment'));
  });
  it('never lets a details failure look like a provider refusal', async () => {
    const rpc = claimedRpc(() => { throw new Error('database unavailable'); });
    const create = vi.fn().mockResolvedValue(link());
    const get = vi.fn().mockResolvedValue({ ...payment(), amountPaid: 0, amountRemaining: 95000, status: 'PENDING' });
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => undefined);
    const result = await createProtonCheckout({ rpc }, { paymentRequests: { create, get } } as unknown as ProtonPayOS, order);
    expect(result.order.status).toBe('pending');
    expect(rpc).not.toHaveBeenCalledWith('record_proton_creation_rejection', expect.anything());
    expect(create).toHaveBeenCalledTimes(1);
    expect(warn).toHaveBeenCalledWith('atum_proton_payment_details_unrecorded', { order_code: order.order_code, reason: 'database unavailable' });
    expect(JSON.stringify(warn.mock.calls)).not.toContain('VQRQ00012345');
    warn.mockRestore();
  });
  it('reports a refused details write, which the database answers as an error value', async () => {
    const rpc = claimedRpc(() => ({ data: null, error: { message: 'payment_mismatch' } }));
    const create = vi.fn().mockResolvedValue(link());
    const get = vi.fn().mockResolvedValue({ ...payment(), amountPaid: 0, amountRemaining: 95000, status: 'PENDING' });
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => undefined);
    await createProtonCheckout({ rpc }, { paymentRequests: { create, get } } as unknown as ProtonPayOS, order);
    expect(warn).toHaveBeenCalledWith('atum_proton_payment_details_unrecorded', { order_code: order.order_code, reason: 'payment_mismatch' });
    warn.mockRestore();
  });
  it('refuses details for another order, amount, or malformed bank lines', () => {
    for (const change of [{ orderCode: 11 }, { amount: 94000 }, { bin: '97042' }, { accountNumber: '12 34' },
      { accountName: '' }, { description: 'x'.repeat(65) }, { qrCode: 'line\nbreak' }]) {
      expect(() => verifiedPaymentDetails(order, { ...link(), ...change })).toThrow();
    }
  });
  it('verifies real webhook bytes with the official SDK and rejects tampering', async () => {
    const checksumKey = 'local-test-checksum-not-a-merchant-secret';
    const client = new PayOS({ clientId: 'fixture', apiKey: 'fixture', checksumKey, maxRetries: 0 });
    const data = { orderCode: order.order_code, amount: 95000, description: 'ATUM', accountNumber: 'fixture',
      reference: 'fixture-reference', transactionDateTime: '2026-09-08 12:00:00', currency: 'VND',
      paymentLinkId: 'payosfixture', code: '00', desc: 'success' };
    const canonical = Object.keys(data).sort().map(key => `${key}=${data[key as keyof typeof data]}`).join('&');
    const signed = { code: '00', desc: 'success', success: true, data,
      signature: createHmac('sha256', checksumKey).update(canonical).digest('hex') };
    await expect(verifyProtonWebhook(client, signed)).resolves.toBe(order.order_code);
    await expect(verifyProtonWebhook(client, { ...signed, data: { ...data, amount: 395000 } })).rejects.toThrow();
  });
});
