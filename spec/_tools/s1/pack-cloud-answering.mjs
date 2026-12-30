// atum.cloud-answering/1 — per-agent answering mode, local fences, origin assertion field and
// request digest v2 (S1 build plan §3.1, §3.2). Fixture builder for spec/cloud-answering/v1.
import { verify } from "node:crypto";

import {
  COMMON_TYPES, arr, assertionHash, b64uSha256, bool, canonicalJson, constant, damage, digestInput, enumOf, int, kid,
  nullable, obj, oneOf, originSignedBytes, ref, requestDigestV2, requestHashV2, sha256Hex, signWith, spkiB64u, str, utf8,
} from "./lib.mjs";
import { ID, T0, nonce16 } from "./fixtures.mjs";

export const ENTRY_POINTS = ["atum.matrix_executor_lease", "atum.matrix_invocation", "atum.matrix_executor_begin",
  "atum.matrix_agent_executor_begin", "atum.matrix_local_executor_begin"];
export const ORIGIN_REASONS = ["malformed", "sender_not_owner", "sender_unverified", "wrong_owner", "wrong_agent",
  "wrong_room", "device_mismatch", "fingerprint_mismatch", "unknown_device_service", "key_mismatch", "stale_enrollment",
  "binding_mismatch", "bad_signature", "digest_mismatch", "clock_skew", "replayed"];
export const ANSWERING_REASONS = ["invalid", "answering_conflict", "cloud_enrollment_required", "queue_busy", "agent_inactive"];
const P = { origin_skew_ms: 300000, nonce_window_days: 7, request_hash_hex_length: 64 };

const T = {
  ...COMMON_TYPES,
  key_id: str(undefined, undefined, "[A-Za-z0-9_-]{43}"),
  sig64: str(undefined, undefined, "[A-Za-z0-9_-]{86}"),
  nonce16: str(undefined, undefined, "[A-Za-z0-9_-]{22}"),
  spki_p256: str(undefined, undefined, "[A-Za-z0-9_-]{122}"),
  fingerprint: str(undefined, undefined, "[A-Za-z0-9+/]{43}"),
  boot_id: str(undefined, undefined, "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"),
  epoch: int(1, 9007199254740991),
  answering_mode: enumOf(["local", "cloud"]),
  origin_assertion: obj({
    v: constant(1), dsid: ref("uuid"), kid: ref("key_id"), ee: ref("epoch"), ae: ref("epoch"), boot: ref("boot_id"),
    n: ref("nonce16"), t: ref("timestamp_ms"), owner: ref("user_id"), agent: ref("user_id"), room: ref("room_id"),
    dev: ref("device_id"), fpr: ref("fingerprint"), dg: ref("b64u_sha256"), sig: ref("sig64"),
  }),
  lease_refusal: obj({ held: constant(false), reason: constant("not_eligible") }),
  cloud_answering_denied: obj({ error: constant("matrix_403"), details: obj({ reason: constant("cloud_answering") }) }),
};

