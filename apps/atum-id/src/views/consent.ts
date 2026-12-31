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
  /** Why consent is being asked. Defaults to what `link_state` says, or no subtitle when unknown. */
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

/**
 * A linked account whose recorded consent is still current confirms in one click. Anything else,
 * including a missing `link_state` or a later connection notice, gets the full unticked choices.
 */
function isFastReturning(view: ConsentView, copy: CopyBundle): boolean {
  return view.link_state === "linked" && view.needs_ack === false &&
    view.connection_confirmed === true && copy.versions.app_connection === 1;
}

function reasonFor(view: ConsentView, copy: CopyBundle): keyof typeof SUBTITLES | undefined {
  if (view.link_state === "never_linked") return "first_link";
  if (view.link_state === "unlinked") return "reconnect";
  if (view.link_state === "linked") return copy.versions.app_connection > 1 ? "updated_consent" : "returning";
  return undefined;
}

function heading(appName: string, title: string, subtitle: string): string {
  return `<div class="intro">
<div class="lockup" aria-hidden="true"><img src="/atum-mark.svg" width="48" height="48" alt=""><span class="link-line"></span>${appMark(appName)}</div>
<h1>${title}</h1>
${subtitle ? `<p class="subtitle">${subtitle}</p>` : ""}
</div>`;
}

function switchForm(view: ConsentView, label: string): string {
  return `<form class="switch" method="post" action="${escapeHtml(view.switchAction)}">
<input type="hidden" name="csrf" value="${escapeHtml(view.csrf)}">
<button type="submit" class="button small">${label}</button>
</form>`;
}

/** The version a returning confirmation submits in place of the ticked box. */
function confirmedConnection(copy: CopyBundle): string {
  return `<input type="hidden" name="app_connection_version" value="${escapeHtml(copy.versions.app_connection)}">`;
}

/**
 * One unbundled choice. It is never rendered ticked. `required` stops an incomplete approval in the
 * browser, and the decline button opts out of it with `formnovalidate`.
 */
function choice(
  name: string,
  version: number,
  label: string,
  problem = "",
  hint = "",
  hintId = "",
): string {
  const describedBy = hint && hintId ? ` aria-describedby="${escapeHtml(hintId)}"` : "";
  return `<div class="choice-group">
<label class="choice"><input type="checkbox" name="${name}" value="${escapeHtml(version)}"${describedBy} required><span>${label}</span></label>
${hint ? `<p class="choice-hint"${hintId ? ` id="${escapeHtml(hintId)}"` : ""}>${hint}</p>` : ""}
${problem ? `<p class="problem">${problem}</p>` : ""}
</div>`;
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
  return items
    .map(([url, label]) => {
      const href = safeDestination(url);
      return href
        ? `<a href="${escapeHtml(href)}" target="_blank" rel="noopener noreferrer">${label}</a>`
        : `<span>${label}</span>`;
    })
    .join(" · ");
}

