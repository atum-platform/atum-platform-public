// atum.agent-home/2.5 — MAS-bearer owner writes with optional enrolled-device signing.
import {
  T, bool, constant, enumOf, fixture, nullable, obj, oneOf, readme, ref,
} from "./cloud-computer-common.mjs";
import { buildAgentHome24 } from "./pack-agent-home-2-4.mjs";

const DIR = "spec/agent-home/v2.5";
const BASE = "spec/agent-home/v2.4";
const PROFILE_24 = "atum.agent-home/2.4";
const PROFILE_25 = "atum.agent-home/2.5";
const OWNER_WRITES = [
  "owner.home.move.preflight-request",
  "owner.home.move.request",
  "owner.home.move.cancel",
  "owner.home.model-choice.write",
];

function widenProfileConstants(value) {
  if (Array.isArray(value)) return value.map(widenProfileConstants);
  if (!value || typeof value !== "object") return value;
  if (Object.keys(value).length === 1 && value.const === PROFILE_24) {
    return enumOf([PROFILE_24, PROFILE_25]);
  }
  return Object.fromEntries(Object.entries(value).map(([key, child]) => [key, widenProfileConstants(child)]));
}

function widenOwnerMeta(schema) {
  const variants = schema.anyOf ?? [schema];
  for (const variant of variants) {
    if (!variant.required?.meta) throw new Error("owner write schema lost top-level meta");
    variant.required.meta = oneOf(ref("owner_client_meta_v24"), ref("owner_bearer_meta_v25"));
  }
}

function fixtureValue(pack, path) {
  const entry = pack.fixtures[path];
  if (!entry) throw new Error(`missing carried fixture ${path}`);
  return structuredClone(entry.value);
}

function unsignedPhone(pack, path) {
  const value = fixtureValue(pack, path);
  value.meta = {
    requestId: value.meta.requestId,
    surface: "phone",
    authenticatedChannel: "phone",
  };
  return value;
}

function profile25(pack, path) {
  const replace = (value) => {
    if (Array.isArray(value)) return value.map(replace);
    if (!value || typeof value !== "object") return value === PROFILE_24 ? PROFILE_25 : value;
    return Object.fromEntries(Object.entries(value).map(([key, child]) => [key, replace(child)]));
  };
  return replace(fixtureValue(pack, path));
}

