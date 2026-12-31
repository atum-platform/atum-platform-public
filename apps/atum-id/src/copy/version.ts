import { createHash } from "node:crypto";

/**
 * Supported user-facing locales for Atum ID.
 * Vietnamese is the primary locale; English has full structural parity.
 */
export type Locale = "vi" | "en";

export const SUPPORTED_LOCALES = ["vi", "en"] as const;
export const DEFAULT_LOCALE: Locale = "vi";

/**
 * Top-level immutable version identifier for the Atum ID copy pack.
 * Bump whenever any rendered consent, notice, or legal wording changes so
 * server-side consent receipts and V3 verification hashes stay exact.
 */
export const COPY_VERSION = "atum-id.copy.v1.2026-12-31" as const;

/**
 * Separate receipt version identifiers for the two unbundled consent acts
 * required by Master Plan §2.2.6 and §3.4 (V1–V3):
 *   1. Atum account Terms & Privacy acknowledgement (platform account scope)
 *   2. Per-app connection consent (pairwise anonymous identifier scope)
 */
export const ATUM_ACCOUNT_TERMS_COPY_VERSION =
  "atum-id.account-terms.v1.2026-12-31" as const;
export const ATUM_APP_CONNECTION_CONSENT_COPY_VERSION =
  "atum-id.app-connection.v1.2026-12-31" as const;

/**
 * Marker tag identifying legal text/entity constants that remain placeholders
 * pending owner/counsel sign-off at Owner Gate O3 (Master Plan §§3.4, 7).
 *
 * Legal context (Law 91/2025/QH15 and Decree 356/2025/ND-CP, effective 1 Jan 2026):
 *   - MAS imprint / Atum shell legal module (`apps/shell/src/lib/legal.ts`,
 *     `deploy/chat/prepare.py:80`): Anka Ventures Vietnam Company Limited
 *     (CÔNG TY TNHH ANKA VENTURES VIETNAM, enterprise code 0110665173).
 *   - Moon legal module (`moon2-app/lib/legal/company.ts:13-14,25`):
 *     CÔNG TY TNHH CÔNG NGHỆ MOON AI (tax code 0111687437, domain moon.atumplatform.com).
 *   - Earlier historical policy (`docs/research/2026-11-26-vietnam-data-privacy.md:31`)
 *     named Công ty TNHH Anka Investment Holdings (historical evidence only).
 *
 * Counsel must confirm exact controller/processor designations, party names,
 * and final published notice URLs before external user exposure (O3 / V3–V5).
 */
export const COUNSEL_PLACEHOLDER_TAG = "COUNSEL_PLACEHOLDER" as const;

/** COUNSEL_PLACEHOLDER (Gate O3): Confirm Atum platform controller name — currently Anka Ventures Vietnam Company Limited vs historical Anka Investment Holdings. */
export const ATUM_CONTROLLER_NAME_PLACEHOLDER_VI =
  "[COUNSEL_PLACEHOLDER: CÔNG TY TNHH ANKA VENTURES VIETNAM]" as const;
export const ATUM_CONTROLLER_NAME_PLACEHOLDER_EN =
  "[COUNSEL_PLACEHOLDER: Anka Ventures Vietnam Company Limited]" as const;
export const ATUM_CONTROLLER_NAME_PLACEHOLDER = {
  marker: COUNSEL_PLACEHOLDER_TAG,
  gate: "O3",
  vi: ATUM_CONTROLLER_NAME_PLACEHOLDER_VI,
  en: ATUM_CONTROLLER_NAME_PLACEHOLDER_EN,
} as const;

/** COUNSEL_PLACEHOLDER (Gate O3): Confirm external app controller name for Moon — currently CÔNG TY TNHH CÔNG NGHỆ MOON AI (tax code 0111687437) vs Anka Ventures Vietnam Company Limited. */
export const APP_CONTROLLER_NAME_PLACEHOLDER_VI =
  "[COUNSEL_PLACEHOLDER: CÔNG TY TNHH CÔNG NGHỆ MOON AI]" as const;
export const APP_CONTROLLER_NAME_PLACEHOLDER_EN =
  "[COUNSEL_PLACEHOLDER: Moon AI Technology Company Limited (CÔNG TY TNHH CÔNG NGHỆ MOON AI)]" as const;
