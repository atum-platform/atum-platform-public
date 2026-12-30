#!/usr/bin/env node
// Author or --check spec/work-desktop-peer/v1.1 (possession proof, caller kind and the target's online check)
// after building @atum/protocol. signatures.json holds signatures made once by a throwaway P-256 key whose private
// half was never stored, so the vectors pin real bytes that no script can quietly re-sign.
import assert from "node:assert/strict";
import { createHash, createPublicKey, verify } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import * as peer from "../../packages/protocol/dist/esm/work-desktop-peer-1.1.js";

const here = new URL("./", import.meta.url);
const target = new URL("v1.1/", import.meta.url);
const json = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");
const byBytes = (a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b));
const signatures = JSON.parse(readFileSync(new URL("signatures.json", here)));

const id = (n) => `06740000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const [OWNER, MAC, PEER, ENVIRONMENT, ASSERTION, PHONE] = [1, 2, 3, 4, 5, 6].map(id);
const NOW = 1_800_000_000;
const host = { endpoint: "https://my-mac.atumplatform.com", environmentId: ENVIRONMENT, routeEpoch: 9, expiresAtMs: (NOW + 3600) * 1000 };
const desktopBinding = { assertionId: ASSERTION, callerKind: "desktop", callerId: PEER, callerEpoch: 7,
  targetEnrollmentEpoch: 4, routeEpoch: 9, environmentId: ENVIRONMENT };
const mobileBinding = { ...desktopBinding, callerKind: "mobile", callerId: PHONE, callerEpoch: 0 };
const bodies = {
  "host-set": { operation: "work_desktop_peer_host_set", contract: "1.1", deviceServiceId: MAC, ...host },
  "host-clear": { operation: "work_desktop_peer_host_clear", contract: "1.1", deviceServiceId: MAC },
  "assertion-mint": { operation: "work_desktop_peer_assertion_mint", contract: "1.1", deviceServiceId: MAC, targetDeviceServiceId: PEER },
  "check-desktop": { operation: "work_desktop_peer_check", contract: "1.1", deviceServiceId: MAC, binding: desktopBinding },
  "check-mobile": { operation: "work_desktop_peer_check", contract: "1.1", deviceServiceId: MAC, binding: mobileBinding },
};
const payloads = Object.fromEntries(Object.entries(bodies).map(([name, body], index) => [name, {
  operation: body.operation, owner: OWNER, deviceServiceId: MAC, enrollmentEpoch: 4,
  bodyDigest: peer.workDesktopPeerBodyDigest(body), nonce: `vector-nonce-00000000000${index}`, expiresAt: NOW + 60,
}]));

const key = createPublicKey({ key: Buffer.from(signatures.identityKey, "base64url"), format: "der", type: "spki" });
const verifies = (payload, signature) => verify("sha256", peer.workDesktopPeerProofBytes(payload),
  { key, dsaEncoding: "ieee-p1363" }, Buffer.from(signature, "base64url"));
const vectors = Object.entries(bodies).map(([name, body]) => {
  const payload = payloads[name], signature = signatures.signatures[name];
  assert.ok(verifies(payload, signature), `signatures.json does not sign ${name}`);
  return { name, valid: true, request: { ...body, proof: { payload, signature } },
    signedBytesHex: Buffer.from(peer.workDesktopPeerProofBytes(payload)).toString("hex") };
});
const [set, clear, mint, checkDesktop, checkMobile] = vectors.map((vector) => vector.request);
const retimed = { ...mint, proof: { ...mint.proof, payload: { ...mint.proof.payload, expiresAt: NOW + 61 } } };
assert.ok(!verifies(retimed.proof.payload, retimed.proof.signature));
vectors.push(
  { name: "payload-changed-after-signing", valid: false, reason: "signature", request: retimed },
  { name: "body-changed-after-signing", valid: false, reason: "bodyDigest", request: { ...mint, targetDeviceServiceId: PHONE } },
);

const ref = (name) => ({ ref: name });
const lit = (value) => ({ const: value });
const obj = (required) => ({ type: "object", required, optional: {}, additional: false });
const int = (min, max = Number.MAX_SAFE_INTEGER) => ({ type: "integer", min, max });
const text = (pattern, min, max) => ({ type: "string", min, max, pattern });
const uuid = ref("uuid"), epoch = ref("epoch"), route = ref("route_epoch");
const binding = (kind, callerEpoch) => obj({
  assertionId: uuid, callerKind: lit(kind), callerId: uuid, callerEpoch, targetEnrollmentEpoch: epoch, routeEpoch: route, environmentId: uuid,
});
const request = (operation, fields) => obj({ operation: lit(operation), contract: lit("1.1"), deviceServiceId: uuid, ...fields, proof: ref("proof") });
const claims = (kind, callerEpoch) => obj({
  iss: text("https://[a-z0-9.-]+", 1, 253), aud: text("atum-work-desktop-peer:[0-9a-f-]{36}", 59, 59), sub: uuid, iat: int(1), exp: int(1), jti: uuid,
  caller: obj({ id: uuid, epoch: callerEpoch, kind: lit(kind) }),
  target: obj({ id: uuid, epoch, route }), env: uuid,
});
const private_ = ["session", "masUser", "sessionIds", "clientId", "identityKey", "privateKey", "*secret*", "*token*", "*authorization*", "*cookie*"];
const contract = {
  contract_id: "atum.work-desktop-peer",
  version: "1.1",
  status: "frozen",
  row: "REQ-MULTIMAC-T3-FAILOVER-01 slice P2: possession proof for host control and minting, the signed caller kind, and the online check a target Mac makes before it serves a peer",
  base: { contract: "atum.work-desktop-peer/1", path: "packages/protocol/src/work-desktop-peer.ts",
    rule: "version 1 has no pack. Its request, reply and claim shapes stay as they are in that module; 1.1 requests are chosen by contract \"1.1\"" },
  routes: { "POST /api/matrix/v1/device-services": { auth: "owner bearer, then the enrolled Mac's identity key", cache_control: "no-store" } },
  parameters: {
    proof_domain: peer.WORK_DESKTOP_PEER_PROOF_DOMAIN, proof_max_ttl_seconds: peer.WORK_DESKTOP_PEER_PROOF_MAX_TTL_SECONDS,
    assertion_typ: "atum-work-desktop-peer+jwt", assertion_ttl_seconds: 90,
  },
  refusals: peer.WORK_DESKTOP_PEER_11_REFUSAL_STATUS,
  types: {
    uuid: text("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", 36, 36),
    epoch: int(1),
    route_epoch: int(1, 999999999),
    endpoint: text("https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?[.])+(?:atumplatform|trycloudflare)[.]com", 1, 253),
    proof: obj({
      payload: obj({
        operation: { enum: [...peer.WORK_DESKTOP_PEER_PROOF_OPERATIONS] }, owner: uuid, deviceServiceId: uuid, enrollmentEpoch: epoch,
        bodyDigest: text("[0-9a-f]{64}", 64, 64), nonce: text("[A-Za-z0-9_-]+", 22, 128), expiresAt: int(1),
      }),
      signature: text("[A-Za-z0-9_-]{85}[AQgw]", 86, 86),
    }),
    host_set_request: request("work_desktop_peer_host_set", { endpoint: ref("endpoint"), environmentId: uuid, routeEpoch: route, expiresAtMs: int(1) }),
    host_clear_request: request("work_desktop_peer_host_clear", {}),
    assertion_mint_request: request("work_desktop_peer_assertion_mint", { targetDeviceServiceId: uuid }),
    binding: { anyOf: [binding("desktop", epoch), binding("mobile", lit(0))] },
    check_request: request("work_desktop_peer_check", { binding: ref("binding") }),
    check_response: obj({ ok: lit(true), assertionId: uuid, checkedAtMs: int(1) }),
    assertion_claims: { anyOf: [claims("desktop", epoch), claims("mobile", lit(0))] },
    refusal: obj({ error: { enum: Object.keys(peer.WORK_DESKTOP_PEER_11_REFUSAL_STATUS) } }),
  },
  directions: {
    mac_to_platform: { forbidden_fields: [...private_, "ownerPrincipal", "companyRestricted"] },
    platform_to_mac: { forbidden_fields: [...private_, "companyRestricted", "reason", "displayName"] },
    platform_to_peer: { forbidden_fields: private_ },
  },
  messages: {
    "peer.1.1.host_set.request": { direction: "mac_to_platform", schema: ref("host_set_request") },
    "peer.1.1.host_clear.request": { direction: "mac_to_platform", schema: ref("host_clear_request") },
    "peer.1.1.assertion_mint.request": { direction: "mac_to_platform", schema: ref("assertion_mint_request") },
    "peer.1.1.check.request": { direction: "mac_to_platform", schema: ref("check_request") },
    "peer.1.1.check.response": { direction: "platform_to_mac", schema: ref("check_response") },
    "peer.1.1.assertion.claims": { direction: "platform_to_peer", schema: ref("assertion_claims") },
    "peer.1.1.refusal": { direction: "platform_to_mac", schema: ref("refusal") },
  },
  invariants: [
    ...["host_set", "host_clear", "assertion_mint", "check"].flatMap((name) => [
      { id: `${name}_proof_operation`, message: `peer.1.1.${name}.request`, op: "same", left: "proof.payload.operation", right: "operation", required: true },
      { id: `${name}_proof_device`, message: `peer.1.1.${name}.request`, op: "same", left: "proof.payload.deviceServiceId", right: "deviceServiceId", required: true },
    ]),
    { id: "mint_other_device", message: "peer.1.1.assertion_mint.request", op: "not_same", left: "targetDeviceServiceId", right: "deviceServiceId", required: true },
    { id: "claims_ttl", message: "peer.1.1.assertion.claims", op: "eq", left: "exp", right: ["iat"], offset: 90, required: true },
    { id: "claims_audience", message: "peer.1.1.assertion.claims", op: "prefixed_same", prefix: "atum-work-desktop-peer:", left: "aud", right: "target.id", required: true },
  ],
  require_reject_per_invariant: true,
  semantic_rules: [
    { id: "proof_bytes", rule: "The enrolled identity key signs proof_domain then the sorted-key compact JSON of payload, ES256 over SHA-256, P1363 r||s, unpadded base64url. bodyDigest is lowercase hex SHA-256 of the same JSON form of the whole request without proof." },
    { id: "proof_binding", rule: "The proof must name the signed-in owner, this Mac at its current enrollment epoch, this operation and this body, and expire within proof_max_ttl_seconds. Anything else is bad_proof." },
    { id: "proof_once", rule: "For host_set, host_clear and assertion_mint the nonce is spent in the transaction that applies the request. A second use is proof_replayed. work_desktop_peer_check changes nothing and spends no nonce." },
    { id: "unsigned_retired", rule: "A version 1 host_set, host_clear or assertion_mint is refused proof_required. Only the operator's temporary cutover switch accepts one, and an assertion minted that way records no binding, so the check refuses it." },
    { id: "caller_kind", rule: "Only the platform writes caller.kind. A phone is mobile at epoch 0, minted only by the mobile route. The desktop route always signs desktop and has no field to ask for anything else. A phone is never looked up as a Mac." },
    { id: "check_per_action", rule: "The target asks before each exchange, redemption, renewal, protected request, socket upgrade and stream emission, over its own connector. An answer covers that one action and is never cached." },
    { id: "check_removal", rule: "binding_revoked, company_host_restricted, caller_denied and capability_off are confirmed: refuse, close the peer's streams and revoke its grants and sessions." },
    { id: "check_outage", rule: "target_unavailable, desktop_peer_policy_unavailable, bad_proof and any transport failure refuse the action too, but are not a removal. Keep the pairing and ask again later." },
    { id: "session_reference_private", rule: "A mobile binding stores which account session the phone used. It stays on the platform and never appears in a message." },
  ],
  fixtures: [],
};

const zod = {
  "host_set.request": peer.WorkDesktopPeerHostSetRequest11Schema, "host_clear.request": peer.WorkDesktopPeerHostClearRequest11Schema,
  "assertion_mint.request": peer.WorkDesktopPeerAssertionMintRequest11Schema, "check.request": peer.WorkDesktopPeerCheckRequestSchema,
  "check.response": peer.WorkDesktopPeerCheckResponseSchema, "assertion.claims": peer.WorkDesktopPeerAssertionClaims11Schema,
};
const without = (value, name) => Object.fromEntries(Object.entries(value).filter(([key]) => key !== name));
const reproof = (value, patch) => ({ ...value, proof: { ...value.proof, payload: { ...value.proof.payload, ...patch } } });
const desktopClaims = { iss: "https://api.atumplatform.com", aud: `atum-work-desktop-peer:${PEER}`, sub: OWNER, iat: NOW, exp: NOW + 90,
  jti: ASSERTION, caller: { id: MAC, epoch: 4, kind: "desktop" }, target: { id: PEER, epoch: 7, route: 9 }, env: ENVIRONMENT };
const checked = { ok: true, assertionId: ASSERTION, checkedAtMs: NOW * 1000 };
const fixtures = {
  "host-set": ["host_set.request", set],
  "host-set-unsigned": ["host_set.request", without(set, "proof"), "missing"],
  "host-set-foreign-endpoint": ["host_set.request", { ...set, endpoint: "https://evil.example" }, "pattern"],
  "host-clear": ["host_clear.request", clear],
  "assertion-mint": ["assertion_mint.request", mint],
  "assertion-mint-asks-to-be-mobile": ["assertion_mint.request", { ...mint, callerKind: "mobile" }, "unknown_field"],
  "assertion-mint-short-nonce": ["assertion_mint.request", reproof(mint, { nonce: "short" }), "bound"],
  "assertion-mint-epoch-zero": ["assertion_mint.request", reproof(mint, { enrollmentEpoch: 0 }), "bound"],
  "assertion-mint-old-version": ["assertion_mint.request", { ...mint, contract: "1" }, "const"],
  "assertion-mint-itself": ["assertion_mint.request", { ...mint, targetDeviceServiceId: MAC }, "invariant"],
  "check-desktop": ["check.request", checkDesktop],
  "check-mobile": ["check.request", checkMobile],
  "check-mobile-with-epoch": ["check.request", { ...checkMobile, binding: { ...mobileBinding, callerEpoch: 7 } }, "variant"],
  "check-desktop-epoch-zero": ["check.request", { ...checkDesktop, binding: { ...desktopBinding, callerEpoch: 0 } }, "variant"],
  "check-with-session-reference": ["check.request", { ...checkMobile, sessionIds: ["01JDRVCMPNXQ7R8S9T0V2W0007"] }, "forbidden_field"],
  "check-response": ["check.response", checked],
  "check-response-leaks-session": ["check.response", { ...checked, session: null }, "forbidden_field"],
  "claims-desktop": ["assertion.claims", desktopClaims],
  "claims-mobile": ["assertion.claims", { ...desktopClaims, caller: { id: PHONE, epoch: 0, kind: "mobile" } }],
  "claims-without-kind": ["assertion.claims", { ...desktopClaims, caller: { id: MAC, epoch: 4 } }, "variant"],
  "claims-long-lived": ["assertion.claims", { ...desktopClaims, exp: NOW + 91 }, "invariant"],
  "claims-other-audience": ["assertion.claims", { ...desktopClaims, aud: `atum-work-desktop-peer:${MAC}` }, "invariant"],
  "refusal-revoked": ["refusal", { error: "binding_revoked" }],
  "refusal-unknown": ["refusal", { error: "maybe" }, "enum"],
};
// Relations a schema cannot state. Zod accepts the shape and the platform refuses the request.
const relational = new Set(["assertion-mint-itself"]);
for (const [name, value] of [["host_set", set], ["host_clear", clear], ["assertion_mint", mint], ["check", checkDesktop]]) {
  const file = name.replace("_", "-"), other = name === "host_clear" ? "work_desktop_peer_host_set" : "work_desktop_peer_host_clear";
  fixtures[`${file}-proof-of-another-operation`] = [`${name}.request`, reproof(value, { operation: other }), "invariant"];
  fixtures[`${file}-proof-of-another-mac`] = [`${name}.request`, reproof(value, { deviceServiceId: PEER }), "invariant"];
  relational.add(`${file}-proof-of-another-operation`).add(`${file}-proof-of-another-mac`);
}

const outputs = new Map([
  ["README.md", readFileSync(new URL("readme-1.1.md", here))],
  ["proof-vectors.json", json({ identityKey: signatures.identityKey, now: NOW, vectors })],
]);
for (const [name, [message, value, violation]] of Object.entries(fixtures)) {
  const file = `fixtures/${name}.${violation ? "reject" : "accept"}.json`;
  if (zod[message]) assert.equal(zod[message].safeParse(value).success, !violation || relational.has(name), `Zod disagrees with ${file}`);
  outputs.set(file, json(value));
  contract.fixtures.push({ file, message: `peer.1.1.${message}`, expect: violation ? "reject" : "accept", ...(violation ? { violation } : {}) });
}
contract.fixtures.sort((a, b) => byBytes(a.file, b.file));
contract.pack_files = ["contract.json", ...outputs.keys()].sort(byBytes);
outputs.set("contract.json", json(contract));

const digest = createHash("sha256");
for (const name of contract.pack_files) {
  const path = Buffer.from(name, "utf8"), body = outputs.get(name);
  const pathLen = Buffer.alloc(4), bodyLen = Buffer.alloc(8);
  pathLen.writeUInt32BE(path.length);
  bodyLen.writeBigUInt64BE(BigInt(body.length));
  digest.update(pathLen).update(path).update(bodyLen).update(body);
}
const pin = digest.digest("hex");
outputs.set("PINNED-SHA256", Buffer.from(`${pin}\n`, "utf8"));
const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  if (checking) assert.deepEqual(readFileSync(new URL(name, target)), body, `drift in spec/work-desktop-peer/v1.1/${name}`);
  else {
    const file = new URL(name, target);
    mkdirSync(new URL("./", file), { recursive: true });
    writeFileSync(file, body);
  }
}
console.log(`OK work-desktop-peer 1.1 pack ${checking ? "matches" : "written"} sha256=${pin} fixtures=${contract.fixtures.length} vectors=${vectors.length}`);
