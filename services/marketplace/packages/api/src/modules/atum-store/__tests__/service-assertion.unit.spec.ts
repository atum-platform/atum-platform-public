import { signStoreAssertion, verifyStoreAssertion } from "../service-assertion";
const key = "x".repeat(32),
  principal = "5ea7a6e0-0000-4000-8000-00000000a001";
describe("Marketplace service assertion", () => {
  it("accepts the signed metadata-only pet publication paths", () => {
    const key = "x".repeat(32);
    const token = signStoreAssertion(
      {
        principal: "5ea7a6e0-0000-4000-8000-000000000001",
        assistantId: null,
        method: "POST",
        path: "/atum-store/pets/publications/begin",
        body: '{"requestId":"5ea7a6e0-0000-4000-8000-000000000002"}',
      },
      key,
    );
    expect(
      verifyStoreAssertion(
        token,
        {
          method: "POST",
          path: "/atum-store/pets/publications/begin",
          body: '{"requestId":"5ea7a6e0-0000-4000-8000-000000000002"}',
        },
        key,
      ),
    ).toMatchObject({ assistantId: null });
  });
  it("accepts the signed hatch-credit projection read", () => {
    const token = signStoreAssertion(
      { principal, assistantId: null, method: "GET", path: "/atum-store/pets/credit", body: "" },
      key,
    );
    expect(
      verifyStoreAssertion(token, { method: "GET", path: "/atum-store/pets/credit", body: "" }, key),
    ).toEqual({ principal, assistantId: null });
  });
  it("binds the exact method/path/body and rejects a different request", () => {
    const token = signStoreAssertion(
      {
        method: "POST",
        path: "/atum-store/purchases",
        body: '{"a":1}',
        principal,
        assistantId: null,
      },
      key,
      { now: 1_000_000 },
    );
    expect(
      verifyStoreAssertion(
        token,
        { method: "POST", path: "/atum-store/purchases", body: '{"a":1}' },
        key,
        { now: 1_000_005 },
      ),
    ).toEqual({ principal, assistantId: null });
    expect(() =>
      verifyStoreAssertion(
        token,
        { method: "POST", path: "/atum-store/purchases", body: '{"a": 1}' },
        key,
        { now: 1_000_005 },
      ),
    ).toThrow("store_service_denied");
  });
});
it("authenticates a principal-scoped by-key read and rejects a changed key", () => {
  const binding={method:"GET",path:`/atum-store/purchases/by-key/${principal}`,body:""};
  const token=signStoreAssertion({...binding,principal,assistantId:null},key);
  expect(verifyStoreAssertion(token,binding,key)).toEqual({principal,assistantId:null});
  expect(()=>verifyStoreAssertion(token,{...binding,path:binding.path.replace(/1$/, "2")},key)).toThrow();
});
