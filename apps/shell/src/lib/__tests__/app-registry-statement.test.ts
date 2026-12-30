// @vitest-environment node
/**
 * Plug-and-play Wave B, slice B0: the frozen approval statement contract
 * (plan §2.3) and the committed vectors under
 * `__fixtures__/app-registry-statement/vectors.json`.
 */
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, sign, type KeyObject } from "node:crypto";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { canonicalJson } from "@atum/protocol";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import {
  APP_REGISTRATION_APPROVAL_MAX_BYTES,
  APP_REGISTRATION_APPROVAL_PROFILE,
  APP_REGISTRATION_APPROVAL_SIGNING_DOMAIN,
  APP_REGISTRY_TUPLE_KEYS,
  AppRegistrationApprovalStatementSchema,
  AppRegistryLegacyAllowlistSchema,
  AppRegistryTrustConfigSchema,
  AppRegistryTupleSchema,
  appRegistryTupleDifference,
  appVersionDeclarationsDigest,
  approvalSigningInput,
  approvalStatementTuple,
  canonicalAppVersionDeclarations,
  decodeEd25519PublicKey,
  decodeEd25519Signature,
  legacyAllowlistDecision,
  parseAppRegistryTrustConfig,
  parseApprovalStatement,
  verifyAppRegistrationApproval,
  verifyAppRegistrationSidecar,
  verifyApprovalSignature,
  type AppRegistrationApprovalRow,
  type AppRegistrationApprovalStatement,
  type AppRegistryTrustConfig,
  type AppRegistryTuple,
  type AppVersionDeclarations,
} from "../app-registry-statement";

// ---------------------------------------------------------------------------
// Committed vectors
// ---------------------------------------------------------------------------

type VectorCase = {
  name: string;
  rule: string;
  statement: string;
  signature: string;
  signing: {
    key: "a" | "b";
    domain: "standard" | "separator_01" | "text_v2" | "none";
    over: string;
    signature_mutation: null | "truncate_to_63_bytes" | "append_padding" | "noncanonical_final_character";
  };
  row: AppRegistrationApprovalRow | null;
  expected: AppRegistryTuple;
  expect: { ok: true } | { ok: false; reason: string; detail: string };
};
type Vectors = {
  signing: {
    domain_prefix_hex: Record<VectorCase["signing"]["domain"], string>;
    keys: Record<"a" | "b", { seed_hex: string; public_key: string }>;
  };
  trust: { text: string; generation: string };
  cases: VectorCase[];
  declarations: { name: string; input: AppVersionDeclarations; canonical: string; digest: string }[];
  legacy: {
    allowlist: unknown;
    decisions: { name: string; project: string; tuple: AppRegistryTuple; now: string; expect: string }[];
  };
};

const vectors = JSON.parse(readFileSync(
  fileURLToPath(new URL("../__fixtures__/app-registry-statement/vectors.json", import.meta.url)),
  "utf8",
)) as Vectors;

const sha256 = (text: string) => createHash("sha256").update(text, "utf8").digest("hex");
const PKCS8_ED25519_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");
function privateKeyFromSeed(seedHex: string): KeyObject {
  return createPrivateKey({
    key: Buffer.concat([PKCS8_ED25519_PREFIX, Buffer.from(seedHex, "hex")]),
    format: "der",
    type: "pkcs8",
  });
}
const publicKeyText = (key: KeyObject) =>
  (key.type === "private" ? createPublicKey(key) : key).export({ format: "jwk" }).x as string;

const vectorTrust = (() => {
  const parsed = parseAppRegistryTrustConfig(vectors.trust.text);
  if (!parsed.ok) throw new Error("vector trust configuration must parse");
  return parsed;
})();
const vectorCase = (name: string) => {
  const found = vectors.cases.find(candidate => candidate.name === name);
  if (!found) throw new Error(`missing vector ${name}`);
  return found;
};

describe("signing input", () => {
  it("is the 33 ASCII domain bytes, one NUL byte, then the statement's UTF-8 bytes", () => {
    expect(APP_REGISTRATION_APPROVAL_PROFILE).toBe("atum.app-registration-approval/1");
    expect(APP_REGISTRATION_APPROVAL_SIGNING_DOMAIN).toBe("atum.app-registration-approval.v1");
    expect(Buffer.byteLength(APP_REGISTRATION_APPROVAL_SIGNING_DOMAIN, "ascii")).toBe(33);
    const statement = "{\"k\":\"Tr\u1EE3 l\u00FD\"}";
    const input = approvalSigningInput(statement);
    expect(input.subarray(0, 33).toString("ascii")).toBe("atum.app-registration-approval.v1");
    expect(input[33]).toBe(0x00);
    expect(input.subarray(34).equals(Buffer.from(statement, "utf8"))).toBe(true);
    expect(input.length).toBe(34 + Buffer.byteLength(statement, "utf8"));
    expect(input.subarray(0, 34).toString("hex")).toBe(vectors.signing.domain_prefix_hex.standard);
  });
});

describe("committed vectors", () => {
  it("cover every case the plan names", () => {
    const names = vectors.cases.map(candidate => candidate.name);
    expect(new Set(names).size).toBe(names.length);
    for (const required of [
      "valid_remote", "valid_internal_null_url", "trailing_newline", "reordered_keys", "signature_63_bytes",
      "signature_padding_characters", "wrong_domain_separator_byte", "wrong_environment", "wrong_project",
      "internal_runtime_with_url", "unknown_key_id", "revoked_approval", "row_approval_id_differs",
    ]) expect(names).toContain(required);
  });

  it("use the RFC 8032 test keys named in the file", () => {
    const published = {
      a: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
      b: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
    };
    for (const id of ["a", "b"] as const) {
      const key = vectors.signing.keys[id];
      expect(Buffer.from(key.public_key, "base64url").toString("hex")).toBe(published[id]);
      expect(publicKeyText(privateKeyFromSeed(key.seed_hex))).toBe(key.public_key);
    }
    expect(vectorTrust.config.keys.map(key => key.public_key))
      .toEqual([vectors.signing.keys.a.public_key, vectors.signing.keys.b.public_key]);
    expect(vectorTrust.generation).toBe(vectors.trust.generation);
    expect(vectorTrust.generation).toBe(sha256(vectors.trust.text));
  });

  it.each(vectors.cases)("$name: the signature is reproducible from its description", (vector) => {
    const signedText = vector.signing.over === "self" ? vector.statement : vectorCase(vector.signing.over).statement;
    const prefix = Buffer.from(vectors.signing.domain_prefix_hex[vector.signing.domain], "hex");
    const raw = sign(
      null,
      Buffer.concat([prefix, Buffer.from(signedText, "utf8")]),
      privateKeyFromSeed(vectors.signing.keys[vector.signing.key].seed_hex),
    );
    let signature = raw.toString("base64url");
    if (vector.signing.signature_mutation === "truncate_to_63_bytes") signature = raw.subarray(0, 63).toString("base64url");
    if (vector.signing.signature_mutation === "append_padding") signature = `${signature}==`;
    if (vector.signing.signature_mutation === "noncanonical_final_character") {
      const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
      signature = signature.slice(0, -1) + alphabet[alphabet.indexOf(signature.at(-1)!) + 1];
    }
    expect(vector.signature).toBe(signature);
    if (vector.signing.domain === "standard" && vector.signing.over === "self") {
      expect(approvalSigningInput(vector.statement).equals(Buffer.concat([prefix, Buffer.from(signedText, "utf8")]))).toBe(true);
    }
  });

  it.each(vectors.cases)("$name: verifies to the recorded outcome, from text and from bytes", (vector) => {
    for (const statement of [vector.statement, Buffer.from(vector.statement, "utf8")]) {
      const input = {
        statement,
        signature: vector.signature,
        trust: vectorTrust.config,
        expected: vector.expected,
      };
      const result = vector.row === null
        ? verifyAppRegistrationSidecar(input)
        : verifyAppRegistrationApproval({ ...input, row: vector.row });
      if (vector.expect.ok) {
        expect(result).toMatchObject({ ok: true, statementText: vector.statement, statementSha256: sha256(vector.statement) });
      } else {
        expect(result).toEqual({ ok: false, reason: vector.expect.reason, detail: vector.expect.detail });
      }
    }
  });

  it("isolate one rule each: a refused case outside rules 3 and 4 still carries a signature valid over its exact bytes", () => {
    const isolated = vectors.cases.filter(vector => !vector.expect.ok
      && !["3 encoding", "4 signature"].includes(vector.rule));
    expect(isolated.length).toBeGreaterThan(15);
    for (const vector of isolated) {
      expect(verifyApprovalSignature({
        statement: vector.statement,
        signature: vector.signature,
        publicKey: vectors.signing.keys[vector.signing.key].public_key,
      }), vector.name).toBe(true);
    }
  });

  it("accepts the two valid tuples with their own schema-checked statements", () => {
    const remote = parseApprovalStatement(vectorCase("valid_remote").statement);
    const internal = parseApprovalStatement(vectorCase("valid_internal_null_url").statement);
    expect(remote.ok && remote.statement.runtime_kind).toBe("remote");
    expect(internal.ok && internal.statement.runtime_base_url).toBeNull();
    expect(internal.ok && internal.statement.review_digest).toBeNull();
  });
});

