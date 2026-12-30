"use client";

import { useEffect, useState } from "react";
import { messages, type Locale } from "@/i18n/messages";

export function InviteRedeemer({ token }: { token: string }) {
  const [error, setError] = useState("");
  const [locale, setLocale] = useState<Locale>("vi");
  const t = messages[locale].invite;
  useEffect(() => {
    const controller = new AbortController();
    void fetch("/api/invites/redeem", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ token }),
      signal: controller.signal,
    }).then(async (response) => {
      const body = await response.json();
      if (response.ok && body.conversation_id) {
        window.location.replace(`/?conversation=${encodeURIComponent(body.conversation_id)}`);
        return;
      }
      const errors: Record<string, string> = { not_found: t.notFound, expired: t.expired, exhausted: t.exhausted, self: t.self };
      setError(errors[body.status] ?? t.failed);
    }).catch((reason) => {
      if (reason.name !== "AbortError") setError(t.offline);
    });
    return () => controller.abort();
  }, [t, token]);
  return (
    <main className="relative flex min-h-dvh items-center justify-center bg-desk p-5 text-ink">
      <section className="floating-surface w-full max-w-sm p-7 text-center">
        <img src="/brand/atum-mark-on-light.svg" alt="Atum" className="mx-auto h-14 w-14" />
        <button type="button" onClick={() => setLocale(locale === "vi" ? "en" : "vi")} className="absolute right-5 top-5 rounded-lg px-2 py-1 text-xs text-ink-muted hover:bg-hover hover:text-ink">{messages[locale].languageToggle}</button>
        {error ? <><h1 className="mt-5 text-lg font-semibold">{t.errorTitle}</h1><p role="alert" className="mt-2 text-sm leading-6 text-ink-muted">{error}</p></> : <><h1 className="mt-5 text-lg font-semibold">{t.connectingTitle}</h1><p className="mt-2 text-sm text-ink-muted">{t.connectingDescription}</p></>}
        <a href="/" className="mt-6 inline-flex h-12 w-full items-center justify-center rounded-xl bg-ink text-sm font-medium text-card shadow-[var(--bubble-shadow)] hover:bg-ink-deep">{t.openAtum}</a>
      </section>
    </main>
  );
}
