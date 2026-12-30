import { ModuleProvider, Modules } from "@medusajs/framework/utils"
import { ProtonPaymentProviderService } from "./service"

export default ModuleProvider(Modules.PAYMENT, {
  services: [ProtonPaymentProviderService],
})
