import { createHmac } from "node:crypto";

const KEY_PATTERN = /^[A-Za-z0-9_-]{43}$/u;

/** Opaque, domain-separated identity key shared by trusted server consumers. */
export function identifierFingerprint(
  kind: "email" | "phone" | "google",
  normalized: string,
  rawKey = process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY,
) {
  if (!rawKey || !KEY_PATTERN.test(rawKey)) return null;
  const key = Buffer.from(rawKey, "base64url");
  if (key.length !== 32) return null;
  return `\\x${createHmac("sha256", key)
    .update(`atum.identifier-fingerprint/v1\0${kind}\0${normalized}`, "utf8")
    .digest("hex")}`;
}
