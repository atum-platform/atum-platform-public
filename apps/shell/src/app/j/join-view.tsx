import { INVITE_COPY, type InviteLanguage } from "@/lib/invite-landing-copy";
import type { JoinLookup } from "@/lib/invite-join";

/**
 * Presentational join card. `landing` is "reading" until the client has read the fragment and asked
 * the (content-free) lookup. The token is rendered only inside the `atum://join/` link.
 */
export function JoinView({ language, landing, token, origin, onLanguage }: {
  language: InviteLanguage;
  landing: JoinLookup | "reading";
  token: string | null;
  origin: string;
  onLanguage?(language: InviteLanguage): void;
}) {
  // A failed lookup (or one still in flight) shows the neutral share page, never a false "expired".
  const copy = INVITE_COPY[language][landing === "email" || landing === "contact" || landing === "unavailable" ? landing : "share"];
  const openable = copy.open !== "" && token !== null && landing !== "reading";
  return (
    <main lang={language} className="flex min-h-dvh items-center justify-center bg-desk p-5 sm:p-8">
      <section
        aria-labelledby="team-invite-title"
        className="w-full max-w-sm rounded-[var(--r-surface)] border border-line bg-card p-6 shadow-[var(--shadow-panel)] sm:p-7"
      >
        <div className="flex items-center gap-3">
          <span className="flex size-9 items-center justify-center rounded-xl bg-ink-deep" aria-hidden>
            <img className="size-5" src="/brand/atum-mark-on-dark.svg" alt="" />
          </span>
          <span className="text-[19px] font-semibold tracking-[-0.025em]">Atum</span>
        </div>

        <h1 id="team-invite-title" className="mt-10 text-[26px] font-semibold leading-[1.15] tracking-[-0.035em]">
          {copy.title}
        </h1>
        <p className="mt-3 text-sm leading-6 text-ink-muted">{copy.body}</p>

        {openable ? (
          <a
            className="mt-8 flex min-h-12 w-full items-center justify-center rounded-[var(--r-control)] bg-ink px-4 text-sm font-semibold text-card"
            href={`atum://join/${token}`}
            rel="noreferrer"
          >
            {copy.open}
          </a>
        ) : null}
        <a
          className={`${openable ? "mt-3 border border-line text-ink" : "mt-8 bg-ink text-card"} flex min-h-12 w-full items-center justify-center rounded-[var(--r-control)] px-4 text-sm font-semibold`}
          href={`${origin}/download`}
        >
          {copy.download}
        </a>
        {openable && copy.recovery ? <p className="mt-5 text-xs leading-5 text-ink-muted">{copy.recovery}</p> : null}
        <p className="mt-6 text-xs text-ink-muted">
          {/* A button, not a link: switching language must not navigate and drop the fragment. */}
          <button type="button" className="underline" lang={copy.other} onClick={() => onLanguage?.(copy.other)}>
            {copy.otherLabel}
          </button>
        </p>
      </section>
    </main>
  );
}
