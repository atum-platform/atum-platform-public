import { ExecArgs } from "@medusajs/framework/types"
import { ContainerRegistrationKeys, Modules } from "@medusajs/framework/utils"
import { MercurModules, ProductStatus } from "@mercurjs/types"
import {
  approveSellerWorkflow,
  createOffersWorkflow,
  createProductsWorkflow,
  createSellerAccountWorkflow,
  createSellerShippingOptionsWorkflow,
  createSellerStockLocationsWorkflow,
} from "@mercurjs/core/workflows"
import { createWorkflow, transform, WorkflowResponse } from "@medusajs/framework/workflows-sdk"
import {
  createApiKeysWorkflow,
  createLocationFulfillmentSetWorkflow,
  createRegionsWorkflow,
  createSalesChannelsWorkflow,
  createServiceZonesWorkflow,
  createShippingProfilesWorkflow,
  createTaxRegionsWorkflow,
  linkSalesChannelsToApiKeyWorkflow,
  linkSalesChannelsToStockLocationWorkflow,
  updateStoresStep,
  updateStoresWorkflow,
} from "@medusajs/medusa/core-flows"

/**
 * Staging seed for the Proton checkout acceptance (docs/plans/2026-09-26-commerce-build.md):
 * one Proton-priced region (prices ride in the VND slot; 1 Proton sells for 1 VND),
 * one approved seller linked to an Atum principal through seller.external_id, one
 * digital product offered at 250 Protons, and free digital delivery. Safe to rerun.
 * Env: ATUM_SEED_SELLER_PRINCIPAL, ATUM_SEED_SELLER_EMAIL, ATUM_SEED_SELLER_PASSWORD.
 */
const CURRENCY = "vnd"
const COUNTRY = "vn"
const NAMES = {
  channel: "Atum",
  key: "Atum staging storefront",
  region: "Việt Nam (Protons)",
  profile: "Digital delivery",
  seller: "Atum Staging Creator",
  product: "atum-staging-pong-skill",
}

const setStoreCurrency = createWorkflow("atum-set-store-currency", (input: { store_id: string }) => {
  const update = transform({ input }, ({ input }) => ({
    selector: { id: input.store_id },
    update: { supported_currencies: [{ currency_code: CURRENCY, is_default: true }] },
  }))
  return new WorkflowResponse(updateStoresStep(update))
})

