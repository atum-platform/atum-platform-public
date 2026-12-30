import { refuseClientAtumMetadata, refuseMedusaProtonCheckout } from "../middlewares"

function call(body: unknown) {
  const res: any = { statusCode: 200, payload: undefined }
  res.status = (code: number) => ((res.statusCode = code), res)
  res.json = (payload: unknown) => ((res.payload = payload), res)
  const next = jest.fn()
  refuseClientAtumMetadata({ body } as any, res, next)
  return { res, next }
}

describe("customer metadata reserved for Atum", () => {
  it.each([
    [{ metadata: { atum_principal: "20000000-0000-4000-8000-000000000001" } }],
    [{ email: "a@b.c", metadata: { ATUM_PRINCIPAL: "x" } }],
    [{ metadata: { atum_anything: true, other: 1 } }],
  ])("refuses a customer setting %j", body => {
    const { res, next } = call(body)
    expect(res.statusCode).toBe(400)
    expect(res.payload).toEqual({ message: "atum_reserved_metadata" })
    expect(next).not.toHaveBeenCalled()
  })

  it.each([[{}], [{ metadata: { nickname: "an" } }], [{ metadata: null }], [undefined]])("lets %j through", body => {
    const { res, next } = call(body)
    expect(next).toHaveBeenCalledTimes(1)
    expect(res.statusCode).toBe(200)
  })
})

describe("Medusa checkout closed to Protons", () => {
  function pay(body: unknown) {
    const res: any = { statusCode: 200, payload: undefined }
    res.status = (code: number) => ((res.statusCode = code), res)
    res.json = (payload: unknown) => ((res.payload = payload), res)
    const next = jest.fn()
    refuseMedusaProtonCheckout({ body } as any, res, next)
    return { res, next }
  }

  it.each([
    [{ provider_id: "pp_proton_proton" }],
    [{ provider_id: "pp_proton_proton", data: { atum_principal: "20000000-0000-4000-8000-000000000001" } }],
  ])("refuses a Proton payment session %j before any customer lookup", body => {
    const { res, next } = pay(body)
    expect(res.statusCode).toBe(403)
    expect(res.payload).toEqual({ message: "medusa_checkout_closed" })
    expect(next).not.toHaveBeenCalled()
  })

  it.each([[{ provider_id: "pp_system_default" }], [{}], [undefined]])("leaves %j to Medusa", body => {
    const { res, next } = pay(body)
    expect(next).toHaveBeenCalledTimes(1)
    expect(res.statusCode).toBe(200)
  })
})