// ---------------------------------------------------------------------------
// Statement rules, with a throwaway key
// ---------------------------------------------------------------------------

const throwaway = generateKeyPairSync("ed25519");
const throwawayPublic = publicKeyText(throwaway.publicKey);
const base: AppRegistrationApprovalStatement = (() => {
  const parsed = parseApprovalStatement(vectorCase("valid_remote").statement);
  if (!parsed.ok) throw new Error("valid_remote must parse");
  return { ...parsed.statement, key_id: "reg-throwaway" };
})();
const trust: AppRegistryTrustConfig = {
  profile: "atum.app-registry-trust/1",
  environment: "atum-prod",
  project: base.project,
  keys: [{ key_id: "reg-throwaway", public_key: throwawayPublic, state: "signing" }],
  revoked_approvals: [],
};
const signStatement = (text: string, key: KeyObject = throwaway.privateKey) =>
  sign(null, approvalSigningInput(text), key).toString("base64url");
const rowFor = (statement: AppRegistrationApprovalStatement, text: string): AppRegistrationApprovalRow => ({
  approval_id: statement.approval_id,
  app_id: statement.app_id,
  app_version_id: statement.app_version_id,
  generation: statement.generation,
  supersedes: statement.supersedes,
  manifest_digest: statement.manifest_digest,
  key_id: statement.key_id,
  signer: statement.signer,
  statement_sha256: sha256(text),
});
/** Sign the exact text, checking the sidecar unless a stored row is supplied. */
function verifyText(text: string, overrides: Partial<Parameters<typeof verifyAppRegistrationApproval>[0]> = {}) {
  const input = {
    statement: text,
    signature: signStatement(text),
    trust,
    expected: approvalStatementTuple(base),
    ...overrides,
  };
  return overrides.row
    ? verifyAppRegistrationApproval({ ...input, row: overrides.row })
    : verifyAppRegistrationSidecar(input);
}
const baseText = canonicalJson(base);

describe("statement schema", () => {
  it("freezes the twenty-one keys, all required", () => {
    expect(Object.keys(base).sort()).toEqual([
      "app_id", "app_version_id", "approval_id", "config_digest", "declarations_digest", "environment",
      "evidence_digest", "generation", "issued_at", "key_id", "manifest_digest", "origin", "profile", "project",
      "protocol_version", "review_digest", "runtime_base_url", "runtime_kind", "signer", "slug", "supersedes",
    ]);
    expect(AppRegistrationApprovalStatementSchema.safeParse(base).success).toBe(true);
    for (const key of Object.keys(base)) {
      const { [key as keyof typeof base]: _removed, ...rest } = base;
      expect(AppRegistrationApprovalStatementSchema.safeParse(rest).success, key).toBe(false);
      expect(verifyText(canonicalJson(rest)), key).toEqual({
        ok: false, reason: "registry_signature_invalid", detail: "statement_schema",
      });
    }
  });

  it("accepts the signed base statement", () => {
    expect(verifyText(baseText)).toMatchObject({ ok: true, keyState: "signing", statement: base });
    expect(verifyText(baseText, { row: rowFor(base, baseText) })).toMatchObject({ ok: true });
  });

  it.each([
    ["profile", "atum.app-registration-approval/2"],
    ["environment", "atum-staging"],
    ["project", "ab"],
    ["project", "Vectorprojectref01"],
    ["approval_id", "not-a-uuid"],
    ["approval_id", "0A000000-0000-4000-8000-000000000001"],
    ["generation", 0],
    ["generation", -1],
    ["generation", "1"],
    ["supersedes", ""],
    ["key_id", "has space"],
    ["key_id", ""],
    ["key_id", "k".repeat(65)],
    ["signer", "Vector-Signer"],
    ["signer", "ab"],
    ["origin", "self_serve"],
    ["slug", "VectorApp"],
    ["app_id", null],
    ["app_version_id", "0c000000-0000-4000-8000-00000000000"],
    ["manifest_digest", "A".repeat(64)],
    ["manifest_digest", "a".repeat(63)],
    ["runtime_kind", "local"],
    ["runtime_base_url", ""],
    ["runtime_base_url", "not-a-url"],
    ["runtime_base_url", "http://vectorapp.example"],
    ["runtime_base_url", "https://vectorapp.example/?q=1"],
    ["runtime_base_url", "https://vectorapp.example/\u0000"],
    ["runtime_base_url", `https://vectorapp.example/${"a".repeat(2048)}`],
    ["protocol_version", -1],
    ["protocol_version", 32_768],
    ["protocol_version", 2_147_483_648],
    ["protocol_version", "0"],
    ["config_digest", "g".repeat(64)],
    ["declarations_digest", null],
    ["evidence_digest", ""],
    ["review_digest", "abc"],
    ["issued_at", "2026-12-14T00:00:00+00:00"],
    ["issued_at", "2026-12-14 00:00:00Z"],
    ["issued_at", "2026-02-30T00:00:00Z"],
    ["issued_at", "2026-12-14T24:00:00Z"],
    ["issued_at", "2026-12-14T00:00:60Z"],
    ["issued_at", "2026-12-14T00:00:00Z\n"],
  ] as const)("refuses %s = %j", (key, value) => {
    const candidate = { ...base, [key]: value };
    expect(AppRegistrationApprovalStatementSchema.safeParse(candidate).success).toBe(false);
    expect(verifyText(canonicalJson(candidate))).toEqual({
      ok: false, reason: "registry_signature_invalid", detail: "statement_schema",
    });
  });

  it("ties the URL to the runtime kind and the review digest to the origin", () => {
    expect(AppRegistryTupleSchema.safeParse({
      ...approvalStatementTuple(base), protocol_version: 32_767, runtime_base_url: "http://localhost:3000",
    }).success).toBe(true);
    const internal = { ...base, runtime_kind: "internal" as const, runtime_base_url: null };
    const backfill = { ...base, origin: "legacy_backfill" as const, review_digest: null };
    expect(AppRegistrationApprovalStatementSchema.safeParse(internal).success).toBe(true);
    expect(AppRegistrationApprovalStatementSchema.safeParse(backfill).success).toBe(true);
    expect(AppRegistrationApprovalStatementSchema.safeParse({ ...internal, runtime_base_url: base.runtime_base_url }).success).toBe(false);
    expect(AppRegistrationApprovalStatementSchema.safeParse({ ...base, runtime_base_url: null }).success).toBe(false);
    expect(AppRegistrationApprovalStatementSchema.safeParse({ ...backfill, review_digest: base.review_digest }).success).toBe(false);
    expect(AppRegistrationApprovalStatementSchema.safeParse({ ...base, review_digest: null }).success).toBe(false);
    expect(AppRegistrationApprovalStatementSchema.safeParse({ ...base, origin: "submission" }).success).toBe(true);
  });

  it("refuses an unknown key, including one a parser could hide", () => {
    expect(verifyText(canonicalJson({ ...base, extra: null }))).toMatchObject({ ok: false, detail: "statement_schema" });
    const hidden = `{"__proto__":{"origin":"operator"},${baseText.slice(1)}`;
    expect(canonicalJson(JSON.parse(hidden))).toBe(hidden);
    expect(verifyText(hidden)).toMatchObject({ ok: false, reason: "registry_signature_invalid", detail: "statement_schema" });
  });
});

