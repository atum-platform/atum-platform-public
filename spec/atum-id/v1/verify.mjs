#!/usr/bin/env node
// Standard-library verifier for the atum.id/1 pack. It needs no install.
//
//   node spec/atum-id/v1/verify.mjs              check pins, contract, vectors
//   node spec/atum-id/v1/verify.mjs --rederive   rewrite every derived field of vectors.json
//   node spec/atum-id/v1/verify.mjs --pin        rewrite PINNED-SHA256
//
// Every signature in vectors.json is deterministic ECDSA (RFC 6979) over P-256,
// made by the BigInt code below from the TEST_ONLY_SYNTHETIC seeds, and then
// verified a second time by node:crypto. The reference functions here are the
// decision rules of contract.json; each vector must agree with them.

import { createHash, createHmac, createPublicKey, verify as cryptoVerify } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO = join(HERE, "..", "..", "..");
const LABEL = "TEST_ONLY_SYNTHETIC";

class Failure extends Error {}
const fail = (message) => { throw new Failure(message); };
const need = (condition, message) => { if (!condition) fail(message); };

// ---------------------------------------------------------------- bytes

const sha256 = (data) => createHash("sha256").update(data).digest();
const sha256Hex = (text) => createHash("sha256").update(text, "utf8").digest("hex");
const b64u = (data) => Buffer.from(data).toString("base64url");
const B64U = /^[A-Za-z0-9_-]*$/;
const fromB64u = (text) => Buffer.from(text, "base64url");
const isObject = (value) => value !== null && typeof value === "object" && !Array.isArray(value);
const has = (object, key) => Object.prototype.hasOwnProperty.call(object, key);

function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (isObject(value)) return `{${Object.keys(value).sort().map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(",")}}`;
  return JSON.stringify(value);
}
const same = (left, right) => canonical(left) === canonical(right);

// Strict JSON: no duplicate member, no trailing data. `integersOnly` is the pack rule.
function parseStrict(text, name, integersOnly) {
  let index = 0;
  const bad = (what) => fail(`${name}: ${what} at ${index}`);
  const space = () => { while (index < text.length && " \t\n\r".includes(text[index])) index += 1; };
  const literal = (word) => { if (text.slice(index, index + word.length) !== word) bad("invalid JSON"); index += word.length; };
  const string = () => {
    literal('"');
    let out = "";
    for (;;) {
      if (index >= text.length) bad("unterminated string");
      const char = text[index];
      if (char === '"') { index += 1; return out; }
      if (char === "\\") {
        const next = text[index + 1];
        const simple = { '"': '"', "\\": "\\", "/": "/", b: "\b", f: "\f", n: "\n", r: "\r", t: "\t" };
        if (next in simple) { out += simple[next]; index += 2; continue; }
        const hex = text.slice(index + 2, index + 6);
        if (next !== "u" || !/^[0-9a-fA-F]{4}$/.test(hex)) bad("invalid escape");
        out += String.fromCharCode(parseInt(hex, 16));
        index += 6;
        continue;
      }
      if (char.charCodeAt(0) < 0x20) bad("control character");
      out += char;
      index += 1;
    }
  };
  const value = () => {
    space();
    const char = text[index];
    if (char === "{") {
      index += 1;
      const out = {};
      space();
      if (text[index] === "}") { index += 1; return out; }
      for (;;) {
        space();
        const key = string();
        if (has(out, key)) bad("duplicate member");
        space();
        literal(":");
        Object.defineProperty(out, key, { value: value(), enumerable: true, writable: true, configurable: true });
        space();
        if (text[index] === ",") { index += 1; continue; }
        literal("}");
        return out;
      }
    }
    if (char === "[") {
      index += 1;
      const out = [];
      space();
      if (text[index] === "]") { index += 1; return out; }
      for (;;) {
        out.push(value());
        space();
        if (text[index] === ",") { index += 1; continue; }
        literal("]");
        return out;
      }
    }
    if (char === '"') return string();
    if (char === "t") { literal("true"); return true; }
    if (char === "f") { literal("false"); return false; }
    if (char === "n") { literal("null"); return null; }
    const match = /^-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/.exec(text.slice(index));
    if (!match) bad("invalid JSON");
    if (integersOnly && (/[.eE]/.test(match[0]) || !Number.isSafeInteger(Number(match[0])))) bad("non-integer number");
    index += match[0].length;
    return Number(match[0]);
  };
  const result = value();
  space();
  if (index !== text.length) bad("trailing data");
  return result;
}

function loadPackJson(file) {
  const raw = readFileSync(join(HERE, file));
  need(!(raw[0] === 0xef && raw[1] === 0xbb && raw[2] === 0xbf), `${file}: byte order mark`);
  return parseStrict(new TextDecoder("utf-8", { fatal: true }).decode(raw), file, true);
}

// ---------------------------------------------------------------- P-256, RFC 6979

const P = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn;
const N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n;
const B = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn;
const G = [
  0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296n,
  0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5n,
];
const mod = (value, modulus) => ((value % modulus) + modulus) % modulus;
function inverse(value, modulus) {
  let [a, b, x, y] = [mod(value, modulus), modulus, 1n, 0n];
  while (b !== 0n) { const q = a / b; [a, b] = [b, a - q * b]; [x, y] = [y, x - q * y]; }
  return mod(x, modulus);
}
function add(left, right) {
  if (left === null) return right;
  if (right === null) return left;
  const [x1, y1] = left;
  const [x2, y2] = right;
  if (x1 === x2 && mod(y1 + y2, P) === 0n) return null;
  const slope = x1 === x2
    ? mod((3n * x1 * x1 - 3n) * inverse(2n * y1, P), P)
    : mod((y2 - y1) * inverse(x2 - x1, P), P);
  const x3 = mod(slope * slope - x1 - x2, P);
  return [x3, mod(slope * (x1 - x3) - y1, P)];
}
function multiply(scalar, point) {
  let result = null;
  let addend = point;
  for (let k = scalar; k > 0n; k >>= 1n) {
    if (k & 1n) result = add(result, addend);
    addend = add(addend, addend);
  }
  return result;
}
const toBytes = (value) => Buffer.from(value.toString(16).padStart(64, "0"), "hex");
const toInt = (bytes) => BigInt(`0x${Buffer.from(bytes).toString("hex")}`);
const hmac = (key, ...parts) => createHmac("sha256", key).update(Buffer.concat(parts)).digest();

