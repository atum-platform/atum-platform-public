// Shared helpers for the four S1 contract packs (2026-10-04): cloud-answering/1,
// device-service/1, agent-home/1 and workspace-transactions/1.
//
// Canonical JSON is THE platform function, packages/protocol/src/host-fs.ts `canonicalJson`
// (NFC, sorted keys, safe integers). Run with `node --experimental-strip-types`.

import { createHash, createPrivateKey, createPublicKey, sign, verify } from "node:crypto";
import { readFileSync } from "node:fs";

import { canonicalJson } from "../../../packages/protocol/src/host-fs.ts";

export { canonicalJson };

export const DEVICE_DOMAIN = "atum.device-service.v1\0";
export const ORIGIN_DOMAIN = "atum.origin.v1\0";

export const sha256 = (bytes) => createHash("sha256").update(bytes).digest();
export const sha256Hex = (bytes) => sha256(bytes).toString("hex");
export const b64u = (bytes) => Buffer.from(bytes).toString("base64url");
export const b64uSha256 = (bytes) => b64u(sha256(bytes));
export const utf8 = (text) => Buffer.from(text, "utf8");

/** `atum.device-service/1` signed bytes: utf8(DOMAIN + type + "\0") || utf8(canonicalJson(body)). */
export const deviceSignedBytes = (type, body) => utf8(`${DEVICE_DOMAIN}${type}\0${canonicalJson(body)}`);
/** helloHash, commandHash, approvalHash: b64u(sha256(signed bytes)). */
export const messageHash = (type, body) => b64uSha256(deviceSignedBytes(type, body));
/** `atum.cloud-answering/1` origin assertion signed bytes (the assertion without `sig`). */
export const originSignedBytes = (assertion) => {
  const { sig: _sig, ...rest } = assertion;
  return utf8(`${ORIGIN_DOMAIN}${canonicalJson(rest)}`);
};
export const assertionHash = (assertion) => b64uSha256(originSignedBytes(assertion));
/** Request digest v2: the whole content minus the top-level "io.atum.origin" key. */
export const digestInput = (content) => {
  const { "io.atum.origin": _origin, ...rest } = content;
  return canonicalJson(rest);
};
export const requestDigestV2 = (content) => b64uSha256(utf8(digestInput(content)));
export const requestHashV2 = (content) => sha256Hex(utf8(digestInput(content)));
export const argsHash = (args) => b64uSha256(utf8(canonicalJson(args)));
export const leaseTokenHash = (token) => b64uSha256(utf8(token));

// ------------------------------------------------------------------ test keys

// Only the public halves are committed (test-public-keys.json). Every signature the packs use is
// kept in signature-cache.json, so `author-packs.mjs --check` rebuilds the packs byte for byte
// with no private key. Authoring a NEW signature needs the private test keys, read from the file
// named by S1_TEST_PRIVATE_KEYS (never committed).
const publicFile = JSON.parse(readFileSync(new URL("./test-public-keys.json", import.meta.url), "utf8"));
export const KEYS = publicFile.keys;

let privateKeys;
function privateKey(name) {
  if (!privateKeys) {
    const file = process.env.S1_TEST_PRIVATE_KEYS;
    if (!file) throw new Error(`a new signature by ${name} needs S1_TEST_PRIVATE_KEYS (the packs are frozen; see README)`);
    privateKeys = JSON.parse(readFileSync(file, "utf8")).keys;
  }
  const entry = privateKeys[name];
  if (!entry) throw new Error(`unknown test key ${name}`);
  return createPrivateKey({ key: entry.jwk, format: "jwk" });
}
export function publicKey(name) {
  const entry = KEYS[name];
  if (!entry) throw new Error(`unknown test key ${name}`);
  return createPublicKey({ key: Buffer.from(entry.publicKey, "base64url"), format: "der", type: "spki" });
}
export const spkiB64u = (name) => {
  if (!KEYS[name]) throw new Error(`unknown test key ${name}`);
  return KEYS[name].publicKey;
};
/** A key ID: b64u(sha256(SPKI DER)), 43 characters. */
export const kid = (name) => b64uSha256(Buffer.from(spkiB64u(name), "base64url"));
export const kidOfSpki = (spkiB64) => b64uSha256(Buffer.from(spkiB64, "base64url"));