describe("canonical statement text (encoding rule 1)", () => {
  const notCanonical = { ok: false, reason: "registry_signature_invalid", detail: "statement_not_canonical" };

  it.each([
    ["a trailing newline", `${baseText}\n`],
    ["a leading space", ` ${baseText}`],
    ["whitespace inside", baseText.replace("\":", "\": ")],
    ["pretty printing", JSON.stringify(base, null, 2)],
    ["reversed key order", JSON.stringify(Object.fromEntries(Object.entries(JSON.parse(baseText) as object).reverse()))],
    ["a duplicate key with the same value", baseText.replace("\"generation\":1,", "\"generation\":1,\"generation\":1,")],
    ["a duplicate key where the first value differs", baseText.replace("\"generation\":1,", "\"generation\":7,\"generation\":1,")],
    ["an unnecessary escape", baseText.replace("\"vectorapp\"", "\"\\u0076ectorapp\"")],
    ["a number with a fraction part", baseText.replace("\"generation\":1,", "\"generation\":1.0,")],
    ["a number in exponent form", baseText.replace("\"generation\":1,", "\"generation\":1e0,")],
    ["negative zero", baseText.replace("\"protocol_version\":0,", "\"protocol_version\":-0,")],
    ["a non-integer number", baseText.replace("\"generation\":1,", "\"generation\":1.5,")],
    ["an unsafe integer", baseText.replace("\"generation\":1,", "\"generation\":9007199254740993,")],
    ["text that is not NFC", canonicalJson({ ...base, runtime_base_url: "https://vectorapp.example/e\u0301" })
      .replace("\u00E9", "e\u0301")],
  ])("refuses %s even though the signature covers those exact bytes", (_case, text) => {
    expect(verifyApprovalSignature({ statement: text, signature: signStatement(text), publicKey: throwawayPublic })).toBe(true);
    expect(verifyText(text)).toEqual(notCanonical);
  });

  it("really produced non-NFC text in the case above", () => {
    const text = canonicalJson({ ...base, runtime_base_url: "https://vectorapp.example/e\u0301" }).replace("\u00E9", "e\u0301");
    expect(text).toContain("e\u0301");
    expect(text.normalize("NFC")).not.toBe(text);
  });

  it("refuses a byte-order mark, in text and in bytes", () => {
    const withBom = `\uFEFF${baseText}`;
    expect(parseApprovalStatement(withBom)).toEqual({ ok: false, detail: "statement_bom" });
    expect(parseApprovalStatement(Buffer.concat([Buffer.from([0xEF, 0xBB, 0xBF]), Buffer.from(baseText, "utf8")])))
      .toEqual({ ok: false, detail: "statement_bom" });
  });

  it("refuses bytes that are not UTF-8 and text with a lone surrogate", () => {
    expect(parseApprovalStatement(Buffer.from([0x7B, 0x22, 0xFF, 0x22, 0x7D]))).toEqual({ ok: false, detail: "statement_not_utf8" });
    expect(parseApprovalStatement(Buffer.from([0x22, 0xC3, 0x28, 0x22]))).toEqual({ ok: false, detail: "statement_not_utf8" });
    expect(parseApprovalStatement("\"\uD800\"")).toEqual({ ok: false, detail: "statement_not_utf8" });
  });

  it("refuses text that is not JSON", () => {
    expect(parseApprovalStatement("")).toEqual({ ok: false, detail: "statement_not_json" });
    expect(parseApprovalStatement(baseText.slice(0, -1))).toEqual({ ok: false, detail: "statement_not_json" });
    expect(parseApprovalStatement(new Uint8Array())).toEqual({ ok: false, detail: "statement_not_json" });
  });

  it("refuses JSON that is not an object", () => {
    for (const text of ["null", "1", "\"x\"", "[]", `[${baseText}]`]) {
      expect(parseApprovalStatement(text), text).toEqual({ ok: false, detail: "statement_schema" });
    }
  });

  it("limits the statement to 4,096 bytes, counted as UTF-8", () => {
    expect(APP_REGISTRATION_APPROVAL_MAX_BYTES).toBe(4096);
    const atLimit = `"${"a".repeat(4094)}"`;
    const overLimit = `"${"a".repeat(4095)}"`;
    expect(parseApprovalStatement(atLimit)).toEqual({ ok: false, detail: "statement_schema" });
    expect(parseApprovalStatement(Buffer.from(atLimit))).toEqual({ ok: false, detail: "statement_schema" });
    expect(parseApprovalStatement(overLimit)).toEqual({ ok: false, detail: "statement_too_large" });
    expect(parseApprovalStatement(Buffer.from(overLimit))).toEqual({ ok: false, detail: "statement_too_large" });
    // 2,048 two-byte characters are 4,096 UTF-8 bytes; with the quotes the text is 2 bytes over.
    expect(parseApprovalStatement(`"${"\u00E9".repeat(2048)}"`)).toEqual({ ok: false, detail: "statement_too_large" });
    expect(parseApprovalStatement(`"${"\u00E9".repeat(2047)}"`)).toEqual({ ok: false, detail: "statement_schema" });
  });

  it("returns the exact text and its digest", () => {
    const parsed = parseApprovalStatement(Buffer.from(baseText, "utf8"));
    expect(parsed).toEqual({ ok: true, statement: base, text: baseText, sha256: sha256(baseText) });
  });

  it("accepts a signed 4096-byte statement and refuses the next byte", () => {
    const start = base.runtime_base_url!;
    const extra = 4096 - Buffer.byteLength(baseText);
    const suffix = "界".repeat(Math.floor(extra / 3)) + "x".repeat(extra % 3);
    const atLimit = { ...base, runtime_base_url: start + suffix };
    const text = canonicalJson(atLimit);
    expect(Buffer.byteLength(text)).toBe(4096);
    expect(verifyText(text, { expected: approvalStatementTuple(atLimit) })).toMatchObject({ ok: true });
    expect(verifyText(canonicalJson({ ...base, runtime_base_url: start + suffix + "x" })))
      .toMatchObject({ ok: false, detail: "statement_too_large" });
  });
});

