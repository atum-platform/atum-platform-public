import { createHash, createHmac, timingSafeEqual } from "node:crypto";

export interface StoreServiceBinding {
  method: string;
  path: string;
  body: string;
}
export interface StoreServiceIdentity {
  principal: string;
  assistantId: string | null;
  caps?: string[];
}
export interface StoreServiceClaims extends StoreServiceIdentity {
  audience: "atum-marketplace-store-v1";
  method: string;
  path: string;
  digest: string;
  issuedAt: number;
  expiresAt: number;
}
function canonicalStoreCapabilities(value: unknown): value is string[] {
  return (
    Array.isArray(value) &&
    value.length > 0 &&
    value.length <= 16 &&
    value.every(
      (v) =>
        typeof v === "string" &&
        /^[a-z][a-z0-9-]*(\.[a-z0-9-]+)*\.[0-9]{1,3}$/.test(v),
    ) &&
    Buffer.byteLength(value.join(","), "utf8") <= 256 &&
    value.every((v, i) => i === 0 || value[i - 1] < v)
  );
}

const uuid = (v: unknown): v is string =>
  typeof v === "string" &&
  /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(v);
const fail = (): never => {
  throw new Error("store_service_denied");
};
function keyBytes(key: string): Buffer {
  if (
    typeof key !== "string" ||
    Buffer.byteLength(key) < 32 ||
    Buffer.byteLength(key) > 256 ||
    key.trim() !== key ||
    /[\r\n\0]/.test(key)
  )
    fail();
  return Buffer.from(key, "utf8");
}
function binding(input: StoreServiceBinding): string {
  if (
    !["GET", "POST"].includes(input.method) ||
    !/^\/atum-store\/(catalog|paid-content|entitlements|purchases|purchases\/by-key\/[a-f0-9-]{36}|purchases\/[a-f0-9-]{36}|entitlements\/[a-f0-9-]{36}\/cancel|tasks|tasks\/resolve|topups|topups\/[a-f0-9-]{36}|pets\/assets|pets\/credit|pets\/publications\/(begin|finish))$/i.test(
      input.path,
    ) ||
    typeof input.body !== "string" ||
    Buffer.byteLength(input.body) > 32768 ||
    (input.method === "GET" && input.body !== "")
  )
    fail();
  return createHash("sha256").update(input.body, "utf8").digest("hex");
}
export function signStoreAssertion(
  input: StoreServiceBinding & StoreServiceIdentity,
  key: string,
  options: { now?: number } = {},
): string {
  const now = Math.floor((options.now ?? Date.now()) / 1000);
  if (
    !Number.isSafeInteger(now) ||
    !uuid(input.principal) ||
    !(input.assistantId === null || uuid(input.assistantId)) ||
    (input.caps !== undefined && !canonicalStoreCapabilities(input.caps))
  )
    fail();
  const claims: StoreServiceClaims = {
    audience: "atum-marketplace-store-v1",
    principal: input.principal,
    assistantId: input.assistantId,
    method: input.method,
    path: input.path,
    digest: binding(input),
    issuedAt: now,
    expiresAt: now + 30,
    ...(input.caps ? { caps: input.caps } : {}),
  };
  const payload = Buffer.from(JSON.stringify(claims), "utf8").toString(
    "base64url",
  );
  return `${payload}.${createHmac("sha256", keyBytes(key)).update(payload).digest("base64url")}`;
}
export function verifyStoreAssertion(
  token: string,
  input: StoreServiceBinding,
  key: string,
  options: { now?: number } = {},
): StoreServiceIdentity {
  if (
    typeof token !== "string" ||
    token.length > 2048 ||
    !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}$/.test(token)
  )
    fail();
  const [payload, encoded] = token.split(".") as [string, string];
  const supplied = Buffer.from(encoded, "base64url");
  const expected = createHmac("sha256", keyBytes(key)).update(payload).digest();
  if (
    supplied.length !== expected.length ||
    !timingSafeEqual(supplied, expected)
  )
    fail();
  let c: StoreServiceClaims;
  try {
    c = JSON.parse(Buffer.from(payload, "base64url").toString("utf8"));
  } catch {
    return fail();
  }
  const now = Math.floor((options.now ?? Date.now()) / 1000);
  if (
    !c ||
    Object.keys(c).length !== (c.caps === undefined ? 8 : 9) ||
    (c.caps !== undefined && !canonicalStoreCapabilities(c.caps)) ||
    c.audience !== "atum-marketplace-store-v1" ||
    !uuid(c.principal) ||
    !(c.assistantId === null || uuid(c.assistantId)) ||
    c.method !== input.method ||
    c.path !== input.path ||
    c.digest !== binding(input) ||
    !Number.isSafeInteger(c.issuedAt) ||
    !Number.isSafeInteger(c.expiresAt) ||
    c.expiresAt !== c.issuedAt + 30 ||
    c.issuedAt > now + 5 ||
    c.expiresAt <= now ||
    c.expiresAt > now + 35
  )
    fail();
  return {
    principal: c.principal,
    assistantId: c.assistantId,
    ...(c.caps ? { caps: c.caps } : {}),
  };
}
