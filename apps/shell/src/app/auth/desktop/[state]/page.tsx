"use client";

import { use, useEffect, useState } from "react";
import { desktopAuthHandoff } from "@/lib/desktop-auth-callback";
import { messages, type Locale } from "@/i18n/messages";

type DesktopAuthCopy = (typeof messages)[Locale]["desktopAuth"];

export function DesktopAuthPanel({
  copy,
  handoff,
  opened,
}: {
  copy: DesktopAuthCopy;
  handoff: ReturnType<typeof desktopAuthHandoff>;
  opened: boolean;
}) {
  const title = !handoff.ok
    ? copy.failedTitle
    : handoff.outcome === "success"
      ? copy.doneTitle
      : copy.deniedTitle;
  const body = !handoff.ok
    ? copy.failedBody
    : handoff.outcome === "success"
      ? copy.doneBody
      : copy.deniedBody;

  return (
    <main className="atum-oauth-page flex min-h-dvh items-center justify-center p-5 sm:p-8">
      <section className="atum-oauth-surface w-full max-w-sm p-6 sm:p-7" aria-labelledby="desktop-auth-title">
        <div className="flex items-center gap-3">
          <span className="atum-oauth-brand-tile" aria-hidden>
            <img src="/brand/atum-mark-on-dark.svg" alt="" />
          </span>
          <span className="text-[19px] font-semibold tracking-[-0.025em]">Atum</span>
        </div>

        <div className="mt-10">
          <p className="text-[11px] font-semibold uppercase tracking-[0.12em] text-[var(--atum-oauth-muted)]">
            {copy.eyebrow}
          </p>
          <h1 id="desktop-auth-title" className="mt-2 text-[26px] font-semibold leading-[1.15] tracking-[-0.035em]">
            {title}
          </h1>
          <p className="mt-3 text-[14px] leading-6 text-[var(--atum-oauth-muted)]">{body}</p>
        </div>

        {handoff.ok ? (
          <a className="atum-oauth-action mt-8 flex min-h-12 w-full items-center justify-center px-4 text-sm font-semibold" href={handoff.deepLink}>
            {opened ? copy.openAgain : copy.openNow}
          </a>
        ) : null}
      </section>
    </main>
  );
}

/**
 * The desktop OAuth bridge.
 *
 * Supabase redirects the browser here after Google. This page hands the result
 * to the desktop app over `atum://auth-callback/<state>` and then tells the
 * person the tab is finished — which is the whole point: the previous redirect
 * went straight to the custom scheme, so the browser was left on a "working"
 * screen forever with no sign that anything had succeeded.
 *
 * It never creates a Supabase client and never exchanges the code. The desktop
 * main process holds the PKCE verifier and does that itself; a code spent here
 * would break the sign-in it is supposed to complete.
 */
export default function DesktopAuthBridge({
  params,
  searchParams,
}: {
  params: Promise<{ state: string }>;
  searchParams: Promise<Record<string, string | string[] | undefined>>;
}) {
  const { state } = use(params);
  const query = use(searchParams);
  const [locale, setLocale] = useState<Locale>("vi");
  const [opened, setOpened] = useState(false);

  // A repeated parameter is ambiguous, so treat an array as absent rather than
  // silently picking one.
  const single = (value: string | string[] | undefined) => (typeof value === "string" ? value : null);
  const handoff = desktopAuthHandoff(state, single(query.code), single(query.error));
  const t = messages[locale].desktopAuth;

  useEffect(() => {
    const nextLocale = typeof navigator !== "undefined" && !navigator.language.toLowerCase().startsWith("vi") ? "en" : "vi";

    setLocale(nextLocale);
    document.documentElement.lang = nextLocale;
  }, []);

  useEffect(() => {
    if (!handoff.ok) return;
    // Assigning rather than replacing keeps the tab's history intact, so the
    // browser's own "open this app?" prompt can be re-triggered by the link.
    window.location.href = handoff.deepLink;
    setOpened(true);
  }, [handoff.ok, handoff.ok ? handoff.deepLink : null]);

  // The automatic navigation is blocked by some browsers until the person
  // interacts, so the manual link in the panel is the real guarantee, not a
  // nicety.
  return <DesktopAuthPanel copy={t} handoff={handoff} opened={opened} />;
}