describe("key and signature encoding (encoding rule 3)", () => {
  const signature = signStatement(baseText);

  it("accepts exactly one spelling of a 32-byte key", () => {
    expect(decodeEd25519PublicKey(throwawayPublic)?.length).toBe(32);
    expect(throwawayPublic).toMatch(/^[A-Za-z0-9_-]{43}$/u);
    expect(decodeEd25519PublicKey(`${throwawayPublic}=`)).toBeNull();
    expect(decodeEd25519PublicKey(throwawayPublic.slice(0, 42))).toBeNull();
    expect(decodeEd25519PublicKey(`${throwawayPublic}A`)).toBeNull();
    expect(decodeEd25519PublicKey(Buffer.from(throwawayPublic, "base64url").toString("base64"))).toBeNull();
    expect(decodeEd25519PublicKey(Buffer.from(throwawayPublic, "base64url").toString("hex"))).toBeNull();
    expect(decodeEd25519PublicKey(` ${throwawayPublic.slice(1)}`)).toBeNull();
    expect(decodeEd25519PublicKey(undefined)).toBeNull();
    expect(decodeEd25519PublicKey(Buffer.from(throwawayPublic, "base64url"))).toBeNull();
    // 43 characters carry 258 bits; the last two must be zero. "B" sets one of them.
    expect(decodeEd25519PublicKey("A".repeat(43))?.length).toBe(32);
    expect(decodeEd25519PublicKey(`${"A".repeat(42)}B`)).toBeNull();
    expect(decodeEd25519PublicKey(`${"+".repeat(43)}`)).toBeNull();
    expect(decodeEd25519PublicKey(`${"/".repeat(43)}`)).toBeNull();
  });

  it("accepts exactly one spelling of a 64-byte signature", () => {
    expect(decodeEd25519Signature(signature)?.length).toBe(64);
    expect(signature).toMatch(/^[A-Za-z0-9_-]{86}$/u);
    expect(decodeEd25519Signature(`${signature}==`)).toBeNull();
    expect(decodeEd25519Signature(Buffer.from(signature, "base64url").toString("base64"))).toBeNull();
    expect(decodeEd25519Signature(Buffer.alloc(63).toString("base64url"))).toBeNull();
    expect(decodeEd25519Signature(Buffer.alloc(65).toString("base64url"))).toBeNull();
    expect(decodeEd25519Signature(signature.slice(0, 85))).toBeNull();
    expect(decodeEd25519Signature(`${signature}A`)).toBeNull();
    expect(decodeEd25519Signature(`${signature}\n`)).toBeNull();
    expect(decodeEd25519Signature("A".repeat(86))?.length).toBe(64);
    expect(decodeEd25519Signature(`${"A".repeat(85)}B`)).toBeNull();
    expect(decodeEd25519Signature(null)).toBeNull();
  });

  it.each([
    ["63 bytes", Buffer.from(signStatement(baseText), "base64url").subarray(0, 63).toString("base64url")],
    ["padding", `${signStatement(baseText)}==`],
    ["standard base64", Buffer.from(signStatement(baseText), "base64url").toString("base64")],
    ["empty", ""],
  ])("refuses a signature with %s before any cryptography", (_case, bad) => {
    expect(verifyAppRegistrationSidecar({
      statement: baseText, signature: bad, trust, expected: approvalStatementTuple(base),
    })).toEqual({ ok: false, reason: "registry_signature_invalid", detail: "signature_encoding" });
    expect(verifyApprovalSignature({ statement: baseText, signature: bad, publicKey: throwawayPublic })).toBe(false);
  });

  it("refuses a badly encoded key in a hand-built trust value", () => {
    const badTrust = { ...trust, keys: [{ ...trust.keys[0]!, public_key: `${throwawayPublic}=` }] };
    expect(verifyAppRegistrationSidecar({
      statement: baseText, signature, trust: badTrust, expected: approvalStatementTuple(base),
    })).toEqual({ ok: false, reason: "registry_signature_invalid", detail: "public_key_encoding" });
    expect(verifyApprovalSignature({ statement: baseText, signature, publicKey: `${throwawayPublic}=` })).toBe(false);
  });
});

describe("signature (encoding rule 4)", () => {
  const mismatch = { ok: false, reason: "registry_signature_invalid", detail: "signature_mismatch" };
  const signOver = (prefix: Buffer, text: string) =>
    sign(null, Buffer.concat([prefix, Buffer.from(text, "utf8")]), throwaway.privateKey).toString("base64url");

  it.each([
    ["no prefix", Buffer.alloc(0)],
    ["the domain without the NUL byte", Buffer.from("atum.app-registration-approval.v1", "ascii")],
    ["a different separator byte", Buffer.from("atum.app-registration-approval.v1\u0001", "ascii")],
    ["a newline separator", Buffer.from("atum.app-registration-approval.v1\n", "ascii")],
    ["two NUL bytes", Buffer.from("atum.app-registration-approval.v1\u0000\u0000", "ascii")],
    ["the profile name as the domain", Buffer.from("atum.app-registration-approval/1\u0000", "ascii")],
    ["another version of the domain", Buffer.from("atum.app-registration-approval.v2\u0000", "ascii")],
    ["another contract's domain", Buffer.from("atum.app-lifecycle.v2\u0000", "ascii")],
  ])("refuses a signature made with %s", (_case, prefix) => {
    expect(verifyText(baseText, { signature: signOver(prefix, baseText) })).toEqual(mismatch);
  });

  it("accepts only the exact prefix", () => {
    const prefix = Buffer.from("atum.app-registration-approval.v1\u0000", "ascii");
    expect(verifyText(baseText, { signature: signOver(prefix, baseText) })).toMatchObject({ ok: true });
  });

  it("refuses a statement changed after signing, one field at a time", () => {
    const signature = signStatement(baseText);
    const changes: Partial<AppRegistrationApprovalStatement>[] = [
      { runtime_base_url: "https://other.example/atum" },
      { app_version_id: "0c000000-0000-4000-8000-0000000000ee" },
      { manifest_digest: "0".repeat(64) },
      { config_digest: "0".repeat(64) },
      { declarations_digest: "0".repeat(64) },
      { evidence_digest: "0".repeat(64) },
      { review_digest: "0".repeat(64) },
      { generation: 2 },
      { protocol_version: 1 },
      { slug: "othervector" },
      { issued_at: "2026-12-14T00:00:01Z" },
    ];
    for (const change of changes) {
      const changed = { ...base, ...change };
      expect(verifyText(canonicalJson(changed), { signature, expected: approvalStatementTuple(changed) }), JSON.stringify(change))
        .toEqual(mismatch);
    }
  });

  it("refuses a signature by a key the statement does not name, and a flipped signature bit", () => {
    const other = generateKeyPairSync("ed25519");
    expect(verifyText(baseText, { signature: signStatement(baseText, other.privateKey) })).toEqual(mismatch);
    const bytes = Buffer.from(signStatement(baseText), "base64url");
    bytes[0] = bytes[0]! ^ 0x01;
    expect(verifyText(baseText, { signature: bytes.toString("base64url") })).toEqual(mismatch);
  });
});