export default async function seedAtumStaging({ container }: ExecArgs) {
  const logger = container.resolve(ContainerRegistrationKeys.LOGGER)
  const query = container.resolve(ContainerRegistrationKeys.QUERY)
  const link = container.resolve(ContainerRegistrationKeys.LINK)
  const principal = process.env.ATUM_SEED_SELLER_PRINCIPAL
  const email = process.env.ATUM_SEED_SELLER_EMAIL
  const password = process.env.ATUM_SEED_SELLER_PASSWORD
  if (!principal || !email || !password) throw new Error("ATUM_SEED_SELLER_* not set")

  const [store] = await container.resolve(Modules.STORE).listStores()
  let [channel] = await container.resolve(Modules.SALES_CHANNEL).listSalesChannels({ name: NAMES.channel })
  if (!channel) {
    ;[channel] = (await createSalesChannelsWorkflow(container).run({ input: { salesChannelsData: [{ name: NAMES.channel }] } })).result
  }
  await setStoreCurrency(container).run({ input: { store_id: store.id } })
  await updateStoresWorkflow(container).run({
    input: { selector: { id: store.id }, update: { name: "Atum Marketplace", default_sales_channel_id: channel.id } },
  })

  const { data: keys } = await query.graph({ entity: "api_key", fields: ["id", "token"], filters: { title: NAMES.key } })
  let key = keys[0]
  if (!key) {
    ;[key] = (await createApiKeysWorkflow(container).run({
      input: { api_keys: [{ title: NAMES.key, type: "publishable", created_by: "" }] },
    })).result as any
    await linkSalesChannelsToApiKeyWorkflow(container).run({ input: { id: key.id, add: [channel.id] } })
  }

  let [region] = await container.resolve(Modules.REGION).listRegions({ name: NAMES.region })
  if (!region) {
    ;[region] = (await createRegionsWorkflow(container).run({
      input: { regions: [{ name: NAMES.region, currency_code: CURRENCY, countries: [COUNTRY], payment_providers: ["pp_proton_proton"] }] },
    })).result
    await createTaxRegionsWorkflow(container).run({ input: [{ country_code: COUNTRY, provider_id: "tp_system" }] })
  }

  const { data: profiles } = await query.graph({ entity: "shipping_profile", fields: ["id"], filters: { name: NAMES.profile } })
  const profileId = profiles[0]?.id
    ?? (await createShippingProfilesWorkflow(container).run({ input: { data: [{ name: NAMES.profile, type: "default" }] } })).result[0].id

  const sellers = container.resolve(MercurModules.SELLER) as any
  let [seller] = await sellers.listSellers({ external_id: principal })
  let memberId: string
  if (!seller) {
    const auth = container.resolve(Modules.AUTH)
    const registered = await auth.register("emailpass", { body: { email, password } })
    const authIdentityId = registered.authIdentity?.id
      ?? (await auth.listProviderIdentities({ entity_id: email, provider: "emailpass" }))[0].auth_identity_id!
    seller = (await createSellerAccountWorkflow(container).run({
      input: {
        auth_identity_id: authIdentityId,
        member_email: email,
        first_name: "Atum",
        last_name: "Creator",
        seller: { name: NAMES.seller, email, currency_code: CURRENCY, description: "Staging seller for Proton checkout acceptance." },
      },
    })).result
    await approveSellerWorkflow(container).run({ input: { seller_id: seller.id } })
    await sellers.updateSellers({ id: seller.id, external_id: principal })

    const [location] = (await createSellerStockLocationsWorkflow(container).run({
      input: { seller_id: seller.id, locations: [{ name: `${NAMES.seller} digital`, address: { city: "Hà Nội", country_code: COUNTRY, address_1: "Digital delivery" } }] },
    })).result
    await link.create({
      [Modules.STOCK_LOCATION]: { stock_location_id: location.id },
      [Modules.FULFILLMENT]: { fulfillment_provider_id: "manual_manual" },
    })
    await linkSalesChannelsToStockLocationWorkflow(container).run({ input: { id: location.id, add: [channel.id] } })
    await createLocationFulfillmentSetWorkflow(container).run({
      input: { location_id: location.id, fulfillment_set_data: { name: `${NAMES.seller} delivery`, type: "shipping" } },
    })
    const { data: [withSet] } = await query.graph({ entity: "stock_location", fields: ["fulfillment_sets.id"], filters: { id: location.id } })
    const fulfillmentSetId = withSet?.fulfillment_sets?.[0]?.id
    if (!fulfillmentSetId) throw new Error("fulfillment set was not created for the staging seller")
    const [zone] = (await createServiceZonesWorkflow(container).run({
      input: { data: [{ fulfillment_set_id: fulfillmentSetId, name: "Việt Nam", geo_zones: [{ country_code: COUNTRY, type: "country" }] }] },
    })).result
    await createSellerShippingOptionsWorkflow(container).run({
      input: {
        seller_id: seller.id,
        shipping_options: [{
          name: "Digital delivery",
          price_type: "flat",
          provider_id: "manual_manual",
          service_zone_id: zone.id,
          shipping_profile_id: profileId,
          type: { label: "Digital", description: "Delivered to your Atum account.", code: "digital" },
          prices: [{ currency_code: CURRENCY, amount: 0 }, { region_id: region.id, amount: 0 }],
          rules: [
            { attribute: "enabled_in_store", value: "true", operator: "eq" },
            { attribute: "is_return", value: "false", operator: "eq" },
          ],
        }],
      },
    })
  }
  const { data: members } = await query.graph({ entity: "member", fields: ["id"], filters: { email } })
  memberId = members[0].id

  const { data: existing } = await query.graph({ entity: "product", fields: ["id", "variants.id"], filters: { handle: NAMES.product } })
  if (!existing[0]) {
    await createProductsWorkflow(container).run({
      input: {
        created_by: memberId,
        products: [{
          title: "Pong (staging skill)",
          handle: NAMES.product,
          description: "A staging-only skill used to verify Proton checkout.",
          status: ProductStatus.PUBLISHED,
          // Mercur supplies the default option itself; declaring one yields two values.
          variants: [{ title: "Standard", sku: "ATUM-STAGING-PONG" }],
        } as any],
      },
    })
    const { data: [created] } = await query.graph({ entity: "product", fields: ["variants.id"], filters: { handle: NAMES.product } })
    const { data: [location] } = await query.graph({ entity: "stock_location", fields: ["id"], filters: { name: `${NAMES.seller} digital` } })
    await createOffersWorkflow(container).run({
      input: {
        offers: [{
          seller_id: seller.id,
          created_by: memberId,
          sku: "OFFER-ATUM-STAGING-PONG",
          variant_id: created.variants[0].id,
          shipping_profile_id: profileId,
          inventory_items: [{ sku: "OFFER-ATUM-STAGING-PONG", stock_levels: [{ location_id: location.id, stocked_quantity: 1000000 }] }],
          prices: [{ amount: 250, currency_code: CURRENCY }],
        } as any],
      },
    })
  }

  const { data: offers } = await query.graph({ entity: "offer", fields: ["id"], filters: { sku: "OFFER-ATUM-STAGING-PONG" } })
  const { data: options } = await query.graph({ entity: "shipping_option", fields: ["id"], filters: { name: "Digital delivery" } })
  logger.info(`ATUM_SEED region=${region.id} seller=${seller.id} offer=${offers[0]?.id} shipping_option=${options[0]?.id} publishable_key=${key.token}`)
}
