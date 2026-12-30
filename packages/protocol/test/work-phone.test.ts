import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  MobileMeV16BrowserResponseSchema,
  MobileMeV16NativeResponseSchema,
  WORK_PHONE_CONTRACT,
  WORK_PHONE_DOOR_REFUSAL_CODES,
  WORK_PHONE_MOBILE_NATIVE_API_CONTRACT,
  WORK_PHONE_PLATFORM_REFUSAL_CODES,
  WORK_PHONE_USER_PRESENCE_POLICY,
  WORK_PHONE_WORK_ROUTE_CONTRACT,
  WorkPhoneAcceptedPrunedUnknownResponseSchema,
  WorkPhoneAnswerRequestSchema,
  WorkPhoneAnswerResponseSchema,
  WorkPhoneAssertionClaimsSchema,
  WorkPhoneAssertionHeaderSchema,
  WorkPhoneChallengeRequestSchema,
  WorkPhoneChallengeResponseSchema,
  WorkPhoneCursorPayloadSchema,
  WorkPhoneDecisionRequestSchema,
  WorkPhoneDecisionResponseSchema,
  WorkPhoneDirectoryReadRequestSchema,
  WorkPhoneDirectoryReadResponseSchema,
  WorkPhoneDoorErrorResponseSchema,
  WorkPhoneEventsResponseSchema,
  WorkPhoneHostClearRequestSchema,
  WorkPhoneHostClearResponseSchema,
  WorkPhoneHostSetRequestSchema,
  WorkPhoneHostSetResponseSchema,
  WorkPhoneHostStatementSchema,
  WorkPhoneHostsResponseSchema,
  WorkPhoneJwksResponseSchema,
  WorkPhoneMintRequestSchema,
  WorkPhoneMintResponseSchema,
  WorkPhonePlatformErrorResponseSchema,
  WorkPhoneProjectClassificationClearRequestSchema,
  WorkPhoneProjectClassificationClearResponseSchema,
  WorkPhoneProjectClassificationsReadRequestSchema,
  WorkPhoneProjectClassificationsReadResponseSchema,
  WorkPhoneProjectClassifyRequestSchema,
  WorkPhoneProjectClassifyResponseSchema,
  WorkPhoneReceiptRecoveryVectorSchema,
  WorkPhoneRegisterRequestSchema,
  WorkPhoneRegisterResponseSchema,
  WorkPhoneReplyRequestSchema,
  WorkPhoneReplyResponseSchema,
  WorkPhoneRequestItemSchema,
  WorkPhoneRevokeResponseSchema,
  WorkPhoneStatusResponseSchema,
  WorkPhoneThreadDetailResponseSchema,
  WorkPhoneThreadHistoryResponseSchema,
  WorkPhoneThreadsFirstPageResponseSchema,
  WorkPhoneThreadsListQuerySchema,
  WorkPhoneThreadsNextPageResponseSchema,
  checkWorkPhoneAssertionConformance,
  computeWorkPhonePairingCode,
  convertWorkPhoneAnswersToDrafts,
  decodeBase64Url,
  encodeBase64Url,
  encodeWorkPhoneView,
  evaluateMobileMeResponse,
  evaluateWorkPhoneSchemaInvariants,
  extractProvenCommandApprovalEvidence,
  formatWorkPhonePairingCode,
  parseWorkPhoneView,
  sha256Hex,
  verifyWorkPhoneApprovalEvidence,
  workPhoneKeyId,
  workPhoneSignedBytes,
  workPhoneViewsEqual,
  type WorkPhoneApprovalCallbackInput,
  type WorkPhoneAssertionConformanceContext,
  type WorkPhoneNativeQuestionMeta,
  type WorkPhoneSignedDomain,
} from "../src/work-phone.js";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const workPhoneRoot = path.join(repoRoot, "spec/work-phone/v1");
const mobileApi16Root = path.join(repoRoot, "spec/mobile-native-api/v1.6");
const workRoute17Root = path.join(repoRoot, "spec/work-route/v1.7");

const loadJson = (root: string, rel: string) =>
  JSON.parse(readFileSync(path.join(root, rel), "utf8"));

type PackFixture = {
  file: string;
  message?: string;
  machine?: string;
  expect: "accept" | "reject";
  violation?: string;
};