const cachePath = new URL("./signature-cache.json", import.meta.url);
let cache;
try { cache = JSON.parse(readFileSync(cachePath, "utf8")); } catch { cache = {}; }
export const signatureCache = () => cache;
export const cacheState = { dirty: false };

const verifyWith = (name, bytes, signature) => (KEYS[name].alg === "Ed25519"
  ? verify(null, bytes, publicKey(name), signature)
  : verify("sha256", bytes, { key: publicKey(name), dsaEncoding: "ieee-p1363" }, signature));

export function signWith(name, bytes) {
  const slot = `${name}:${sha256Hex(bytes)}`;
  if (cache[slot]) {
    if (!verifyWith(name, bytes, Buffer.from(cache[slot], "base64url"))) throw new Error(`cached signature ${slot} does not verify`);
    return cache[slot];
  }
  const signature = KEYS[name].alg === "Ed25519"
    ? sign(null, bytes, privateKey(name))
    : sign("sha256", bytes, { key: privateKey(name), dsaEncoding: "ieee-p1363" });
  cache[slot] = b64u(signature);
  cacheState.dirty = true;
  return cache[slot];
}

/** An `atum.device-service/1` envelope. */
export function envelope(type, body, signer) {
  return { v: 1, type, body, kid: kid(signer), sig: signWith(signer, deviceSignedBytes(type, body)) };
}

/** A damaged signature that still has the right shape (the last character changes). */
export function damage(signature) {
  const bytes = Buffer.from(signature, "base64url");
  bytes[bytes.length - 1] ^= 0x01;
  return b64u(bytes);
}

// ------------------------------------------------------------------ schema helpers

export const ref = (name) => ({ ref: name });
export const obj = (required, optional, additional) => ({
  type: "object",
  required,
  ...(optional ? { optional } : {}),
  ...(additional ? { additional: true } : {}),
});
export const arr = (items, { min, max, unique } = {}) => ({
  type: "array",
  items,
  ...(min !== undefined ? { min } : {}),
  ...(max !== undefined ? { max } : {}),
  ...(unique ? { unique: true } : {}),
});
export const tuple = (...items) => ({ type: "array", prefixItems: items, min: items.length, max: items.length });
export const int = (min, max) => ({ type: "integer", ...(min !== undefined ? { min } : {}), ...(max !== undefined ? { max } : {}) });
export const str = (min, max, pattern) => ({
  type: "string",
  ...(min !== undefined ? { min } : {}),
  ...(max !== undefined ? { max } : {}),
  ...(pattern ? { pattern } : {}),
});
export const oneOf = (...options) => ({ anyOf: options });
export const enumOf = (values) => ({ enum: values });
export const constant = (value) => ({ const: value });
export const bool = { type: "boolean" };
export const nul = { type: "null" };
export const nullable = (schema) => ({ anyOf: [schema, nul] });

/** Types every S1 pack shares, with the same patterns as `atum.cloud-execution/1`. */
export const COMMON_TYPES = {
  uuid: str(undefined, undefined, "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
  timestamp_ms: int(0, 9007199254740991),
  sha256_hex: str(undefined, undefined, "[0-9a-f]{64}"),
  b64u_sha256: str(undefined, undefined, "[A-Za-z0-9_-]{43}"),
  room_id: str(2, 1024, "![!-~]+"),
  event_id: str(2, 1024, "[$][!-~]+"),
  user_id: str(4, 1024, "@[!-9;-~]+:[!-~]+"),
  device_id: str(1, 255, "[!-~]+"),
  json_value: oneOf(
    { type: "object", additional: true },
    { type: "array", items: { ref: "json_value" } },
    { type: "string" },
    { type: "integer" },
    { type: "boolean" },
    { type: "null" },
  ),
};

// ------------------------------------------------------------------ the pin (spec/_tools/README.md)

export function packDigest(files) {
  // files: [[path, Buffer]] already sorted by path bytes.
  const digest = createHash("sha256");
  for (const [file, body] of files) {
    const encoded = Buffer.from(file, "utf8");
    const pathLength = Buffer.alloc(4);
    pathLength.writeUInt32BE(encoded.length);
    const bodyLength = Buffer.alloc(8);
    bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(pathLength).update(encoded).update(bodyLength).update(body);
  }
  return digest.digest("hex");
}

export const json = (value) => `${JSON.stringify(value, null, 2)}\n`;
