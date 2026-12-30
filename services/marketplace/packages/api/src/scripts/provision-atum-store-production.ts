import type { ExecArgs } from "@medusajs/framework/types";
import { ContainerRegistrationKeys, Modules, ProductStatus as MedusaProductStatus } from "@medusajs/framework/utils";
import { MercurModules, ProductStatus } from "@mercurjs/types";
import {
  approveSellerWorkflow,
  createOffersWorkflow,
  createProductsWorkflow,
  createSellerAccountWorkflow,
  createSellerShippingOptionsWorkflow,
  createSellerStockLocationsWorkflow,
  linkSellersToProductWorkflow,
} from "@mercurjs/core/workflows";
import {
  createLocationFulfillmentSetWorkflow,
  createRegionsWorkflow,
  createSalesChannelsWorkflow,
  createServiceZonesWorkflow,
  createShippingProfilesWorkflow,
  createTaxRegionsWorkflow,
  linkSalesChannelsToStockLocationWorkflow,
  updateStoresStep,
  updateStoresWorkflow,
  updateProductsWorkflow,
} from "@medusajs/medusa/core-flows";
import { createWorkflow, transform, WorkflowResponse } from "@medusajs/framework/workflows-sdk";
import {
  PROTON_CURRENCY,
  VIETNAM_COUNTRY,
  makeProvisioningReceipt,
  readPrivateProvisioningInput,
  writePrivateProvisioningReceipt,
  type ProductionItem,
} from "./atum-production-provisioning";

const PASSWORD_ENV = "ATUM_STORE_SELLER_PASSWORD";
const PROFILE_NAME = "Atum Store digital delivery";

const setStoreCurrency = createWorkflow("atum-production-store-currency", (input: { store_id: string }) => {
  const update = transform({ input }, ({ input }) => ({
    selector: { id: input.store_id },
    update: { supported_currencies: [{ currency_code: PROTON_CURRENCY, is_default: true }] },
  }));
  return new WorkflowResponse(updateStoresStep(update));
});

interface GraphRequest {
  entity: string;
  fields: string[];
  filters: Record<string, unknown>;
}

interface GraphQuery {
  graph(request: GraphRequest): Promise<unknown>;
}

interface PriceProjection {
  amount?: number | string;
  currency_code?: string;
}

interface SalesChannelProjection {
  id: string;
  name: string;
}

interface RegionProjection {
  id: string;
  name: string;
  currency_code: string;
}

interface RegionConfigurationProjection {
  countries?: Array<{ iso_2?: string }>;
  payment_providers?: Array<{ id?: string }>;
}

interface TaxRegionProjection {
  country_code: string;
  provider_id: string;
}

interface ShippingProfileProjection {
  id: string;
  name: string;
  type: string;
}

interface SellerProjection {
  id: string;
  name: string;
  email: string;
  currency_code: string;
  external_id?: string | null;
  status?: string | null;
}

interface SellerMemberProjection {
  seller_id: string;
  member_id: string;
  is_owner?: boolean;
  member?: { email?: string; is_active?: boolean };
}

interface FulfillmentSetProjection {
  id: string;
  name: string;
}

interface StockLocationProjection {
  id: string;
  name: string;
  fulfillment_providers?: Array<{ id?: string }>;
  fulfillment_sets?: FulfillmentSetProjection[];
  sales_channels?: Array<{ id?: string }>;
}

interface StockLocationSellerProjection {
  seller_id: string;
  stock_location_id: string;
}

interface ServiceZoneProjection {
  id: string;
  name: string;
  fulfillment_set_id: string;
  geo_zones?: Array<{ country_code?: string }>;
}

interface ShippingOptionProjection {
  id: string;
  name: string;
  seller?: { id?: string };
  service_zone_id: string;
  shipping_profile_id: string;
  provider_id: string;
  price_type: string;
  prices?: PriceProjection[];
}

interface ProductVariantProjection {
  id: string;
  sku: string;
  title: string;
}

