import {
  PRODUCTION_COMPANY,
  makeProvisioningReceipt,
  parseProductionProvisioningInput,
} from "../atum-production-provisioning";

const input = (): any => ({
  schemaVersion: 1,
  operatorAuthorization: {
    confirmedBy: "Anka launch operator",
    confirmedAt: "2026-10-03T04:00:00.000Z",
    evidence: "Owner authorization recorded in the launch runbook.",
  },
  seller: {
    companyName: PRODUCTION_COMPANY,
    principal: "5fef881c-ceb5-46bd-b93b-fda7150de381",
    email: "store@anka.vc",
    firstName: "Anka",
    lastName: "Store",
  },
  region: { name: "Việt Nam (Protons)", salesChannelName: "Atum Store" },
  fulfillment: {
    locationName: "Anka Store digital delivery",
    fulfillmentSetName: "Anka Store digital fulfillment",
    serviceZoneName: "Việt Nam",
    shippingOptionName: "Digital delivery",
  },
  items: [
    ["pet/gigi", 90000], ["pet/cookie", 90000], ["pet/mochi", 90000],
    ["pet/bailey", 90000], ["pet/hatch-first", 65000], ["pet/hatch", 180000],
  ].map(([itemId, priceProtons]) => ({
    itemId,
    titleVi: `Sản phẩm ${itemId}`,
    descriptionVi: `Mô tả tiếng Việt cho ${itemId}.`,
    handle: `atum-${String(itemId).replace("/", "-")}`,
    sku: `ATUM-${String(itemId).replace("/", "-").toUpperCase()}`,
    priceProtons,
  })),
});

describe("production Store provisioning input", () => {
  it("accepts the six genuine pet offers at their whole-Proton prices", () => {
    const parsed = parseProductionProvisioningInput(input());
    expect(parsed.seller.companyName).toBe(PRODUCTION_COMPANY);
    expect(parsed.items).toHaveLength(6);
  });

  it("does not require a physical address for a digital stock location", () => {
    expect(parseProductionProvisioningInput(input()).fulfillment.address).toBeUndefined();
  });

  it("accepts an operator-supplied address only when it has the upstream-required address line", () => {
    const value = input();
    value.fulfillment.address = { address1: "12 Đường Mẫu" };
    expect(parseProductionProvisioningInput(value).fulfillment.address).toEqual({ address1: "12 Đường Mẫu" });
    value.fulfillment.address = { city: "Hồ Chí Minh" };
    expect(() => parseProductionProvisioningInput(value)).toThrow("invalid production provisioning input");
  });

  it("permits a separately operator-authored skill offer without changing pet requirements", () => {
    const value = input();
    value.items.push({
      itemId: "skill/research-notes",
      titleVi: "Ghi chú nghiên cứu",
      descriptionVi: "Kỹ năng ghi chú bằng tiếng Việt.",
      handle: "atum-skill-research-notes",
      sku: "ATUM-SKILL-RESEARCH-NOTES",
      priceProtons: 39000,
    });
    expect(parseProductionProvisioningInput(value).items).toHaveLength(7);
  });

  it.each([
    ["wrong company", (value: any) => { value.seller.companyName = "Anka Ventures"; }],
    ["missing required pet", (value: any) => { value.items.pop(); }],
    ["changed fixed pet price", (value: any) => { value.items[0].priceProtons = 1; }],
    ["missing authorization evidence", (value: any) => { value.operatorAuthorization.evidence = ""; }],
    ["duplicate handle", (value: any) => { value.items[1].handle = value.items[0].handle; }],
    ["duplicate SKU", (value: any) => { value.items[1].sku = value.items[0].sku; }],
  ])("fails closed for %s", (_name, change) => {
    const value = input();
    change(value);
    expect(() => parseProductionProvisioningInput(value)).toThrow("invalid production provisioning input");
  });

  it("keeps secrets and authorization evidence out of the receipt shape", () => {
    const parsed = parseProductionProvisioningInput(input());
    const receipt = makeProvisioningReceipt(parsed, {
      sellerId: "sel_01",
      memberId: "mem_01",
      regionId: "reg_01",
      salesChannelId: "sc_01",
      shippingProfileId: "sp_01",
      stockLocationId: "sloc_01",
      serviceZoneId: "fz_01",
      shippingOptionId: "so_01",
      items: [{ itemId: "pet/gigi", productId: "prod_01", variantId: "var_01", offerId: "offer_01" }],
    });
    expect(JSON.stringify(receipt)).not.toContain("authorization");
    expect(JSON.stringify(receipt)).not.toContain("password");
    expect(receipt.sellerPrincipal).toBe(parsed.seller.principal);
  });
});
