import { AbstractPaymentProvider, MedusaError, PaymentActions, PaymentSessionStatus } from "@medusajs/framework/utils"
import type {
  AuthorizePaymentInput, AuthorizePaymentOutput, CancelPaymentInput, CancelPaymentOutput,
  CapturePaymentInput, CapturePaymentOutput, DeletePaymentInput, DeletePaymentOutput,
  GetPaymentStatusInput, GetPaymentStatusOutput, InitiatePaymentInput, InitiatePaymentOutput,
  ProviderWebhookPayload, RefundPaymentInput, RefundPaymentOutput, RetrievePaymentInput,
  RetrievePaymentOutput, UpdatePaymentInput, UpdatePaymentOutput, WebhookActionResult,
} from "@medusajs/framework/types"
import { LedgerError, protonLedger } from "./ledger"

/**
 * Medusa's own cart checkout cannot spend Protons. Atum Store purchases go through
 * AtumStoreService.purchase, which checks the offer can be delivered, holds and
 * settles in the ledger itself and grants the entitlement; it never opens a Medusa
 * payment session. A cart paid here would skip all of that: Protons taken, nothing
 * delivered. Reopening this path is a reviewed code change that routes it through
 * the same offer and entitlement checks, never a setting.
 */
export const MEDUSA_CHECKOUT_CLOSED = "medusa_checkout_closed"

/**
 * Registered as `pp_proton_proton` so the production region stays valid and any
 * session or hold left from before the closure can still be cancelled. It never
 * starts or authorizes a payment (see MEDUSA_CHECKOUT_CLOSED).
 *
 * - initiate, update: refused.
 * - authorize: refused. A session that already holds Protons from before the
 *   closure has its hold released first, so the buyer is whole and no order exists.
 * - capture: bookkeeping only.
 * - cancel, delete: release any hold.
 * - refund: refused; refunds are an operator ledger reversal.
 */
export class ProtonPaymentProviderService extends AbstractPaymentProvider<Record<string, never>> {
  static identifier = "proton"

  constructor(container: Record<string, unknown>, options: Record<string, never>) {
    super(container, options)
  }

  private fail(error: unknown): never {
    if (error instanceof LedgerError) throw new MedusaError(MedusaError.Types.INVALID_DATA, error.code)
    throw error
  }

  async initiatePayment(_input: InitiatePaymentInput): Promise<InitiatePaymentOutput> {
    throw new MedusaError(MedusaError.Types.NOT_ALLOWED, MEDUSA_CHECKOUT_CLOSED)
  }

  async authorizePayment(input: AuthorizePaymentInput): Promise<AuthorizePaymentOutput> {
    await this.releaseHold(input.data ?? {})
    throw new MedusaError(MedusaError.Types.NOT_ALLOWED, MEDUSA_CHECKOUT_CLOSED)
  }

  async capturePayment(input: CapturePaymentInput): Promise<CapturePaymentOutput> {
    return { data: { ...(input.data ?? {}), captured: true } }
  }

  /** Releases a hold taken before the closure; an already closed hold is fine. */
  private async releaseHold(data: Record<string, unknown>) {
    if (!data.hold || data.settled) return
    try {
      await protonLedger().release(String(data.hold), `${data.hold_key}:release`)
    } catch (error) {
      if (!(error instanceof LedgerError && error.code === "ledger_hold_not_open")) this.fail(error)
    }
  }

  async cancelPayment(input: CancelPaymentInput): Promise<CancelPaymentOutput> {
    const data = input.data ?? {}
    await this.releaseHold(data)
    return { data: { ...data, released: true } }
  }

  async refundPayment(_input: RefundPaymentInput): Promise<RefundPaymentOutput> {
    throw new MedusaError(MedusaError.Types.NOT_ALLOWED, "refunds_disabled")
  }

  async deletePayment(input: DeletePaymentInput): Promise<DeletePaymentOutput> {
    return this.cancelPayment(input)
  }

  async retrievePayment(input: RetrievePaymentInput): Promise<RetrievePaymentOutput> {
    return { data: input.data ?? {} }
  }

  async updatePayment(_input: UpdatePaymentInput): Promise<UpdatePaymentOutput> {
    throw new MedusaError(MedusaError.Types.NOT_ALLOWED, MEDUSA_CHECKOUT_CLOSED)
  }

  async getPaymentStatus(input: GetPaymentStatusInput): Promise<GetPaymentStatusOutput> {
    const data = input.data ?? {}
    if (data.captured) return { status: PaymentSessionStatus.CAPTURED, data }
    if (data.released) return { status: PaymentSessionStatus.CANCELED, data }
    return { status: data.hold ? PaymentSessionStatus.AUTHORIZED : PaymentSessionStatus.PENDING, data }
  }

  async getWebhookActionAndData(_payload: ProviderWebhookPayload["payload"]): Promise<WebhookActionResult> {
    return { action: PaymentActions.NOT_SUPPORTED }
  }
}

export default ProtonPaymentProviderService
