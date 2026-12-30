import { mkdir, lstat, readFile, rename, writeFile, chmod, unlink } from "node:fs/promises";
import path from "node:path";

export const PRODUCTION_COMPANY = "Anka Ventures Vietnam Company Limited";
export const PROTON_CURRENCY = "vnd";
export const VIETNAM_COUNTRY = "vn";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const HANDLE = /^[a-z0-9][a-z0-9-]{2,120}$/;
const SKU = /^[A-Z0-9][A-Z0-9_-]{2,120}$/;
const GENERIC_ITEM = /^(skill|agent)\/[a-z0-9][a-z0-9-]{1,100}$/;

const REQUIRED_PETS = new Map<string, number>([
  ["pet/gigi", 90_000],
  ["pet/cookie", 90_000],
  ["pet/mochi", 90_000],
  ["pet/bailey", 90_000],
  ["pet/hatch-first", 65_000],
  ["pet/hatch", 180_000],
]);

export interface ProductionItem {
  itemId: string;
  titleVi: string;
  descriptionVi: string;
  handle: string;
  sku: string;
  priceProtons: number;
}

export interface ProductionProvisioningInput {
  schemaVersion: 1;
  operatorAuthorization: {
    confirmedBy: string;
    confirmedAt: string;
    evidence: string;
  };
  seller: {
    companyName: string;
    principal: string;
    email: string;
    firstName: string;
    lastName: string;
  };
  region: {
    name: string;
    salesChannelName: string;
  };
  fulfillment: {
    locationName: string;
    fulfillmentSetName: string;
    serviceZoneName: string;
    shippingOptionName: string;
    /**
     * A digital location has no dispatch address. When an operator elects to
     * record one, Medusa requires address_1 and country_code; city remains
     * optional in the upstream input type.
     */
    address?: {
      address1: string;
      city?: string;
    };
  };
  items: ProductionItem[];
}

export interface ProvisioningReceipt {
  schemaVersion: 1;
  createdAt: string;
  companyName: string;
  sellerPrincipal: string;
  sellerId: string;
  memberId: string;
  regionId: string;
  salesChannelId: string;
  shippingProfileId: string;
  stockLocationId: string;
  serviceZoneId: string;
  shippingOptionId: string;
  items: Array<{
    itemId: string;
    productId: string;
    variantId: string;
    offerId: string;
  }>;
}

const fail = (message: string): never => {
  throw new Error(`invalid production provisioning input: ${message}`);
};

const requiredString = (value: unknown, field: string, max = 500): string => {
  if (typeof value !== "string" || !value.trim() || value.length > max) fail(field);
  const text = value as string;
  return text.trim();
};

const object = (value: unknown, field: string): Record<string, unknown> => {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail(field);
  return value as Record<string, unknown>;
};

const wholeProtons = (value: unknown, field: string): number => {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value < 1 || value > 10_000_000)
    fail(field);
  return value as number;
};

/**
 * Parses only operator-authored input. This deliberately does not model a
 * filing, merchant acceptance, or shelf-publication decision: those records
 * have different owners and are not inferred by product provisioning.
 */