function signEs256(d, message) {
  const h1 = sha256(Buffer.from(message, "utf8"));
  const e = toInt(h1);
  const x = toBytes(d);
  const h = toBytes(mod(e, N));
  let v = Buffer.alloc(32, 1);
  let k = Buffer.alloc(32, 0);
  k = hmac(k, v, Buffer.from([0]), x, h); v = hmac(k, v);
  k = hmac(k, v, Buffer.from([1]), x, h); v = hmac(k, v);
  for (;;) {
    v = hmac(k, v);
    const nonce = toInt(v);
    if (nonce >= 1n && nonce < N) {
      const r = mod(multiply(nonce, G)[0], N);
      const s = mod(inverse(nonce, N) * (e + r * d), N);
      if (r !== 0n && s !== 0n) return Buffer.concat([toBytes(r), toBytes(s)]);
    }
    k = hmac(k, v, Buffer.from([0])); v = hmac(k, v);
  }
}

function deriveKey(kid, seed) {
  const d = (toInt(sha256(Buffer.from(seed, "utf8"))) % (N - 1n)) + 1n;
  const [x, y] = multiply(d, G);
  need(mod(y * y - (x * x * x - 3n * x + B), P) === 0n, `${kid}: point is not on P-256`);
  const publicJwk = { kty: "EC", crv: "P-256", x: b64u(toBytes(x)), y: b64u(toBytes(y)), kid, alg: "ES256", use: "sig" };
  return { d, point: Buffer.concat([Buffer.from([4]), toBytes(x), toBytes(y)]), publicJwk, privateJwk: { kty: "EC", crv: "P-256", x: publicJwk.x, y: publicJwk.y, d: b64u(toBytes(d)) } };
}

function verifyEs256(jwk, message, signature) {
  if (signature.length !== 64) return false;
  try {
    const key = createPublicKey({ key: { kty: jwk.kty, crv: jwk.crv, x: jwk.x, y: jwk.y }, format: "jwk" });
    return cryptoVerify("sha256", Buffer.from(message, "utf8"), { key, dsaEncoding: "ieee-p1363" }, signature);
  } catch { return false; }
}

// RFC 6979 appendix A.2.5, P-256 with SHA-256, message "sample".
function selfTest() {
  const d = 0xc9afa9d845ba75166b5c215767b1d6934e50c3db36e89b127b8a622b120f6721n;
  const got = signEs256(d, "sample").toString("hex");
  const want = "efd48b2aacb6a8fd1140dd9cd45e81d69d2c877b56aaf991c34d0ea84eaf3716"
    + "f7cb1c942d657c41d436c7a1b6e29f65f3e900dbb9aff4064dc4ab2f843acda8";
  need(got === want, "RFC 6979 A.2.5 self-test failed");
}

// ---------------------------------------------------------------- schema language (spec/_tools/README.md subset)

function check(schema, value, path, types, out) {
  if (has(schema, "ref")) { need(has(types, schema.ref), `unknown type ${schema.ref}`); check(types[schema.ref], value, path, types, out); return; }
  if (has(schema, "anyOf")) {
    if (schema.anyOf.some((option) => { const trial = []; check(option, value, path, types, trial); return trial.length === 0; })) return;
    out.push(["variant", path]);
    return;
  }
  if (has(schema, "const")) { if (!same(value, schema.const)) out.push(["const", path]); return; }
  if (has(schema, "enum")) { if (typeof value !== "string" || !schema.enum.includes(value)) out.push(["enum", path]); return; }
  switch (schema.type) {
    case "string": {
      if (typeof value !== "string") { out.push(["type", path]); return; }
      const size = [...value].length;
      if (size < (schema.min ?? 0) || (has(schema, "max") && size > schema.max)) out.push(["bound", path]);
      if (has(schema, "pattern") && !new RegExp(`^(?:${schema.pattern})$`, "u").test(value)) out.push(["pattern", path]);
      return;
    }
    case "integer":
      if (typeof value !== "number" || !Number.isSafeInteger(value)) { out.push(["type", path]); return; }
      if ((has(schema, "min") && value < schema.min) || (has(schema, "max") && value > schema.max)) out.push(["bound", path]);
      return;
    case "boolean": if (typeof value !== "boolean") out.push(["type", path]); return;
    case "object": {
      if (!isObject(value)) { out.push(["type", path]); return; }
      const required = schema.required ?? {};
      const optional = schema.optional ?? {};
      for (const [key, child] of Object.entries(required)) {
        if (!has(value, key)) out.push(["missing", `${path}.${key}`]);
        else check(child, value[key], `${path}.${key}`, types, out);
      }
      for (const [key, child] of Object.entries(optional)) if (has(value, key)) check(child, value[key], `${path}.${key}`, types, out);
      for (const key of Object.keys(value)) {
        if (!has(required, key) && !has(optional, key) && !schema.additional) out.push(["unknown_field", `${path}.${key}`]);
      }
      return;
    }
    case "array":
      if (!Array.isArray(value)) { out.push(["type", path]); return; }
      if (value.length < (schema.min ?? 0) || (has(schema, "max") && value.length > schema.max)) out.push(["bound", path]);
      if (schema.unique && new Set(value.map(canonical)).size !== value.length) out.push(["unique", path]);
      value.forEach((item, index) => check(schema.items, item, `${path}[${index}]`, types, out));
      return;
    default: fail(`unknown schema type ${schema.type} at ${path}`);
  }
}
const violations = (schema, value, types) => { const out = []; check(schema, value, "$", types, out); return out; };
const matches = (schema, value, types) => violations(schema, value, types).length === 0;

// ---------------------------------------------------------------- reference rules of contract.json

