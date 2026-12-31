import {
  buildCopyBundleFromAtumIdCopy,
  type AtumIdCopy,
  type ConsentView,
  type CopyBundle,
  type ResolvedLegal,
  type RichCopyBundle,
} from "./copy-bundle.js";
import { escapeHtml, fill, safeDestination } from "./escape.js";
import { page } from "./layout.js";

const SUBTITLES = {
  first_link: "subtitleFirstLink",
  returning: "subtitleReturning",
  reconnect: "subtitleReconnect",
  updated_consent: "subtitleUpdatedConsent",
} as const;

export interface ConsentPageOptions {
  /** Why consent is being asked. Omit when unknown: the subtitle is then left out, not guessed. */
  reason?: keyof typeof SUBTITLES;
  /** True only when Atum really did ask for a fresh sign-in on this attempt. */
  freshAuth?: boolean;
}

// Shown when no legal copy is supplied, so a missing party is obvious rather than silently dropped.
const MISSING_LEGAL: ResolvedLegal = {
  atumController: "[COUNSEL_PLACEHOLDER: atumController]",
  appController: "[COUNSEL_PLACEHOLDER: appController]",
  urls: { atumTerms: "", atumPrivacy: "", appTerms: "", appPrivacy: "" },
};

function appMark(appName: string): string {
  const first = [...new Intl.Segmenter().segment(appName.trim())][0]?.segment ?? "";
  return `<span class="app-mark">${escapeHtml(first.toLocaleUpperCase())}</span>`;
}

function heading(appName: string, eyebrow: string, title: string, subtitle = ""): string {
  return `<div class="intro">
<div class="lockup" aria-hidden="true"><img src="/atum-mark.svg" width="52" height="52" alt=""><span class="link-line"></span>${appMark(appName)}</div>
${eyebrow && `<p class="eyebrow">${eyebrow}</p>`}
<h1>${title}</h1>
${subtitle && `<p class="subtitle">${subtitle}</p>`}
</div>`;
}

function switchForm(view: ConsentView, label: string): string {
  return `<form class="switch" method="post" action="${escapeHtml(view.switchAction)}">
<input type="hidden" name="csrf" value="${escapeHtml(view.csrf)}">
<button type="submit" class="button small">${label}</button>
</form>`;
}

/**
 * One unbundled choice. It is never rendered ticked. `required` stops an incomplete approval in the
 * browser, and the decline button opts out of it with `formnovalidate`.
 */
function choice(name: string, version: number, label: string, problem = ""): string {
  return `<label class="choice"><input type="checkbox" name="${name}" value="${escapeHtml(version)}" required><span>${label}</span></label>
${problem && `<p class="problem">${problem}</p>`}`;
}

// autocomplete="off" stops browsers from restoring an earlier tick when the page is reloaded.
function decisionForm(
  view: ConsentView,
  copy: CopyBundle,
  body: string,
  approve: string,
  decline: string,
): string {
  return `<form class="decision" method="post" action="${escapeHtml(view.action)}" autocomplete="off">
<input type="hidden" name="csrf" value="${escapeHtml(view.csrf)}">
<input type="hidden" name="locale" value="${escapeHtml(copy.locale)}">
<input type="hidden" name="copy_digest" value="${escapeHtml(copy.digest)}">
${body}
<div class="actions">
<button type="submit" class="button primary" name="decision" value="approve">${approve}</button>
<button type="submit" class="button" name="decision" value="deny" formnovalidate>${decline}</button>
</div>
</form>`;
}

function links(...items: [url: string, label: string][]): string {
  const rendered = items.map(([url, label]) => {
    const href = safeDestination(url);
    return href
      ? `<a href="${escapeHtml(href)}" target="_blank" rel="noopener noreferrer">${label}</a>`
      : `<span>${label}</span>`;
  });
  return `<p class="links">${rendered.join("")}</p>`;
}

function bullets(kind: "shared" | "withheld", title: string, items: string[]): string {
  return `<div class="facts ${kind}"><h3>${title}</h3>
<ul role="list">${items.map((item) => `<li>${item}</li>`).join("")}</ul></div>`;
}

function section(id: string, title: string, badge: string, body: string): string {
  return `<section class="card" aria-labelledby="${id}">
<div class="card-head"><h2 id="${id}">${title}</h2><span class="badge">${badge}</span></div>
${body}
</section>`;
}

/**
 * The full consent page. `copy` is normally the bundle the server also checks `copy_digest` against.
 * Raw `ATUM_ID_COPY[locale]` works for previews, where its digest carries no legal copy.
 */
