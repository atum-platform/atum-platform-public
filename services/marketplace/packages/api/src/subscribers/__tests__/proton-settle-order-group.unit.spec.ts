import { LedgerError, setProtonLedger, type ProtonLedger } from "../../modules/proton-payment/ledger"
import protonSettleOrderGroup, { PROTON_PROVIDER_ID } from "../proton-settle-order-group"

class FakeLedger implements ProtonLedger {
  calls: unknown[][] = []
  fail?: string
  async hold(principal: string, amount: bigint, key: string) {
    this.calls.push(["hold", principal, amount, key])
    return {}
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

function run(payments: unknown[]) {
  const errors: string[] = []
  const group = {
    id: "og_1",
    orders: [{ id: "order_1", seller: { id: "sel_1", external_id: "5ea7a6e0-0000-4000-8000-00000000b001" } }],
    cart: { payment_collection: { payments } },
  }
  const container: any = {
    resolve: (key: string) =>
      key === "query"
        ? { graph: async () => ({ data: [group] }) }
        : { error: (line: string) => errors.push(line), warn: jest.fn(), info: jest.fn() },
  }
  return { errors, done: protonSettleOrderGroup({ event: { data: { id: "og_1" } }, container } as any) }
}

describe("order groups from Medusa checkout", () => {
  let ledger: FakeLedger
  beforeEach(() => {
    ledger = new FakeLedger()
    setProtonLedger(ledger)
  })
  afterAll(() => setProtonLedger(undefined))

  it("never settles a Proton hold to the seller; it releases it for the buyer", async () => {
    const { errors, done } = run([{ id: "pay_1", provider_id: PROTON_PROVIDER_ID, data: { hold: "hold-1", hold_key: "pay:k" } }])
    await done
    expect(ledger.calls).toEqual([["release", "hold-1", "pay:k:release"]])
    expect(errors.join("\n")).toContain("medusa_checkout_closed")
  })

  it("treats an already released hold as released", async () => {
    ledger.fail = "ledger_hold_not_open"
    const { errors, done } = run([{ id: "pay_1", provider_id: PROTON_PROVIDER_ID, data: { hold: "hold-1", hold_key: "pay:k" } }])
    await done
    expect(ledger.calls.filter(([kind]) => kind === "settle")).toEqual([])
    expect(errors.join("\n")).toContain("released, needs an operator")
  })

  it("reports a hold it could not release", async () => {
    ledger.fail = "ledger_error"
    const { errors, done } = run([{ id: "pay_1", provider_id: PROTON_PROVIDER_ID, data: { hold: "hold-1", hold_key: "pay:k" } }])
    await done
    expect(errors.join("\n")).toContain("not released: ledger_error")
  })

  it("ignores other providers and Proton payments without a hold", async () => {
    const { errors, done } = run([
      { id: "pay_1", provider_id: "pp_system_default", data: { hold: "hold-x" } },
      { id: "pay_2", provider_id: PROTON_PROVIDER_ID, data: {} },
    ])
    await done
    expect(ledger.calls).toEqual([])
    expect(errors).toEqual([])
  })
})
