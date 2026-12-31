import {
  createHash,
  createPrivateKey,
  createPublicKey,
  createSign,
  createVerify,
  generateKeyPairSync,
  randomBytes,
  timingSafeEqual,
  type JsonWebKey as NodeJsonWebKey,
  type KeyObject,
} from "node:crypto";

export type Es256Jwk = {
  kty: "EC";
  crv: "P-256";
  x: string;
  y: string;
  kid: string;
  use: "sig";
  alg: "ES256";
};

export interface Es256KeyPair {
  kid: string;
  privateKey: KeyObject;
  publicKey: KeyObject;
  publicJwk: Es256Jwk;
}

export interface JwtHeader {
  alg: string;
  typ?: string;
  kid?: string;
  jku?: string;
  jwk?: Record<string, unknown>;
  x5u?: string;
  [key: string]: unknown;
}

export interface JwtPayload {
  iss?: string;
  sub?: string;
  aud?: string | string[];
  exp?: number;
  iat?: number;
  nbf?: number;
  jti?: string;
  nonce?: string;
  [key: string]: unknown;
}

export interface DecodedJwt {
  header: JwtHeader;
  payload: JwtPayload;
  signature: Buffer;
  signingInput: string;
  raw: string;
}

export interface PkcePair {
  codeVerifier: string;
  codeChallenge: string;
  codeChallengeMethod: "S256";
}

export function base64UrlEncode(input: Buffer | Uint8Array | string): string {
  const buf = typeof input === "string" ? Buffer.from(input, "utf8") : Buffer.from(input);
  return buf.toString("base64url");
}

export function base64UrlDecode(input: string): Buffer {
  return Buffer.from(input, "base64url");
}

export function sha256Hex(input: string | Buffer): string {
  return createHash("sha256").update(input).digest("hex");
}

export function sha256Base64Url(input: string | Buffer): string {
  return createHash("sha256").update(input).digest("base64url");
}

export function randomBase64Url(byteLength = 32): string {
  return randomBytes(byteLength).toString("base64url");
}

export function generatePkceS256(): PkcePair {
  const codeVerifier = randomBase64Url(32);
  const codeChallenge = sha256Base64Url(codeVerifier);
  return {
    codeVerifier,
    codeChallenge,
    codeChallengeMethod: "S256",
  };
}

export function generateEs256KeyPair(kid = `kid-${randomBase64Url(8)}`): Es256KeyPair {
  const { privateKey, publicKey } = generateKeyPairSync("ec", {
    namedCurve: "prime256v1",
  });
  const exported = publicKey.export({ format: "jwk" }) as NodeJsonWebKey;
  if (!exported.x || !exported.y) {
    throw new Error("Failed to export P-256 public key coordinates");
  }
  const publicJwk: Es256Jwk = {
    kty: "EC",
    crv: "P-256",
    x: exported.x,
    y: exported.y,
    kid,
    use: "sig",
    alg: "ES256",
  };
  return {
    kid,
    privateKey,
    publicKey,
    publicJwk,
  };
}

export function generateP384KeyPair(kid = `kid-p384-${randomBase64Url(6)}`): {
  kid: string;
  privateKey: KeyObject;
  publicKey: KeyObject;
  publicJwk: Record<string, unknown>;
} {
  const { privateKey, publicKey } = generateKeyPairSync("ec", {
    namedCurve: "secp384r1",
  });
  const exported = publicKey.export({ format: "jwk" }) as NodeJsonWebKey;
  return {
    kid,
    privateKey,
    publicKey,
    publicJwk: {
      kty: "EC",
      crv: "P-384",
      x: exported.x,
      y: exported.y,
      kid,
      use: "sig",
      alg: "ES384",
    },
  };
}

export function generateRs256KeyPair(kid = `kid-rs256-${randomBase64Url(6)}`): {
  kid: string;
  privateKey: KeyObject;
  publicKey: KeyObject;
  publicJwk: Record<string, unknown>;
} {
  const { privateKey, publicKey } = generateKeyPairSync("rsa", {
    modulusLength: 2048,
  });
  const exported = publicKey.export({ format: "jwk" }) as NodeJsonWebKey;
  return {
    kid,
    privateKey,
    publicKey,
    publicJwk: {
      kty: "RSA",
      n: exported.n,
      e: exported.e,
      kid,
      use: "sig",
      alg: "RS256",
    },
  };
}

export function publicKeyFromJwk(jwk: Record<string, unknown>): KeyObject {
  return createPublicKey({
    key: jwk as NodeJsonWebKey,
    format: "jwk",
  });
}

export function signJwtEs256(
  payload: JwtPayload,
  keyPair: Es256KeyPair,
  headerOverrides: Partial<JwtHeader> = {},
): string {
  const header: JwtHeader = {
    alg: "ES256",
    kid: keyPair.kid,
    ...headerOverrides,
  };
  const encodedHeader = base64UrlEncode(JSON.stringify(header));
  const encodedPayload = base64UrlEncode(JSON.stringify(payload));
  const signingInput = `${encodedHeader}.${encodedPayload}`;

  const signer = createSign("SHA256");
  signer.update(signingInput, "utf8");
  signer.end();
  const signature = signer.sign({
    key: keyPair.privateKey,
    dsaEncoding: "ieee-p1363",
  });

  return `${signingInput}.${base64UrlEncode(signature)}`;
}

export function signJwtUnsigned(
  payload: JwtPayload,
  headerOverrides: Partial<JwtHeader> = {},
): string {
  const header: JwtHeader = {
    alg: "none",
    typ: "JWT",
    ...headerOverrides,
  };
  const encodedHeader = base64UrlEncode(JSON.stringify(header));
  const encodedPayload = base64UrlEncode(JSON.stringify(payload));
  return `${encodedHeader}.${encodedPayload}.`;
}

