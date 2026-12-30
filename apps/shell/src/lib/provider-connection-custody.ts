import { createCipheriv, createDecipheriv, randomBytes as systemRandomBytes } from "node:crypto";

import { CloudAuthorityError } from "./cloud-execution-authority.ts";

/** The account-wide subscription providers R1 can hold. Adding one is a contract change. */
export const PROVIDER_CONNECTION_IDS = ["opencode_go", "openrouter_free"] as const;
export type ProviderConnectionId = (typeof PROVIDER_CONNECTION_IDS)[number];

export const PROVIDER_CONNECTIONS_PROFILE = "atum.provider-connections/1" as const;
export const OPENCODE_GO_MODEL_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u;
export const PROVIDER_KEY_MIN_BYTES = 8;
export const PROVIDER_KEY_MAX_BYTES = 512;
export const PROVIDER_SEALED = /^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{16,10924}$/u;

const T3_MCP_SEALED = /^v1[.][A-Za-z0-9_-]{16}[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{2,10923}$/u;
type CustodyPurpose = ProviderConnectionId | "openai_codex" | "openai_codex_device" | "matrix_runtime" | "work_grant" | "work_t3_mcp";

export interface ProviderCustody {
  readonly sealingKey: Buffer;
  readonly keyVersion: number;
}

export function isProviderConnectionId(value: unknown): value is ProviderConnectionId {
  return typeof value === "string" && PROVIDER_CONNECTION_IDS.includes(value as ProviderConnectionId);
}

function clean(value: string | undefined, max = 4096): value is string {
  return !!value && value.length <= max && value.trim() === value && !/[\r\n\0]/u.test(value);
}

/**
 * The Shell-held envelope key. SQL only ever receives the sealed ciphertext; the plaintext key
 * exists in this process's memory for one provider call. A missing or malformed key is a closed
 * `unavailable`, never a plaintext fallback.
 */
export function providerCustody(env: Record<string, string | undefined> = process.env): ProviderCustody | null {
  const raw = env.ATUM_PROVIDER_CONNECTION_SEALING_KEY;
  const rawVersion = env.ATUM_PROVIDER_CONNECTION_SEALING_KEY_VERSION ?? "1";
  if (!clean(raw, 128) || !/^[1-9][0-9]{0,8}$/u.test(rawVersion)) return null;
  let key: Buffer;
  try { key = Buffer.from(raw, "base64url"); } catch { return null; }
  if (key.byteLength !== 32 || key.toString("base64url") !== raw) return null;
  return { sealingKey: key, keyVersion: Number(rawVersion) };
}

export function validT3McpCredential(value: string): boolean {
  return value.length >= 1 && value.length <= 8192 && !/[^!-~]/u.test(value);
}

function validPlaintext(value: string, purpose: CustodyPurpose): boolean {
  if (purpose === "work_t3_mcp") return validT3McpCredential(value);
  const max = purpose.startsWith("openai_codex") || purpose === "matrix_runtime" ? 8192 : PROVIDER_KEY_MAX_BYTES;
  return clean(value, max) && Buffer.byteLength(value, "utf8") >= PROVIDER_KEY_MIN_BYTES;
}

function aad(provider: CustodyPurpose, owner: string) {
  return Buffer.from(`atum.provider-connection/1\0${provider}\0${owner}`, "utf8");
}

/** AES-256-GCM with a purpose-, owner- and provider-bound AAD. */
export function sealProviderKey(
  value: string,
  custody: ProviderCustody,
  provider: CustodyPurpose,
  owner: string,
  randomBytes: (size: number) => Buffer = systemRandomBytes,
): string {
  if (typeof value !== "string" || !validPlaintext(value, provider)
    || custody.sealingKey.byteLength !== 32) throw new CloudAuthorityError(400, "invalid");
  const nonce = randomBytes(12);
  if (nonce.byteLength !== 12) throw new CloudAuthorityError(503, "unavailable");
  const cipher = createCipheriv("aes-256-gcm", custody.sealingKey, nonce);
  cipher.setAAD(aad(provider, owner));
  const encrypted = Buffer.concat([cipher.update(value, "utf8"), cipher.final()]);
  return `v1.${nonce.toString("base64url")}.${cipher.getAuthTag().toString("base64url")}.${encrypted.toString("base64url")}`;
}

/** Open one sealed key for exactly one provider call. A wrong owner/provider or a damaged
 * envelope is a closed provider failure; nothing from the plaintext enters the error. */
export function openProviderKey(
  value: string,
  custody: ProviderCustody,
  provider: CustodyPurpose,
  owner: string,
): string {
  const envelope = provider === "work_t3_mcp" ? T3_MCP_SEALED : PROVIDER_SEALED;
  if (!envelope.test(value) || custody.sealingKey.byteLength !== 32) {
    throw new CloudAuthorityError(503, "provider_unavailable");
  }
  try {
    const [, nonce, tag, encrypted] = value.split(".");
    const decipher = createDecipheriv("aes-256-gcm", custody.sealingKey, Buffer.from(nonce!, "base64url"));
    decipher.setAAD(aad(provider, owner));
    decipher.setAuthTag(Buffer.from(tag!, "base64url"));
    const plaintext = Buffer.concat([decipher.update(Buffer.from(encrypted!, "base64url")), decipher.final()]);
    const clear = plaintext.toString("utf8");
    plaintext.fill(0);
    if (!validPlaintext(clear, provider)) {
      throw new Error("invalid plaintext");
    }
    return clear;
  } catch {
    throw new CloudAuthorityError(503, "provider_unavailable");
  }
}
