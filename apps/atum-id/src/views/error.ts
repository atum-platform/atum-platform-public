import type { AtumIdCopy, ViewLocale } from "./copy-bundle.js";
import { escapeHtml, fill, safeDestination } from "./escape.js";
import { page } from "./layout.js";

type Action = "return" | "retry" | "switch" | "close";

/** What each code's primary and secondary labels do, in the order WS-C wrote them. */
const ACTIONS = {
  access_denied: ["return", "retry"],
  client_disabled: ["return", "close"],
  cohort_not_eligible: ["return", "switch"],
  expired_interaction: ["return", "retry"],
  cookie_blocked: ["return", "retry"],
  upstream_unavailable: ["retry", "return"],
  invalid_request: ["return", "close"],
  rate_limited: ["return", "retry"],
  generic_error: ["retry", "return"],
} as const satisfies Record<string, readonly [Action, Action]>;

export type ErrorPageCode = keyof typeof ACTIONS;

/** WS-P2 `Refusal` codes that have a page of their own under another name. */
const REFUSALS: Record<string, ErrorPageCode> = {
  invalid_client: "client_disabled",
  consent_stale: "expired_interaction",
  csrf_failed: "expired_interaction",
  interaction_expired: "expired_interaction",
  temporarily_unavailable: "upstream_unavailable",
  upstream_error: "upstream_unavailable",
};

// WS-C has no wording for an unnamed app. These fill {appName} until the app is verified.
const UNNAMED_APP = { vi: "ứng dụng", en: "the app" } as const;

export interface ErrorPageOptions {
  /** WS-C's `ATUM_ID_COPY`, or its entry for this locale. */
  copy: AtumIdCopy | Record<ViewLocale, AtumIdCopy>;
  /** Registered display name. Leave out when the client could not be verified. */
  appName?: string;
  /** Registered app page, as a bare https URL. Without it no return button is shown. */
  returnUrl?: string;
  /** Where sign-in starts again, as a bare https URL. Without it no retry button is shown. */
  retryUrl?: string;
  /** The live interaction's switch form, if there still is one. */
  switchAccount?: { action: string; csrf: string };
  /** Path this page can be reloaded from by GET. Without it no language link is shown. */
  languagePath?: string;
}

/**
 * Renders one of the typed error pages. An unrecognised code becomes `generic_error` and is never
 * echoed. An action with no usable destination is left out, so nothing on the page is a dead end.
 */
export function renderErrorPage(errorCode: string, locale: ViewLocale, options: ErrorPageOptions): string {
  const code: ErrorPageCode = Object.hasOwn(ACTIONS, errorCode)
    ? (errorCode as ErrorPageCode)
    : Object.hasOwn(REFUSALS, errorCode)
      ? REFUSALS[errorCode]!
      : "generic_error";
  const full = "errors" in options.copy ? options.copy : options.copy[locale];
  const { chrome, errors } = full.errors;
  const entry = errors[code]!;
  const appName = options.appName?.trim() || UNNAMED_APP[locale];
  const t = (template: string) => fill(template, { appName, code });

  const urls = { return: safeDestination(options.returnUrl), retry: safeDestination(options.retryUrl) };
  const labels = [entry.primaryActionLabel, entry.secondaryActionLabel];
  const actions: string[] = [];
  let closing = "";
  ACTIONS[code].forEach((action, i) => {
    const label = t(labels[i]!);
    const style = actions.length ? "button" : "button primary";
    if (action === "close") closing = `<p class="note closing">${label}</p>`;
    else if (action === "switch") {
      if (options.switchAccount)
        actions.push(`<form method="post" action="${escapeHtml(options.switchAccount.action)}">
<input type="hidden" name="csrf" value="${escapeHtml(options.switchAccount.csrf)}">
<button type="submit" class="${style}">${label}</button>
</form>`);
    } else if (urls[action])
      actions.push(`<a class="${style}" href="${escapeHtml(urls[action])}" rel="noreferrer">${label}</a>`);
  });

  // Declining is the user's own choice, not a fault, so it gets a calm mark and no support note.
  const chosen = code === "access_denied";
  const title = entry.title.replace("{appName}", () => appName);
  return page({
    lang: locale,
    title: `${title} · ${chrome.eyebrow}`,
    brand: chrome.eyebrow,
    ...(options.languagePath && {
      language: {
        path: options.languagePath,
        label: full.consent.chrome.languageSwitchLabel,
        hint: full.consent.chrome.languageSwitchAria,
      },
    }),
    main: `<div class="card error${chosen ? " chosen" : ""}">
<span class="error-mark" aria-hidden="true"></span>
<h1>${t(entry.title)}</h1>
<p class="lead">${t(entry.body)}</p>
<p class="guidance">${t(entry.recoveryGuidance)}</p>
${actions.length ? `<div class="actions">${actions.join("\n")}</div>` : ""}
${closing}
</div>`,
    footer: `${chosen ? "" : `<p>${t(chrome.supportNote)}</p>`}
<p class="fine">${t(chrome.codeLabel)}</p>`,
  });
}