/** Secondary notes, one tap away. Native disclosure, because the page runs no script. */
function more(summary: string, ...notes: string[]): string {
  return `<details class="more"><summary>${summary}</summary>
${notes.map((note) => `<p class="note">${note}</p>`).join("\n")}
</details>`;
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

  const fastReturning = isFastReturning(view, bundle);
  const reason = options.reason ?? reasonFor(view, bundle);
  const showSubtitle =
    reason === "reconnect" ||
    reason === "updated_consent" ||
    (reason === "returning" && fastReturning);
  const subtitle = showSubtitle ? t(c.header[SUBTITLES[reason]]) : "";
  const intro = heading(view.app_label, t(c.header.title), subtitle);
  const account = `<section class="account" aria-label="${t(c.accountBanner.sectionLabel)}">
<p class="signed-in">${t(view.account_label.trim() ? c.accountBanner.signedInAs : c.accountBanner.signedInAsFallback)}</p>
${switchForm(view, t(c.accountBanner.switchAccountButton))}
${options.freshAuth ? `<p class="note">${t(c.accountBanner.freshAuthNotice)}</p>` : ""}
</section>`;
  const receipt = [t(c.receiptNotice.recordSummary), t(c.receiptNotice.withdrawalHint)];
  const legalFooter = `<div class="legal-lines">
<p class="legal-line">${t(c.accountTerms.summary)} · ${links([legal.urls.atumTerms, t(c.accountTerms.termsLinkText)], [legal.urls.atumPrivacy, t(c.accountTerms.privacyLinkText)])}</p>
<p class="legal-line">${t(c.appConnection.controllerDisclosure)} · ${links([legal.urls.appTerms, t(c.appConnection.appTermsLinkText)], [legal.urls.appPrivacy, t(c.appConnection.appPrivacyLinkText)])}</p>
</div>`;
  const shell = {
    lang: bundle.locale,
    title: c.chrome.pageTitle.replace("{appName}", () => view.app_label),
    brand: c.chrome.brandName,
    language: { path: "", label: c.chrome.languageSwitchLabel, hint: c.chrome.languageSwitchAria },
  };

  if (fastReturning) {
    return page({
      ...shell,
      main: `<div class="sheet returning">${intro}
${account}
${decisionForm(view, bundle, confirmedConnection(bundle), t(c.actions.continue), t(c.actions.cancel))}
</div>`,
      footer: `${legalFooter}
${more(t(c.appConnection.badgeOptional), ...receipt, t(c.receiptNotice.versionLabel), t(c.chrome.securityNote))}`,
    });
  }

  const termsChoice = view.needs_ack
    ? choice(
        "account_terms_version",
        bundle.versions.account_terms,
        t(c.accountTerms.checkboxLabel),
        t(c.accountTerms.validationRequired),
      )
    : "";
  const connectionHint = c.appConnection.whatIsSharedBullets[0] ? t(c.appConnection.whatIsSharedBullets[0]) : "";
  const connectionChoice = choice(
    "app_connection_version",
    bundle.versions.app_connection,
    t(c.appConnection.checkboxLabel),
    t(c.appConnection.validationRequired),
    connectionHint,
    "app-connection-hint",
  );
  const choices = `<div class="choices">${termsChoice ? `${termsChoice}\n` : ""}${connectionChoice}</div>`;
  const detailNotes = [
    ...(view.needs_ack ? [t(c.accountTerms.separationNote), t(c.accountTerms.preSignupNotice)] : []),
    t(c.appConnection.declineConsequence),
    ...receipt,
    t(c.receiptNotice.versionLabel),
    t(c.chrome.securityNote),
  ];

  return page({
    ...shell,
    main: `<div class="sheet">${intro}
${account}
${decisionForm(view, bundle, choices, t(c.actions.continue), t(c.actions.decline))}
</div>`,
    footer: `${legalFooter}
${more(t(c.appConnection.badgeOptional), ...detailNotes)}`,
  });
}

/** The reduced page for a bare `CopyBundle`, used by isolated previews. */
function renderMinimalConsent(view: ConsentView, copy: CopyBundle): string {
  const t = (template: string) => fill(template, { appName: view.app_label });
  const fastReturning = isFastReturning(view, copy);
  const terms = view.needs_ack
    ? choice("account_terms_version", copy.versions.account_terms, t(copy.acknowledge))
    : "";
  const body = fastReturning
    ? confirmedConnection(copy)
    : `<div class="choices">${terms ? `${terms}\n` : ""}${choice("app_connection_version", copy.versions.app_connection, t(copy.connect))}</div>`;
  const main = `${heading(view.app_label, t(copy.title), "")}
<section class="account"><p class="signed-in"><bdi>${escapeHtml(view.account_label)}</bdi></p>
${switchForm(view, t(copy.switch))}</section>
${decisionForm(view, copy, body, t(copy.approve), t(copy.decline))}`;
  return page({
    lang: copy.locale,
    title: copy.title.replace("{appName}", () => view.app_label),
    brand: "Atum ID",
    language: { path: "", label: copy.locale === "vi" ? "English" : "Tiếng Việt" },
    main: `<div class="sheet${fastReturning ? " returning" : ""}">${main}</div>`,
  });
}

/** Implements WS-P2's `ViewRenderer`. */
export const atumIdViews = {
  consent(view: ConsentView, copy: CopyBundle | RichCopyBundle): string {
    return "full" in copy ? renderConsentPage(view, copy) : renderMinimalConsent(view, copy);
  },
};
