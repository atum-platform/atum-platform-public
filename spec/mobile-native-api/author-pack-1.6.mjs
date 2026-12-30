#!/usr/bin/env node
// Author or --check the frozen spec/mobile-native-api/v1.6 (atum.mobile-native-api/1.6) contract pack.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";

const base = new URL("v1.5/", import.meta.url);
const workPhone = new URL("../work-phone/v1/", import.meta.url);
const target = new URL("v1.6/", import.meta.url);
const readText = (url) => readFileSync(url, "utf8");
const jsonBuf = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");
const sha256Hex = (input) => createHash("sha256").update(input, "utf8").digest("hex");

const basePin = readText(new URL("PINNED-SHA256", base)).trim();
const workPhonePin = readText(new URL("PINNED-SHA256", workPhone)).trim();

const ISSUER = "https://auth.atum.test/";
const SUBJECT = "01JPHNUSER0000000000000001";
const PRINCIPAL = "22222222-2222-4222-8222-222222222222";
const REVISION = "cap-rev-1";

function evalMe({ caller, header, flagEnabled, audience, targetAudience }) {
  const baseObj = { issuer: ISSUER, subject: SUBJECT, principal: PRINCIPAL };
  if (caller === "browser") return baseObj;
  const betaFeatures = audience === "internal";
  if (!header) return { ...baseObj, betaFeatures };
  const account = {};
  if (flagEnabled && audience !== "lookup_failed") {
    account.work_relay = {
      contract: "atum.work-phone/1",
      entitled: audience === "internal" || targetAudience === "public",
    };
  }
  return {
    ...baseObj,
    betaFeatures,
    capabilities: { revision: REVISION, account, companies: {} },
  };
}

const b1 = evalMe({ caller: "native", header: false, flagEnabled: false, audience: "internal", targetAudience: "internal" });
const b2 = evalMe({ caller: "native", header: false, flagEnabled: true, audience: "internal", targetAudience: "internal" });
const b3AbsentOff = evalMe({ caller: "browser", header: false, flagEnabled: false, audience: "internal", targetAudience: "internal" });
const b3AbsentOn = evalMe({ caller: "browser", header: false, flagEnabled: true, audience: "internal", targetAudience: "internal" });
const b3PresentOff = evalMe({ caller: "browser", header: true, flagEnabled: false, audience: "internal", targetAudience: "internal" });
const b3PresentOn = evalMe({ caller: "browser", header: true, flagEnabled: true, audience: "internal", targetAudience: "internal" });
const b4Public = evalMe({ caller: "native", header: false, flagEnabled: true, audience: "public", targetAudience: "internal" });
const b5HeaderAbsent = evalMe({ caller: "native", header: false, flagEnabled: true, audience: "lookup_failed", targetAudience: "public" });
const b5HeaderPresent = evalMe({ caller: "native", header: true, flagEnabled: true, audience: "lookup_failed", targetAudience: "public" });
const b6 = evalMe({ caller: "native", header: true, flagEnabled: false, audience: "internal", targetAudience: "internal" });
const enabledEntitled = evalMe({ caller: "native", header: true, flagEnabled: true, audience: "internal", targetAudience: "internal" });
const enabledPublicEntitled = evalMe({ caller: "native", header: true, flagEnabled: true, audience: "public", targetAudience: "public" });
const enabledNotEntitled = evalMe({ caller: "native", header: true, flagEnabled: true, audience: "public", targetAudience: "internal" });

// Assert byte-identity guarantees
assert.equal(JSON.stringify(b1), JSON.stringify(b2), "B-1 and B-2 must be byte-identical");
for (const other of [b3AbsentOn, b3PresentOff, b3PresentOn]) {
  assert.equal(JSON.stringify(b3AbsentOff), JSON.stringify(other), "all four B-3 browser responses must be byte-identical");
}

