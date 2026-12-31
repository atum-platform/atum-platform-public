import {
  ATUM_ID_CONSENT_COPY,
  type AtumIdConsentCopy,
} from "./consent.js";
import {
  ATUM_ID_ERRORS_COPY,
  ATUM_ID_ERROR_CODES,
  getAtumIdErrorEntry,
  isAtumIdErrorCode,
  type AtumIdErrorBundle,
  type AtumIdErrorChrome,
  type AtumIdErrorCode,
  type AtumIdErrorEntry,
} from "./errors.js";
import {
  APP_CONTROLLER_NAME_PLACEHOLDER,
  APP_CONTROLLER_NAME_PLACEHOLDER_EN,
  APP_CONTROLLER_NAME_PLACEHOLDER_VI,
  APP_PRIVACY_URL_PLACEHOLDER,
  APP_TERMS_URL_PLACEHOLDER,
  ATUM_ACCOUNT_TERMS_COPY_VERSION,
  ATUM_APP_CONNECTION_CONSENT_COPY_VERSION,
  ATUM_CONTROLLER_NAME_PLACEHOLDER,
  ATUM_CONTROLLER_NAME_PLACEHOLDER_EN,
  ATUM_CONTROLLER_NAME_PLACEHOLDER_VI,
  ATUM_PRIVACY_URL_PLACEHOLDER,
  ATUM_TERMS_URL_PLACEHOLDER,
  COPY_VERSION,
  COUNSEL_PLACEHOLDER_TAG,
  DEFAULT_LOCALE,
  LEGAL_PLACEHOLDERS,
  SUPPORTED_LOCALES,
  canonicalizeForDigest,
  computeCopyDigest,
  type Locale,
} from "./version.js";

export {
  APP_CONTROLLER_NAME_PLACEHOLDER,
  APP_CONTROLLER_NAME_PLACEHOLDER_EN,
  APP_CONTROLLER_NAME_PLACEHOLDER_VI,
  APP_PRIVACY_URL_PLACEHOLDER,
  APP_TERMS_URL_PLACEHOLDER,
  ATUM_ACCOUNT_TERMS_COPY_VERSION,
  ATUM_APP_CONNECTION_CONSENT_COPY_VERSION,
  ATUM_CONTROLLER_NAME_PLACEHOLDER,
  ATUM_CONTROLLER_NAME_PLACEHOLDER_EN,
  ATUM_CONTROLLER_NAME_PLACEHOLDER_VI,
  ATUM_ID_CONSENT_COPY,
  ATUM_ID_ERRORS_COPY,
  ATUM_ID_ERROR_CODES,
  ATUM_PRIVACY_URL_PLACEHOLDER,
  ATUM_TERMS_URL_PLACEHOLDER,
  COPY_VERSION,
  COUNSEL_PLACEHOLDER_TAG,
  DEFAULT_LOCALE,
  LEGAL_PLACEHOLDERS,
  SUPPORTED_LOCALES,
  canonicalizeForDigest,
  computeCopyDigest,
  getAtumIdErrorEntry,
  isAtumIdErrorCode,
};

export type {
  AtumIdConsentCopy,
  AtumIdErrorBundle,
  AtumIdErrorChrome,
  AtumIdErrorCode,
  AtumIdErrorEntry,
  Locale,
};

export interface AtumIdCopyBundle {
  version: typeof COPY_VERSION;
  locale: Locale;
  consent: AtumIdConsentCopy;
  errors: AtumIdErrorBundle;
}

export const ATUM_ID_COPY: Record<Locale, AtumIdCopyBundle> = {
  vi: {
    version: COPY_VERSION,
    locale: "vi",
    consent: ATUM_ID_CONSENT_COPY.vi,
    errors: ATUM_ID_ERRORS_COPY.vi,
  },
  en: {
    version: COPY_VERSION,
    locale: "en",
    consent: ATUM_ID_CONSENT_COPY.en,
    errors: ATUM_ID_ERRORS_COPY.en,
  },
};

/**
 * Selects the Atum ID locale.
 * Precedence: explicit `lang` parameter (`vi` | `en`) > `Accept-Language` header > `vi` default.
 */
export function pickAtumIdLocale(
  explicitLang?: string | null,
  acceptLanguage?: string | null,
): Locale {
  const normalized = explicitLang?.trim().toLowerCase();
  if (normalized === "vi" || normalized === "en") {
    return normalized;
  }
  const firstTag = (acceptLanguage ?? "").split(",")[0]?.trim().toLowerCase() ?? "";
  if (firstTag === "en" || firstTag.startsWith("en-")) {
    return "en";
  }
  return DEFAULT_LOCALE;
}

/**
 * Returns the complete localized Atum ID copy bundle.
 */
export function getAtumIdCopy(locale: Locale = DEFAULT_LOCALE): AtumIdCopyBundle {
  return ATUM_ID_COPY[locale];
}

/**
 * Replaces `{token}` placeholders in a copy template string.
 * Leaves unknown placeholders untouched rather than silently stripping them.
 */
export function formatCopyTemplate(
  template: string,
  params: Readonly<Record<string, string | number>>,
): string {
  return template.replace(/\{([A-Za-z0-9_]+)\}/g, (match, key: string) => {
    const value = params[key];
    return value === undefined ? match : String(value);
  });
}

/**
 * Receipt digest for the standalone Atum account Terms & Privacy checkbox
 * (Master Plan §2.2.6, §3.4 V1–V3).
 */
export function computeAccountTermsCopyDigest(locale: Locale): string {
  return computeCopyDigest(
    locale,
    ATUM_ACCOUNT_TERMS_COPY_VERSION,
    {
      accountTerms: ATUM_ID_CONSENT_COPY[locale].accountTerms,
      atumController: LEGAL_PLACEHOLDERS.atumController[locale],
      atumTermsUrl: LEGAL_PLACEHOLDERS.urls.atumTerms,
      atumPrivacyUrl: LEGAL_PLACEHOLDERS.urls.atumPrivacy,
    },
  );
}

/**
 * Receipt digest for the standalone per-app connection consent checkbox
 * (Master Plan §2.2.6, §3.4 V1–V3).
 */
export function computeAppConnectionCopyDigest(locale: Locale): string {
  return computeCopyDigest(
    locale,
    ATUM_APP_CONNECTION_CONSENT_COPY_VERSION,
    {
      appConnection: ATUM_ID_CONSENT_COPY[locale].appConnection,
      appController: LEGAL_PLACEHOLDERS.appController[locale],
      appTermsUrl: LEGAL_PLACEHOLDERS.urls.appTerms,
      appPrivacyUrl: LEGAL_PLACEHOLDERS.urls.appPrivacy,
    },
  );
}

/**
 * Digest of the entire localized Atum ID copy bundle for release/V3 verification.
 */
export function computeFullAtumIdCopyDigest(locale: Locale): string {
  return computeCopyDigest(locale, COPY_VERSION, ATUM_ID_COPY[locale]);
}