const MESSAGES = {
  "answering.request": { direction: "owner_to_platform", schema: obj({ mode: ref("answering_mode"), expectedMode: ref("answering_mode") }) },
  "answering.response": { direction: "platform_to_owner", schema: obj({ agentPrincipal: ref("uuid"), mode: ref("answering_mode"),
    changedAt: ref("timestamp_ms") }) },
  "answering.error": { direction: "platform_to_client", schema: obj({ error: enumOf(["matrix_400", "matrix_403", "matrix_404", "matrix_409"]) },
    { details: obj({ reason: enumOf(ANSWERING_REASONS) }) }) },
  "agent_projection.entry": { direction: "platform_to_owner", schema: obj({ agentPrincipal: ref("uuid"), answering: ref("answering_mode") },
    { answeringChangedAt: nullable(ref("timestamp_ms")) }, true) },
  "local_fence.lease_refusal": { direction: "platform_to_local", schema: ref("lease_refusal") },
  "local_fence.denied": { direction: "platform_to_local", schema: ref("cloud_answering_denied") },
  "local_fence.facts": { direction: "conformance", schema: oneOf(
    obj({ entryPoint: constant("atum.matrix_executor_lease"), answeringMode: constant("cloud"),
      outcome: obj({ kind: constant("refused"), response: ref("lease_refusal") }) }),
    obj({ entryPoint: enumOf(ENTRY_POINTS.slice(1)), answeringMode: constant("cloud"),
      outcome: obj({ kind: constant("refused"), response: ref("cloud_answering_denied") }) }),
    obj({ entryPoint: enumOf(ENTRY_POINTS), answeringMode: constant("local"), outcome: obj({ kind: constant("inner") }) }),
  ) },
  "origin.assertion": { direction: "owner_device_to_controller", schema: ref("origin_assertion") },
  "origin.content": { direction: "owner_device_to_controller", schema: obj({ msgtype: str(1, 64), body: str(1, 65536),
    "io.atum.origin": ref("origin_assertion") }, undefined, true) },
  "digest.vectors": { direction: "conformance", schema: obj({ vectors: arr(oneOf(
    obj({ name: str(1, 80), version: constant(2), content: { type: "object", additional: true }, digestInput: str(2, 70000),
      dg: ref("b64u_sha256"), requestHash: ref("sha256_hex") }),
    obj({ name: str(1, 80), version: constant(1), body: str(1, 65536), requestHash: ref("sha256_hex") }),
  ), { min: 1, max: 32 }) }) },
  "origin.case": { direction: "conformance", schema: obj({
    name: str(1, 80),
    assignment: obj({ ownerUserId: ref("user_id"), agentUserId: ref("user_id") }),
    message: obj({ roomId: ref("room_id"), eventId: ref("event_id"), sender: ref("user_id"), senderDevice: ref("device_id"),
      senderVerified: bool, senderFingerprint: ref("fingerprint"), originServerTs: ref("timestamp_ms"),
      content: { type: "object", additional: true } }),
    assertion: nullable({ type: "object", additional: true }),
    registry: arr(obj({ deviceServiceId: ref("uuid"), identityKey: ref("spki_p256"), identityKeyId: ref("key_id"),
      enrollmentEpoch: ref("epoch"), matrixDeviceId: ref("device_id"), matrixFingerprint: ref("fingerprint"),
      state: enumOf(["active", "revoked"]) }), { max: 16 }),
    seenNonces: arr(obj({ deviceServiceId: ref("uuid"), n: ref("nonce16"), t: ref("timestamp_ms") }), { max: 64 }),
    facts: obj({ contentDigest: ref("b64u_sha256"), assertionHash: nullable(ref("b64u_sha256")), registryMatch: bool,
      signatureValid: bool, nonceSeen: bool, trueValue: constant(true), falseValue: constant(false) }),
    expect: oneOf(
      obj({ kind: constant("device"), deviceServiceId: ref("uuid"), assertionHash: ref("b64u_sha256") }),
      obj({ kind: constant("other") }),
      obj({ kind: constant("invalid"), reason: enumOf(ORIGIN_REASONS) }),
    ),
  }) },
};