export function renderConsentPage(
  view: ConsentView,
  copy: RichCopyBundle | AtumIdCopy,
  options: ConsentPageOptions = {},
): string {
  const bundle = "full" in copy ? copy : buildCopyBundleFromAtumIdCopy(copy.locale, copy);
  const legal = bundle.legal ?? MISSING_LEGAL;
  const c = bundle.full.consent;
  const values = {
    appName: view.app_label,
    handle: view.account_label,
    atumController: legal.atumController,
    appController: legal.appController,
    copyVersion: bundle.full.version,
  };
  const t = (template: string) => fill(template, values, { handle: "bdi" });

  const account = `<section class="account" aria-labelledby="account">
<div class="who"><h2 id="account">${t(c.accountBanner.sectionLabel)}</h2>
<p class="signed-in">${t(view.account_label.trim() ? c.accountBanner.signedInAs : c.accountBanner.signedInAsFallback)}</p></div>
${switchForm(view, t(c.accountBanner.switchAccountButton))}
<p class="note">${t(c.accountBanner.verifyAccountHint)} ${t(c.accountBanner.switchAccountHelper)}</p>
${options.freshAuth ? `<p class="note">${t(c.accountBanner.freshAuthNotice)}</p>` : ""}
</section>`;

  const terms = view.needs_ack
    ? section(
        "account-terms",
        t(c.accountTerms.heading),
        t(c.accountTerms.badgeRequired),
        `<p>${t(c.accountTerms.summary)}</p>
${links([legal.urls.atumTerms, t(c.accountTerms.termsLinkText)], [legal.urls.atumPrivacy, t(c.accountTerms.privacyLinkText)])}
${choice("account_terms_version", bundle.versions.account_terms, t(c.accountTerms.checkboxLabel), t(c.accountTerms.validationRequired))}
<p class="note">${t(c.accountTerms.separationNote)}</p>
<p class="note">${t(c.accountTerms.preSignupNotice)}</p>`,
      )
    : "";

  const connection = section(
    "app-connection",
    t(c.appConnection.heading),
    t(c.appConnection.badgeOptional),
    `${bullets("shared", t(c.appConnection.whatIsSharedHeading), c.appConnection.whatIsSharedBullets.map(t))}
${bullets("withheld", t(c.appConnection.whatIsNotSharedHeading), c.appConnection.whatIsNotSharedBullets.map(t))}
<p>${t(c.appConnection.controllerDisclosure)}</p>
${links([legal.urls.appTerms, t(c.appConnection.appTermsLinkText)], [legal.urls.appPrivacy, t(c.appConnection.appPrivacyLinkText)])}
${choice("app_connection_version", bundle.versions.app_connection, t(c.appConnection.checkboxLabel), t(c.appConnection.validationRequired))}
<p class="note">${t(c.appConnection.declineConsequence)}</p>`,
  );

  const subtitle = options.reason ? t(c.header[SUBTITLES[options.reason]]) : "";
  return page({
    lang: bundle.locale,
    title: c.chrome.pageTitle.replace("{appName}", () => view.app_label),
    brand: c.chrome.brandName,
    language: { path: "", label: c.chrome.languageSwitchLabel, hint: c.chrome.languageSwitchAria },
    main: `${heading(view.app_label, t(c.chrome.eyebrow), t(c.header.title), subtitle)}
${account}
${decisionForm(view, bundle, terms + "\n" + connection, t(c.actions.continue), t(c.actions.decline))}`,
    footer: `<p>${t(c.receiptNotice.recordSummary)} ${t(c.receiptNotice.withdrawalHint)}</p>
<p>${t(c.chrome.securityNote)}</p>
<p class="fine">${t(c.receiptNotice.versionLabel)}</p>`,
  });
}

/** The reduced page for a bare `CopyBundle`, used by isolated previews. */
function renderMinimalConsent(view: ConsentView, copy: CopyBundle): string {
  const t = (template: string) => fill(template, { appName: view.app_label });
  const terms = view.needs_ack
    ? `<section class="card">${choice("account_terms_version", copy.versions.account_terms, t(copy.acknowledge))}</section>`
    : "";
  const connection = `<section class="card">${choice("app_connection_version", copy.versions.app_connection, t(copy.connect))}</section>`;
  return page({
    lang: copy.locale,
    title: copy.title.replace("{appName}", () => view.app_label),
    brand: "Atum ID",
    language: { path: "", label: copy.locale === "vi" ? "English" : "Tiếng Việt" },
    main: `${heading(view.app_label, "", t(copy.title), escapeHtml(view.app_label))}
<section class="account"><p class="who signed-in"><bdi>${escapeHtml(view.account_label)}</bdi></p>
${switchForm(view, t(copy.switch))}</section>
${decisionForm(view, copy, terms + connection, t(copy.approve), t(copy.decline))}`,
  });
}

/** Implements WS-P2's `ViewRenderer`. */
export const atumIdViews = {
  consent(view: ConsentView, copy: CopyBundle | RichCopyBundle): string {
    return "full" in copy ? renderConsentPage(view, copy) : renderMinimalConsent(view, copy);
  },
};