const byteIdentityVector = {
  profile: "atum.mobile-native-api.me-byte-identity/1.6",
  cases: [
    { id: "B-1", caller: "native", capabilitiesHeaderPresent: false, flagEnabled: false, audience: "internal", targetAudience: "internal", body: b1, compactJsonSha256: sha256Hex(JSON.stringify(b1)), byteIdenticalTo: "B-2" },
    { id: "B-2", caller: "native", capabilitiesHeaderPresent: false, flagEnabled: true, audience: "internal", targetAudience: "internal", body: b2, compactJsonSha256: sha256Hex(JSON.stringify(b2)), byteIdenticalTo: "B-1" },
    { id: "B-3-absent-off", caller: "browser", capabilitiesHeaderPresent: false, flagEnabled: false, audience: "internal", targetAudience: "internal", body: b3AbsentOff, compactJsonSha256: sha256Hex(JSON.stringify(b3AbsentOff)), byteIdenticalTo: "B-3-present-on" },
    { id: "B-3-absent-on", caller: "browser", capabilitiesHeaderPresent: false, flagEnabled: true, audience: "internal", targetAudience: "internal", body: b3AbsentOn, compactJsonSha256: sha256Hex(JSON.stringify(b3AbsentOn)), byteIdenticalTo: "B-3-absent-off" },
    { id: "B-3-present-off", caller: "browser", capabilitiesHeaderPresent: true, flagEnabled: false, audience: "internal", targetAudience: "internal", body: b3PresentOff, compactJsonSha256: sha256Hex(JSON.stringify(b3PresentOff)), byteIdenticalTo: "B-3-absent-off" },
    { id: "B-3-present-on", caller: "browser", capabilitiesHeaderPresent: true, flagEnabled: true, audience: "internal", targetAudience: "internal", body: b3PresentOn, compactJsonSha256: sha256Hex(JSON.stringify(b3PresentOn)), byteIdenticalTo: "B-3-absent-off" },
    { id: "B-4-public", caller: "native", capabilitiesHeaderPresent: false, flagEnabled: true, audience: "public", targetAudience: "internal", body: b4Public, compactJsonSha256: sha256Hex(JSON.stringify(b4Public)), byteIdenticalTo: null },
    { id: "B-5-absent", caller: "native", capabilitiesHeaderPresent: false, flagEnabled: true, audience: "lookup_failed", targetAudience: "public", body: b5HeaderAbsent, compactJsonSha256: sha256Hex(JSON.stringify(b5HeaderAbsent)), byteIdenticalTo: null },
    { id: "B-5-present", caller: "native", capabilitiesHeaderPresent: true, flagEnabled: true, audience: "lookup_failed", targetAudience: "public", body: b5HeaderPresent, compactJsonSha256: sha256Hex(JSON.stringify(b5HeaderPresent)), byteIdenticalTo: null },
    { id: "B-6", caller: "native", capabilitiesHeaderPresent: true, flagEnabled: false, audience: "internal", targetAudience: "internal", body: b6, compactJsonSha256: sha256Hex(JSON.stringify(b6)), byteIdenticalTo: null },
    { id: "enabled-internal-entitled", caller: "native", capabilitiesHeaderPresent: true, flagEnabled: true, audience: "internal", targetAudience: "internal", body: enabledEntitled, compactJsonSha256: sha256Hex(JSON.stringify(enabledEntitled)), byteIdenticalTo: null },
    { id: "enabled-public-entitled", caller: "native", capabilitiesHeaderPresent: true, flagEnabled: true, audience: "public", targetAudience: "public", body: enabledPublicEntitled, compactJsonSha256: sha256Hex(JSON.stringify(enabledPublicEntitled)), byteIdenticalTo: null },
    { id: "enabled-public-not-entitled", caller: "native", capabilitiesHeaderPresent: true, flagEnabled: true, audience: "public", targetAudience: "internal", body: enabledNotEntitled, compactJsonSha256: sha256Hex(JSON.stringify(enabledNotEntitled)), byteIdenticalTo: null },
  ],
};

const ref = (name) => ({ ref: name });
const lit = (value) => ({ const: value });
const obj = (required, optional = {}) => ({ type: "object", required, optional, additional: false });