const whenDevice = { when: { path: "expect.kind", equals: "device" } };
const inv = (id, op, left, right, extra = {}) => ({ id, message: "origin.case", op, left, right, required: true, ...whenDevice, ...extra });
const INVARIANTS = [
  inv("origin.sender_is_owner", "same", "message.sender", "assignment.ownerUserId"),
  inv("origin.sender_verified", "same", "message.senderVerified", "facts.trueValue"),
  inv("origin.names_owner", "same", "assertion.owner", "message.sender"),
  inv("origin.names_agent", "same", "assertion.agent", "assignment.agentUserId"),
  inv("origin.names_room", "same", "assertion.room", "message.roomId"),
  inv("origin.same_matrix_device", "same", "assertion.dev", "message.senderDevice"),
  inv("origin.same_fingerprint", "same", "assertion.fpr", "message.senderFingerprint"),
  inv("origin.registry", "same", "facts.registryMatch", "facts.trueValue"),
  inv("origin.signature", "same", "facts.signatureValid", "facts.trueValue"),
  inv("origin.digest", "same", "assertion.dg", "facts.contentDigest"),
  inv("origin.not_after_event", "le", "assertion.t", ["message.originServerTs"], { offset: P.origin_skew_ms }),
  inv("origin.not_before_event", "le", "message.originServerTs", ["assertion.t"], { offset: P.origin_skew_ms }),
  inv("origin.fresh_nonce", "same", "facts.nonceSeen", "facts.falseValue"),
  inv("origin.assertion_hash", "same", "expect.assertionHash", "facts.assertionHash"),
  inv("origin.service", "same", "expect.deviceServiceId", "assertion.dsid"),
];

const MACHINES = {
  answering_mode: {
    states: ["local", "cloud"], initial: ["local"], terminal: [],
    transitions: [["local", "cloud", "switch_to_cloud"], ["cloud", "local", "switch_to_local"]],
  },
};

// ------------------------------------------------------------------ fixtures

const contentBase = () => ({ msgtype: "m.text", body: "Make ~/Desktop/s1-demo/hello.txt containing today's date, open it in TextEdit." });

export function signAssertion(content, extra = {}, signer = "macbook.identity") {
  const unsigned = {
    v: 1, dsid: ID.macbook, kid: kid("macbook.identity"), ee: 3, ae: 7, boot: ID.bootId, n: nonce16("origin nonce 1"),
    t: T0 - 1500, owner: ID.owner, agent: ID.agent, room: ID.room, dev: ID.macbookMatrixDevice, fpr: ID.macbookFingerprint,
    dg: requestDigestV2(content), ...extra,
  };
  const sig = signWith(signer, originSignedBytes(unsigned));
  return { ...unsigned, sig };
}

const REGISTRY = [
  { deviceServiceId: ID.macbook, identityKey: spkiB64u("macbook.identity"), identityKeyId: kid("macbook.identity"), enrollmentEpoch: 3,
    matrixDeviceId: ID.macbookMatrixDevice, matrixFingerprint: ID.macbookFingerprint, state: "active" },
  { deviceServiceId: ID.mini, identityKey: spkiB64u("mini.identity"), identityKeyId: kid("mini.identity"), enrollmentEpoch: 1,
    matrixDeviceId: ID.miniMatrixDevice, matrixFingerprint: ID.miniFingerprint, state: "active" },
];

function verifyAssertion(assertion, registry) {
  const entry = registry.find((item) => item.deviceServiceId === assertion.dsid && item.state === "active");
  if (!entry) return false;
  try {
    return verify("sha256", originSignedBytes(assertion), { key: Buffer.from(entry.identityKey, "base64url"), format: "der",
      type: "spki", dsaEncoding: "ieee-p1363" }, Buffer.from(assertion.sig, "base64url"));
  } catch { return false; }
}

function originCase(name, { content, assertion, message = {}, registry = REGISTRY, seenNonces = [], expect }) {
  const fullContent = assertion === null ? content : { ...content, "io.atum.origin": assertion };
  const m = { roomId: ID.room, eventId: ID.event, sender: ID.owner, senderDevice: ID.macbookMatrixDevice, senderVerified: true,
    senderFingerprint: ID.macbookFingerprint, originServerTs: T0, content: fullContent, ...message };
  const entry = assertion && registry.find((item) => item.deviceServiceId === assertion.dsid && item.state === "active");
  const facts = {
    contentDigest: requestDigestV2(m.content),
    assertionHash: assertion ? assertionHash(assertion) : null,
    registryMatch: Boolean(entry && entry.identityKeyId === assertion.kid && entry.enrollmentEpoch === assertion.ee &&
      entry.matrixDeviceId === assertion.dev && entry.matrixFingerprint === assertion.fpr),
    signatureValid: Boolean(assertion && verifyAssertion(assertion, registry)),
    nonceSeen: Boolean(assertion && seenNonces.some((item) => item.deviceServiceId === assertion.dsid && item.n === assertion.n)),
    trueValue: true, falseValue: false,
  };
  return { name, assignment: { ownerUserId: ID.owner, agentUserId: ID.agent }, message: m, assertion, registry, seenNonces, facts,
    expect: typeof expect === "function" ? expect(facts) : expect };
}