describe("atum.work-phone/1 frozen contract pack mirror", () => {
  const contract = loadJson(workPhoneRoot, "contract.json") as {
    contract_id: string;
    version: number;
    fixtures: PackFixture[];
  };

  const schemas = {
    "platform.register.request": WorkPhoneRegisterRequestSchema,
    "platform.register.response": WorkPhoneRegisterResponseSchema,
    "platform.revoke.response": WorkPhoneRevokeResponseSchema,
    "platform.hosts.response": WorkPhoneHostsResponseSchema,
    "platform.mint.request": WorkPhoneMintRequestSchema,
    "platform.mint.response": WorkPhoneMintResponseSchema,
    "platform.jwks.response": WorkPhoneJwksResponseSchema,
    "platform.error.response": WorkPhonePlatformErrorResponseSchema,
    "assertion.header": WorkPhoneAssertionHeaderSchema,
    "assertion.claims": WorkPhoneAssertionClaimsSchema,
    "door.status.response": WorkPhoneStatusResponseSchema,
    "door.threads.query": WorkPhoneThreadsListQuerySchema,
    "door.threads.first_page.response": WorkPhoneThreadsFirstPageResponseSchema,
    "door.threads.next_page.response": WorkPhoneThreadsNextPageResponseSchema,
    "door.thread_detail.response": WorkPhoneThreadDetailResponseSchema,
    "door.thread_history.response": WorkPhoneThreadHistoryResponseSchema,
    "door.events.response": WorkPhoneEventsResponseSchema,
    "door.request_item": WorkPhoneRequestItemSchema,
    "door.cursor.payload": WorkPhoneCursorPayloadSchema,
    "door.reply.request": WorkPhoneReplyRequestSchema,
    "door.reply.response": WorkPhoneReplyResponseSchema,
    "door.answer.request": WorkPhoneAnswerRequestSchema,
    "door.answer.response": WorkPhoneAnswerResponseSchema,
    "door.challenge.request": WorkPhoneChallengeRequestSchema,
    "door.challenge.response": WorkPhoneChallengeResponseSchema,
    "door.decision.request": WorkPhoneDecisionRequestSchema,
    "door.decision.response": WorkPhoneDecisionResponseSchema,
    "door.error.response": WorkPhoneDoorErrorResponseSchema,
  } as const;

  it("matches pack identity and agrees on EVERY wire fixture in spec/work-phone/v1", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(WORK_PHONE_CONTRACT);
    expect(contract.fixtures.length).toBe(115);

    let checked = 0;
    for (const fixture of contract.fixtures) {
      if (!fixture.message || fixture.message.startsWith("vector.")) continue;
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `missing Zod mirror for ${fixture.message}`).toBeDefined();
      const body = loadJson(workPhoneRoot, fixture.file);
      const parsed = schema.safeParse(body);
      expect(parsed.success, `${fixture.file} (${fixture.message})`).toBe(fixture.expect === "accept");
      checked += 1;
    }
    expect(checked).toBe(102);

    // Every Platform refusal code (12) and every Door refusal code (17) has a committed fixture
    const platformErrorCodes = new Set(
      contract.fixtures
        .filter((f) => f.message === "platform.error.response" && f.expect === "accept")
        .map((f) => (loadJson(workPhoneRoot, f.file) as { error: string }).error),
    );
    expect([...platformErrorCodes].sort()).toEqual([...WORK_PHONE_PLATFORM_REFUSAL_CODES].sort());

    const doorErrorCodes = new Set(
      contract.fixtures
        .filter((f) => f.message === "door.error.response" && f.expect === "accept")
        .map((f) => (loadJson(workPhoneRoot, f.file) as { error: string }).error),
    );
    expect([...doorErrorCodes].sort()).toEqual([...WORK_PHONE_DOOR_REFUSAL_CODES].sort());
  });

  it("enforces 5-part view revision equality (hide-then-restore rev bump) and forbids ifView/unchanged", () => {
    const view1 = {
      processEpoch: "77777777-7777-4777-8777-777777777777",
      settingsGen: 5,
      scopeGen: 9,
      chainDigest: sha256Hex("chain:thr_personal_01:v1"),
      rev: 14,
    };
    const encoded = encodeWorkPhoneView(view1);
    expect(parseWorkPhoneView(encoded)).toEqual(view1);
    expect(workPhoneViewsEqual(view1, { ...view1 })).toBe(true);

    // Hide-then-restore: chainDigest hashes identical, but rev increased twice -> distinct view!
    const restored = { ...view1, rev: 16 };
    expect(workPhoneViewsEqual(view1, restored)).toBe(false);
    expect(encodeWorkPhoneView(view1)).not.toBe(encodeWorkPhoneView(restored));

    // Reject ifView on list query & unchanged on list response
    expect(WorkPhoneThreadsListQuerySchema.safeParse({ group: "needs_you", ifView: encoded }).success).toBe(false);
    expect(
      WorkPhoneThreadsFirstPageResponseSchema.safeParse({
        view: encoded,
        unchanged: true,
        counts: { needs_you: 0, running: 0, recent: 0 },
        threads: [],
        next: null,
      }).success,
    ).toBe(false);
  });

  it("verifies all committed software test-key P-256 P1363 and Ed25519 signature vectors and tampered cases", () => {
    const vector = loadJson(workPhoneRoot, "fixtures/vectors/signatures.vectors.json") as {
      userPresencePolicy: typeof WORK_PHONE_USER_PRESENCE_POLICY;
      publicKeys: Record<string, { spkiB64u: string; kid: string; pem?: string }>;
      cases: Array<{
        id: string;
        domain: WorkPhoneSignedDomain;
        keyName: string;
        payload: unknown;
        signedBytesUtf8: string;
        signedBytesSha256: string;
        sig: string;
        tamperedSig: string;
        environmentSig?: string;
        tamperedEnvironmentSig?: string;
        environmentKeyName?: string;
      }>;
    };

    expect(vector.userPresencePolicy).toEqual(WORK_PHONE_USER_PRESENCE_POLICY);
    expect(vector.userPresencePolicy.faceIdOnly).toBe(false);
    expect(vector.userPresencePolicy.acceptsBiometricsOrPasscode).toBe(true);

    for (const [name, key] of Object.entries(vector.publicKeys)) {
      const spki = decodeBase64Url(key.spkiB64u);
      expect(spki, `spki decode ${name}`).not.toBeNull();
      expect(workPhoneKeyId(spki!)).toBe(key.kid);
    }

    for (const c of vector.cases) {
      const bytes = workPhoneSignedBytes(c.domain, c.payload);
      expect(Buffer.from(bytes).toString("utf8"), `signedBytesUtf8 ${c.id}`).toBe(c.signedBytesUtf8);
      expect(sha256Hex(bytes), `signedBytesSha256 ${c.id}`).toBe(c.signedBytesSha256);

      const spkiBytes = decodeBase64Url(vector.publicKeys[c.keyName]!.spkiB64u)!;
      const pub = createPublicKey({ key: Buffer.from(spkiBytes), format: "der", type: "spki" });
      expect(
        verify("sha256", Buffer.from(bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.sig, "base64url")),
        `valid sig ${c.id}`,
      ).toBe(true);
      expect(
        verify("sha256", Buffer.from(bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.tamperedSig, "base64url")),
        `tampered sig ${c.id}`,
      ).toBe(false);

      if (c.environmentSig && c.environmentKeyName) {
        const envPem = vector.publicKeys[c.environmentKeyName]!.pem!;
        const envPub = createPublicKey(envPem);
        const digest = createHash("sha256").update(Buffer.from(bytes)).digest();
        expect(verify(null, digest, envPub, Buffer.from(c.environmentSig, "base64url")), `envSig ${c.id}`).toBe(true);
        expect(
          verify(null, digest, envPub, Buffer.from(c.tamperedEnvironmentSig!, "base64url")),
          `tampered envSig ${c.id}`,
        ).toBe(false);
      }
    }
  });

  it("verifies fixed-width 6-digit zero-padded pairing code boundary & preimage vectors", () => {
    const vector = loadJson(workPhoneRoot, "fixtures/vectors/pairing-code.vectors.json") as {
      moduloBoundaryCases: Array<{ uint32Be: number; code: string }>;
      preimageCases: Array<{
        id: string;
        phoneIdentitySpkiB64u: string;
        phoneApprovalSpkiB64u: string;
        macIdentitySpkiB64u: string;
        deviceServiceId: string;
        enrollmentEpoch: number;
        digestHex: string;
        uint32Be: number;
        code: string;
      }>;
    };

    for (const boundary of vector.moduloBoundaryCases) {
      expect(formatWorkPhonePairingCode(boundary.uint32Be)).toBe(boundary.code);
      expect(boundary.code).toMatch(/^[0-9]{6}$/);
    }

    const byId = new Map<string, string>();
    for (const c of vector.preimageCases) {
      const result = computeWorkPhonePairingCode({
        phoneIdentitySpki: decodeBase64Url(c.phoneIdentitySpkiB64u)!,
        phoneApprovalSpki: decodeBase64Url(c.phoneApprovalSpkiB64u)!,
        macIdentitySpki: decodeBase64Url(c.macIdentitySpkiB64u)!,
        deviceServiceId: c.deviceServiceId,
        enrollmentEpoch: c.enrollmentEpoch,
      });
      expect(result.digestHex, c.id).toBe(c.digestHex);
      expect(result.uint32Be, c.id).toBe(c.uint32Be);
      expect(result.code, c.id).toBe(c.code);
      byId.set(c.id, result.code);
    }

    expect(byId.get("normal-epoch-3")).not.toBe(byId.get("key-swap-mismatch-epoch-3"));
    expect(byId.get("leading-zero-under-100k-epoch-7")!.startsWith("0")).toBe(true);
    expect(byId.get("leading-zeros-under-1k-epoch-516")!.startsWith("000")).toBe(true);
    expect(Number(byId.get("high-end-over-999k-epoch-2543"))).toBeGreaterThanOrEqual(999_000);
  });

  it("verifies all 3 proven command approval evidence vectors (byte-exact, NFD preserved) and Deny-only exclusions", () => {
    const vector = loadJson(workPhoneRoot, "fixtures/vectors/approval-evidence.vectors.json") as {
      provenCases: Array<{
        id: string;
        input: WorkPhoneApprovalCallbackInput;
        canonical: string;
        canonicalB64: string;
        sha256: string;
        tamperedSha256: string;
      }>;
      unprovenDenyOnlyCases: Array<{
        id: string;
        input: WorkPhoneApprovalCallbackInput;
        expectEvidence: null;
      }>;
    };

    const digests = new Map<string, string>();
    for (const c of vector.provenCases) {
      const built = extractProvenCommandApprovalEvidence(c.input);
      expect(built, c.id).not.toBeNull();
      expect(built!.canonical, c.id).toBe(c.canonical);
      expect(built!.canonicalB64, c.id).toBe(c.canonicalB64);
      expect(built!.sha256, c.id).toBe(c.sha256);
      digests.set(c.id, built!.sha256);

      // Verify wire decode & tampered sha256 rejection
      const verified = verifyWorkPhoneApprovalEvidence({ canonicalB64: c.canonicalB64, sha256: c.sha256 });
      expect(verified.ok, `verify ${c.id}`).toBe(true);
      const tampered = verifyWorkPhoneApprovalEvidence({ canonicalB64: c.canonicalB64, sha256: c.tamperedSha256 });
      expect(tampered.ok, `tampered ${c.id}`).toBe(false);
    }

    // Two callbacks on one item with distinct request IDs MUST have distinct digests
    expect(digests.get("codex-modern-reason-plus-command")).not.toBe(
      digests.get("codex-modern-second-callback-same-item-distinct-request"),
    );

    // Invalid UTF-8 bytes inside canonicalB64 must be refused even with matching sha256
    const badUtf8 = new Uint8Array([0xff, 0xfe, 0xfd]);
    expect(
      verifyWorkPhoneApprovalEvidence({
        canonicalB64: encodeBase64Url(badUtf8),
        sha256: sha256Hex(badUtf8),
      }),
    ).toEqual({ ok: false, reason: "invalid_utf8" });

    // Non-proven callbacks must yield null (Deny-only)
    for (const u of vector.unprovenDenyOnlyCases) {
      expect(extractProvenCommandApprovalEvidence(u.input), u.id).toBeNull();
    }
  });

  it("verifies Ed25519 assertion conformance vectors across all §14.1 dimensions and Connect isolation", () => {
    const vector = loadJson(workPhoneRoot, "fixtures/vectors/assertion-conformance.vectors.json") as {
      jwks: { keys: Array<{ kty: string; crv: string; x: string; kid: string; alg: string; use: string }> };
      connectAssertionIsolation: { connectTyp: string; workPhoneTyp: string; connectVectorsUnchanged: boolean; refusedCrossCredentials: string[] };
      signedValidCases: Array<{ id: string; purpose: "read" | "reply" | "decide"; jwt: string; expected: Record<string, unknown> }>;
      conformanceMatrix: Array<{
        id: string;
        dimension: string;
        expect: "accept" | "reject";
        expectedReason: string | null;
        nowSeconds: number;
        header: unknown;
        claims: unknown;
      }>;
    };

    expect(WorkPhoneJwksResponseSchema.safeParse(vector.jwks).success).toBe(true);
    expect(vector.connectAssertionIsolation.connectTyp).toBe("atum-relay-assertion+jwt");
    expect(vector.connectAssertionIsolation.workPhoneTyp).toBe("atum-work-phone+jwt");
    expect(vector.connectAssertionIsolation.connectVectorsUnchanged).toBe(true);

    const jwk = vector.jwks.keys[0]!;
    const pub = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: jwk.x }, format: "jwk" });

    for (const c of vector.signedValidCases) {
      const [hB64, pB64, sB64] = c.jwt.split(".") as [string, string, string];
      expect(verify(null, Buffer.from(`${hB64}.${pB64}`), pub, Buffer.from(sB64, "base64url")), c.id).toBe(true);
      const header = JSON.parse(Buffer.from(hB64, "base64url").toString("utf8"));
      const claims = JSON.parse(Buffer.from(pB64, "base64url").toString("utf8"));
      expect(claims).toEqual(c.expected);
      expect(WorkPhoneAssertionHeaderSchema.safeParse(header).success).toBe(true);
      expect(WorkPhoneAssertionClaimsSchema.safeParse(claims).success).toBe(true);
    }

    const baseCtx: WorkPhoneAssertionConformanceContext = {
      expectedIssuer: "https://api.atum.test",
      expectedOwner: "22222222-2222-4222-8222-222222222222",
      expectedMacId: "11111111-1111-4111-8111-111111111111",
      expectedMacEpoch: 3,
      expectedMacRoute: 7,
      expectedEnv: "33333333-3333-4333-8333-333333333333",
      expectedPhoneId: "44444444-4444-4444-8444-444444444444",
      expectedPhoneEpoch: 1,
      expectedPhoneKeyId: "scLgfb2QRcs5x75BckAor8ZFx5T4nq7gpmuY5zF3Btc",
      expectedPurpose: "read",
      expectedGrantGen: 4,
      expectedClsGen: 12,
      nowSeconds: 1797140030,
    };

    for (const row of vector.conformanceMatrix) {
      const result = checkWorkPhoneAssertionConformance(row.header, row.claims, {
        ...baseCtx,
        nowSeconds: row.nowSeconds,
      });
      if (row.expect === "accept") {
        expect(result.ok, row.id).toBe(true);
      } else {
        expect(result.ok, row.id).toBe(false);
        if (!result.ok) {
          expect(result.reason, row.id).toBe(row.expectedReason);
        }
      }
    }
  });

  it("verifies question answer conversion vectors (tap order A-9, ACP Mac-only D-8, invalid_answer)", () => {
    const vector = loadJson(workPhoneRoot, "fixtures/vectors/question-answers.vectors.json") as {
      acceptedCases: Array<{
        id: string;
        questions: WorkPhoneNativeQuestionMeta[];
        answers: Record<string, any>;
        expectedDrafts: Record<string, { selectedOptionValues: string[]; customAnswer: string }>;
      }>;
      rejectedCases: Array<{
        id: string;
        reason: "invalid_answer" | "answer_unsupported";
        phoneAnswerable: boolean;
        responseCapability: "live" | "message";
        questions: WorkPhoneNativeQuestionMeta[];
        answers: Record<string, any>;
      }>;
    };

    for (const c of vector.acceptedCases) {
      const result = convertWorkPhoneAnswersToDrafts(c.questions, c.answers);
      expect(result.ok, c.id).toBe(true);
      if (result.ok) {
        expect(result.drafts, c.id).toEqual(c.expectedDrafts);
      }
    }

    for (const r of vector.rejectedCases) {
      if (r.reason === "answer_unsupported") {
        expect(!r.phoneAnswerable || r.responseCapability !== "live", r.id).toBe(true);
      } else {
        const result = convertWorkPhoneAnswersToDrafts(r.questions, r.answers);
        expect(result.ok, r.id).toBe(false);
      }
    }
  });

  it("verifies raw literal answers byte slice in answer.request.accept.json hashes to signed envelope.answersSha256 (P1-1)", () => {
    const rawFile = readFileSync(path.join(workPhoneRoot, "fixtures/door/answer.request.accept.json"), "utf8");
    const marker = '"answers":';
    const start = rawFile.indexOf(marker) + marker.length;
    expect(start).toBeGreaterThan(marker.length);
    expect(rawFile[start]).toBe("{");
    let depth = 0;
    let inStr = false;
    let esc = false;
    let end = -1;
    for (let i = start; i < rawFile.length; i += 1) {
      const ch = rawFile[i]!;
      if (inStr) {
        if (esc) esc = false;
        else if (ch === "\\") esc = true;
        else if (ch === '"') inStr = false;
      } else if (ch === '"') {
        inStr = true;
      } else if (ch === "{") {
        depth += 1;
      } else if (ch === "}") {
        depth -= 1;
        if (depth === 0) {
          end = i + 1;
          break;
        }
      }
    }
    expect(end).toBeGreaterThan(start);
    const literalAnswersSlice = rawFile.slice(start, end);
    const parsed = JSON.parse(rawFile) as { envelope: { answersSha256: string } };
    expect(sha256Hex(literalAnswersSlice)).toBe(parsed.envelope.answersSha256);

    const vector = loadJson(workPhoneRoot, "fixtures/vectors/question-answers.vectors.json") as {
      wireAnswerRequest: { fixtureFile: string; rawAnswersBytesUtf8: string; answersSha256: string };
    };
    expect(literalAnswersSlice).toBe(vector.wireAnswerRequest.rawAnswersBytesUtf8);
    expect(sha256Hex(literalAnswersSlice)).toBe(vector.wireAnswerRequest.answersSha256);
  });

  it("rejects contradictory request item remote/evidence/reason states in Zod (P1-2)", () => {
    const detail = loadJson(workPhoneRoot, "fixtures/door/thread-detail.response.accept.json") as {
      items: Array<Record<string, any>>;
    };
    const cmdApproval = detail.items.find((item) => item.id === "req_cmd_01")!;
    const acpQuestion = detail.items.find((item) => item.id === "req_q_acp_02")!;

    expect(WorkPhoneRequestItemSchema.safeParse({ ...cmdApproval, evidence: null }).success).toBe(false);
    expect(
      WorkPhoneRequestItemSchema.safeParse({
        ...acpQuestion,
        remote: { ...acpQuestion.remote, answer: true, reason: "review_on_mac" },
      }).success,
    ).toBe(false);
  });

  it("enforces Astra R3 note #1: rejected receipt never credited to phone & accepted-but-pruned unknown distinct from delivery uncertainty", () => {
    const vector = loadJson(workPhoneRoot, "fixtures/vectors/receipt-recovery.vectors.json") as {
      cases: unknown[];
    };

    for (const row of vector.cases) {
      const parsed = WorkPhoneReceiptRecoveryVectorSchema.safeParse(row);
      expect(parsed.success, JSON.stringify(row)).toBe(true);
    }

    // Rejected receipt crediting this_phone MUST fail schema validation
    expect(
      WorkPhoneReceiptRecoveryVectorSchema.safeParse({
        caseId: "bad-rejected-credits-phone",
        actionKind: "decision",
        receiptStatus: "rejected",
        eventsAvailable: true,
        reDispatched: false,
        creditedToPhone: false,
        refusalStatus: 409,
        response: { error: "already_resolved", decision: "allow_once", resolver: "this_phone" },
      }).success,
    ).toBe(false);

    // Accepted-but-pruned unknown fixture is distinct from delivery pending/unknown
    const prunedUnknown = loadJson(workPhoneRoot, "fixtures/door/decision-accepted-pruned-unknown.response.accept.json");
    const recordedPending = loadJson(workPhoneRoot, "fixtures/door/decision-recorded-pending.response.accept.json");
    const deliveryUnknownItem = loadJson(workPhoneRoot, "fixtures/door/request-item-delivery-unknown.accept.json");

    expect(WorkPhoneAcceptedPrunedUnknownResponseSchema.safeParse(prunedUnknown).success).toBe(true);
    expect(WorkPhoneAcceptedPrunedUnknownResponseSchema.safeParse(recordedPending).success).toBe(false);
    expect(WorkPhoneDecisionResponseSchema.safeParse(prunedUnknown).success).toBe(true);
    expect(WorkPhoneDecisionResponseSchema.safeParse(recordedPending).success).toBe(true);
    expect(WorkPhoneRequestItemSchema.safeParse(deliveryUnknownItem).success).toBe(true);
  });
});

