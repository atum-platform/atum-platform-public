import { COMMON_TYPES, arr, bool, constant, enumOf, int, nullable, obj, oneOf, ref, str, tuple } from "./lib.mjs";

export { arr, bool, constant, enumOf, int, nullable, obj, oneOf, ref, str, tuple };

export const T = {
  ownerUserId: "@owner:atum.example",
  agentPrincipal: "11111111-1111-4111-8111-111111111111",
  computerId: "22222222-2222-4222-8222-222222222222",
  diskId: "33333333-3333-4333-8333-333333333333",
  requestId: "44444444-4444-4444-8444-444444444444",
  commandId: "55555555-5555-4555-8555-555555555555",
  jobId: "66666666-6666-4666-8666-666666666666",
  sessionId: "77777777-7777-4777-8777-777777777777",
  leaseId: "88888888-8888-4888-8888-888888888888",
  generationId: "99999999-9999-4999-8999-999999999999",
  migrationId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
  installerId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
  keyId: "A".repeat(43),
  signature: "B".repeat(86),
  nonce: "C".repeat(43),
  sha256: "d".repeat(64),
  now: 1_800_000_000_000,
};

export const BINDING = {
  ownerUserId: T.ownerUserId,
  agentPrincipal: T.agentPrincipal,
  computerId: T.computerId,
};

export const EPOCHS = { enrollmentEpoch: 2, attachmentEpoch: 7, runtimeEpoch: 4 };

export const META = {
  requestId: T.requestId,
  commandId: T.commandId,
  signer: "platform_controller",
  signerKeyId: T.keyId,
  sequence: 12,
  issuedAt: T.now,
  expiresAt: T.now + 15_000,
  nonce: T.nonce,
  signature: T.signature,
};

export const CLOUD_COMMON_TYPES = {
  ...COMMON_TYPES,
  key_id: str(43, 43, "[A-Za-z0-9_-]{43}"),
  sig64: str(86, 86, "[A-Za-z0-9_-]{86}"),
  semver: str(5, 64, "[0-9]+[.][0-9]+[.][0-9]+(?:[-+][A-Za-z0-9.-]+)?"),
  epoch: int(1, 9_007_199_254_740_991),
  sequence: int(1, 9_007_199_254_740_991),
  owner_binding: obj({ ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), computerId: ref("uuid") }),
  runtime_epochs: obj({ enrollmentEpoch: ref("epoch"), attachmentEpoch: ref("epoch"), runtimeEpoch: ref("epoch") }),
  signed_meta: obj({
    requestId: ref("uuid"), commandId: ref("uuid"), signer: enumOf(["platform_controller", "cloud_workload", "owner_client"]),
    signerKeyId: ref("key_id"), sequence: ref("sequence"), issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"),
    nonce: ref("b64u_sha256"), signature: ref("sig64"),
  }),
  platform_meta: obj({
    requestId: ref("uuid"), commandId: ref("uuid"), signer: constant("platform_controller"),
    signerKeyId: ref("key_id"), sequence: ref("sequence"), issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"),
    nonce: ref("b64u_sha256"), signature: ref("sig64"),
  }),
  workload_meta: obj({
    requestId: ref("uuid"), commandId: ref("uuid"), signer: constant("cloud_workload"),
    signerKeyId: ref("key_id"), sequence: ref("sequence"), issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"),
    nonce: ref("b64u_sha256"), signature: ref("sig64"),
  }),
  optional_sha256: nullable(ref("sha256_hex")),
};

export const DIRECTIONS = {
  cloud_workload_enrollment: { forbidden_fields: ["ownerUserId", "accessToken", "refreshToken", "privateKey", "leaseToken"] },
  cloud_workload_to_registry: { forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken"] },
  controller_to_computer: { forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant", "grantToken"] },
  computer_to_controller: { forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant", "grantToken"] },
  owner_to_controller: { forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant", "grantToken"] },
  platform_internal: { forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant", "grantToken"] },
  conformance: { forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken"] },
};

export const binding = () => ({ ...BINDING });
export const epochs = () => ({ ...EPOCHS });
export const meta = (overrides = {}) => ({ ...META, ...overrides });
export const fixture = (message, value, expect = "accept", violation) => ({ message, value, expect, ...(violation ? { violation } : {}) });
export const machineFixture = (machine, value, expect = "accept", violation) => ({ machine, value, expect, ...(violation ? { violation } : {}) });

export function readme(title, version, body) {
  return `# \`${title}/${version}\`\n\n${body.trim()}\n`;
}