export const APP_CONTROLLER_NAME_PLACEHOLDER = {
  marker: COUNSEL_PLACEHOLDER_TAG,
  gate: "O3",
  vi: APP_CONTROLLER_NAME_PLACEHOLDER_VI,
  en: APP_CONTROLLER_NAME_PLACEHOLDER_EN,
} as const;

/** COUNSEL_PLACEHOLDER (Gate O3): Confirm final Atum account Terms & Privacy URLs and published text versions. */
export const ATUM_TERMS_URL_PLACEHOLDER =
  "https://www.atumplatform.com/terms" as const;
export const ATUM_PRIVACY_URL_PLACEHOLDER =
  "https://www.atumplatform.com/privacy" as const;

/** COUNSEL_PLACEHOLDER (Gate O3): Confirm final Moon Terms & Privacy URLs for per-app disclosure links. */
export const APP_TERMS_URL_PLACEHOLDER =
  "https://moon.atumplatform.com/chinh-sach/dieu-khoan-ai-va-du-lieu" as const;
export const APP_PRIVACY_URL_PLACEHOLDER =
  "https://moon.atumplatform.com/chinh-sach/chinh-sach-bao-mat" as const;

export const LEGAL_PLACEHOLDERS = {
  marker: COUNSEL_PLACEHOLDER_TAG,
  counselGate: "O3" as const,
  counselApproved: false as const,
  atumController: ATUM_CONTROLLER_NAME_PLACEHOLDER,
  appController: APP_CONTROLLER_NAME_PLACEHOLDER,
  urls: {
    atumTerms: ATUM_TERMS_URL_PLACEHOLDER,
    atumPrivacy: ATUM_PRIVACY_URL_PLACEHOLDER,
    appTerms: APP_TERMS_URL_PLACEHOLDER,
    appPrivacy: APP_PRIVACY_URL_PLACEHOLDER,
  },
} as const;

const COPY_DIGEST_SCHEMA = "atum-id.copy-digest.v1" as const;

/**
 * Deterministic canonical JSON serialization for cryptographic content digests.
 *
 * Rules:
 * - Object keys are sorted strictly by UTF-16 code unit order (`a < b ? -1 : a > b ? 1 : 0`).
 * - Array order is preserved.
 * - Object properties whose value is `undefined` are omitted (matching JSON.stringify).
 * - Non-JSON values (functions, symbols, bigints, non-finite numbers) throw loudly so
 *   unserializable dynamic closures can never silently weaken V3 digest verification.
 */
export function canonicalizeForDigest(value: unknown): string {
  if (value === null) return "null";

  const kind = typeof value;
  if (kind === "string" || kind === "boolean") {
    return JSON.stringify(value);
  }
  if (kind === "number") {
    if (!Number.isFinite(value)) {
      throw new TypeError("Cannot canonicalize non-finite number for copy digest.");
    }
    return JSON.stringify(value);
  }
  if (kind !== "object") {
    throw new TypeError(`Unsupported value type "${kind}" in copy digest bundle.`);
  }

  if (Array.isArray(value)) {
    const items = value.map((item) => {
      if (item === undefined) {
        throw new TypeError("Array element cannot be undefined in copy digest bundle.");
      }
      return canonicalizeForDigest(item);
    });
    return `[${items.join(",")}]`;
  }

  const record = value as Record<string, unknown>;
  const keys = Object.keys(record).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
  const pairs: string[] = [];
  for (const key of keys) {
    const prop = record[key];
    if (prop === undefined) continue;
    pairs.push(`${JSON.stringify(key)}:${canonicalizeForDigest(prop)}`);
  }
  return `{${pairs.join(",")}}`;
}

/**
 * Computes the deterministic lowercase hex SHA-256 content digest for a
 * `(locale, version, bundle)` tuple recorded on Atum ID consent/terms receipts
 * (Master Plan §§2.2.6, 3.4 V1–V3).
 */
export function computeCopyDigest(
  locale: Locale,
  version: string,
  bundle: unknown,
): string {
  if (locale !== "vi" && locale !== "en") {
    throw new RangeError(`Unsupported copy digest locale: ${String(locale)}`);
  }
  if (typeof version !== "string" || version.trim().length === 0) {
    throw new TypeError("Copy version must be a non-empty string.");
  }

  const canonical = canonicalizeForDigest({
    schema: COPY_DIGEST_SCHEMA,
    locale,
    version,
    bundle,
  });

  return createHash("sha256").update(canonical, "utf8").digest("hex");
}