// application/x-www-form-urlencoded, strict: null when the text is not valid.
function parseForm(raw) {
  if (raw === "") return [];
  const pairs = [];
  for (const part of raw.split("&")) {
    const cut = part.indexOf("=");
    if (part === "" || cut < 1) return null;
    try {
      pairs.push([part.slice(0, cut), part.slice(cut + 1)].map((text) => {
        if (/%(?![0-9A-Fa-f]{2})/.test(text)) throw new Error("escape");
        return new TextDecoder("utf-8", { fatal: true }).decode(Buffer.from(
          text.replace(/\+/g, " ").replace(/%([0-9A-Fa-f]{2})|([^%]+)/g, (_, hex, plain) =>
            hex ? String.fromCharCode(parseInt(hex, 16)) : [...Buffer.from(plain, "utf8")].map((byte) => String.fromCharCode(byte)).join("")),
          "latin1"));
      }));
    } catch { return null; }
  }
  return pairs;
}

function linkCompleteCanonical({ url, access_token: token, claim_id: claimId, claim_token: claimToken }) {
  return ["atum.id/1 link.complete", "POST", url, sha256Hex(token), claimId, sha256Hex(claimToken)].map((line) => `${line}\n`).join("");
}
function linkStatusCanonical({ url, claim_id: claimId, link_attempt: attempt }) {
  return ["atum.id/1 link.status", "POST", url, claimId, sha256Hex(attempt)].map((line) => `${line}\n`).join("");
}
const DIGEST_VARIANTS = {
  canonical: (text) => text,
  crlf: (text) => text.replace(/\n/g, "\r\n"),
  no_final_lf: (text) => text.slice(0, -1),
  no_domain_line: (text) => text.slice(text.indexOf("\n") + 1),
  lowercase_method: (text) => text.replace("\nPOST\n", "\npost\n"),
  uppercase_hex: (text) => text.replace(/[0-9a-f]{64}/g, (hex) => hex.toUpperCase()),
  url_without_path: (text) => text.replace(/(\nhttps:\/\/[^/\n]+\/)[^\n]*/, "$1"),
  raw_secrets: null,
};

function metadataCanonical(metadata) {
  const sorted = { ...metadata, jwks: { keys: [...metadata.jwks.keys].sort((a, b) => (a.kid < b.kid ? -1 : a.kid > b.kid ? 1 : 0)) } };
  return canonical(sorted);
}

function splitJwt(jwt, limit) {
  const parts = jwt.split(".");
  if (Buffer.byteLength(jwt, "utf8") > limit || parts.length !== 3 || !parts.every((part) => B64U.test(part))
    || parts[0] === "" || parts[1] === "") return null;
  return parts;
}
function strictObject(segment) {
  try {
    const value = parseStrict(new TextDecoder("utf-8", { fatal: true }).decode(fromB64u(segment)), "jwt", false);
    return isObject(value) ? value : null;
  } catch { return null; }
}
const integer = (value) => typeof value === "number" && Number.isSafeInteger(value) && value > 0;

function validateIdToken(jwt, context, contract) {
  const { parameters: limits, types, cryptography, id_token: rules } = contract;
  const skew = limits.clock_skew_seconds_max;
  const parts = splitJwt(jwt, limits.jwt_bytes_max);
  if (!parts) return "malformed_jwt";
  const header = strictObject(parts[0]);
  if (!header || Object.keys(header).some((key) => !cryptography.jwt_header_allowlist.includes(key))
    || has(header, "typ")) return "header_invalid";
  if (header.alg !== "ES256") return "alg_not_allowed";
  const candidates = context.jwks.filter((key) => typeof header.kid === "string" && key.kid === header.kid);
  if (candidates.length !== 1) return "unknown_kid";
  if (!matches({ ref: "public_jwk" }, candidates[0], types)) return "key_policy";
  if (!verifyEs256(candidates[0], `${parts[0]}.${parts[1]}`, fromB64u(parts[2]))) return "bad_signature";
  const claims = strictObject(parts[1]);
  if (!claims) return "payload_invalid";
  if (Object.keys(claims).some((key) => !rules.claim_allowlist.includes(key))) return "claim_not_allowed";
  const required = ["iss", "aud", "sub", "iat", "exp", "nonce", "atum_installation_id", "atum_link_state", "atum_link_epoch"];
  if (required.some((key) => !has(claims, key))) return "claim_missing";
  if (claims.iss !== context.issuer) return "iss_mismatch";
  if (typeof claims.aud !== "string" || claims.aud !== context.client_id) return "aud_mismatch";
  if (typeof claims.sub !== "string" || !new RegExp(rules.sub_regex).test(claims.sub)) return "sub_malformed";
  if (!integer(claims.iat) || !integer(claims.exp)) return "time_malformed";
  if (claims.exp <= claims.iat || claims.exp - claims.iat > limits.id_token_lifetime_seconds_max) return "lifetime_exceeded";
  if (claims.exp <= context.now - skew) return "expired";
  if (claims.iat > context.now + skew) return "iat_in_future";
  if (claims.nonce !== context.nonce) return "nonce_mismatch";
  if (!matches({ ref: "uuid" }, claims.atum_installation_id, types)) return "installation_malformed";
  if (!matches({ ref: "link_state" }, claims.atum_link_state, types)) return "link_state_invalid";
  const never = claims.atum_link_state === "never_linked";
  const epoch = claims.atum_link_epoch;
  if (typeof epoch !== "number" || !Number.isSafeInteger(epoch)
    || (never ? epoch !== 0 : epoch < 1 || epoch > limits.link_epoch_max)) return "link_epoch_invalid";
  if (never !== has(claims, "atum_link_attempt")
    || (never && !matches({ ref: "b64u43" }, claims.atum_link_attempt, types))) return "link_attempt_invalid";
  need(matches(rules.payload, claims, types), "reference validator accepted a payload the schema refuses");
  return null;
}