describe("atum.mobile-native-api/1.6 frozen pack & B-1..B-6 byte-identity vectors", () => {
  const contract = loadJson(mobileApi16Root, "contract.json") as {
    contract_id: string;
    version: string;
    fixtures: PackFixture[];
  };

  it("matches pack identity and agrees on every fixture in spec/mobile-native-api/v1.6", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(WORK_PHONE_MOBILE_NATIVE_API_CONTRACT);
    expect(contract.fixtures.length).toBe(18);

    const schemas = {
      "me.native.response": MobileMeV16NativeResponseSchema,
      "me.browser.response": MobileMeV16BrowserResponseSchema,
    } as const;

    for (const fixture of contract.fixtures) {
      if (!fixture.message || fixture.message.startsWith("vector.")) continue;
      const schema = schemas[fixture.message as keyof typeof schemas];
      const body = loadJson(mobileApi16Root, fixture.file);
      expect(schema.safeParse(body).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("verifies B-1..B-6 /me block-presence & byte-identity vectors", () => {
    const vector = loadJson(mobileApi16Root, "fixtures/vectors/me-byte-identity-b1-b6.vectors.json") as {
      cases: Array<{
        id: string;
        caller: "native" | "browser";
        capabilitiesHeaderPresent: boolean;
        flagEnabled: boolean;
        audience: "internal" | "public" | "lookup_failed";
        targetAudience: "internal" | "public";
        body: Record<string, unknown>;
        compactJsonSha256: string;
        byteIdenticalTo: string | null;
      }>;
    };

    const digests = new Map<string, string>();
    for (const c of vector.cases) {
      const evaluated = evaluateMobileMeResponse({
        caller: c.caller,
        capabilitiesHeaderPresent: c.capabilitiesHeaderPresent,
        flagEnabled: c.flagEnabled,
        audience: c.audience,
        targetAudience: c.targetAudience,
        issuer: "https://auth.atum.test/",
        subject: "01JPHNUSER0000000000000001",
        principal: "22222222-2222-4222-8222-222222222222",
        revision: "cap-rev-1",
      });
      expect(evaluated, c.id).toEqual(c.body);
      const digest = sha256Hex(JSON.stringify(evaluated));
      expect(digest, c.id).toBe(c.compactJsonSha256);
      digests.set(c.id, digest);
    }

    for (const c of vector.cases) {
      if (c.byteIdenticalTo) {
        expect(digests.get(c.id), `${c.id} === ${c.byteIdenticalTo}`).toBe(digests.get(c.byteIdenticalTo));
      }
    }

    // Verify all 4 B-3 browser combinations (header absent/present x flag off/on) exist and are byte-identical
    const b3Ids = ["B-3-absent-off", "B-3-absent-on", "B-3-present-off", "B-3-present-on"];
    for (const id of b3Ids) {
      expect(digests.has(id), `missing ${id}`).toBe(true);
      expect(digests.get(id)).toBe(digests.get("B-3-absent-off"));
    }
  });
});

describe("atum.work-route/1.7 frozen pack mirror (six RD-7 Mac operations)", () => {
  const contract = loadJson(workRoute17Root, "contract.json") as {
    contract_id: string;
    version: string;
    fixtures: PackFixture[];
  };

  it("matches pack identity and agrees on every added 1.7 fixture in Zod AND published Ajv 2020 schemas.json (P1-4)", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(WORK_PHONE_WORK_ROUTE_CONTRACT);
    const added = contract.fixtures.filter((f) => f.file.startsWith("fixtures/1.7/"));
    expect(added.length).toBe(27);

    const schemas = {
      "work.1.7.phone_host_set.request": WorkPhoneHostSetRequestSchema,
      "work.1.7.phone_host_set.response": WorkPhoneHostSetResponseSchema,
      "work.1.7.phone_host_clear.request": WorkPhoneHostClearRequestSchema,
      "work.1.7.phone_host_clear.response": WorkPhoneHostClearResponseSchema,
      "work.1.7.phone_directory_read.request": WorkPhoneDirectoryReadRequestSchema,
      "work.1.7.phone_directory_read.response": WorkPhoneDirectoryReadResponseSchema,
      "work.1.7.project_classify.request": WorkPhoneProjectClassifyRequestSchema,
      "work.1.7.project_classify.response": WorkPhoneProjectClassifyResponseSchema,
      "work.1.7.project_classification_clear.request": WorkPhoneProjectClassificationClearRequestSchema,
      "work.1.7.project_classification_clear.response": WorkPhoneProjectClassificationClearResponseSchema,
      "work.1.7.project_classifications_read.request": WorkPhoneProjectClassificationsReadRequestSchema,
      "work.1.7.project_classifications_read.response": WorkPhoneProjectClassificationsReadResponseSchema,
    } as const;

    const jsonSchemas = loadJson(workRoute17Root, "schemas.json") as Record<string, Record<string, unknown>>;
    const rootRequire = createRequire(path.join(repoRoot, "package.json"));
    const Ajv2020 = rootRequire("ajv/dist/2020") as new (opts: Record<string, unknown>) => {
      addKeyword: (def: Record<string, unknown>) => unknown;
      compile: (schema: Record<string, unknown>) => (data: unknown) => boolean;
    };
    const ajv = new Ajv2020({ strict: false, allErrors: true });
    ajv.addKeyword({
      keyword: "x-atum-invariants",
      validate: evaluateWorkPhoneSchemaInvariants,
    });
    const messageToJsonSchemaName: Record<keyof typeof schemas, string> = {
      "work.1.7.phone_host_set.request": "WorkPhoneHostSetRequestSchema",
      "work.1.7.phone_host_set.response": "WorkPhoneHostSetResponseSchema",
      "work.1.7.phone_host_clear.request": "WorkPhoneHostClearRequestSchema",
      "work.1.7.phone_host_clear.response": "WorkPhoneHostClearResponseSchema",
      "work.1.7.phone_directory_read.request": "WorkPhoneDirectoryReadRequestSchema",
      "work.1.7.phone_directory_read.response": "WorkPhoneDirectoryReadResponseSchema",
      "work.1.7.project_classify.request": "WorkPhoneProjectClassifyRequestSchema",
      "work.1.7.project_classify.response": "WorkPhoneProjectClassifyResponseSchema",
      "work.1.7.project_classification_clear.request": "WorkPhoneProjectClassificationClearRequestSchema",
      "work.1.7.project_classification_clear.response": "WorkPhoneProjectClassificationClearResponseSchema",
      "work.1.7.project_classifications_read.request": "WorkPhoneProjectClassificationsReadRequestSchema",
      "work.1.7.project_classifications_read.response": "WorkPhoneProjectClassificationsReadResponseSchema",
    };

    for (const fixture of added) {
      const msg = fixture.message as keyof typeof schemas;
      const schema = schemas[msg];
      expect(schema, `missing Zod mirror for ${fixture.message}`).toBeDefined();
      const body = loadJson(workRoute17Root, fixture.file);
      expect(schema.safeParse(body).success, `Zod ${fixture.file}`).toBe(fixture.expect === "accept");

      const jsonSchema = jsonSchemas[messageToJsonSchemaName[msg]];
      expect(jsonSchema, `missing schemas.json entry for ${msg}`).toBeDefined();
      const validateAjv = ajv.compile(jsonSchema!);
      expect(Boolean(validateAjv(body)), `Ajv 2020 ${fixture.file}`).toBe(fixture.expect === "accept");
    }

    // Explicitly verify standalone WorkPhoneHostStatementSchema in both Zod and published Ajv 2020 schemas.json
    const hostSetAccept = loadJson(workRoute17Root, "fixtures/1.7/host-set.request.accept.json") as {
      statement: { issuedAt: number; expiresAt: number };
      ttlMs: number;
    };
    const validateStmtAjv = ajv.compile(jsonSchemas.WorkPhoneHostStatementSchema!);
    for (const [delta, shouldAccept] of [
      [1, true],
      [900_000, true],
      [0, false],
      [-1, false],
      [900_001, false],
    ] as const) {
      const stmt = { ...hostSetAccept.statement, expiresAt: hostSetAccept.statement.issuedAt + delta };
      expect(WorkPhoneHostStatementSchema.safeParse(stmt).success, `Zod statement delta=${delta}`).toBe(shouldAccept);
      expect(Boolean(validateStmtAjv(stmt)), `Ajv statement delta=${delta}`).toBe(shouldAccept);
    }

    // Verify all 3 committed in-range ttlMs lifetime reject fixtures truly keep ttlMs in range (300000)
    for (const file of [
      "fixtures/1.7/host-set-lifetime-zero.request.reject.json",
      "fixtures/1.7/host-set-lifetime-negative.request.reject.json",
      "fixtures/1.7/host-set-lifetime-overlong.request.reject.json",
    ]) {
      const fixture = loadJson(workRoute17Root, file) as { ttlMs: number };
      expect(fixture.ttlMs, file).toBe(300_000);
    }
  });
});
