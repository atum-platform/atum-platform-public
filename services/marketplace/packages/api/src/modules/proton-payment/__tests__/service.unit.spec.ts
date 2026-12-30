import { MedusaError, PaymentSessionStatus } from "@medusajs/framework/utils"
import { LedgerError, PgProtonLedger, setProtonLedger, type ProtonLedger } from "../ledger"
import { MEDUSA_CHECKOUT_CLOSED, ProtonPaymentProviderService } from "../service"

const BUYER = "5ea7a6e0-0000-4000-8000-00000000a001"

class FakeLedger implements ProtonLedger {
  calls: unknown[][] = []
  holds = new Map<string, string>()
  fail?: string

  async hold(principal: string, amount: bigint, key: string) {
    this.calls.push(["hold", principal, amount, key])
    if (this.fail) throw new LedgerError(this.fail)
    if (!this.holds.has(key)) this.holds.set(key, `hold-${this.holds.size + 1}`)
    return { hold: this.holds.get(key) }
  }

  async settlePurchase(hold: string, seller: string, order: string, key: string) {
    this.calls.push(["settle", hold, seller, order, key])
    return {}
  }

  async release(hold: string, key: string) {
    this.calls.push(["release", hold, key])
    if (this.fail) throw new LedgerError(this.fail)
    return {}
  }
}

describe("Proton payment provider", () => {
  let ledger: FakeLedger
  const provider = new ProtonPaymentProviderService({} as any, {} as any)

  beforeEach(() => {
    ledger = new FakeLedger()
    setProtonLedger(ledger)
  })

  const initiate = (overrides: Record<string, unknown> = {}) =>
    provider.initiatePayment({ amount: 250, currency_code: "vnd", data: { atum_principal: BUYER }, ...overrides } as any)

  it("refuses to start a Medusa checkout session, whatever the client sends", async () => {
    for (const overrides of [{}, { data: {} }, { currency_code: "usd" }, { data: { atum_principal: BUYER, hold: "h" } }]) {
      const refusal = initiate(overrides)
      await expect(refusal).rejects.toBeInstanceOf(MedusaError)
      await expect(refusal).rejects.toThrow(MEDUSA_CHECKOUT_CLOSED)
    }
    await expect(provider.updatePayment({ amount: 250, currency_code: "vnd", data: { atum_principal: BUYER } } as any))
      .rejects.toThrow(MEDUSA_CHECKOUT_CLOSED)
    expect(ledger.calls).toEqual([])
  })

  it("never takes a hold on authorize", async () => {
    const data = { atum_principal: BUYER, amount_micro: "250000000", session_key: "k" }
    await expect(provider.authorizePayment({ data } as any)).rejects.toThrow(MEDUSA_CHECKOUT_CLOSED)
    await expect(provider.authorizePayment({ data } as any)).rejects.toThrow(MEDUSA_CHECKOUT_CLOSED)
    expect(ledger.calls).toEqual([])
  })

  it("releases a hold from before the closure instead of authorizing it", async () => {
    const data = { atum_principal: BUYER, hold: "hold-1", hold_key: "pay:k" }
    await expect(provider.authorizePayment({ data } as any)).rejects.toThrow(MEDUSA_CHECKOUT_CLOSED)
    expect(ledger.calls).toEqual([["release", "hold-1", "pay:k:release"]])
    ledger.fail = "ledger_hold_not_open"
    await expect(provider.authorizePayment({ data } as any)).rejects.toThrow(MEDUSA_CHECKOUT_CLOSED)
    expect(ledger.calls.filter(([kind]) => kind === "hold" || kind === "settle")).toEqual([])
  })

  it("releases on cancel, tolerates an already closed hold, and never refunds", async () => {
    const data = { hold: "hold-1", hold_key: "pay:k" }
    expect((await provider.cancelPayment({ data } as any)).data?.released).toBe(true)
    expect(ledger.calls.at(-1)).toEqual(["release", "hold-1", "pay:k:release"])
    ledger.fail = "ledger_hold_not_open"
    await expect(provider.cancelPayment({ data } as any)).resolves.toBeDefined()
    await expect(provider.deletePayment({ data } as any)).resolves.toBeDefined()
    ledger.fail = "ledger_error"
    await expect(provider.cancelPayment({ data } as any)).rejects.toThrow("ledger_error")
    await expect(provider.refundPayment({ data, amount: 1 } as any)).rejects.toThrow("refunds_disabled")
  })

  it("reports status from the session data", async () => {
    expect((await provider.getPaymentStatus({ data: {} } as any)).status).toBe(PaymentSessionStatus.PENDING)
    expect((await provider.getPaymentStatus({ data: { hold: "h" } } as any)).status).toBe(PaymentSessionStatus.AUTHORIZED)
    expect((await provider.getPaymentStatus({ data: { hold: "h", captured: true } } as any)).status).toBe(PaymentSessionStatus.CAPTURED)
    expect((await provider.getPaymentStatus({ data: { hold: "h", released: true } } as any)).status).toBe(PaymentSessionStatus.CANCELED)
  })
})

describe("PgProtonLedger pool hardening", () => {
  it("handles idle pool errors without crashing, configures timeouts/keepalive, and closes cleanly", async () => {
    const ledger = new PgProtonLedger("postgresql://localhost/proton_ledger_unit_test")
    const errorSpy = jest.spyOn(console, "error").mockImplementation(() => undefined)
    try {
      expect(ledger.pool.options).toMatchObject({
        max: 16,
        keepAlive: true,
        connectionTimeoutMillis: 5_000,
        idleTimeoutMillis: 30_000,
        statement_timeout: 10_000,
        ssl: { rejectUnauthorized: false },
      })
      expect(ledger.pool.listenerCount("error")).toBeGreaterThanOrEqual(1)
      expect(() => ledger.pool.emit("error", Object.assign(new Error("postgres://private:secret@db"), { code: "57P01" }))).not.toThrow()
      expect(errorSpy).toHaveBeenCalledWith("proton_ledger_pool_error", "57P01")
    } finally {
      errorSpy.mockRestore()
      await ledger.close()
    }
  })
})