const types = {
  uuid: { type: "string", min: 36, max: 36, pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
  sha256: { type: "string", min: 64, max: 64, pattern: "[0-9a-f]{64}" },
  work_relay_capability: obj({ contract: lit("atum.work-phone/1"), entitled: { type: "boolean" } }),
  me_capabilities: obj({
    revision: { type: "string", min: 1, max: 128, pattern: "[A-Za-z0-9._:-]{1,128}" },
    account: obj({}, { work_relay: ref("work_relay_capability") }),
    companies: obj({}),
  }),
};

const directions = {
  platform_to_native: {
    from: "platform",
    to: "native_client",
    forbidden_fields: ["company_work", "pairwise_subject", "installation_id", "link_epoch"],
  },
  platform_to_browser: {
    from: "platform",
    to: "browser_client",
    forbidden_fields: ["capabilities", "betaFeatures", "company_work"],
  },
  conformance_vector: {
    from: "contract_pack",
    to: "all_homes",
    forbidden_fields: ["company_work"],
  },
};

const messages = {
  "me.native.response": {
    direction: "platform_to_native",
    schema: obj(
      {
        issuer: { type: "string", min: 1, max: 512 },
        subject: { type: "string", min: 1, max: 256 },
        principal: ref("uuid"),
        betaFeatures: { type: "boolean" },
      },
      { capabilities: ref("me_capabilities") },
    ),
  },
  "me.browser.response": {
    direction: "platform_to_browser",
    schema: obj({
      issuer: { type: "string", min: 1, max: 512 },
      subject: { type: "string", min: 1, max: 256 },
      principal: ref("uuid"),
    }),
  },
  "vector.me_byte_identity": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.mobile-native-api.me-byte-identity/1.6"),
      cases: {
        type: "array",
        min: 8,
        max: 32,
        items: obj({
          id: { type: "string", min: 1, max: 64, pattern: "[A-Za-z0-9_-]{1,64}" },
          caller: { enum: ["native", "browser"] },
          capabilitiesHeaderPresent: { type: "boolean" },
          flagEnabled: { type: "boolean" },
          audience: { enum: ["internal", "public", "lookup_failed"] },
          targetAudience: { enum: ["internal", "public"] },
          body: { type: "object", required: {}, optional: {}, additional: true },
          compactJsonSha256: ref("sha256"),
          byteIdenticalTo: { anyOf: [{ type: "string", min: 1, max: 64 }, { type: "null" }] },
        }),
      },
    }),
  },
};

const fixtureTable = {
  "fixtures/me/native.b1-header-absent-flag-off.accept.json": ["me.native.response", b1],
  "fixtures/me/native.b2-header-absent-flag-on.accept.json": ["me.native.response", b2],
  "fixtures/me/native.b4-header-absent-public.accept.json": ["me.native.response", b4Public],
  "fixtures/me/native.b5-header-absent-audience-failed.accept.json": ["me.native.response", b5HeaderAbsent],
  "fixtures/me/native.b5-header-present-audience-failed.accept.json": ["me.native.response", b5HeaderPresent],
  "fixtures/me/native.b6-header-present-flag-off.accept.json": ["me.native.response", b6],
  "fixtures/me/native.header-present-enabled-entitled.accept.json": ["me.native.response", enabledEntitled],
  "fixtures/me/native.header-present-enabled-public-entitled.accept.json": ["me.native.response", enabledPublicEntitled],
  "fixtures/me/native.header-present-enabled-not-entitled.accept.json": ["me.native.response", enabledNotEntitled],
  "fixtures/me/native.leaked-company-work.reject.json": [
    "me.native.response",
    { ...enabledEntitled, capabilities: { ...enabledEntitled.capabilities, account: { ...enabledEntitled.capabilities.account, company_work: { contract: "atum.work-phone/1", entitled: true } } } },
    "forbidden_field",
  ],
  "fixtures/me/native.wrong-contract-version.reject.json": [
    "me.native.response",
    { ...enabledEntitled, capabilities: { ...enabledEntitled.capabilities, account: { work_relay: { contract: "atum.work-phone/2", entitled: true } } } },
    "const",
  ],
  "fixtures/me/browser.b3-header-absent.accept.json": ["me.browser.response", b3AbsentOff],
  "fixtures/me/browser.b3-header-absent-flag-on.accept.json": ["me.browser.response", b3AbsentOn],
  "fixtures/me/browser.b3-header-present-flag-off.accept.json": ["me.browser.response", b3PresentOff],
  "fixtures/me/browser.b3-header-present-flag-on.accept.json": ["me.browser.response", b3PresentOn],
  "fixtures/me/browser.with-capabilities.reject.json": ["me.browser.response", { ...b3AbsentOff, capabilities: { revision: REVISION, account: {}, companies: {} } }, "forbidden_field"],
  "fixtures/me/browser.with-beta-features.reject.json": ["me.browser.response", { ...b3AbsentOff, betaFeatures: false }, "forbidden_field"],
  "fixtures/vectors/me-byte-identity-b1-b6.vectors.json": ["vector.me_byte_identity", byteIdentityVector],
};