interface ProductProjection {
  id: string;
  handle: string;
  title: string;
  description: string;
  status: string;
  sellers?: Array<{ id?: string }>;
  variants?: ProductVariantProjection[];
}

interface OfferProjection {
  id: string;
  sku: string;
  seller?: { id?: string };
  variant_id: string;
  shipping_profile_id: string;
  prices?: PriceProjection[];
}

const exactlyOne = <T>(values: readonly T[], description: string): T | undefined => {
  if (values.length > 1) throw new Error(`production provisioning conflict: multiple ${description}`);
  return values[0];
};

const requireResult = <T>(value: T | undefined | null, description: string): T => {
  if (value === undefined || value === null)
    throw new Error(`production provisioning failed: ${description} was not returned`);
  return value;
};

const graph = async <T>(query: GraphQuery, request: GraphRequest): Promise<T[]> => {
  const response = await query.graph(request);
  if (!response || typeof response !== "object" || !Array.isArray((response as { data?: unknown }).data))
    throw new Error(`production provisioning failed: invalid ${request.entity} query result`);
  return (response as { data: T[] }).data;
};

const sameText = (actual: unknown, expected: string, description: string) => {
  if (actual !== expected)
    throw new Error(`production provisioning conflict: ${description}`);
};

const samePrice = (prices: PriceProjection[] | undefined, price: number) =>
  Array.isArray(prices) && (() => {
    const protonPrices = prices.filter((entry) => entry?.currency_code === PROTON_CURRENCY);
    return protonPrices.length > 0 && protonPrices.every((entry) => Number(entry?.amount) === price);
  })();

const getInputPaths = () => {
  const input = process.env.ATUM_STORE_PROVISIONING_INPUT;
  const receipt = process.env.ATUM_STORE_PROVISIONING_RECEIPT;
  if (!input || !receipt)
    throw new Error("ATUM_STORE_PROVISIONING_INPUT and ATUM_STORE_PROVISIONING_RECEIPT are required");
  return { input, receipt };
};

/**
 * Creates only the private Mercur records needed for a reviewed Store launch.
 * It never writes atum_store catalog rows, enables checkout, or publishes a
 * Store shelf; those are separately authorized activation steps.
 */