describe("trust: keys, the deny list and row equality", () => {
  it("requires a stored row even for JavaScript callers", () => {
    const input = { statement: baseText, signature: signStatement(baseText), trust, expected: approvalStatementTuple(base) };
    for (const candidate of [input, { ...input, row: null }]) {
      // @ts-expect-error JavaScript can omit the row or pass null despite the required type.
      expect(verifyAppRegistrationApproval(candidate))
        .toEqual({ ok: false, reason: "registry_statement_mismatch", detail: "row_missing" });
    }
  });

  it.each(["retired", "revoked"])("never verifies with a %s key supplied by an untyped caller", state => {
    const invalid = { ...trust, keys: [{ ...trust.keys[0]!, state }] } as AppRegistryTrustConfig;
    expect(verifyText(baseText, { trust: invalid }))
      .toEqual({ ok: false, reason: "registry_key_unknown", detail: "key_unknown" });
  });

  it("refuses a key id the configuration does not list, and a retired key", () => {
    const text = canonicalJson({ ...base, key_id: "reg-unlisted" });
    expect(verifyText(text)).toEqual({ ok: false, reason: "registry_key_unknown", detail: "key_unknown" });
    expect(verifyText(baseText, { trust: { ...trust, keys: [] } }))
      .toEqual({ ok: false, reason: "registry_key_unknown", detail: "key_unknown" });
  });

  it("verifies under a verify_only key and reports its state", () => {
    const verifyOnly = { ...trust, keys: [{ ...trust.keys[0]!, state: "verify_only" as const }] };
    expect(verifyText(baseText, { trust: verifyOnly })).toMatchObject({ ok: true, keyState: "verify_only" });
  });

  it("refuses a revoked approval by its signed id, with or without a row", () => {
    const revoked = { ...trust, revoked_approvals: ["0a000000-0000-4000-8000-0000000000ee", base.approval_id] };
    const refusal = { ok: false, reason: "registry_approval_revoked", detail: "approval_revoked" };
    expect(verifyText(baseText, { trust: revoked })).toEqual(refusal);
    expect(verifyText(baseText, { trust: revoked, row: rowFor(base, baseText) })).toEqual(refusal);
    expect(verifyText(baseText, { trust: { ...trust, revoked_approvals: ["0a000000-0000-4000-8000-0000000000ee"] } }))
      .toMatchObject({ ok: true });
  });

  it("checks the deny list against the signed id only: relabelling the row neither hides nor revokes an approval", () => {
    const relabelled = { ...rowFor(base, baseText), approval_id: "0a000000-0000-4000-8000-0000000000aa" };
    const rowMismatch = { ok: false, reason: "registry_statement_mismatch", detail: "row_mismatch:approval_id" };
    // A revoked approval stored under a fresh row id is still refused.
    expect(verifyText(baseText, { trust: { ...trust, revoked_approvals: [base.approval_id] }, row: relabelled })).toEqual(rowMismatch);
    // Listing only the row's relabelled id does not make the signed id revoked, and the row is refused anyway.
    expect(verifyText(baseText, { trust: { ...trust, revoked_approvals: [relabelled.approval_id] }, row: relabelled })).toEqual(rowMismatch);
    expect(verifyText(baseText, { trust: { ...trust, revoked_approvals: [relabelled.approval_id] }, row: rowFor(base, baseText) }))
      .toMatchObject({ ok: true });
  });

  it.each([
    ["approval_id", "0a000000-0000-4000-8000-0000000000aa"],
    ["app_id", "0b000000-0000-4000-8000-0000000000aa"],
    ["app_version_id", "0c000000-0000-4000-8000-0000000000aa"],
    ["generation", 2],
    ["generation", "1"],
    ["supersedes", "0a000000-0000-4000-8000-0000000000aa"],
    ["manifest_digest", "0".repeat(64)],
    ["key_id", "reg-other"],
    ["signer", "someone-else"],
    ["statement_sha256", "0".repeat(64)],
  ] as const)("refuses a row whose %s column is not the signed value (%j)", (column, value) => {
    const row = { ...rowFor(base, baseText), [column]: value } as AppRegistrationApprovalRow;
    expect(verifyText(baseText, { row })).toEqual({
      ok: false, reason: "registry_statement_mismatch", detail: `row_mismatch:${column}`,
    });
  });

  it("refuses a statement for another environment or project", () => {
    const refusal = (detail: string) => ({ ok: false, reason: "registry_statement_mismatch", detail });
    expect(verifyText(canonicalJson({ ...base, environment: "atum-nonprod" }))).toEqual(refusal("environment_mismatch"));
    expect(verifyText(canonicalJson({ ...base, project: "otherprojectref02" }))).toEqual(refusal("project_mismatch"));
    expect(verifyText(baseText, { trust: { ...trust, environment: "atum-nonprod" } })).toEqual(refusal("environment_mismatch"));
    expect(verifyText(baseText, { trust: { ...trust, project: "otherprojectref02" } })).toEqual(refusal("project_mismatch"));
  });

  it.each(APP_REGISTRY_TUPLE_KEYS.map(key => [key] as const))("refuses a live tuple that differs in %s", (key) => {
    const changed: Record<string, unknown> = { ...approvalStatementTuple(base) };
    changed[key] = key === "protocol_version" ? 1
      : key === "runtime_kind" ? "internal"
      : key === "runtime_base_url" ? "https://other.example/atum"
      : key === "slug" ? "othervector"
      : key.endsWith("_digest") ? "0".repeat(64)
      : "0e000000-0000-4000-8000-000000000001";
    expect(verifyText(baseText, { expected: changed as AppRegistryTuple })).toEqual({
      ok: false, reason: "registry_statement_mismatch", detail: `tuple_mismatch:${key}`,
    });
  });

  it("applies the checks in the plan's order: signature, row equality, deny list, binding", () => {
    const revoked = { ...trust, revoked_approvals: [base.approval_id] };
    const badRow = { ...rowFor(base, baseText), signer: "someone-else" };
    const otherTuple = { ...approvalStatementTuple(base), evidence_digest: "0".repeat(64) };
    const wrongSignature = signStatement(`${baseText} `);
    expect(verifyText(baseText, { signature: wrongSignature, trust: revoked, row: badRow, expected: otherTuple }))
      .toMatchObject({ detail: "signature_mismatch" });
    expect(verifyText(baseText, { trust: revoked, row: badRow, expected: otherTuple })).toMatchObject({ detail: "row_mismatch:signer" });
    expect(verifyText(baseText, { trust: { ...revoked, environment: "atum-nonprod" }, expected: otherTuple }))
      .toMatchObject({ detail: "approval_revoked" });
    expect(verifyText(baseText, { trust: { ...trust, environment: "atum-nonprod" }, expected: otherTuple }))
      .toMatchObject({ detail: "environment_mismatch" });
    expect(verifyText(baseText, { expected: otherTuple })).toMatchObject({ detail: "tuple_mismatch:evidence_digest" });
  });
});

describe("tuple helpers", () => {
  it("projects exactly the ten bound keys, in the frozen order", () => {
    expect([...APP_REGISTRY_TUPLE_KEYS]).toEqual([
      "slug", "app_id", "app_version_id", "manifest_digest", "runtime_kind", "runtime_base_url",
      "protocol_version", "config_digest", "declarations_digest", "evidence_digest",
    ]);
    const tuple = approvalStatementTuple(base);
    expect(Object.keys(tuple)).toEqual([...APP_REGISTRY_TUPLE_KEYS]);
    expect(AppRegistryTupleSchema.safeParse(tuple).success).toBe(true);
    expect(appRegistryTupleDifference(tuple, { ...tuple })).toBeNull();
    expect(appRegistryTupleDifference(tuple, { ...tuple, config_digest: "0".repeat(64), evidence_digest: "0".repeat(64) }))
      .toBe("config_digest");
  });

  it("requires a complete tuple with the same runtime rule", () => {
    const tuple = approvalStatementTuple(base);
    for (const key of APP_REGISTRY_TUPLE_KEYS) {
      const { [key]: _removed, ...rest } = tuple;
      expect(AppRegistryTupleSchema.safeParse(rest).success, key).toBe(false);
    }
    expect(AppRegistryTupleSchema.safeParse({ ...tuple, extra: 1 }).success).toBe(false);
    expect(AppRegistryTupleSchema.safeParse({ ...tuple, runtime_kind: "internal" }).success).toBe(false);
    expect(AppRegistryTupleSchema.safeParse({ ...tuple, runtime_base_url: null }).success).toBe(false);
    expect(AppRegistryTupleSchema.safeParse({ ...tuple, runtime_kind: "internal", runtime_base_url: null }).success).toBe(true);
  });
});

// ---------------------------------------------------------------------------
// Trust configuration
// ---------------------------------------------------------------------------