function validateAssertion(jwt, kind, context, contract) {
  const { parameters: limits, types, cryptography, client_assertions: rules } = contract;
  const skew = limits.assertion_future_skew_seconds_max;
  const rule = rules[kind];
  const parts = splitJwt(jwt, limits.jwt_bytes_max);
  if (!parts) return "malformed_jwt";
  const header = strictObject(parts[0]);
  if (!header || Object.keys(header).some((key) => !cryptography.jwt_header_allowlist.includes(key))) return "header_invalid";
  if (header.alg !== "ES256") return "alg_not_allowed";
  if (kind === "token" ? has(header, "typ") && header.typ !== "JWT" : header.typ !== rule.typ) return "typ_mismatch";
  const candidates = context.client_keys.filter((key) => typeof header.kid === "string" && key.kid === header.kid);
  if (candidates.length !== 1) return "unknown_kid";
  if (!verifyEs256(candidates[0], `${parts[0]}.${parts[1]}`, fromB64u(parts[2]))) return "bad_signature";
  const claims = strictObject(parts[1]);
  if (!claims) return "payload_invalid";
  if (Object.keys(claims).some((key) => !rule.claim_allowlist.includes(key))) return "claim_not_allowed";
  const required = ["iss", "sub", "aud", "iat", "exp", "jti", ...(kind === "token" ? [] : ["atum_request_digest"])];
  if (required.some((key) => !has(claims, key))) return "claim_missing";
  if (claims.iss !== context.client_id) return "iss_mismatch";
  if (claims.sub !== context.client_id) return "sub_mismatch";
  if (typeof claims.aud !== "string" || claims.aud !== context.audience) return "aud_mismatch";
  if (!integer(claims.iat) || !integer(claims.exp) || (has(claims, "nbf") && !integer(claims.nbf))) return "time_malformed";
  if (claims.exp <= claims.iat || claims.exp - claims.iat > limits.client_assertion_lifetime_seconds_max) return "lifetime_exceeded";
  if (claims.exp <= context.now) return "expired";
  if (claims.iat > context.now + skew || (has(claims, "nbf") && claims.nbf > context.now)) return "iat_in_future";
  if (!matches({ ref: "jti" }, claims.jti, types)) return "jti_invalid";
  if (context.seen_jti.includes(claims.jti)) return "jti_replayed";
  if (kind !== "token" && claims.atum_request_digest !== context.expected_digest) return "digest_mismatch";
  return null;
}

function classifyAuthorization(request, environment, contract) {
  const { parameters: limits, types, authorization_request: rules } = contract;
  const render = (status, error) => ({ disposition: "render", status, error, redirect: null });
  if (request.method !== "GET") return render(405, "invalid_request");
  const pairs = Buffer.byteLength(request.query, "utf8") <= limits.authorization_query_bytes_max ? parseForm(request.query) : null;
  if (!pairs) return render(400, "invalid_request");
  const names = pairs.map(([name]) => name);
  if (new Set(names).size !== names.length) return render(400, "invalid_request");
  const query = Object.fromEntries(pairs);
  const client = has(query, "client_id") && matches({ ref: "client_id" }, query.client_id, types) ? environment.clients[query.client_id] : undefined;
  if (!client || !["cohort", "live"].includes(client.status)) return render(400, "invalid_client");
  if (query.redirect_uri !== client.metadata.redirect_uris[0]) return render(400, "invalid_redirect_uri");
  if (query.response_type !== "code") return render(400, "unsupported_response_type");
  if (has(query, "response_mode") && query.response_mode !== "query") return render(400, "invalid_request");
  const stateOk = has(query, "state") && matches({ ref: "state_value" }, query.state, types);
  const redirect = (error) => ({
    disposition: "redirect", status: 303, error,
    redirect: { uri: client.metadata.redirect_uris[0], params: { error, ...(stateOk ? { state: query.state } : {}), iss: environment.issuer } },
  });
  for (const [name, error] of Object.entries(rules.parameters.named_refusals)) if (has(query, name)) return redirect(error);
  const allowed = [...Object.keys(rules.parameters.required), ...Object.keys(rules.parameters.optional)];
  if (names.some((name) => !allowed.includes(name))) return redirect("invalid_request");
  if (!stateOk) return redirect("invalid_request");
  if (query.scope !== "openid") return redirect("invalid_scope");
  if (!has(query, "nonce") || !matches({ ref: "nonce_value" }, query.nonce, types)) return redirect("invalid_request");
  if (query.code_challenge_method !== "S256") return redirect("invalid_request");
  if (!has(query, "code_challenge") || !matches({ ref: "code_challenge" }, query.code_challenge, types)) return redirect("invalid_request");
  return { disposition: "continue", status: 303, error: null, redirect: null };
}

function classifyCallback(request, context, environment, contract) {
  const reject = (reason, spent) => ({ outcome: "reject", reason, state_spent: spent });
  const headers = Object.fromEntries(Object.entries(request.headers ?? {}).map(([name, value]) => [name.toLowerCase(), value]));
  if (request.method !== "GET") return reject("method_not_get", false);
  if ((has(headers, "sec-fetch-mode") && headers["sec-fetch-mode"] !== "navigate")
    || (has(headers, "sec-fetch-dest") && headers["sec-fetch-dest"] !== "document")
    || ["sec-purpose", "purpose"].some((name) => has(headers, name) && /prefetch|prerender/.test(headers[name]))) return reject("not_navigation", false);
  const pairs = parseForm(request.query);
  const names = pairs ? pairs.map(([name]) => name) : [];
  if (!pairs || new Set(names).size !== names.length) return reject("duplicate_parameter", false);
  const query = Object.fromEntries(pairs);
  if (!has(query, "state") || !matches({ ref: "state_value" }, query.state, contract.types)) return reject("missing_state", false);
  if (context.binding === "missing" || context.binding === "duplicate") return reject("binding_missing", false);
  if (context.transaction === "unknown") return reject("state_unknown", false);
  if (context.binding === "mismatch") return reject("binding_mismatch", false);
  if (context.transaction === "spent") return reject("state_spent", false);
  if (context.transaction === "expired") return reject("state_expired", false);
  if (names.some((name) => !["code", "state", "iss", "error", "error_description"].includes(name))) return reject("unknown_parameter", true);
  if (has(query, "code") === has(query, "error")) return reject("mixed_code_and_error", true);
  if (!has(query, "iss")) return reject("missing_iss", true);
  if (query.iss !== environment.issuer) return reject("iss_mismatch", true);
  if (has(query, "error")) return reject("authorization_error", true);
  if (!matches({ ref: "authorization_code" }, query.code, contract.types)) return reject("invalid_code", true);
  return { outcome: "exchange", reason: null, state_spent: true };
}

