import 'server-only';
import { PayOS, UnauthorizedError, ForbiddenError, type CreatePaymentLinkResponse, type PaymentLink, type Webhook } from '@payos/node';

/** The QR card lines, captured once from the signed create response (0127). */
export interface ProtonOrderPayment {
  qr_code: string;
  bank_bin: string;
  account_number: string;
  account_name: string;
  description: string;
  expires_at: string;
}
export interface ProtonOrder {
  id: string;
  package_id: string;
  amount_vnd: number;
  paid_protons: number;
  bonus_protons: number;
  total_protons: number;
  order_code: number;
  status: 'creating' | 'pending' | 'paid' | 'cancelled' | 'expired';
  checkout_url: string | null;
  created_at: string;
  paid_at: string | null;
  payment?: ProtonOrderPayment | null;
  /**
   * Native Matrix orders since 0190 (passed through unchanged). An order refunded as a
   * failed payment reports the status it had when refunded (cancelled or expired) even
   * after a late PayOS paid, with credited false, so no app shows it as Protons added.
   */
  credited?: boolean;
  refund?: {
    category: 'unused' | 'closure' | 'uncredited';
    state: 'awaiting_transfer' | 'transferred';
    amount_vnd: number;
    created_at: string;
    transferred_at: string | null;
  } | null;
  /** record_payment's marker: a verified paid arrived after the payment was refunded. */
  refunded?: boolean;
}
interface RpcError { message: string }
/**
 * The RPC names this module calls (`record_proton_payment`,
 * `claim_proton_order_creation`, ...) are protocol keys. Their only caller is
 * the Matrix top-up path, whose `matrixProtonDatabase` remaps them to the
 * `atum.matrix_proton_topup_*` functions (0164). The legacy functions with
 * these literal names were revoked when the desktop checkout was retired
 * (0191); never pass a raw service client here.
 */
export interface ProtonDatabase {
  rpc(name: string, args: Record<string, unknown>): PromiseLike<{ data: any; error: RpcError | null }>;
}
export function protonPayOS(): PayOS | null {
  const clientId = process.env.PAYOS_CLIENT_ID;
  const apiKey = process.env.PAYOS_API_KEY;
  const checksumKey = process.env.PAYOS_CHECKSUM_KEY;
  if (!clientId || !apiKey || !checksumKey) return null;
  // A create timeout is ambiguous. We reconcile the persisted order code and
  // never let SDK transport retries POST a second payment request.
  return new PayOS({ clientId, apiKey, checksumKey, timeout: 8000, maxRetries: 0 });
}
export type ProtonPayOS = Pick<PayOS, 'paymentRequests' | 'webhooks'>;

export function verifiedPayment(order: ProtonOrder, payment: PaymentLink) {
  if (payment.orderCode !== order.order_code || payment.amount !== order.amount_vnd
    || !Number.isSafeInteger(payment.amount) || !/^[a-zA-Z0-9_-]{1,128}$/.test(payment.id)) {
    throw new Error('payment_mismatch');
  }
  const states: Partial<Record<PaymentLink['status'], 'pending' | 'paid' | 'cancelled' | 'expired'>> = {
    PENDING: 'pending', PAID: 'paid', CANCELLED: 'cancelled', EXPIRED: 'expired',
  };
  const status = states[payment.status];
  if (!status || !Number.isSafeInteger(payment.amountPaid) || payment.amountPaid < 0
    || (status === 'paid' && (payment.amountPaid !== order.amount_vnd || payment.amountRemaining !== 0))
    || (status !== 'paid' && payment.amountPaid !== 0)) throw new Error('payment_reconciliation_pending');
  return {
    target_order_code: order.order_code,
    target_provider_id: payment.id,
    target_amount_vnd: payment.amount,
    target_status: status,
    target_checkout_url: `https://pay.payos.vn/web/${payment.id}`,
  };
}

const printable = (value: unknown, maximum: number): value is string =>
  typeof value === 'string' && value.length > 0 && value.length <= maximum && !/\p{Cc}/u.test(value);

/** The transfer details PayOS answered for this exact order code and amount. */
export function verifiedPaymentDetails(order: ProtonOrder, link: CreatePaymentLinkResponse) {
  if (link.orderCode !== order.order_code || link.amount !== order.amount_vnd) throw new Error('payment_mismatch');
  if (!printable(link.qrCode, 1024) || typeof link.bin !== 'string' || !/^[0-9]{6}$/.test(link.bin)
    || typeof link.accountNumber !== 'string' || !/^[0-9A-Za-z]{1,32}$/.test(link.accountNumber)
    || !printable(link.accountName, 128) || !printable(link.description, 64)) throw new Error('payment_details_invalid');
  return {
    target_order_id: order.id,
    target_order_code: order.order_code,
    target_amount_vnd: order.amount_vnd,
    target_qr_code: link.qrCode,
    target_bank_bin: link.bin,
    target_account_number: link.accountNumber,
    target_account_name: link.accountName,
    target_description: link.description,
  };
}

/** Details are a convenience for the in-place QR card. Failing to keep them
 * never fails the checkout: the desktop falls back to the PayOS page. */