describe("trust configuration", () => {
  const config = JSON.parse(vectors.trust.text) as AppRegistryTrustConfig;
  const invalid = { ok: false, reason: "registry_trust_config_invalid" };
  const parse = (value: unknown) => parseAppRegistryTrustConfig(JSON.stringify(value));
  const keyN = (index: number) => ({
    key_id: `reg-${index}`,
    public_key: publicKeyText(generateKeyPairSync("ed25519").publicKey),
    state: "verify_only" as const,
  });

  it("parses the plan's shape and derives the generation from the exact text", () => {
    expect(parseAppRegistryTrustConfig(vectors.trust.text)).toEqual({
      ok: true, config, generation: sha256(vectors.trust.text),
    });
    const respaced = ` ${vectors.trust.text}`;
    const again = parseAppRegistryTrustConfig(respaced);
    expect(again).toMatchObject({ ok: true, config });
    expect(again.ok && again.generation).toBe(sha256(respaced));
    expect(again.ok && again.generation).not.toBe(vectors.trust.generation);
  });

  it("is one closed reason when absent or unparsable, never an empty configuration", () => {
    expect(parseAppRegistryTrustConfig(undefined)).toEqual(invalid);
    expect(parseAppRegistryTrustConfig("")).toEqual(invalid);
    expect(parseAppRegistryTrustConfig("{")).toEqual(invalid);
    expect(parseAppRegistryTrustConfig("null")).toEqual(invalid);
    expect(parseAppRegistryTrustConfig("[]")).toEqual(invalid);
  });

  it("is deny-only: no allow list or any other key is accepted", () => {
    expect(parse({ ...config, allowed_approvals: [] })).toEqual(invalid);
    expect(parse({ ...config, approved_approvals: [base.approval_id] })).toEqual(invalid);
    expect(parse({ ...config, keys: [{ ...config.keys[0]!, note: "x" }] })).toEqual(invalid);
    const { revoked_approvals: _removed, ...withoutDenyList } = config;
    expect(parse(withoutDenyList)).toEqual(invalid);
  });

  it.each([
    ["a wrong profile", { profile: "atum.app-registry-trust/2" }],
    ["an unknown environment", { environment: "atum-staging" }],
    ["a malformed project", { project: "ab" }],
    ["a project with upper case", { project: "VectorProject" }],
    ["keys that are not an array", { keys: {} }],
    ["an upper-case revoked id", { revoked_approvals: ["0A000000-0000-4000-8000-0000000000FF"] }],
    ["a revoked id that is not a UUID", { revoked_approvals: ["all"] }],
    ["257 revoked ids", { revoked_approvals: Array.from({ length: 257 }, () => "0a000000-0000-4000-8000-0000000000ff") }],
  ])("refuses %s", (_case, patch) => {
    expect(parse({ ...config, ...patch })).toEqual(invalid);
  });

  it.each([
    ["a padded key", (key: string) => `${key}=`],
    ["a short key", (key: string) => key.slice(0, 42)],
    ["a standard-base64 key", () => "+".repeat(43)],
    ["a key with a non-canonical final character", () => `${"A".repeat(42)}B`],
    ["a hex key", (key: string) => Buffer.from(key, "base64url").toString("hex")],
  ])("refuses %s", (_case, mutate) => {
    const first = config.keys[0]!;
    expect(parse({ ...config, keys: [{ ...first, public_key: mutate(first.public_key) }] })).toEqual(invalid);
  });

  it("refuses a bad key id or state, repeated key ids, repeated keys and a ninth key", () => {
    const first = config.keys[0]!;
    const second = config.keys[1]!;
    expect(parse({ ...config, keys: [{ ...first, key_id: "has space" }] })).toEqual(invalid);
    expect(parse({ ...config, keys: [{ ...first, state: "retired" }] })).toEqual(invalid);
    expect(parse({ ...config, keys: [first, { ...second, key_id: first.key_id }] })).toEqual(invalid);
    expect(parse({ ...config, keys: [first, { ...second, public_key: first.public_key }] })).toEqual(invalid);
    expect(parse({ ...config, keys: Array.from({ length: 8 }, (_, index) => keyN(index)) })).toMatchObject({ ok: true });
    expect(parse({ ...config, keys: Array.from({ length: 9 }, (_, index) => keyN(index)) })).toEqual(invalid);
  });

  it("accepts no keys, an empty deny list, a full one and a repeated id", () => {
    expect(parse({ ...config, keys: [] })).toMatchObject({ ok: true });
    expect(parse({ ...config, revoked_approvals: [] })).toMatchObject({ ok: true });
    const repeated = Array.from({ length: 256 }, () => "0a000000-0000-4000-8000-0000000000ff");
    expect(parse({ ...config, revoked_approvals: repeated })).toMatchObject({ ok: true });
    expect(AppRegistryTrustConfigSchema.safeParse(config).success).toBe(true);
  });
});

// ---------------------------------------------------------------------------
// Declarations digest
// ---------------------------------------------------------------------------