export function buildAgentHome25({ base }) {
  const v24 = buildAgentHome24({ base });
  const contract = structuredClone(v24.contract);
  contract.version = "2.5";
  contract.base = {
    contract: PROFILE_24,
    path: BASE,
    kind: "pack",
    sha256: base(BASE).digest,
    rule: "minimal owner-authorization amendment; every 2.4 fixture remains byte-identical",
  };
  contract.row = "Owner MAS-bearer writes with optional same-owner enrolled-device signatures";
  contract.types = widenProfileConstants(contract.types);
  contract.ownerWriteAuthorization = {
    messages: OWNER_WRITES,
    authority: "the authenticated MAS bearer establishes the owner and native phone or desktop surface",
    unsignedMeta: ["requestId", "surface", "authenticatedChannel"],
    signature: "optional; if any owner_client signing field is present, the complete 2.4 signed metadata is required",
    signedAdmission: "resolve signerKeyId through the owner's device-service registry, then verify the signature against that same owner's ACTIVE enrolled identity key using the inherited device-service/3 domain and bytes",
    signedRefusals: {
      signature_expired: "issuedAt/expiresAt is outside the inherited signed-message window",
      bad_signature: "the key is unknown, revoked, belongs to another owner, does not match signerKeyId, or the signature is invalid",
    },
    replay: "a retry of one logical owner operation reuses both requestId and the operation idempotency key; effect identity excludes signed or bearer metadata, so renewed authentication bytes cannot create a second effect; changing any effect field conflicts",
    deferredSafeguard: "bind bearer-only owner writes to a separately enrolled owner key when a phone key lifecycle exists; 2.5 deliberately adds no owner-key registration, rotation or recovery machinery",
  };
  contract.placementConnection.negotiation = "owner.home.snapshot.moveCapability advertises exact profile 2.5 before Move is offered";
  contract.placementConnection.preflight.request = "MAS-owner-authorized target, chosen model and catalog revision; surface must equal the authenticated channel; an optional desktop owner_client signature is verified when present";
  contract.placementConnection.generationBinding = "when a cloud placement is first materialized, selectedGeneration is the exact committed cloud HomeStore generation (not a synthetic genesis counter); every move-drain checkpoint then has parentGeneration equal to selectedGeneration, and its committed generation becomes both portable lineage.generation and move-commit selectedGeneration";
  contract.placementConnection.catalogEpochBinding = "outside a move every enrolled Mac publishes homeEpoch N with activeMoveId null; during a move only the target Mac publishes N+1 with that moveId, while every other Mac remains at N/null; catalog freshness gates preflight and move admission but elapsed wall time alone never aborts an admitted move whose exact revision, content and epoch binding still match";
  contract.placementConnection.overrideClearing = "conversationOverrideCount is frozen by accepted preflight; the participant clears that disclosed count before commit, but clearConversationOverrides is not a home.move.commit field and must not be added to the commit RPC body";
  contract.modelApplication.preferenceWrite = "owner.home.model-choice.write is authorized by the MAS owner bearer in 2.5; an optional owner_client signature is verified when present; atum.model-choice/1.3 remains the byte-frozen persistence predecessor";

  contract.types.owner_bearer_meta_v25 = obj({
    requestId: ref("uuid"),
    surface: ref("owner_surface_v24"),
    authenticatedChannel: ref("owner_surface_v24"),
  });
  contract.types.owner_write_meta_v25 = oneOf(
    ref("owner_client_meta_v24"),
    ref("owner_bearer_meta_v25"),
  );
  contract.types.owner_device_identity_key_v25 = oneOf(
    obj({
      state: constant("active"), ownerUserId: ref("user_id"), signerKeyId: ref("key_id"),
      signatureValid: bool,
    }),
    obj({
      state: constant("revoked"), ownerUserId: ref("user_id"), signerKeyId: ref("key_id"),
      signatureValid: constant(false),
    }),
  );
  contract.types.owner_write_authorization_case_v25 = obj({
    message: enumOf(OWNER_WRITES),
    meta: ref("owner_write_meta_v25"),
    authenticated: obj({
      ownerUserId: ref("user_id"), surface: ref("owner_surface_v24"), nowPlatform: ref("timestamp_ms"),
    }),
    resolvedKey: nullable(ref("owner_device_identity_key_v25")),
  });

  for (const type of ["owner_preflight_request_v24", "owner_move_request_v24",
    "owner_move_cancel_v24", "owner_model_choice_write_v24"]) {
    widenOwnerMeta(contract.types[type]);
  }
  contract.messages["case.owner-write-authorization-v25"] = {
    direction: "conformance",
    schema: ref("owner_write_authorization_case_v25"),
  };
  contract.invariants.push({
    id: "owner_write.authorization_v25",
    message: "case.owner-write-authorization-v25",
    op: "owner_write_authorization_v25",
  });

  const signedMeta = fixtureValue(v24, "fixtures/owner.move.request.desktop-back-to-cloud.json").meta;
  const bearerMeta = { requestId: T.requestId, surface: "phone", authenticatedChannel: "phone" };
  const activeKey = {
    state: "active", ownerUserId: T.ownerUserId, signerKeyId: signedMeta.signerKeyId, signatureValid: true,
  };
  const authCase = (overrides = {}) => ({
    message: "owner.home.move.request",
    meta: structuredClone(signedMeta),
    authenticated: { ownerUserId: T.ownerUserId, surface: "desktop", nowPlatform: T.now },
    resolvedKey: structuredClone(activeKey),
    ...overrides,
  });
  const expiredMeta = { ...signedMeta, issuedAt: T.now - 60_000, expiresAt: T.now };

  const fixtures = {
    ...v24.fixtures,
    "fixtures/owner.placement.snapshot.v25.json": fixture(
      "owner.home.snapshot", profile25(v24, "fixtures/owner.placement.snapshot.json"),
    ),
    "fixtures/owner.move.preflight-request.unsigned-phone.json": fixture(
      "owner.home.move.preflight-request",
      unsignedPhone(v24, "fixtures/owner.move.preflight-request.json"),
    ),
    "fixtures/owner.move.request.unsigned-phone.json": fixture(
      "owner.home.move.request",
      unsignedPhone(v24, "fixtures/owner.move.request.phone.json"),
    ),
    "fixtures/owner.move.cancel.unsigned-phone.json": fixture(
      "owner.home.move.cancel",
      unsignedPhone(v24, "fixtures/owner.move.cancel.json"),
    ),
    "fixtures/owner.model-choice.write.unsigned-phone.json": fixture(
      "owner.home.model-choice.write",
      unsignedPhone(v24, "fixtures/owner.model-choice.write.mac.json"),
    ),
    "fixtures/owner.write-auth.unsigned-phone.json": fixture(
      "case.owner-write-authorization-v25",
      authCase({
        message: "owner.home.move.preflight-request",
        meta: bearerMeta,
        authenticated: { ownerUserId: T.ownerUserId, surface: "phone", nowPlatform: T.now },
        resolvedKey: null,
      }),
    ),
    "fixtures/owner.write-auth.signed-desktop.json": fixture(
      "case.owner-write-authorization-v25", authCase(),
    ),
    "fixtures/reject-owner.write-auth.other-owner-key.json": fixture(
      "case.owner-write-authorization-v25",
      authCase({ resolvedKey: { ...activeKey, ownerUserId: "@other:atum.example" } }),
      "reject", "invariant",
    ),
    "fixtures/reject-owner.write-auth.revoked-key.json": fixture(
      "case.owner-write-authorization-v25",
      authCase({ resolvedKey: { ...activeKey, state: "revoked", signatureValid: false } }),
      "reject", "invariant",
    ),
    "fixtures/reject-owner.write-auth.unknown-key.json": fixture(
      "case.owner-write-authorization-v25", authCase({ resolvedKey: null }), "reject", "invariant",
    ),
    "fixtures/reject-owner.write-auth.bad-signature.json": fixture(
      "case.owner-write-authorization-v25",
      authCase({ resolvedKey: { ...activeKey, signatureValid: false } }),
      "reject", "invariant",
    ),
    "fixtures/reject-owner.write-auth.expired-signature.json": fixture(
      "case.owner-write-authorization-v25", authCase({ meta: expiredMeta }), "reject", "invariant",
    ),
  };

  return {
    dir: DIR,
    carriesBase: BASE,
    contract,
    fixtures,
    readme: readme("atum.agent-home", "2.5", [
      "This minimal amendment authorizes the four owner writes with the authenticated MAS bearer and its derived phone or desktop surface, matching every other owner action. The accepted bearer-only metadata is exactly requestId, surface and authenticatedChannel. A retry of one logical operation reuses both requestId and the operation idempotency key; authentication metadata is excluded from effect identity, while a changed effect conflicts.",
      "",
      "An owner_client signature is optional, never ignored. When present, its complete 2.4 metadata is verified under the inherited device-service/3 domain against an ACTIVE enrolled device-service identity key belonging to the same bearer owner. Unknown, revoked, other-owner and invalid keys refuse as bad_signature; an invalid signing window refuses as signature_expired.",
      "",
      "Desktop keeps signing with its enrolled Mac identity key. Phone sends the bearer-only metadata and owns no new key. The deferred safeguard is an owner-key binding for bearer-only writes once a phone owner-key enrollment, rotation and recovery lifecycle exists; 2.5 deliberately adds none of that machinery.",
      "",
      "Cloud placement bootstraps selectedGeneration from the exact committed cloud HomeStore generation. A move-drain checkpoint names that selected generation as its parent; its committed generation is the portable lineage and the move commit's selected generation. Catalogs use N/null outside a move; only the target republishes N+1/moveId during a move, while every other Mac remains N/null. Freshness is an admission check, not a long-move commit timeout.",
      "",
      "The accepted preflight freezes conversationOverrideCount. The participant clears that disclosed count before commit. clearConversationOverrides is not part of home.move.commit and must not be sent as an extra commit field.",
      "",
      "Every 2.4 fixture remains byte-identical.",
    ].join("\n")),
  };
}