export function signJwtRs256(
  payload: JwtPayload,
  privateKey: KeyObject,
  kid: string,
  headerOverrides: Partial<JwtHeader> = {},
): string {
  const header: JwtHeader = {
    alg: "RS256",
    typ: "JWT",
    kid,
    ...headerOverrides,
  };
  const encodedHeader = base64UrlEncode(JSON.stringify(header));
  const encodedPayload = base64UrlEncode(JSON.stringify(payload));
  const signingInput = `${encodedHeader}.${encodedPayload}`;

  const signer = createSign("SHA256");
  signer.update(signingInput, "utf8");
  signer.end();
  const signature = signer.sign(privateKey);
  return `${signingInput}.${base64UrlEncode(signature)}`;
}

export function signJwtEs384(
  payload: JwtPayload,
  privateKey: KeyObject,
  kid: string,
  headerOverrides: Partial<JwtHeader> = {},
): string {
  const header: JwtHeader = {
    alg: "ES384",
    typ: "JWT",
    kid,
    ...headerOverrides,
  };
  const encodedHeader = base64UrlEncode(JSON.stringify(header));
  const encodedPayload = base64UrlEncode(JSON.stringify(payload));
  const signingInput = `${encodedHeader}.${encodedPayload}`;

  const signer = createSign("SHA384");
  signer.update(signingInput, "utf8");
  signer.end();
  const signature = signer.sign({
    key: privateKey,
    dsaEncoding: "ieee-p1363",
  });
  return `${signingInput}.${base64UrlEncode(signature)}`;
}

export function decodeJwt(token: string): DecodedJwt {
  const parts = token.split(".");
  if (parts.length !== 3) {
    throw new Error(`Invalid compact JWS: expected 3 segments, got ${parts.length}`);
  }
  const [rawHeader, rawPayload, rawSignature] = parts;
  const header = JSON.parse(base64UrlDecode(rawHeader).toString("utf8")) as JwtHeader;
  const payload = JSON.parse(base64UrlDecode(rawPayload).toString("utf8")) as JwtPayload;
  return {
    header,
    payload,
    signature: base64UrlDecode(rawSignature),
    signingInput: `${rawHeader}.${rawPayload}`,
    raw: token,
  };
}

export function verifyJwtEs256(
  token: string,
  jwks: ReadonlyArray<Record<string, unknown>>,
): DecodedJwt {
  const decoded = decodeJwt(token);
  if (decoded.header.alg !== "ES256") {
    throw new Error(`Unexpected JWT alg: expected ES256, got ${String(decoded.header.alg)}`);
  }
  if (decoded.header.jku || decoded.header.jwk || decoded.header.x5u) {
    throw new Error("Rejected JWT containing forbidden attacker-controlled key header");
  }
  const kid = decoded.header.kid;
  if (typeof kid !== "string" || kid.length === 0) {
    throw new Error("Missing JWT kid header");
  }
  const matching = jwks.find(
    (entry) =>
      entry.kid === kid &&
      entry.kty === "EC" &&
      entry.crv === "P-256" &&
      (entry.use === undefined || entry.use === "sig") &&
      (entry.alg === undefined || entry.alg === "ES256"),
  );
  if (!matching) {
    throw new Error(`No matching ES256 P-256 key in JWKS for kid=${kid}`);
  }

  const publicKey = publicKeyFromJwk(matching);
  const verifier = createVerify("SHA256");
  verifier.update(decoded.signingInput, "utf8");
  verifier.end();
  const valid = verifier.verify(
    {
      key: publicKey,
      dsaEncoding: "ieee-p1363",
    },
    decoded.signature,
  );
  if (!valid) {
    throw new Error(`Invalid ES256 signature for kid=${kid}`);
  }
  return decoded;
}

/**
 * Computes OIDC Core at_hash / c_hash for ES256 (leftmost 128 bits of SHA-256, base64url).
 */
export function computeOidcLeftHalfHash(value: string): string {
  const digest = createHash("sha256").update(value, "ascii").digest();
  return digest.subarray(0, 16).toString("base64url");
}

export interface LinkCompleteCanonicalInput {
  method: string;
  url: string;
  bearerToken: string;
  claimId: string;
  claimToken: string;
}

/**
 * Canonical SHA-256 UTF-8 hex digest for POST /link/complete client assertions
 * per Master Plan §2.3.3: method, exact completion URL, bearer token digest,
 * claim_id, and claim_token digest.
 *
 * Byte encoding (UTF-8, newline-separated, deterministic):
 *   atum.id/1 link.complete\n
 *   <UPPERCASE_METHOD>\n
 *   <EXACT_URL>\n
 *   <SHA256_HEX(bearerToken)>\n
 *   <claimId>\n
 *   <SHA256_HEX(claimToken)>\n
 *
 * When WS-0 freezes spec/atum-id/v1/vectors.json, this function can be cross-checked
 * directly against the frozen test vectors.
 */
export function computeLinkCompleteRequestDigest(input: LinkCompleteCanonicalInput): string {
  const canonical = [
    "atum.id/1 link.complete",
    input.method.toUpperCase(),
    input.url,
    sha256Hex(input.bearerToken),
    input.claimId,
    sha256Hex(input.claimToken),
    "",
  ].join("\n");
  return sha256Hex(canonical);
}

export function constantTimeEqualUtf8(a: string, b: string): boolean {
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length) return false;
  return timingSafeEqual(bufA, bufB);
}

export function privateKeyFromPem(pem: string): KeyObject {
  return createPrivateKey(pem);
}