describe("appVersionDeclarationsDigest", () => {
  const full = vectors.declarations.find(vector => vector.name === "full_remote")!.input;
  const none = vectors.declarations.find(vector => vector.name === "none")!.input;
  const digest = appVersionDeclarationsDigest;

  it.each(vectors.declarations)("$name: hashes the recorded canonical text", (vector) => {
    expect(canonicalJson(canonicalAppVersionDeclarations(vector.input))).toBe(vector.canonical);
    expect(sha256(vector.canonical)).toBe(vector.digest);
    expect(digest(vector.input)).toBe(vector.digest);
    expect(JSON.parse(vector.canonical).profile).toBe("atum.app-version-declarations/1");
  });

  it("is the digest the valid statements carry", () => {
    const remote = parseApprovalStatement(vectorCase("valid_remote").statement);
    const internal = parseApprovalStatement(vectorCase("valid_internal_null_url").statement);
    expect(remote.ok && remote.statement.declarations_digest).toBe(digest(full));
    expect(internal.ok && internal.statement.declarations_digest).toBe(digest(none));
  });

  it("is stable: the order of a set never matters, and neither does key order or a second call", () => {
    const reference = digest(full);
    expect(digest(structuredClone(full))).toBe(reference);
    const shuffled: AppVersionDeclarations = {
      panel: full.panel,
      action_capabilities: [...full.action_capabilities].reverse(),
      network_origins: [...full.network_origins].reverse().map(entry => ({ kinds: [...entry.kinds].reverse(), origin: entry.origin })),
      launch: full.launch,
      lifecycle: { ...full.lifecycle!, accepted_profiles: [...full.lifecycle!.accepted_profiles].reverse() },
      return_uris: [...full.return_uris].reverse(),
      app_version_id: full.app_version_id,
    };
    expect(digest(shuffled)).toBe(reference);
    expect(digest(full)).toBe(reference);
    expect(reference).toMatch(/^[0-9a-f]{64}$/u);
  });

  it("does not mutate its input", () => {
    const input = structuredClone(full);
    digest(input);
    expect(input).toEqual(full);
  });

  it("keeps declared order where the database stores order", () => {
    const reference = digest(full);
    expect(digest({ ...full, launch: { ...full.launch!, session_route_ids: [...full.launch!.session_route_ids].reverse() } }))
      .not.toBe(reference);
    const panel = full.panel as { pages: unknown[] };
    expect(digest({ ...full, panel: { ...panel, pages: [...panel.pages].reverse() } })).not.toBe(reference);
  });

  it("changes with every bound field", () => {
    const reference = digest(full);
    const lifecycle = full.lifecycle!;
    const launch = full.launch!;
    const variants: AppVersionDeclarations[] = [
      { ...full, app_version_id: "0c000000-0000-4000-8000-0000000000ee" },
      { ...full, return_uris: full.return_uris.slice(1) },
      { ...full, return_uris: [...full.return_uris, "https://vectorapp.example/atum/extra"] },
      { ...full, lifecycle: { ...lifecycle, issuer: "https://other.example" } },
      { ...full, lifecycle: { ...lifecycle, audience: "https://other.example" } },
      { ...full, lifecycle: { ...lifecycle, delivery_url: "https://vectorapp.example/atum/lifecycle2" } },
      { ...full, lifecycle: { ...lifecycle, credential_id: "0d000000-0000-4000-8000-0000000000ee" } },
      { ...full, lifecycle: { ...lifecycle, accepted_profiles: ["atum.app-lifecycle/2"] } },
      { ...full, launch: { ...launch, path: "/atum/other" } },
      { ...full, launch: { ...launch, session_route_ids: ["readings"] } },
      { ...full, launch: { ...launch, audience: "https://other.example" } },
      { ...full, launch: { ...launch, embed: false } },
      { ...full, launch: { profile: "atum.app-launch/1", path: launch.path, session_route_ids: launch.session_route_ids, audience: null, embed: false } },
      { ...full, network_origins: full.network_origins.slice(1) },
      { ...full, network_origins: full.network_origins.map((entry, index) => index === 0 ? { ...entry, kinds: ["media"] } : entry) },
      { ...full, action_capabilities: full.action_capabilities.slice(1) },
      { ...full, action_capabilities: full.action_capabilities.map((entry, index) => index === 0 ? { ...entry, action_domain: "platform" } : entry) },
      { ...full, action_capabilities: full.action_capabilities.map((entry, index) => index === 0 ? { ...entry, executor_kind: "device" } : entry) },
      { ...full, action_capabilities: full.action_capabilities.map((entry, index) => index === 0 ? { ...entry, policy_expires_at: "2027-06-30T00:00:00.000001Z" } : entry) },
      { ...full, panel: { ...full.panel!, profile: "atum.app-panel/2" } },
    ];
    const digests = variants.map(variant => digest(variant));
    expect(digests).not.toContain(reference);
    expect(new Set(digests).size).toBe(variants.length);
  });

  it("never conflates an absent declaration with an empty one", () => {
    const absent = digest(none);
    const emptyPanel = digest({ ...none, panel: {} });
    const emptyPages = digest({ ...none, panel: { pages: [] } });
    expect(new Set([absent, emptyPanel, emptyPages]).size).toBe(3);
    expect(emptyPanel).toBe(vectors.declarations.find(vector => vector.name === "empty_panel")!.digest);
    // A single declaration is absent as null, a set is absent as []: each has exactly one spelling.
    expect(digest({ ...none, lifecycle: null })).toBe(absent);
    expect(digest({ ...full, lifecycle: null })).not.toBe(digest(full));
    expect(digest({ ...full, launch: null })).not.toBe(digest(full));
    expect(digest({ ...full, panel: null })).not.toBe(digest(full));
    expect(digest({ ...full, return_uris: [] })).not.toBe(digest(full));
    expect(digest({ ...full, network_origins: [] })).not.toBe(digest(full));
    expect(digest({ ...full, action_capabilities: [] })).not.toBe(digest(full));
    for (const key of ["return_uris", "network_origins", "action_capabilities"] as const) {
      expect(() => digest({ ...none, [key]: null } as unknown as AppVersionDeclarations), key).toThrow();
    }
    for (const key of Object.keys(none) as (keyof AppVersionDeclarations)[]) {
      const { [key]: _removed, ...rest } = none;
      expect(() => digest(rest as unknown as AppVersionDeclarations), key).toThrow();
    }
    expect(() => digest({ ...none, lifecycle: undefined } as unknown as AppVersionDeclarations)).toThrow();
    expect(() => digest({ ...none, panel: [] } as unknown as AppVersionDeclarations)).toThrow();
    expect(() => digest({ ...none, launch: {} } as unknown as AppVersionDeclarations)).toThrow();
  });

  it("digests a v1 launch the same from the plan's spelling and the stored column", () => {
    const v1 = { profile: "atum.app-launch/1" as const, path: "/atum/launch", session_route_ids: ["chat"], audience: null };
    const fromPlan = digest({ ...none, launch: { ...v1, embed: null } });
    expect(digest({ ...none, launch: { ...v1, embed: false } })).toBe(fromPlan);
    expect(fromPlan).toBe(vectors.declarations.find(vector => vector.name === "launch_v1_plan_spelling")!.digest);
    expect(() => digest({ ...none, launch: { ...v1, embed: true } })).toThrow();
    expect(() => digest({ ...none, launch: { ...v1, audience: "https://vectorapp.example", embed: false } })).toThrow();
    const v2 = { ...v1, profile: "atum.app-launch/2" as const, audience: "https://vectorapp.example" };
    expect(() => digest({ ...none, launch: { ...v2, embed: null } })).toThrow();
    expect(() => digest({ ...none, launch: { ...v2, audience: null, embed: true } })).toThrow();
    expect(digest({ ...none, launch: { ...v2, embed: false } })).not.toBe(fromPlan);
  });

  it("refuses enablement flags, timestamps and any other unknown field", () => {
    const withState = { ...full, launch: { ...full.launch!, state: "enabled" } };
    expect(() => digest(withState as unknown as AppVersionDeclarations)).toThrow();
    expect(() => digest({ ...full, lifecycle: { ...full.lifecycle!, enabled: true } } as unknown as AppVersionDeclarations)).toThrow();
    expect(() => digest({ ...full, created_at: "2026-12-14T00:00:00Z" } as unknown as AppVersionDeclarations)).toThrow();
    expect(() => digest({ ...full, profile: "atum.app-version-declarations/1" } as unknown as AppVersionDeclarations)).toThrow();
  });

  it("refuses a repeated set member and a malformed field", () => {
    const origin = full.network_origins[0]!;
    const capability = full.action_capabilities[0]!;
    const invalid = [
      { ...full, return_uris: [full.return_uris[0]!, full.return_uris[0]!] },
      { ...full, lifecycle: { ...full.lifecycle!, accepted_profiles: ["atum.app-lifecycle/2", "atum.app-lifecycle/2"] } },
      { ...full, lifecycle: { ...full.lifecycle!, accepted_profiles: [] } },
      { ...full, launch: { ...full.launch!, session_route_ids: ["chat", "chat"] } },
      { ...full, launch: { ...full.launch!, session_route_ids: [] } },
      { ...full, network_origins: [origin, { ...origin, kinds: ["frame"] }] },
      { ...full, network_origins: [{ ...origin, kinds: ["media", "media"] }] },
      { ...full, network_origins: [{ ...origin, kinds: [] }] },
      { ...full, action_capabilities: [capability, { ...capability, action_domain: "self" }] },
      { ...full, action_capabilities: [{ ...capability, policy_expires_at: "2027-06-30T00:00:00Z" }] },
      { ...full, action_capabilities: [{ ...capability, policy_expires_at: "2027-06-30T00:00:00.000000+00:00" }] },
      { ...full, action_capabilities: [{ ...capability, policy_expires_at: "2027-02-30T00:00:00.000000Z" }] },
      { ...full, launch: { ...full.launch!, session_route_ids: ["invalid route"] } },
      { ...full, lifecycle: { ...full.lifecycle!, accepted_profiles: ["atum.app-lifecycle/3"] } },
      { ...full, action_capabilities: [{ ...capability, action_kind: "invalid" }] },
      { ...full, action_capabilities: [{ ...capability, action_domain: "unknown" }] },
      { ...full, action_capabilities: [{ ...capability, executor_kind: "unknown" }] },
      { ...full, return_uris: [""] },
      { ...full, app_version_id: "0C000000-0000-4000-8000-000000000001" },
      { ...full, panel: { size: 1.5 } },
    ];
    for (const [index, input] of invalid.entries()) expect(() => digest(input as AppVersionDeclarations), `case ${index}`).toThrow();
  });

  it("treats NFC and NFD spellings of a set member as the same member", () => {
    const nfc = "https://vectorapp.example/caf\u00E9";
    const nfd = nfc.normalize("NFD");
    expect(nfd).not.toBe(nfc);
    expect(digest({ ...none, return_uris: [nfd] })).toBe(digest({ ...none, return_uris: [nfc] }));
    expect(() => digest({ ...none, return_uris: [nfc, nfd] })).toThrow();
  });

  it("pins nested JSON key order, escaping, supplementary characters and NFC", () => {
    const panel = { "2": [true, null, { z: -0, a: "e\u0301😀\n\"\\" }], "10": false };
    const text = canonicalJson(canonicalAppVersionDeclarations({ ...none, panel }));
    expect(text).toContain('"panel":{"10":false,"2":[true,null,{"a":"é😀\\n\\"\\\\","z":0}]}');
    expect(digest({ ...none, panel })).toBe(sha256(text));
    for (const invalid of [{ title: "\uD800" }, { "é": 1, "e\u0301": 2 }, { size: Number.MAX_SAFE_INTEGER + 1 }]) {
      expect(() => digest({ ...none, panel: invalid })).toThrow();
    }
  });
});