export function parseProductionProvisioningInput(value: unknown): ProductionProvisioningInput {
  const root = object(value, "root");
  if (root.schemaVersion !== 1) fail("schemaVersion");
  const authorization = object(root.operatorAuthorization, "operatorAuthorization");
  const confirmedAt = requiredString(authorization.confirmedAt, "operatorAuthorization.confirmedAt");
  if (!Number.isFinite(Date.parse(confirmedAt))) fail("operatorAuthorization.confirmedAt");
  const seller = object(root.seller, "seller");
  const companyName = requiredString(seller.companyName, "seller.companyName");
  if (companyName !== PRODUCTION_COMPANY) fail("seller.companyName");
  const principal = requiredString(seller.principal, "seller.principal");
  if (!UUID.test(principal)) fail("seller.principal");
  const email = requiredString(seller.email, "seller.email", 254).toLowerCase();
  if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email)) fail("seller.email");

  const region = object(root.region, "region");
  const fulfillment = object(root.fulfillment, "fulfillment");
  const suppliedItems = root.items;
  if (!Array.isArray(suppliedItems) || suppliedItems.length < REQUIRED_PETS.size) fail("items");
  const itemValues = suppliedItems as unknown[];
  const ids = new Set<string>();
  const handles = new Set<string>();
  const skus = new Set<string>();
  const items = itemValues.map((candidate, index) => {
    const item = object(candidate, `items[${index}]`);
    const itemId = requiredString(item.itemId, `items[${index}].itemId`, 120);
    if (ids.has(itemId)) fail(`duplicate itemId ${itemId}`);
    ids.add(itemId);
    const priceProtons = wholeProtons(item.priceProtons, `items[${index}].priceProtons`);
    const expectedPrice = REQUIRED_PETS.get(itemId);
    if (expectedPrice !== undefined && priceProtons !== expectedPrice)
      fail(`fixed price for ${itemId}`);
    if (expectedPrice === undefined && !GENERIC_ITEM.test(itemId))
      fail(`unsupported itemId ${itemId}`);
    const handle = requiredString(item.handle, `items[${index}].handle`, 121);
    const sku = requiredString(item.sku, `items[${index}].sku`, 121);
    if (!HANDLE.test(handle)) fail(`items[${index}].handle`);
    if (!SKU.test(sku)) fail(`items[${index}].sku`);
    if (handles.has(handle) || skus.has(sku)) fail(`duplicate product handle or SKU for ${itemId}`);
    handles.add(handle);
    skus.add(sku);
    return {
      itemId,
      titleVi: requiredString(item.titleVi, `items[${index}].titleVi`, 500),
      descriptionVi: requiredString(item.descriptionVi, `items[${index}].descriptionVi`, 4_000),
      handle,
      sku,
      priceProtons,
    };
  });
  for (const [itemId] of REQUIRED_PETS)
    if (!ids.has(itemId)) fail(`missing required item ${itemId}`);

  return {
    schemaVersion: 1,
    operatorAuthorization: {
      confirmedBy: requiredString(authorization.confirmedBy, "operatorAuthorization.confirmedBy"),
      confirmedAt,
      evidence: requiredString(authorization.evidence, "operatorAuthorization.evidence", 2_000),
    },
    seller: {
      companyName,
      principal,
      email,
      firstName: requiredString(seller.firstName, "seller.firstName", 120),
      lastName: requiredString(seller.lastName, "seller.lastName", 120),
    },
    region: {
      name: requiredString(region.name, "region.name", 200),
      salesChannelName: requiredString(region.salesChannelName, "region.salesChannelName", 200),
    },
    fulfillment: {
      locationName: requiredString(fulfillment.locationName, "fulfillment.locationName", 200),
      fulfillmentSetName: requiredString(fulfillment.fulfillmentSetName, "fulfillment.fulfillmentSetName", 200),
      serviceZoneName: requiredString(fulfillment.serviceZoneName, "fulfillment.serviceZoneName", 200),
      shippingOptionName: requiredString(fulfillment.shippingOptionName, "fulfillment.shippingOptionName", 200),
      address: (() => {
        if (fulfillment.address === undefined) return undefined;
        const address = object(fulfillment.address, "fulfillment.address");
        const city = address.city === undefined
          ? undefined
          : requiredString(address.city, "fulfillment.address.city", 200);
        return {
          address1: requiredString(address.address1, "fulfillment.address.address1", 300),
          ...(city ? { city } : {}),
        };
      })(),
    },
    items,
  };
}

export async function readPrivateProvisioningInput(file: string): Promise<ProductionProvisioningInput> {
  const directory = await lstat(path.dirname(file));
  if (!directory.isDirectory() || directory.isSymbolicLink() || (directory.mode & 0o077))
    throw new Error("provisioning input directory must not be group/world accessible");
  const stat = await lstat(file);
  if (!stat.isFile() || stat.isSymbolicLink()) throw new Error("provisioning input must be a regular file");
  if (stat.mode & 0o077) throw new Error("provisioning input must not be group/world accessible");
  return parseProductionProvisioningInput(JSON.parse(await readFile(file, "utf8")));
}

export function makeProvisioningReceipt(input: ProductionProvisioningInput, ids: Omit<ProvisioningReceipt, "schemaVersion" | "createdAt" | "companyName" | "sellerPrincipal">): ProvisioningReceipt {
  return {
    schemaVersion: 1,
    createdAt: new Date().toISOString(),
    companyName: input.seller.companyName,
    sellerPrincipal: input.seller.principal,
    ...ids,
  };
}

/** Writes IDs only; passwords, API keys and operator evidence never enter this receipt. */
export async function writePrivateProvisioningReceipt(file: string, receipt: ProvisioningReceipt): Promise<void> {
  const directory = path.dirname(file);
  await mkdir(directory, { recursive: true, mode: 0o700 });
  const directoryStat = await lstat(directory);
  if (!directoryStat.isDirectory() || (directoryStat.mode & 0o077))
    throw new Error("provisioning receipt directory must not be group/world accessible");
  try {
    const existing = await lstat(file);
    if (!existing.isFile() || existing.isSymbolicLink() || (existing.mode & 0o077))
      throw new Error("existing provisioning receipt is not private regular file");
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
  }
  const temporary = path.join(directory, `.${path.basename(file)}.${process.pid}.tmp`);
  await writeFile(temporary, `${JSON.stringify(receipt, null, 2)}\n`, { mode: 0o600, flag: "wx" });
  try {
    await rename(temporary, file);
    await chmod(file, 0o600);
  } catch (error) {
    await unlink(temporary).catch(() => undefined);
    throw error;
  }
}