export default async function provisionAtumStoreProduction({ container }: ExecArgs) {
  const { input: inputPath, receipt: receiptPath } = getInputPaths();
  const input = await readPrivateProvisioningInput(inputPath);
  const query = container.resolve(ContainerRegistrationKeys.QUERY) as GraphQuery;
  const link = container.resolve(ContainerRegistrationKeys.LINK) as any;
  const sellers = container.resolve(MercurModules.SELLER) as any;

  let channel = exactlyOne<SalesChannelProjection>(
    await container.resolve(Modules.SALES_CHANNEL).listSalesChannels({ name: input.region.salesChannelName }) as SalesChannelProjection[],
    "sales channels",
  );
  if (!channel) {
    channel = requireResult(exactlyOne((await createSalesChannelsWorkflow(container).run({
      input: { salesChannelsData: [{ name: input.region.salesChannelName }] },
    })).result as SalesChannelProjection[], "created sales channels"), "sales channel");
  }
  sameText(channel.name, input.region.salesChannelName, "sales channel name");
  const store = requireResult(exactlyOne<{ id: string }>(
    await container.resolve(Modules.STORE).listStores(), "stores"), "store");
  await setStoreCurrency(container).run({ input: { store_id: store.id } });
  await updateStoresWorkflow(container).run({
    input: { selector: { id: store.id }, update: { name: "Atum Marketplace", default_sales_channel_id: channel.id } },
  });

  let region = exactlyOne<RegionProjection>(
    await container.resolve(Modules.REGION).listRegions({ name: input.region.name }) as RegionProjection[],
    "regions",
  );
  const existingRegion = Boolean(region);
  if (!region) {
    region = requireResult(exactlyOne((await createRegionsWorkflow(container).run({
      input: {
        regions: [{
          name: input.region.name,
          currency_code: PROTON_CURRENCY,
          countries: [VIETNAM_COUNTRY],
          payment_providers: ["pp_proton_proton"],
        }],
      },
    })).result as RegionProjection[], "created regions"), "region");
  }
  sameText(region.name, input.region.name, "region name");
  sameText(region.currency_code, PROTON_CURRENCY, "region currency");
  if (existingRegion) {
    const authoritativeRegions = await graph<RegionConfigurationProjection>(query, {
      entity: "region",
      fields: ["id", "countries.iso_2", "payment_providers.id"],
      filters: { id: region.id },
    });
    const authoritativeRegion = requireResult(exactlyOne(authoritativeRegions, "region records"), "region record");
    if (!authoritativeRegion.countries?.some((country) => country.iso_2 === VIETNAM_COUNTRY))
      throw new Error("production provisioning conflict: region countries");
    if (!authoritativeRegion.payment_providers?.some((provider) => provider.id === "pp_proton_proton"))
      throw new Error("production provisioning conflict: region payment provider");
  }
  // Region creation and tax-region creation are independent workflows. Re-read
  // this boundary on every run so an interrupted first provision is repaired.
  const taxRegions = await container.resolve(Modules.TAX).listTaxRegions() as TaxRegionProjection[];
  const taxRegion = exactlyOne<TaxRegionProjection>(
    taxRegions.filter((entry) => entry.country_code === VIETNAM_COUNTRY),
    "Vietnam tax regions",
  );
  if (!taxRegion) {
    await createTaxRegionsWorkflow(container).run({
      input: [{ country_code: VIETNAM_COUNTRY, provider_id: "tp_system" }],
    });
  } else {
    sameText(taxRegion.provider_id, "tp_system", "tax region provider");
  }

  const profiles = await graph<ShippingProfileProjection>(query, {
    entity: "shipping_profile",
    fields: ["id", "name", "type"],
    filters: { name: PROFILE_NAME },
  });
  let profile = exactlyOne(profiles, "shipping profiles");
  if (!profile) {
    profile = requireResult(exactlyOne((await createShippingProfilesWorkflow(container).run({
      input: { data: [{ name: PROFILE_NAME, type: "default" }] },
    })).result as ShippingProfileProjection[], "created shipping profiles"), "shipping profile");
  }
  sameText(profile.name, PROFILE_NAME, "shipping profile name");
  sameText(profile.type, "default", "shipping profile type");

  let seller = exactlyOne<SellerProjection>(
    await sellers.listSellers({ external_id: input.seller.principal }),
    "sellers for the MAS principal",
  );
  if (!seller) {
    // A crash after createSellerAccountWorkflow but before external_id is
    // recorded must resume the same company account, never create a second
    // seller with the same legal email.
    seller = exactlyOne<SellerProjection>(
      await sellers.listSellers({ email: input.seller.email }),
      "sellers for the contact email",
    );
    if (seller && seller.external_id && seller.external_id !== input.seller.principal)
      throw new Error("production provisioning conflict: seller email belongs to another MAS principal");
  }
  if (!seller) {
    const password = process.env[PASSWORD_ENV];
    if (!password) throw new Error(`${PASSWORD_ENV} is required when creating the seller`);
    const auth = container.resolve(Modules.AUTH) as any;
    const existingIdentity = exactlyOne<any>(await auth.listProviderIdentities({
      entity_id: input.seller.email,
      provider: "emailpass",
    }), "seller contact auth identities");
    let authIdentityId = existingIdentity?.auth_identity_id;
    if (authIdentityId) {
      const identity = await auth.retrieveAuthIdentity(authIdentityId);
      const members = await graph<{ id: string }>(query, {
        entity: "member", fields: ["id"], filters: { email: input.seller.email },
      });
      // Registration is outside Mercur's seller workflow. Its compensation can
      // leave this identity after removing the member/seller. Reuse only that
      // unattached identity, never an existing actor's account.
      if (members.length || Object.values(identity.app_metadata ?? {}).some(Boolean))
        throw new Error("production provisioning conflict: seller contact auth identity already belongs to an actor");
      const authenticated = await auth.authenticate("emailpass", {
        body: { email: input.seller.email, password },
      });
      if (!authenticated.success || authenticated.authIdentity?.id !== authIdentityId)
        throw new Error("production provisioning conflict: unlinked seller identity credentials do not match");
    } else {
      const registered = await auth.register("emailpass", {
        body: { email: input.seller.email, password },
      });
      authIdentityId = registered.authIdentity?.id
        ?? (await auth.listProviderIdentities({ entity_id: input.seller.email, provider: "emailpass" }))[0]?.auth_identity_id;
    }
    if (!authIdentityId) throw new Error("seller auth identity was not created");
    seller = requireResult((await createSellerAccountWorkflow(container).run({
      input: {
        auth_identity_id: authIdentityId,
        member_email: input.seller.email,
        first_name: input.seller.firstName,
        last_name: input.seller.lastName,
        seller: {
          name: input.seller.companyName,
          email: input.seller.email,
          currency_code: PROTON_CURRENCY,
          description: "Digital goods seller for Atum Store.",
        },
      },
    })).result as SellerProjection | undefined, "seller account");
  }
  sameText(seller.name, input.seller.companyName, "seller company name");
  sameText(seller.email, input.seller.email, "seller email");
  sameText(seller.currency_code, PROTON_CURRENCY, "seller currency");
  if (!seller.external_id) {
    await sellers.updateSellers({ id: seller.id, external_id: input.seller.principal });
    seller.external_id = input.seller.principal;
  }
  sameText(seller.external_id, input.seller.principal, "seller MAS principal");
  if (seller.status === "pending_approval")
    await approveSellerWorkflow(container).run({ input: { seller_id: seller.id } });
  else
    sameText(seller.status, "open", "seller approval state");

  const sellerMembers = await graph<SellerMemberProjection>(query, {
    entity: "seller_member",
    fields: ["id", "seller_id", "member_id", "is_owner", "role_id", "member.email", "member.is_active"],
    filters: { seller_id: seller.id },
  });
  const membership = exactlyOne<SellerMemberProjection>(
    sellerMembers.filter((entry) => entry.member?.email === input.seller.email),
    "seller memberships for the contact email",
  );
  const membershipMember = membership?.member;
  if (!membership || !membershipMember?.is_active || !membership.is_owner)
    throw new Error("production provisioning conflict: seller requires its active owner membership");
  sameText(membership.seller_id, seller.id, "seller membership seller");
  const member = { id: membership.member_id, email: membershipMember.email };

  const locationRows = await graph<StockLocationProjection>(query, {
    entity: "stock_location",
    fields: ["id", "name", "fulfillment_providers.id", "fulfillment_sets.id", "fulfillment_sets.name", "sales_channels.id"],
    filters: { name: input.fulfillment.locationName },
  });
  let location = exactlyOne(locationRows, "stock locations");
  if (!location) {
    const address = input.fulfillment.address && {
      address_1: input.fulfillment.address.address1,
      country_code: VIETNAM_COUNTRY,
      ...(input.fulfillment.address.city ? { city: input.fulfillment.address.city } : {}),
    };
    location = requireResult(exactlyOne((await createSellerStockLocationsWorkflow(container).run({
      input: {
        seller_id: seller.id,
        locations: [{
          name: input.fulfillment.locationName,
          ...(address ? { address } : {}),
        }],
      },
    })).result as StockLocationProjection[], "created stock locations"), "stock location");
    await link.create({
      [Modules.STOCK_LOCATION]: { stock_location_id: location.id },
      [Modules.FULFILLMENT]: { fulfillment_provider_id: "manual_manual" },
    });
    const refreshed = await graph<StockLocationProjection>(query, {
      entity: "stock_location",
      fields: ["id", "name", "fulfillment_providers.id", "fulfillment_sets.id", "fulfillment_sets.name", "sales_channels.id"],
      filters: { id: location.id },
    });
    location = exactlyOne(refreshed, "stock location records");
  }
  if (!location) throw new Error("stock location was not created");
  sameText(location.name, input.fulfillment.locationName, "stock location name");
  const locationOwners = await graph<StockLocationSellerProjection>(query, {
    entity: "stock_location_seller",
    fields: ["seller_id", "stock_location_id"],
    filters: { stock_location_id: location.id },
  });
  const locationOwner = exactlyOne(locationOwners, "stock location owners");
  if (!locationOwner || locationOwner.seller_id !== seller.id)
    throw new Error("production provisioning conflict: stock location belongs to another seller");
  if (!location.fulfillment_providers?.some((entry) => entry.id === "manual_manual")) {
    if (location.fulfillment_providers?.length)
      throw new Error("production provisioning conflict: stock location fulfillment provider");
    await link.create({
      [Modules.STOCK_LOCATION]: { stock_location_id: location.id },
      [Modules.FULFILLMENT]: { fulfillment_provider_id: "manual_manual" },
    });
  }
  if (!location.sales_channels?.some((value) => value.id === channel.id))
    await linkSalesChannelsToStockLocationWorkflow(container).run({ input: { id: location.id, add: [channel.id] } });

  const locationWithSetRows = await graph<StockLocationProjection>(query, {
    entity: "stock_location",
    fields: ["id", "name", "fulfillment_sets.id", "fulfillment_sets.name"],
    filters: { id: location.id },
  });
  const locationWithSet = exactlyOne(locationWithSetRows, "stock location records");
  if (!locationWithSet) throw new Error("stock location could not be reread");
  let fulfillmentSet = exactlyOne(
    locationWithSet.fulfillment_sets?.filter((entry) => entry.name === input.fulfillment.fulfillmentSetName) ?? [],
    "fulfillment sets",
  );
  if (!fulfillmentSet && (locationWithSet.fulfillment_sets?.length ?? 0))
    throw new Error("production provisioning conflict: stock location has a different fulfillment set");
  if (!fulfillmentSet) {
    await createLocationFulfillmentSetWorkflow(container).run({
      input: {
        location_id: location.id,
        fulfillment_set_data: { name: input.fulfillment.fulfillmentSetName, type: "shipping" },
      },
    });
    const refreshed = await graph<StockLocationProjection>(query, {
      entity: "stock_location",
      fields: ["fulfillment_sets.id", "fulfillment_sets.name"],
      filters: { id: location.id },
    });
    fulfillmentSet = exactlyOne(
      refreshed[0]?.fulfillment_sets?.filter((entry) => entry.name === input.fulfillment.fulfillmentSetName) ?? [],
      "fulfillment sets",
    );
  }
  if (!fulfillmentSet?.id) throw new Error("fulfillment set was not created");

  const zones = await graph<ServiceZoneProjection>(query, {
    entity: "service_zone",
    fields: ["id", "name", "fulfillment_set_id", "geo_zones.country_code"],
    filters: { name: input.fulfillment.serviceZoneName },
  });
  let zone = exactlyOne(zones, "service zones");
  if (!zone) {
    zone = requireResult(exactlyOne((await createServiceZonesWorkflow(container).run({
      input: {
        data: [{
          fulfillment_set_id: fulfillmentSet.id,
          name: input.fulfillment.serviceZoneName,
          geo_zones: [{ country_code: VIETNAM_COUNTRY, type: "country" }],
        }],
      },
    })).result as ServiceZoneProjection[], "created service zones"), "service zone");
  }
  sameText(zone.name, input.fulfillment.serviceZoneName, "service zone name");
  sameText(zone.fulfillment_set_id, fulfillmentSet.id, "service zone fulfillment set");
  if (!Array.isArray(zone.geo_zones) || !zone.geo_zones.some((entry) => entry.country_code === VIETNAM_COUNTRY))
    throw new Error("production provisioning conflict: service zone country");

  const shippingOptions = await graph<ShippingOptionProjection>(query, {
    entity: "shipping_option",
    fields: ["id", "name", "seller.id", "service_zone_id", "shipping_profile_id", "provider_id", "price_type", "prices.amount", "prices.currency_code"],
    filters: { name: input.fulfillment.shippingOptionName },
  });
  let shippingOption = exactlyOne(shippingOptions, "shipping options");
  if (!shippingOption) {
    await createSellerShippingOptionsWorkflow(container).run({
      input: {
        seller_id: seller.id,
        shipping_options: [{
          name: input.fulfillment.shippingOptionName,
          price_type: "flat",
          provider_id: "manual_manual",
          service_zone_id: zone.id,
          shipping_profile_id: profile.id,
          type: { label: "Digital", description: "Delivered to your Atum account.", code: "digital" },
          prices: [{ currency_code: PROTON_CURRENCY, amount: 0 }, { region_id: region.id, amount: 0 }],
          rules: [
            { attribute: "enabled_in_store", value: "true", operator: "eq" },
            { attribute: "is_return", value: "false", operator: "eq" },
          ],
        }],
      },
    });
    const refreshed = await graph<ShippingOptionProjection>(query, {
      entity: "shipping_option",
      fields: ["id", "name", "seller.id", "service_zone_id", "shipping_profile_id", "provider_id", "price_type", "prices.amount", "prices.currency_code"],
      filters: { name: input.fulfillment.shippingOptionName },
    });
    shippingOption = exactlyOne(refreshed, "shipping options");
  }
  if (!shippingOption) throw new Error("shipping option was not created");
  sameText(shippingOption.service_zone_id, zone.id, "shipping option service zone");
  sameText(shippingOption.shipping_profile_id, profile.id, "shipping option profile");
  sameText(shippingOption.provider_id, "manual_manual", "shipping option provider");
  sameText(shippingOption.price_type, "flat", "shipping option price type");
  if (shippingOption.seller?.id !== seller.id)
    throw new Error("production provisioning conflict: shipping option belongs to another seller");
  if (!Array.isArray(shippingOption.prices) || !samePrice(shippingOption.prices, 0))
    throw new Error("production provisioning conflict: shipping option price");

  const records = [] as Array<{ itemId: string; productId: string; variantId: string; offerId: string }>;
  for (const item of input.items) records.push(await ensureOffer(container, query, seller, member, location, profile, item));

  await writePrivateProvisioningReceipt(receiptPath, makeProvisioningReceipt(input, {
    sellerId: seller.id,
    memberId: member.id,
    regionId: region.id,
    salesChannelId: channel.id,
    shippingProfileId: profile.id,
    stockLocationId: location.id,
    serviceZoneId: zone.id,
    shippingOptionId: shippingOption.id,
    items: records,
  }));
  // Deliberately avoids IDs and authorization evidence in stdout/logs.
  container.resolve(ContainerRegistrationKeys.LOGGER).info(`Atum Store production products reconciled (${records.length} items)`);
}

