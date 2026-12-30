"use client";

import { useEffect, useMemo, useState } from "react";
import { QR_VIEWBOX_SIZE, qrPath } from "@/lib/qr";
import { messages, type Locale } from "@/i18n/messages";

export default function QrPage() {
  const [url, setUrl] = useState("");
  const [message, setMessage] = useState("");
  const [locale, setLocale] = useState<Locale>("vi");
  const t = messages[locale].qr;
  const path = useMemo(() => url ? qrPath(url) : "", [url]);

  useEffect(() => {
    let active = true;
    void fetch("/api/invites").then(async (response) => {
      const existing = await response.json();
      if (!response.ok) throw new Error(existing.error);
      if (existing.url) return existing;
      const created = await fetch("/api/invites", { method: "POST", headers: { "content-type": "application/json" }, body: "{}" });
      const body = await created.json();
      if (!created.ok) throw new Error(body.error);
      return body;
    }).then((body) => {
        if (active) setUrl(body.url);
      })
      .catch(() => active && setMessage(t.failed));
    return () => { active = false; };
  }, []);

  async function copyLink() {
    await navigator.clipboard.writeText(url);
    setMessage(t.copied);
  }

  async function shareLink() {
    if (navigator.share) await navigator.share({ title: t.shareTitle, url });
    else await copyLink();
  }

  return (
    <main className="flex min-h-dvh items-center justify-center bg-desk p-5 text-ink">
      <section className="floating-surface w-full max-w-sm p-6 text-center">
        <a href="/" className="float-left rounded-lg px-2 py-1 text-sm text-ink-muted hover:bg-hover hover:text-ink">← {t.back}</a>
        <button type="button" onClick={() => setLocale(locale === "vi" ? "en" : "vi")} className="float-right rounded-lg px-2 py-1 text-xs text-ink-muted hover:bg-hover hover:text-ink">{messages[locale].languageToggle}</button>
        <div className="clear-both pt-3">
          <h1 className="text-xl font-semibold">{t.title}</h1>
          <p className="mt-1 text-sm text-ink-muted">{t.description}</p>
        </div>
        <div className="mx-auto mt-6 aspect-square w-full max-w-72 rounded-2xl border border-line bg-white p-3 shadow-[inset_0_0_0_1px_rgb(28_27_25/0.02)]">
          {url ? (
            <svg role="img" aria-label={t.label} viewBox={`0 0 ${QR_VIEWBOX_SIZE} ${QR_VIEWBOX_SIZE}`} className="h-full w-full" shapeRendering="crispEdges">
              <rect width={QR_VIEWBOX_SIZE} height={QR_VIEWBOX_SIZE} fill="white" />
              <path d={path} fill="#1C1B19" />
            </svg>
          ) : <div aria-hidden className="shimmer h-full w-full rounded-xl" />}
        </div>
        <div className="mt-5 grid grid-cols-2 gap-3">
          <button type="button" disabled={!url} onClick={() => void copyLink()} className="h-12 rounded-xl border border-line-strong text-sm font-medium hover:bg-hover disabled:text-ink-muted">{t.copy}</button>
          <button type="button" disabled={!url} onClick={() => void shareLink()} className="h-12 rounded-xl bg-ink text-sm font-medium text-card shadow-[var(--bubble-shadow)] hover:bg-ink-deep disabled:bg-panel disabled:text-ink-muted disabled:shadow-none">{t.share}</button>
        </div>
        {message ? <p role="status" className="mt-4 text-sm text-ink-muted">{message}</p> : null}
      </section>
    </main>
  );
}