function compareDiscovery(document, environment, contract) {
  const { required, optional_pinned: optional, endpoint_paths: paths } = contract.discovery;
  const expected = { ...required, issuer: environment.issuer };
  for (const [key, path] of Object.entries(paths)) expected[key] = environment.issuer + path;
  const equal = (left, right) => (Array.isArray(right)
    ? Array.isArray(left) && new Set(left).size === left.length && same([...left].sort(), [...right].sort()) : same(left, right));
  const reasons = [];
  for (const key of Object.keys(expected)) {
    if (!has(document, key)) reasons.push(`missing_key:${key}`);
    else if (!equal(document[key], expected[key])) reasons.push(`value_mismatch:${key}`);
  }
  for (const key of Object.keys(document)) {
    if (has(expected, key)) continue;
    if (!has(optional, key)) reasons.push(`forbidden_key:${key}`);
    else if (!equal(document[key], optional[key])) reasons.push(`value_mismatch:${key}`);
  }
  return reasons.sort();
}

// ---------------------------------------------------------------- token construction

function buildJwt(token, keys) {
  const headerText = token.header_raw ?? JSON.stringify(token.header);
  const payloadText = token.payload_raw ?? JSON.stringify(token.payload);
  const signedText = has(token, "signed_over") ? JSON.stringify(token.signed_over) : payloadText;
  const signingInput = `${b64u(headerText)}.${b64u(signedText)}`;
  need(has(keys, token.signed_by), `unknown key ${token.signed_by}`);
  let signature;
  if (token.mode === "es256") signature = signEs256(keys[token.signed_by].d, signingInput);
  else if (token.mode === "none") signature = Buffer.alloc(0);
  else if (token.mode === "hs256_public_key") signature = hmac(keys[token.signed_by].point, Buffer.from(signingInput, "utf8"));
  else fail(`unknown token mode ${token.mode}`);
  const parts = [b64u(headerText), b64u(payloadText), b64u(signature)];
  switch (token.postprocess ?? "none") {
    case "none": break;
    case "pad_payload": parts[1] += "="; break;
    case "drop_signature": parts.length = 2; break;
    case "flip_signature": { const flipped = Buffer.from(signature); flipped[0] ^= 1; parts[2] = b64u(flipped); break; }
    default: fail(`unknown postprocess ${token.postprocess}`);
  }
  return parts.join(".");
}

// ---------------------------------------------------------------- the checks

const args = new Set(process.argv.slice(2));
const REDERIVE = args.has("--rederive");
const PIN = args.has("--pin");
const counts = {};
const tally = (kind) => { counts[kind] = (counts[kind] ?? 0) + 1; };

function pinText(files) {
  return files.map((file) => `${createHash("sha256").update(readFileSync(join(HERE, file))).digest("hex")}  ${file}\n`).join("");
}

function walk(value, visit, path = "$") {
  visit(value, path);
  if (Array.isArray(value)) value.forEach((child, index) => walk(child, visit, `${path}[${index}]`));
  else if (isObject(value)) for (const [key, child] of Object.entries(value)) walk(child, visit, `${path}.${key}`);
}
const lookup = (root, dotted) => dotted.split(".").reduce((current, key) => (isObject(current) && has(current, key) ? current[key] : undefined), root);

