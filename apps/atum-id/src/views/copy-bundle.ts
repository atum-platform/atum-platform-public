import { createHash } from "node:crypto";

/** The renderer consumes these fields from the shared consent and copy modules. */
export type ViewLocale = "vi" | "en";

export interface CopyBundle {
  locale: string;
  versions: { account_terms: number; app_connection: number };
  digest: string;
  title: string;
  acknowledge: string;
  connect: string;
  approve: string;
  decline: string;
  switch: string;
}

export interface ConsentView {
  action: string;
  csrf: string;
  switchAction: string;
  account_label: string;
  app_label: string;
  needs_ack: boolean;
  /** The pair's state when this screen began. When it is missing, full consent is shown. */
  link_state?: "never_linked" | "linked" | "unlinked";
  connection_confirmed?: boolean;
}

export interface ConsentCopy {
  chrome: Record<
    "brandName" | "eyebrow" | "pageTitle" | "languageSwitchLabel" | "languageSwitchAria" | "securityNote",
    string
  >;
  accountBanner: Record<
    | "sectionLabel"
    | "signedInAs"
    | "signedInAsFallback"
    | "verifyAccountHint"
    | "switchAccountButton"
    | "switchAccountHelper"
    | "freshAuthNotice",
    string
  >;
  header: Record<
    "title" | "subtitleFirstLink" | "subtitleReturning" | "subtitleReconnect" | "subtitleUpdatedConsent",
    string
  >;
  accountTerms: Record<
    | "heading"
    | "badgeRequired"
    | "summary"
    | "checkboxLabel"
    | "termsLinkText"
    | "privacyLinkText"
    | "separationNote"
    | "preSignupNotice"
    | "validationRequired",
    string
  >;
  appConnection: Record<
    | "heading"
    | "badgeOptional"
    | "controllerDisclosure"
    | "whatIsSharedHeading"
    | "whatIsNotSharedHeading"
    | "checkboxLabel"
    | "appTermsLinkText"
    | "appPrivacyLinkText"
    | "declineConsequence"
    | "validationRequired",
    string
  > & { whatIsSharedBullets: readonly string[]; whatIsNotSharedBullets: readonly string[] };
  actions: Record<"continue" | "decline" | "cancel", string>;
  receiptNotice: Record<"recordSummary" | "withdrawalHint" | "versionLabel", string>;
}

export interface ErrorEntry {
  title: string;
  body: string;
  recoveryGuidance: string;
  primaryActionLabel: string;
  secondaryActionLabel: string;
}

export interface AtumIdCopy {
  version: string;
  locale: ViewLocale;
  consent: ConsentCopy;
  errors: {
    chrome: Record<"eyebrow" | "codeLabel" | "supportNote", string>;
    errors: Record<string, ErrorEntry>;
  };
}

/** WS-C's `LEGAL_PLACEHOLDERS` fits this shape. */
export interface LegalCopy {
  atumController: Record<ViewLocale, string>;
  appController: Record<ViewLocale, string>;
  urls: Record<"atumTerms" | "atumPrivacy" | "appTerms" | "appPrivacy", string>;
}

export interface ResolvedLegal {
  atumController: string;
  appController: string;
  urls: LegalCopy["urls"];
}

/** A `CopyBundle` that also carries the full copy, so `ViewRenderer.consent` can render all of it. */
export interface RichCopyBundle extends CopyBundle {
  locale: ViewLocale;
  full: AtumIdCopy;
  legal?: ResolvedLegal;
}

/** Key-sorted JSON. Matches WS-C's `canonicalizeForDigest` for the plain-data copy pack. */
function canonical(value: unknown): string {
  return JSON.stringify(value, (_key, item: unknown) =>
    item && typeof item === "object" && !Array.isArray(item)
      ? Object.fromEntries(Object.entries(item).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)))
      : item,
  );
}

/**
 * Bridges WS-C's `ATUM_ID_COPY` (the whole record, or one locale's entry) to WS-P2's `CopyBundle`.
 *
 * Pass `legal` (WS-C's `LEGAL_PLACEHOLDERS`) so the controllers and policy links are rendered. The
 * digest then covers them too, because a consent receipt has to identify what was on screen. It
 * equals WS-C's `computeCopyDigest(locale, version, { copy, legal })`, or
 * `computeFullAtumIdCopyDigest(locale)` when `legal` is omitted.
 */
export function buildCopyBundleFromAtumIdCopy(
  locale: ViewLocale,
  fullCopy: AtumIdCopy | Record<ViewLocale, AtumIdCopy>,
  options: { legal?: LegalCopy; versions?: CopyBundle["versions"] } = {},
): RichCopyBundle {
  const full = "consent" in fullCopy ? fullCopy : fullCopy[locale];
  if (full?.locale !== locale) throw new RangeError("Atum ID copy does not match locale " + locale);
  const legal = options.legal && {
    atumController: options.legal.atumController[locale],
    appController: options.legal.appController[locale],
    urls: { ...options.legal.urls },
  };
  const { consent, version } = full;
  const digest = createHash("sha256")
    .update(
      canonical({
        schema: "atum-id.copy-digest.v1",
        locale,
        version,
        bundle: legal ? { copy: full, legal } : full,
      }),
    )
    .digest("hex");
  return {
    locale,
    versions: options.versions ?? { account_terms: 1, app_connection: 1 },
    digest,
    title: consent.header.title,
    acknowledge: consent.accountTerms.checkboxLabel,
    connect: consent.appConnection.checkboxLabel,
    approve: consent.actions.continue,
    decline: consent.actions.decline,
    switch: consent.accountBanner.switchAccountButton,
    full,
    ...(legal && { legal }),
  };
}