async function recordPaymentDetails(db: ProtonDatabase, order: ProtonOrder, link: CreatePaymentLinkResponse) {
  let reason: string | null = null;
  try {
    const { error } = await db.rpc('record_proton_payment_details', verifiedPaymentDetails(order, link));
    if (error) reason = error.message;
  } catch (error) {
    reason = error instanceof Error ? error.message : 'unknown';
  }
  // The order, its claim and reconciliation are unaffected, but the capture is
  // one-shot: this order will show the checkout-page fallback for good. Say so.
  // Only the order code and a reason — never payment instructions or payer data.
  if (reason) console.warn('atum_proton_payment_details_unrecorded', { order_code: order.order_code, reason });
}

export type ClaimedProtonCheckoutResult =
  | {
      kind: 'creation_rejected';
      reason: 'provider_unauthorized' | 'provider_forbidden' | 'deadline_elapsed_before_post';
    }
  | {
      kind: 'order';
      order: ProtonOrder;
      reconciliation_pending: boolean;
    };

/**
 * Runs the reviewed PayOS POST/reconcile sequence after SQL has granted the
 * caller the durable once-only creation claim. Personal checkout obtains that
 * claim below; company checkout obtains the equivalent company claim before
 * entering its provider-neutral adapter. Keeping the provider operation here
 * gives both payees the same signed-response, ambiguity and retry rules.
 */
export async function synchronizeClaimedProtonCheckout(
  db: ProtonDatabase,
  payos: ProtonPayOS,
  order: ProtonOrder & { checkout_origin?: string; creation_expires_at?: string },
): Promise<ClaimedProtonCheckoutResult> {
  const origin = order.checkout_origin;
  if (typeof origin !== 'string' || !/^https:\/\/[a-zA-Z0-9.-]+(?::[0-9]+)?$/.test(origin))
    throw new Error('checkout_unavailable');
  const returnUrl = `${origin}/payments/return`;
  const expiration = Date.parse(order.creation_expires_at ?? '');
  if (!Number.isFinite(expiration)) throw new Error('payment_reconciliation_pending');
  if (expiration <= Date.now())
    return { kind: 'creation_rejected', reason: 'deadline_elapsed_before_post' };
  let link: CreatePaymentLinkResponse | null = null;
  try {
    link = await payos.paymentRequests.create({
      orderCode: order.order_code, amount: order.amount_vnd, description: 'ATUM',
      returnUrl, cancelUrl: returnUrl, expiredAt: Math.floor(expiration / 1000),
    });
  } catch (error) {
    // Only explicit authentication/authorization refusal proves this once-only
    // POST was rejected. Every other outcome reconciles the persisted code.
    if (error instanceof UnauthorizedError)
      return { kind: 'creation_rejected', reason: 'provider_unauthorized' };
    if (error instanceof ForbiddenError)
      return { kind: 'creation_rejected', reason: 'provider_forbidden' };
  }
  if (link) await recordPaymentDetails(db, order, link);
  return { kind: 'order', ...(await reconcileProtonOrder(db, payos, order)) };
}

/** The SDK verifies response signatures for both create and get. A status
 * read also repairs a paid order whose webhook was lost. Payer data is dropped. */
export async function reconcileProtonOrder(db: ProtonDatabase, payos: ProtonPayOS, order: ProtonOrder) {
  if (order.status === 'paid') return { order, reconciliation_pending: false };
  try {
    const payment = await payos.paymentRequests.get(order.order_code);
    const { data, error } = await db.rpc('record_proton_payment', verifiedPayment(order, payment));
    if (error || !data) throw new Error('payment_reconciliation_pending');
    return { order: data as ProtonOrder, reconciliation_pending: false };
  } catch {
    // A transport error is not proof that payment failed. Preserve the durable
    // order so another device or a later webhook can finish it.
    return { order, reconciliation_pending: true };
  }
}

export async function createProtonCheckout(db: ProtonDatabase, payos: ProtonPayOS, order: ProtonOrder) {
  if (order.status === 'paid' || order.status === 'cancelled' || order.status === 'expired')
    return { order, reconciliation_pending: false };
  const claim = await db.rpc('claim_proton_order_creation', { target_order_id: order.id });
  if (claim.error || !claim.data) throw new Error('temporarily_unavailable');
  if (claim.data.claimed) {
    const synchronized = await synchronizeClaimedProtonCheckout(db, payos, claim.data.order);
    if (synchronized.kind === 'creation_rejected') {
      const { data, error } = await db.rpc('record_proton_creation_rejection', {
        target_order_id: order.id, target_reason: synchronized.reason,
      });
      if (error || !data) return { order, reconciliation_pending: true };
      return { order: data as ProtonOrder, reconciliation_pending: false };
    }
    return {
      order: synchronized.order,
      reconciliation_pending: synchronized.reconciliation_pending,
    };
  }
  return reconcileProtonOrder(db, payos, order);
}

export async function verifyProtonWebhook(payos: ProtonPayOS, value: unknown): Promise<number | null> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('invalid_webhook');
  const signed = await payos.webhooks.verify(value as Webhook);
  if (!Number.isSafeInteger(signed.orderCode) || signed.orderCode < 1) throw new Error('invalid_webhook');
  if (signed.code !== '00' || signed.currency !== 'VND') return null;
  return signed.orderCode;
}