const outputs = new Map();
const fixtures = [];
for (const file of Object.keys(fixtureTable).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) {
  const [message, body, violation] = fixtureTable[file];
  outputs.set(file, jsonBuf(body));
  fixtures.push({ file, message, expect: violation ? "reject" : "accept", ...(violation ? { violation } : {}) });
}

outputs.set(
  "README.md",
  Buffer.from(
    readText(new URL("readme-1.6.md", import.meta.url))
      .replace("{{BASE_PIN}}", basePin)
      .replace("{{WORK_PHONE_PIN}}", workPhonePin),
    "utf8",
  ),
);

const packFiles = ["contract.json", ...outputs.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

const contract = {
  contract_id: "atum.mobile-native-api",
  version: "1.6",
  status: "frozen",
  pack_files: packFiles,
  base: {
    contract: "atum.mobile-native-api/1.5",
    path: "spec/mobile-native-api/v1.5",
    sha256: basePin,
    rule: "additive amendment: /1 through /1.5 remain unchanged; adds header-gated capabilities block on non-browser GET /me (x-atum-capabilities: 1) and admits the four /api/matrix/v1/work/phone/* routes for ios_domain and ios_combined",
  },
  dependencies: [
    {
      contract: "atum.work-phone/1",
      path: "spec/work-phone/v1",
      sha256: workPhonePin,
    },
  ],
  row: "RD-7 Work on iPhone — P-0 /me capability negotiation & P-1 phone route admission",
  amendments: [
    {
      id: "me-capabilities-header-gated",
      change: "GET /api/matrix/v1/me with header x-atum-capabilities: 1 on the non-browser branch adds capabilities: { revision, account: { work_relay? }, companies: {} }. Header present always yields capabilities (account: {} when flag off or audience lookup fails); header absent never yields it; browser branch never yields betaFeatures or capabilities with or without the header. Audience lookup failure keeps betaFeatures: false and the existing note and omits work_relay.",
    },
    {
      id: "work-phone-ios-admission",
      change: "Admits POST /api/matrix/v1/work/phone/registration, DELETE /api/matrix/v1/work/phone/registration/{phoneId}, GET /api/matrix/v1/work/phone/{phoneId}/hosts, and POST /api/matrix/v1/work/phone/{phoneId}/assertion to configured ios_domain and ios_combined clients under unchanged /1, /1.3, and /1.5 MAS introspection, no-cookie, no-Origin, no-store, and budget rules, requiring x-atum-work-phone-contract: 1.",
    },
    {
      id: "app-review-freeze-byte-identity",
      change: "Freezes B-1 through B-6 byte-identity comparison vectors proving zero wire change when x-atum-capabilities: 1 is absent or on the browser branch.",
    },
  ],
  directions,
  types,
  messages,
  invariants: [],
  state_machines: {},
  fixtures,
};

outputs.set("contract.json", jsonBuf(contract));

const digest = createHash("sha256");
for (const name of packFiles) {
  const pathBytes = Buffer.from(name, "utf8");
  const body = outputs.get(name);
  const pathLen = Buffer.alloc(4);
  const bodyLen = Buffer.alloc(8);
  pathLen.writeUInt32BE(pathBytes.length, 0);
  bodyLen.writeBigUInt64BE(BigInt(body.length), 0);
  digest.update(pathLen).update(pathBytes).update(bodyLen).update(body);
}
const pin = digest.digest("hex");
outputs.set("PINNED-SHA256", Buffer.from(`${pin}\n`, "utf8"));

const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  const fileUrl = new URL(name, target);
  if (checking) {
    assert.deepEqual(readFileSync(fileUrl), body, `drift in spec/mobile-native-api/v1.6/${name}`);
  } else {
    mkdirSync(new URL("./", fileUrl), { recursive: true });
    writeFileSync(fileUrl, body);
  }
}

console.log(`OK mobile-native-api 1.6 pack ${checking ? "matches" : "written"} sha256=${pin} fixtures=${fixtures.length}`);