function checkContract(contract, readme) {
  need(contract.contract_id === "atum.id" && contract.profile === "atum.id/1" && contract.version === 1, "contract identity");
  need(contract.status === "FROZEN_G1" && readme.includes(contract.status), "G1 status");
  const { proof, resolutions, open_items: openItems } = contract.g1;
  need(openItems.length === 0 && resolutions.length === 11 &&
    resolutions.every(({ id, resolution }, i) => id === "G1-" + String(i + 1).padStart(2, "0")
      && resolution && readme.includes(id)), "G1 resolutions");
  need(proof.provider_version === "9.16.4" && proof.openid_client === "6.8.8" &&
    proof.conformance.passed >= 39 && proof.conformance.failed === 0 && proof.conformance.skipped === 0 &&
    proof.browser.passed >= 1 && proof.browser.failed === 0 && proof.browser.skipped === 0, "G1 proof");
  need(contract.client_assertions.token.aud === "<issuer>token", "token assertion audience");
  need(same(contract.pack_files, [...contract.pack_files].sort()) && contract.pack_files.every((file) => existsSync(join(HERE, file))), "pack_files");
  for (const related of contract.related_contracts) {
    const path = join(REPO, related.path);
    need(existsSync(path), `related contract file missing: ${related.path}`);
    need(createHash("sha256").update(readFileSync(path)).digest("hex") === related.sha256, `related contract changed: ${related.path}`);
  }
  const { types } = contract;
  walk(contract, (node, path) => {
    if (!isObject(node)) return;
    if (has(node, "pattern")) { need(!/[\\.]|\\[dws]/.test(node.pattern.replace(/\[[^\]]*\]/g, "")), `${path}: pattern uses a shorthand class`); new RegExp(`^(?:${node.pattern})$`, "u"); }
    if (Object.keys(node).length === 1 && typeof node.ref === "string") {
      need(node.ref.includes(".") ? lookup(contract, node.ref) !== undefined : has(types, node.ref), `${path}: unresolved ref ${node.ref}`);
    }
  });
  const production = contract.environments.production;
  const { discovery, id_token: idToken, cryptography, error_matrix: matrix, sql } = contract;
  need(discovery.required.issuer === production.issuer, "discovery issuer");
  for (const [key, path] of Object.entries(discovery.endpoint_paths)) need(discovery.required[key] === production.issuer + path, `discovery ${key}`);
  need(same([...discovery.optional_pinned.claims_supported].sort(), [...idToken.claim_allowlist].sort()), "claims_supported differs from the ID token allowlist");
  need(!discovery.forbidden_key_examples.some((key) => has(discovery.required, key) || has(discovery.optional_pinned, key)), "a forbidden discovery key is pinned");
  need(!idToken.forbidden_claim_examples.some((claim) => idToken.claim_allowlist.includes(claim)), "a forbidden claim is allowed");
  need(!cryptography.jwt_header_forbidden_examples.some((name) => cryptography.jwt_header_allowlist.includes(name)), "a forbidden header is allowed");
  const schemaClaims = new Set(idToken.payload.anyOf.flatMap((variant) => [...Object.keys(variant.required), ...Object.keys(variant.optional ?? {})]));
  need(same([...schemaClaims].sort(), [...idToken.claim_allowlist].sort()), "ID token schema claims differ from the allowlist");
  need(new RegExp(idToken.sub_regex).source === `^${types.pairwise_subject.pattern}$`, "sub_regex differs from pairwise_subject");
  for (const order of [idToken.verification_order, contract.client_assertions.verification_order]) {
    need(new Set(order.map((step) => step.reason)).size === order.length, "verification_order reasons are not unique");
  }
  const inMatrix = (endpoint, status, error) => has(matrix[endpoint].codes, error) && matrix[endpoint].codes[error].includes(status);
  for (const step of contract.authorization_request.evaluation_order) {
    const { disposition, status, error } = step.on_failure;
    if (disposition === "render") need(inMatrix("authorization_render", status, error), `${step.step}: not in authorization_render`);
    else if (!error.startsWith("per ")) need(matrix.authorization_redirect.codes.includes(error), `${step.step}: not in authorization_redirect`);
  }
  for (const error of Object.values(contract.authorization_request.parameters.named_refusals)) need(matrix.authorization_redirect.codes.includes(error), `named refusal ${error}`);
  for (const outcome of contract.authorization_request.interaction_outcomes) need(matrix.authorization_redirect.codes.includes(outcome.error), `interaction outcome ${outcome.error}`);
  for (const entry of contract.token_endpoint.errors) need(inMatrix("token", entry.status, entry.error), `token error ${entry.error}`);
  for (const step of contract.token_endpoint.evaluation_order) need(inMatrix("token", step.status, step.error), `${step.step}: not in token matrix`);
  for (const endpoint of ["link_complete", "link_status"]) {
    for (const entry of contract[endpoint].errors) need(same(entry.status, matrix[endpoint].codes[entry.error]), `${endpoint} error ${entry.error}`);
    need(same(contract[endpoint].errors.map((entry) => entry.error).sort(), Object.keys(matrix[endpoint].codes).sort()), `${endpoint} error list`);
  }
  need(same(contract.link_complete.error_body.required.error.enum, contract.link_complete.errors.map((entry) => entry.error)), "link_complete error_body enum");
  for (const step of contract.link_complete.evaluation_order) {
    if (typeof step.status === "number") need(inMatrix("link_complete", step.status, step.error), `${step.step}: not in link_complete matrix`);
  }
  need(inMatrix("link_complete", contract.client_assertions.http.status, contract.client_assertions.http.error)
    && inMatrix("token", contract.client_assertions.http.status, contract.client_assertions.http.error), "client assertion http response");
  need(same(contract.rp_callback.evaluation_order.map((step) => step.reason).filter(Boolean), matrix.rp_callback.reasons), "rp_callback reasons differ from the matrix");
  const reasons = new Set(sql.refusal_mapping.map((entry) => entry.reason));
  const used = new Set();
  for (const fn of sql.functions) {
    const rebuilt = `${sql.schema}.${fn.name}(${fn.arguments.map((arg) => `${arg.name} ${arg.sql_type}`).join(", ")}) returns jsonb`;
    need(fn.signature === rebuilt, `${fn.name}: signature differs from its arguments`);
    need(fn.name.startsWith("atum_id_") && fn.arguments.every((arg) => arg.nullable === false), `${fn.name}: naming or nullability`);
    for (const reason of fn.refusals) { need(reasons.has(reason), `${fn.name}: unmapped refusal ${reason}`); used.add(reason); }
  }
  need(same(sql.functions.map((fn) => fn.name), ["atum_id_client_states", "atum_id_begin", "atum_id_authorize", "atum_id_bind_token", "atum_id_complete_link", "atum_id_claim_status", "atum_id_revoke_grant"]), "the seven fixed functions");
  for (const entry of sql.refusal_mapping) {
    need(used.has(entry.reason) || entry.reason.startsWith("atum_id_"), `refusal ${entry.reason} is used by no function`);
    for (const endpoint of ["token", "link_complete", "link_status"]) {
      if (has(entry, endpoint)) need(inMatrix(endpoint, entry[endpoint][0], entry[endpoint][1]), `refusal ${entry.reason}: ${endpoint} response not in matrix`);
    }
    if (has(entry, "authorization")) {
      const [error, how] = entry.authorization.split(", ");
      if (how === "redirect") need(matrix.authorization_redirect.codes.includes(error), `refusal ${entry.reason}: authorization redirect`);
      else need(inMatrix("authorization_render", Number(how.replace("rendered ", "")), error), `refusal ${entry.reason}: authorization render`);
    }
  }
  need(same(contract.state_matrix.map((row) => row.state), ["never_linked", "linked", "unlinked", "disabled", "dark", "cohort_denied", "outage", "pending_delivery", "conflict"]), "state matrix states");
  need(contract.state_matrix.filter((row) => row.completion_authority).map((row) => row.state).join() === "never_linked", "only never_linked carries completion authority");
}