// ---------------------------------------------------------------------------
// Legacy allowlist
// ---------------------------------------------------------------------------

describe("legacy allowlist", () => {
  const raw = vectors.legacy.allowlist as {
    profile: string;
    not_after: string;
    tuples: Record<string, AppRegistryTuple[]>;
  };
  const allowlist = AppRegistryLegacyAllowlistSchema.parse(raw);
  const projectId = Object.keys(raw.tuples)[0]!;
  const tuple = raw.tuples[projectId]![0]!;
  const valid = (value: unknown) => AppRegistryLegacyAllowlistSchema.safeParse(value).success;

  it.each(vectors.legacy.decisions)("$name", (decision) => {
    expect(legacyAllowlistDecision(allowlist, decision.project, decision.tuple, new Date(decision.now))).toBe(decision.expect);
  });

  it("stops applying at not_after, to the millisecond", () => {
    const notAfter = Date.parse(raw.not_after);
    expect(legacyAllowlistDecision(allowlist, projectId, tuple, new Date(notAfter - 1))).toBe("listed");
    expect(legacyAllowlistDecision(allowlist, projectId, tuple, new Date(notAfter))).toBe("expired");
    expect(legacyAllowlistDecision(allowlist, projectId, tuple, new Date(notAfter + 86_400_000))).toBe("expired");
    expect(legacyAllowlistDecision(allowlist, projectId, tuple, new Date(Number.NaN))).toBe("expired");
  });

  it("never lists a match from a malformed allowlist passed directly by JavaScript", () => {
    const now = new Date("2026-12-14T00:00:00Z");
    const incomplete = { ...tuple, evidence_digest: undefined };
    for (const invalid of [
      { ...raw, not_after: "2027-02-30T00:00:00Z" },
      { ...raw, tuples: { [projectId]: [tuple, incomplete] } },
    ]) {
      expect(legacyAllowlistDecision(invalid as typeof allowlist, projectId, tuple, now)).toBe("not_listed");
    }
  });

  it.each(APP_REGISTRY_TUPLE_KEYS.map(key => [key] as const))("lists a tuple only when %s matches too", (key) => {
    const changed: Record<string, unknown> = { ...tuple };
    changed[key] = key === "protocol_version" ? 1
      : key === "runtime_kind" ? "internal"
      : key === "runtime_base_url" ? "https://other.example/atum"
      : key === "slug" ? "othervector"
      : key.endsWith("_digest") ? "0".repeat(64)
      : "0e000000-0000-4000-8000-000000000001";
    expect(legacyAllowlistDecision(allowlist, projectId, changed as AppRegistryTuple, new Date("2026-12-14T00:00:00Z")))
      .toBe("not_listed");
  });

  it("never reads a project that is not an own key", () => {
    for (const name of ["constructor", "toString", "hasownproperty", "__proto__"]) {
      expect(legacyAllowlistDecision(allowlist, name, tuple, new Date("2026-12-14T00:00:00Z")), name).toBe("not_listed");
    }
  });

  it("requires complete tuples: every one of the ten keys, evidence_digest included", () => {
    expect(valid(raw)).toBe(true);
    for (const key of APP_REGISTRY_TUPLE_KEYS) {
      const { [key]: _removed, ...rest } = tuple;
      expect(valid({ ...raw, tuples: { [projectId]: [rest] } }), key).toBe(false);
    }
    expect(valid({ ...raw, tuples: { [projectId]: [{ ...tuple, note: "x" }] } })).toBe(false);
    expect(valid({ ...raw, tuples: { [projectId]: [{ ...tuple, runtime_kind: "internal" }] } })).toBe(false);
    expect(valid({ ...raw, tuples: { [projectId]: [{ ...tuple, evidence_digest: "ABC" }] } })).toBe(false);
  });

  it("requires the profile, a real expiry and well-formed projects", () => {
    expect(valid({ ...raw, profile: "atum.app-registry-legacy/2" })).toBe(false);
    expect(valid({ ...raw, not_after: "2027-03-01" })).toBe(false);
    expect(valid({ ...raw, not_after: "2027-02-30T00:00:00Z" })).toBe(false);
    expect(valid({ ...raw, not_after: "never" })).toBe(false);
    const { not_after: _removed, ...withoutExpiry } = raw;
    expect(valid(withoutExpiry)).toBe(false);
    expect(valid({ ...raw, extra: true })).toBe(false);
    expect(valid({ ...raw, tuples: { "Bad Project": [tuple] } })).toBe(false);
    expect(valid({ ...raw, tuples: [] })).toBe(false);
    expect(valid({ ...raw, tuples: {} })).toBe(true);
    expect(valid({ ...raw, tuples: { [projectId]: [] } })).toBe(true);
  });

  it("refuses a repeated app within a project and bounds the list", () => {
    const other = raw.tuples[projectId]![1]!;
    expect(valid({ ...raw, tuples: { [projectId]: [tuple, { ...other, slug: tuple.slug }] } })).toBe(false);
    expect(valid({ ...raw, tuples: { [projectId]: [tuple, { ...other, app_id: tuple.app_id }] } })).toBe(false);
    expect(valid({ ...raw, tuples: { [projectId]: [tuple, { ...other, app_version_id: tuple.app_version_id }] } })).toBe(false);
    expect(valid({ ...raw, tuples: { [projectId]: [tuple], otherprojectref02: [tuple] } })).toBe(true);
    const many = (count: number) => Array.from({ length: count }, (_, index) => {
      const suffix = index.toString(16).padStart(12, "0");
      return {
        ...tuple,
        slug: `vector${index}`,
        app_id: `0b000000-0000-4000-8000-${suffix}`,
        app_version_id: `0c000000-0000-4000-8000-${suffix}`,
      };
    });
    expect(valid({ ...raw, tuples: { [projectId]: many(16) } })).toBe(true);
    expect(valid({ ...raw, tuples: { [projectId]: many(17) } })).toBe(false);
    const projects = (count: number) => Object.fromEntries(Array.from({ length: count }, (_, index) => [`project-${index}`, [tuple]]));
    expect(valid({ ...raw, tuples: projects(8) })).toBe(true);
    expect(valid({ ...raw, tuples: projects(9) })).toBe(false);
  });
});