async function ensureOffer(
  container: any,
  query: GraphQuery,
  seller: SellerProjection,
  member: { id: string; email?: string },
  location: StockLocationProjection,
  profile: ShippingProfileProjection,
  item: ProductionItem,
) {
  const products = await graph<ProductProjection>(query, {
    entity: "product",
    fields: ["id", "handle", "title", "description", "status", "sellers.id", "variants.id", "variants.sku", "variants.title"],
    filters: { handle: item.handle },
  });
  let product = exactlyOne(products, `products for ${item.itemId}`);
  if (!product) {
    await createProductsWorkflow(container).run({
      input: {
        created_by: member.id,
        products: [{
          title: item.titleVi,
          handle: item.handle,
          description: item.descriptionVi,
          // Publish only after validating the seller, variant and offer below.
          status: ProductStatus.DRAFT,
          variants: [{ title: "Standard", sku: item.sku }],
        } as any],
      },
    });
    const refreshed = await graph<ProductProjection>(query, {
      entity: "product",
      fields: ["id", "handle", "title", "description", "status", "sellers.id", "variants.id", "variants.sku", "variants.title"],
      filters: { handle: item.handle },
    });
    product = exactlyOne(refreshed, `products for ${item.itemId}`);
  }
  if (!product) throw new Error(`product was not created for ${item.itemId}`);
  sameText(product.handle, item.handle, `product handle for ${item.itemId}`);
  sameText(product.title, item.titleVi, `product title for ${item.itemId}`);
  sameText(product.description, item.descriptionVi, `product description for ${item.itemId}`);
  if (product.status !== ProductStatus.DRAFT && product.status !== ProductStatus.PUBLISHED)
    throw new Error(`production provisioning conflict: product status for ${item.itemId}`);
  const variant = exactlyOne(
    product.variants?.filter((entry) => entry.sku === item.sku) ?? [],
    `variants for ${item.itemId}`,
  );
  if (product.variants?.length !== 1)
    throw new Error(`production provisioning conflict: extra product variants for ${item.itemId}`);
  if (!variant?.id) throw new Error(`product variant was not created for ${item.itemId}`);
  sameText(variant.title, "Standard", `product variant title for ${item.itemId}`);
  if (product.sellers?.length && (product.sellers.length !== 1 || product.sellers[0]?.id !== seller.id))
    throw new Error(`production provisioning conflict: product belongs to another seller for ${item.itemId}`);
  if (!product.sellers?.some((entry) => entry.id === seller.id))
    await linkSellersToProductWorkflow(container).run({ input: { id: product.id, add: [seller.id] } });

  const offerSku = `OFFER-${item.sku}`;
  const offers = await graph<OfferProjection>(query, {
    entity: "offer",
    fields: ["id", "sku", "seller.id", "variant_id", "shipping_profile_id", "prices.amount", "prices.currency_code"],
    filters: { sku: offerSku },
  });
  let offer = exactlyOne(offers, `offers for ${item.itemId}`);
  if (!offer) {
    await createOffersWorkflow(container).run({
      input: {
        offers: [{
          seller_id: seller.id,
          created_by: member.id,
          sku: offerSku,
          variant_id: variant.id,
          shipping_profile_id: profile.id,
          inventory_items: [{
            sku: offerSku,
            stock_levels: [{ location_id: location.id, stocked_quantity: 1_000_000 }],
          }],
          prices: [{ amount: item.priceProtons, currency_code: PROTON_CURRENCY }],
        } as any],
      },
    });
    const refreshed = await graph<OfferProjection>(query, {
      entity: "offer",
      fields: ["id", "sku", "seller.id", "variant_id", "shipping_profile_id", "prices.amount", "prices.currency_code"],
      filters: { sku: offerSku },
    });
    offer = exactlyOne(refreshed, `offers for ${item.itemId}`);
  }
  if (!offer) throw new Error(`offer was not created for ${item.itemId}`);
  sameText(offer.sku, offerSku, `offer sku for ${item.itemId}`);
  sameText(offer.seller?.id, seller.id, `offer seller for ${item.itemId}`);
  sameText(offer.variant_id, variant.id, `offer variant for ${item.itemId}`);
  sameText(offer.shipping_profile_id, profile.id, `offer profile for ${item.itemId}`);
  if (!samePrice(offer.prices, item.priceProtons))
    throw new Error(`production provisioning conflict: offer price for ${item.itemId}`);
  // Medusa's order workflow requires published master products. This operator
  // input explicitly authorizes their launch; the separate private Atum shelf
  // publication and checkout policy still control customer access and payment.
  if (product.status === ProductStatus.DRAFT) {
    await updateProductsWorkflow(container).run({
      input: { products: [{ id: product.id, status: MedusaProductStatus.PUBLISHED }] },
    });
  }
  return { itemId: item.itemId, productId: product.id, variantId: variant.id, offerId: offer.id };
}