function checkVectors(contract, vectors) {
  const { types } = contract;
  const { fixtures } = vectors;
  need(vectors.contract_id === contract.contract_id && vectors.version === contract.version && vectors.status === contract.status, "vectors identity differs from the contract");
  need(vectors.label === LABEL, "vectors label");
  need(same(fixtures.environment, contract.environments.fixture), "fixture environment differs from the contract");
  need(fixtures.clock.clock_skew_seconds === contract.parameters.clock_skew_seconds_max, "fixture skew");
  need(new Date(fixtures.clock.now * 1000).toISOString() === fixtures.clock.now_iso, "fixture clock");

  const keys = {};
  for (const [kid, entry] of Object.entries(fixtures.keys)) {
    need(entry.label === LABEL && entry.seed.startsWith(`${LABEL} `), `${kid}: every key is labelled ${LABEL}`);
    const derived = deriveKey(kid, entry.seed);
    keys[kid] = derived;
    if (REDERIVE) { entry.private_jwk = derived.privateJwk; entry.public_jwk = derived.publicJwk; }
    need(same(entry.private_jwk, derived.privateJwk) && same(entry.public_jwk, derived.publicJwk), `${kid}: JWK differs from its seed`);
    need(matches({ ref: "public_jwk" }, entry.public_jwk, types), `${kid}: public JWK shape`);
    need(verifyEs256(entry.public_jwk, "atum.id/1", signEs256(derived.d, "atum.id/1")), `${kid}: node:crypto refuses the derived key`);
  }
  const jwksSets = {};
  for (const [name, kids] of Object.entries(fixtures.jwks_sets)) {
    jwksSets[name] = kids.map((kid) => (typeof kid === "string" ? (need(has(keys, kid), `${name}: unknown key ${kid}`), fixtures.keys[kid].public_jwk) : kid));
  }
  for (const [clientId, client] of Object.entries(fixtures.clients)) {
    need(client.metadata.client_id === clientId && matches(contract.clients.metadata, client.metadata, types), `${clientId}: metadata shape`);
    need(matches({ ref: "client_status" }, client.status, types) && matches({ ref: "uuid" }, client.app_id, types), `${clientId}: status or app`);
    for (const key of client.metadata.jwks.keys) need(same(key, fixtures.keys[key.kid]?.public_jwk), `${clientId}: key ${key.kid} differs from fixtures`);
    const digest = sha256Hex(metadataCanonical(client.metadata));
    if (REDERIVE) client.metadata_sha256 = digest;
    need(client.metadata_sha256 === digest, `${clientId}: metadata_sha256`);
  }
  const values = fixtures.values;
  if (REDERIVE) values.code_challenge = b64u(sha256(Buffer.from(values.code_verifier, "ascii")));
  need(values.code_challenge === b64u(sha256(Buffer.from(values.code_verifier, "ascii"))), "code_challenge is not S256 of code_verifier");
  const environment = { issuer: fixtures.environment.issuer, clients: fixtures.clients };

  const ids = new Set();
  const covered = new Set();
  const canonicalDigests = {};
  const discoveryDocs = {};
  for (const vector of vectors.vectors) {
    const where = `vector ${vector.id}`;
    need(typeof vector.id === "string" && !ids.has(vector.id), `${where}: duplicate or missing id`);
    ids.add(vector.id);
    need(contract.vector_coverage.kinds.includes(vector.kind), `${where}: unknown kind ${vector.kind}`);
    need(typeof vector.title === "string" && Array.isArray(vector.covers), `${where}: title and covers`);
    for (const id of vector.covers) { need(contract.vector_coverage.required_ids.includes(id), `${where}: covers unknown ${id}`); covered.add(id); }
    tally(vector.kind);
    const expect = vector.expect;

    if (vector.kind === "request_digest") {
      const text = (vector.digest === "link_complete" ? linkCompleteCanonical : linkStatusCanonical)(vector.input);
      let bytes;
      if (vector.variant === "raw_secrets") {
        bytes = ["atum.id/1 link.complete", "POST", vector.input.url, vector.input.access_token, vector.input.claim_id, vector.input.claim_token].map((line) => `${line}\n`).join("");
      } else {
        need(typeof DIGEST_VARIANTS[vector.variant] === "function", `${where}: unknown variant`);
        bytes = DIGEST_VARIANTS[vector.variant](text);
      }
      const derived = { canonical_utf8: bytes, sha256: sha256Hex(bytes) };
      if (vector.variant === "canonical") {
        if (vector.digest === "link_complete") Object.assign(derived, { token_sha256: sha256Hex(vector.input.access_token), claim_token_sha256: sha256Hex(vector.input.claim_token) });
        else derived.link_attempt_sha256 = sha256Hex(vector.input.link_attempt);
        canonicalDigests[vector.id] = derived.sha256;
        need(expect.result === "match", `${where}: a canonical digest expects match`);
      } else {
        need(expect.result === "must_differ" && has(canonicalDigests, expect.from), `${where}: a wrong encoding names the canonical vector it must differ from`);
        need(derived.sha256 !== canonicalDigests[expect.from], `${where}: wrong encoding produced the canonical digest`);
      }
      if (REDERIVE) vector.derived = derived;
      need(same(vector.derived, derived), `${where}: derived digest`);
      continue;
    }
    if (vector.kind === "client_metadata_digest") {
      need(matches(contract.clients.metadata, vector.metadata, types), `${where}: metadata shape`);
      const text = metadataCanonical(vector.metadata);
      const derived = { canonical_json: text, sha256: sha256Hex(text) };
      if (REDERIVE) vector.derived = derived;
      need(same(vector.derived, derived), `${where}: derived digest`);
      continue;
    }
    if (vector.kind === "id_token" || vector.kind === "client_assertion") {
      const jwt = buildJwt(vector.token, keys);
      if (REDERIVE) vector.token.jwt = jwt;
      need(vector.token.jwt === jwt, `${where}: jwt differs from its inputs`);
      let reason;
      if (vector.kind === "id_token") {
        need(has(jwksSets, vector.context.jwks), `${where}: unknown jwks set`);
        reason = validateIdToken(jwt, { ...vector.context, issuer: environment.issuer, jwks: jwksSets[vector.context.jwks] }, contract);
      } else {
        const kind = vector.assertion_kind;
        const client = fixtures.clients[vector.context.client_id];
        const request = vector.context.request;
        let expectedDigest = null;
        if (kind === "link_complete") expectedDigest = sha256Hex(linkCompleteCanonical({ url: fixtures.environment.link_complete_url, ...request }));
        if (kind === "link_status") expectedDigest = sha256Hex(linkStatusCanonical({ url: fixtures.environment.link_status_url, ...request }));
        const audience = { token: environment.issuer + "token", link_complete: fixtures.environment.link_complete_url, link_status: fixtures.environment.link_status_url }[kind];
        need(audience !== undefined, `${where}: unknown assertion kind`);
        reason = validateAssertion(jwt, kind, {
          client_id: vector.context.client_id, client_keys: client ? client.metadata.jwks.keys : [],
          audience, now: vector.context.now, seen_jti: vector.context.seen_jti, expected_digest: expectedDigest,
        }, contract);
        const http = reason === null ? null : contract.client_assertions.http;
        need(reason === null ? !has(expect, "http") : same(expect.http, { status: http.status, error: http.error }), `${where}: http expectation`);
      }
      need(expect.result === (reason === null ? "accept" : "reject") && (expect.reason ?? null) === reason,
        `${where}: expects ${expect.result} ${expect.reason ?? ""}, reference says ${reason ?? "accept"}`);
      continue;
    }
    if (vector.kind === "authorization_request") {
      const got = classifyAuthorization(vector.request, environment, contract);
      need(same(got, expect), `${where}: reference says ${canonical(got)}`);
      continue;
    }
    if (vector.kind === "rp_callback") {
      const got = classifyCallback(vector.request, vector.context, environment, contract);
      need(same(got, expect), `${where}: reference says ${canonical(got)}`);
      continue;
    }
    if (vector.kind === "discovery") {
      let document = vector.document;
      if (!document) {
        need(has(discoveryDocs, vector.base), `${where}: unknown base`);
        document = { ...discoveryDocs[vector.base], ...(vector.patch.set ?? {}) };
        for (const key of vector.patch.remove ?? []) delete document[key];
      } else discoveryDocs[vector.id] = document;
      const reasons = compareDiscovery(document, environment, contract);
      need(expect.result === (reasons.length ? "reject" : "accept") && same(expect.reasons ?? [], reasons), `${where}: reference says ${canonical(reasons)}`);
      continue;
    }
    if (vector.kind === "token_response") {
      const exemplar = vectors.vectors.find(v => v.id === "N-C1.p1").token.jwt;
      if (has(vector.response, "id_token")) {
        if (REDERIVE) vector.response.id_token = exemplar;
        need(vector.response.id_token === exemplar, `${where}: ID token differs from N-C1.p1`);
      }
      const found = violations(contract.token_endpoint.success.body, vector.response, types).map(([category, path]) => `${category}:${path}`).sort();
      need(expect.result === (found.length ? "reject" : "accept") && same(expect.violations ?? [], found), `${where}: reference says ${canonical(found)}`);
      continue;
    }
    // scenario: a stateful case for the real provider; only its shape and its codes can be checked here.
    need(Array.isArray(vector.given) && Array.isArray(vector.postconditions) && vector.steps.length > 0, `${where}: given, steps, postconditions`);
    for (const step of vector.steps) {
      const { endpoint, status, error, redirect } = step.expect;
      need(typeof step.actor === "string" && typeof step.action === "string", `${where}: step actor and action`);
      need(["none", "client", "upstream", "local"].includes(redirect), `${where}: redirect must be none, client, upstream or local`);
      if (error === null) { need([200, 303].includes(status), `${where}: a success step is 200 or 303`); continue; }
      const table = contract.error_matrix[endpoint];
      need(table !== undefined, `${where}: unknown endpoint ${endpoint}`);
      if (endpoint === "authorization_redirect") need(status === 303 && redirect === "client" && table.codes.includes(error), `${where}: ${error} is not an authorization redirect error`);
      else if (endpoint === "rp_callback") need([303, 405].includes(status) && table.reasons.includes(error) && redirect !== "client", `${where}: ${error} is not a callback reason`);
      else need(has(table.codes, error) && table.codes[error].includes(status) && redirect === "none", `${where}: ${status} ${error} is not in the ${endpoint} matrix`);
    }
  }
  const missing = contract.vector_coverage.required_ids.filter((id) => !covered.has(id));
  need(missing.length === 0, `no vector covers ${missing.join(", ")}`);
  for (const id of contract.vector_coverage.required_ids) {
    const group = vectors.vectors.filter((vector) => vector.covers.includes(id));
    need(group.some((vector) => vector.kind === "scenario" || ["reject", "must_differ"].includes(vector.expect.result)
      || ["render", "redirect"].includes(vector.expect.disposition) || vector.expect.outcome === "reject"), `${id}: no negative vector`);
  }
}

try {
  selfTest();
  const contract = loadPackJson("contract.json");
  const vectors = loadPackJson("vectors.json");
  checkContract(contract, readFileSync(join(HERE, "README.md"), "utf8"));
  checkVectors(contract, vectors);
  if (REDERIVE) writeFileSync(join(HERE, "vectors.json"), `${JSON.stringify(vectors, null, 2)}\n`);
  const pins = pinText(contract.pack_files);
  if (PIN || REDERIVE) writeFileSync(join(HERE, "PINNED-SHA256"), pins);
  need(readFileSync(join(HERE, "PINNED-SHA256"), "utf8") === pins, "PINNED-SHA256 does not match the pack files");
  const total = Object.values(counts).reduce((sum, count) => sum + count, 0);
  need(total === contract.g1.proof.vectors, "vector count differs from G1 proof");
  console.log(`OK ${contract.profile} ${contract.status} revision=${contract.draft_revision} vectors=${total} `
    + Object.entries(counts).map(([kind, count]) => `${kind}=${count}`).join(" "));
} catch (error) {
  if (!(error instanceof Failure)) throw error;
  console.error(`FAIL ${error.message}`);
  process.exit(1);
}
