import { ExecArgs } from "@medusajs/framework/types"
import { ContainerRegistrationKeys, Modules } from "@medusajs/framework/utils"

/**
 * Records an Atum principal on a customer (metadata.atum_principal). It was the
 * operator step for paying through Medusa checkout, which has been closed to Protons
 * since 2026-10-05 (MEDUSA_CHECKOUT_CLOSED), so a linked customer still cannot pay.
 * Env: ATUM_LINK_CUSTOMER_EMAIL, ATUM_LINK_PRINCIPAL.
 */
export default async function linkCustomerPrincipal({ container }: ExecArgs) {
  const email = process.env.ATUM_LINK_CUSTOMER_EMAIL
  const principal = process.env.ATUM_LINK_PRINCIPAL
  if (!email || !principal || !/^[0-9a-f-]{36}$/i.test(principal)) throw new Error("ATUM_LINK_* not set")
  const customers = container.resolve(Modules.CUSTOMER)
  const [customer] = await customers.listCustomers({ email })
  if (!customer) throw new Error(`no customer ${email}`)
  await customers.updateCustomers(customer.id, { metadata: { ...(customer.metadata ?? {}), atum_principal: principal.toLowerCase() } })
  container.resolve(ContainerRegistrationKeys.LOGGER).info(`ATUM_LINK customer=${customer.id} principal=${principal}`)
}