export function buildCloudAnswering() {
  const fx = {};
  const add = (file, message, value, expect = "accept", violation) => {
    fx[`fixtures/${file}`] = { message, value, expect, ...(violation ? { violation } : {}) };
  };
  const machine = (file, steps, expect = "accept") => {
    fx[`fixtures/${file}`] = { machine: "answering_mode", value: { steps }, expect, ...(expect === "reject" ? { violation: "transition" } : {}) };
  };

  add("answering-to-cloud.request.json", "answering.request", { mode: "cloud", expectedMode: "local" });
  add("answering-to-local.request.json", "answering.request", { mode: "local", expectedMode: "cloud" });
  add("answering.response.json", "answering.response", { agentPrincipal: ID.agentPrincipal, mode: "cloud", changedAt: T0 });
  add("answering-conflict.error.json", "answering.error", { error: "matrix_409", details: { reason: "answering_conflict" } });
  add("answering-needs-cloud.error.json", "answering.error", { error: "matrix_403", details: { reason: "cloud_enrollment_required" } });
  add("answering-queue-busy.error.json", "answering.error", { error: "matrix_409", details: { reason: "queue_busy" } });
  add("answering-names-owner.request.json", "answering.request", { mode: "cloud", expectedMode: "local", ownerPrincipal: ID.ownerPrincipal }, "reject", "forbidden_field");
  add("answering-hybrid.request.json", "answering.request", { mode: "hybrid", expectedMode: "local" }, "reject", "enum");
  add("agent-projection.entry.json", "agent_projection.entry", { agentPrincipal: ID.agentPrincipal, displayName: "T", answering: "cloud", answeringChangedAt: T0 });
  add("agent-projection-default.entry.json", "agent_projection.entry", { agentPrincipal: ID.otherAgentPrincipal, displayName: "Moon", answering: "local", answeringChangedAt: null });
  add("agent-projection-no-mode.entry.json", "agent_projection.entry", { agentPrincipal: ID.agentPrincipal, displayName: "T" }, "reject", "missing");

  add("fence-lease.refusal.json", "local_fence.lease_refusal", { held: false, reason: "not_eligible" });
  add("fence-claim.denied.json", "local_fence.denied", { error: "matrix_403", details: { reason: "cloud_answering" } });
  add("fence-lease-cloud.facts.json", "local_fence.facts", { entryPoint: "atum.matrix_executor_lease", answeringMode: "cloud",
    outcome: { kind: "refused", response: { held: false, reason: "not_eligible" } } });
  for (const entry of ENTRY_POINTS.slice(1)) {
    add(`fence-${entry.slice(5).replaceAll("_", "-")}-cloud.facts.json`, "local_fence.facts", { entryPoint: entry, answeringMode: "cloud",
      outcome: { kind: "refused", response: { error: "matrix_403", details: { reason: "cloud_answering" } } } });
  }
  add("fence-local-passes-through.facts.json", "local_fence.facts", { entryPoint: "atum.matrix_invocation", answeringMode: "local", outcome: { kind: "inner" } });
  add("fence-cloud-claim-passed-through.facts.json", "local_fence.facts", { entryPoint: "atum.matrix_invocation", answeringMode: "cloud", outcome: { kind: "inner" } }, "reject", "variant");
  add("fence-lease-with-403.facts.json", "local_fence.facts", { entryPoint: "atum.matrix_executor_lease", answeringMode: "cloud",
    outcome: { kind: "refused", response: { error: "matrix_403", details: { reason: "cloud_answering" } } } }, "reject", "variant");

  machine("answering-round-trip.sequence.json", [{ from: "local", to: "cloud", event: "switch_to_cloud" }, { from: "cloud", to: "local", event: "switch_to_local" }]);
  machine("answering-starts-cloud.sequence.json", [{ from: "cloud", to: "local", event: "switch_to_local" }], "reject");

  const content = contentBase();
  const assertion = signAssertion(content);
  add("origin.assertion.json", "origin.assertion", assertion);
  add("origin.content.json", "origin.content", { ...content, "io.atum.origin": assertion });
  add("origin-missing-sig.assertion.json", "origin.assertion", (() => { const { sig: _s, ...rest } = assertion; return rest; })(), "reject", "missing");
  add("origin-account-epoch-zero.assertion.json", "origin.assertion", { ...assertion, ae: 0 }, "reject", "bound");
  add("origin-extra-field.assertion.json", "origin.assertion", { ...assertion, hint: "cloud" }, "reject", "unknown_field");

  // Digest vectors (README §5).
  const digestVector = (name, c) => ({ name, version: 2, content: c, digestInput: digestInput(c), dg: requestDigestV2(c), requestHash: requestHashV2(c) });
  const mentions = { ...content, "m.mentions": { user_ids: [ID.agent] } };
  const reply = { msgtype: "m.text", body: "> <@agent-5e6f7a8b9c0d1e2f3a4b:atumplatform.com> Done.\n\nNow do it on the mini", "m.relates_to": { "m.in_reply_to": { event_id: ID.otherEvent } } };
  const taskFiles = { ...content, "io.atum.task-files": { version: 1, requestIds: [ID.task] } };
  const file = { msgtype: "m.file", body: "notes.md", info: { mimetype: "text/markdown", size: 1204 },
    file: { v: "v2", url: "mxc://atumplatform.com/AbCdEfGhIjKlMnOp", key: { kty: "oct", alg: "A256CTR", ext: true, k: "qcHVMSgYg-71CauWBezXI5qkaRb0LuIy-Wx5kIaHMIA", key_ops: ["encrypt", "decrypt"] },
      iv: "X85+XgHN+HEAAAAAAAAAAA", hashes: { sha256: "2UBt5Wq3MIfp/1JS4z/jbFbQuZWjUcvQg5d7cYkP8kE" } } };
  const vietnamese = { msgtype: "m.text", body: "Ghi “xin chào” vào Việt.txt" };
  add("digest.vectors.json", "digest.vectors", { vectors: [
    digestVector("plain text with its origin assertion", { ...content, "io.atum.origin": assertion }),
    digestVector("same content without an assertion digests the same", content),
    digestVector("explicit mention", mentions),
    digestVector("reply (m.relates_to) is covered", reply),
    digestVector("task-file selection is covered", taskFiles),
    digestVector("encrypted attachment info and hashes are covered", file),
    digestVector("decomposed Vietnamese text is NFC-normalized", vietnamese),
    { name: "v1 (today's): sha256 of the body only", version: 1, body: content.body, requestHash: sha256Hex(utf8(content.body)) },
  ] });
  void canonicalJson; void b64uSha256;

  // Origin verification cases (README §6).
  const ok = (facts) => ({ kind: "device", deviceServiceId: ID.macbook, assertionHash: facts.assertionHash });
  add("origin-verified.case.json", "origin.case", originCase("origin-verified", { content, assertion, expect: ok }));
  add("origin-absent.case.json", "origin.case", originCase("origin-absent", { content, assertion: null, message: { senderDevice: ID.phoneMatrixDevice, senderFingerprint: ID.phoneFingerprint }, expect: { kind: "other" } }));
  add("origin-malformed.case.json", "origin.case", originCase("origin-malformed", { content, assertion: { ...assertion, v: 2 }, expect: { kind: "invalid", reason: "malformed" } }));
  add("origin-sender-not-owner.case.json", "origin.case", originCase("origin-sender-not-owner", { content, assertion, message: { sender: ID.otherOwner }, expect: { kind: "invalid", reason: "sender_not_owner" } }));
  add("origin-sender-unverified.case.json", "origin.case", originCase("origin-sender-unverified", { content, assertion, message: { senderVerified: false }, expect: { kind: "invalid", reason: "sender_unverified" } }));
  add("origin-names-other-owner.case.json", "origin.case", originCase("origin-names-other-owner", { content, assertion: signAssertion(content, { owner: ID.otherOwner }), expect: { kind: "invalid", reason: "wrong_owner" } }));
  add("origin-names-other-agent.case.json", "origin.case", originCase("origin-names-other-agent", { content, assertion: signAssertion(content, { agent: ID.otherAgent }), expect: { kind: "invalid", reason: "wrong_agent" } }));
  add("origin-names-other-room.case.json", "origin.case", originCase("origin-names-other-room", { content, assertion: signAssertion(content, { room: ID.otherRoom }), expect: { kind: "invalid", reason: "wrong_room" } }));
  add("origin-other-matrix-device.case.json", "origin.case", originCase("origin-other-matrix-device", { content, assertion, message: { senderDevice: ID.miniMatrixDevice }, expect: { kind: "invalid", reason: "device_mismatch" } }));
  add("origin-fingerprint-mismatch.case.json", "origin.case", originCase("origin-fingerprint-mismatch", { content, assertion, message: { senderFingerprint: ID.phoneFingerprint }, expect: { kind: "invalid", reason: "fingerprint_mismatch" } }));
  add("origin-unknown-service.case.json", "origin.case", originCase("origin-unknown-service", { content, assertion, registry: REGISTRY.slice(1), expect: { kind: "invalid", reason: "unknown_device_service" } }));
  add("origin-revoked-service.case.json", "origin.case", originCase("origin-revoked-service", { content, assertion, registry: [{ ...REGISTRY[0], state: "revoked" }, REGISTRY[1]], expect: { kind: "invalid", reason: "unknown_device_service" } }));
  add("origin-key-mismatch.case.json", "origin.case", originCase("origin-key-mismatch", { content, assertion: signAssertion(content, { kid: kid("foreign.p256") }, "foreign.p256"), expect: { kind: "invalid", reason: "key_mismatch" } }));
  add("origin-stale-enrollment.case.json", "origin.case", originCase("origin-stale-enrollment", { content, assertion: signAssertion(content, { ee: 2 }), expect: { kind: "invalid", reason: "stale_enrollment" } }));
  add("origin-binding-mismatch.case.json", "origin.case", originCase("origin-binding-mismatch", { content, assertion, registry: [{ ...REGISTRY[0], matrixDeviceId: "MACBOOKOLD1" }, REGISTRY[1]], expect: { kind: "invalid", reason: "binding_mismatch" } }));
  add("origin-bad-signature.case.json", "origin.case", originCase("origin-bad-signature", { content, assertion: { ...assertion, sig: damage(assertion.sig) }, expect: { kind: "invalid", reason: "bad_signature" } }));
  add("origin-forged-by-other-key.case.json", "origin.case", originCase("origin-forged-by-other-key", { content, assertion: signAssertion(content, {}, "foreign.p256"), expect: { kind: "invalid", reason: "bad_signature" } }));
  add("origin-content-edited.case.json", "origin.case", originCase("origin-content-edited", { content: { ...content, body: "Make ~/Desktop/s1-demo/other.txt instead." }, assertion, expect: { kind: "invalid", reason: "digest_mismatch" } }));
  add("origin-clock-skew.case.json", "origin.case", originCase("origin-clock-skew", { content, assertion, message: { originServerTs: T0 - 1500 + P.origin_skew_ms + 1 }, expect: { kind: "invalid", reason: "clock_skew" } }));
  add("origin-replayed-nonce.case.json", "origin.case", originCase("origin-replayed-nonce", { content, assertion, seenNonces: [{ deviceServiceId: ID.macbook, n: assertion.n, t: T0 - 86400000 }], expect: { kind: "invalid", reason: "replayed" } }));
  // An implementation that accepts these is wrong.
  add("origin-accepted-edited-content.case.json", "origin.case", originCase("accepted although the content changed", { content: { ...content, body: "Make ~/Desktop/s1-demo/other.txt instead." }, assertion, expect: ok }), "reject", "invariant");
  add("origin-accepted-fingerprint-mismatch.case.json", "origin.case", originCase("accepted from another Matrix device fingerprint", { content, assertion, message: { senderFingerprint: ID.phoneFingerprint }, expect: ok }), "reject", "invariant");
  add("origin-accepted-replay.case.json", "origin.case", originCase("accepted a replayed nonce", { content, assertion, seenNonces: [{ deviceServiceId: ID.macbook, n: assertion.n, t: T0 - 86400000 }], expect: ok }), "reject", "invariant");
  add("origin-accepted-skew.case.json", "origin.case", originCase("accepted outside the clock window", { content, assertion, message: { originServerTs: T0 - 1500 + P.origin_skew_ms + 1 }, expect: ok }), "reject", "invariant");

  return {
    dir: "spec/cloud-answering/v1",
    contract: {
      contract_id: "atum.cloud-answering", version: 1, status: "frozen", row: "S1 C0 (one agent everywhere)",
      providers: ["DA (WS-1): answering mode, local fences, request hash v2 at the ledger"],
      consumers: ["Desktop (WS-3b): mode, origin signing", "CX controller (WS-2, WS-3a): origin verification, digest v2"],
      routes: { owner: { native_base: "/api/matrix/v1", operations: { "POST /agents/{agentPrincipal}/answering": ["answering.request", "answering.response"] } } },
      local_entry_points: ENTRY_POINTS,
      unchanged_functions: ["atum_private.matrix_executor_lease_selected", "atum_private.matrix_invocation_selected", "atum.cloud_controller_lease", "atum.cloud_controller_invocation"],
      origin: { matrix_content_key: "io.atum.origin", signed_bytes: "utf8(\"atum.origin.v1\\u0000\" + canonicalJson(assertion without sig))",
        signature: "ES256 (P-256, SHA-256), IEEE P1363 r||s, unpadded base64url, by the device service's identity key",
        assertion_hash: "unpadded base64url(sha256(signed bytes))" },
      request_digest: { version: 2, input: "canonicalJson(the decrypted m.room.message content without its top-level io.atum.origin key)",
        dg: "unpadded base64url(sha256(input))", requestHash: "lowercase hex(sha256(input)), 64 characters", canonical_json: "packages/protocol/src/host-fs.ts canonicalJson" },
      parameters: P,
      migrations: { reserved: { "0179": "WS-1: answering_mode column, projection field, switch function, five local wrappers (reserved as 0174 in C0; renumbered because 0174-0177 were taken by other lanes)" } },
      types: T,
      directions: {
        owner_to_platform: { description: "The owner's native client to DA. The owner is the introspected principal.", forbidden_fields: ["owner", "ownerPrincipal", "principal", "payer", "agentUserId", "state", "accessToken", "credential", "token", "leaseToken"] },
        platform_to_owner: { description: "DA to the owner's client.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        platform_to_client: { description: "DA's error envelope.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        platform_to_local: { description: "DA's answers to a local executor at the five fenced entry points.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken"] },
        owner_device_to_controller: { description: "Inside the owner's Megolm-encrypted m.room.message content.", forbidden_fields: ["accessToken", "credential", "token", "leaseToken", "privateKey"] },
        conformance: { description: "Typed test vectors and verification cases; not wire payloads.", forbidden_fields: [] },
      },
      messages: MESSAGES,
      invariants: INVARIANTS,
      state_machines: MACHINES,
    },
    fixtures: fx,
  };
}
