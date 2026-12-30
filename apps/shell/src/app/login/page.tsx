"use client";

import { useEffect, useState, type FormEvent } from "react";
import { createClient } from "@/lib/supabase/client";
import { messages, type Locale } from "@/i18n/messages";
import { identityEnsureErrorFromResponse, identityEnsureErrorMessage } from "@/lib/identity-ensure-errors";
import { authCallbackUrl, postAuthDestination, postAuthContinuation } from "@/lib/claims/auth-continuation";
import { PRIVACY_URL, TERMS_URL } from "@/lib/legal";

function GoogleMark() {
  return (
    <svg aria-hidden viewBox="0 0 24 24" className="h-5 w-5">
      <path fill="#4285F4" d="M21.6 12.23c0-.71-.06-1.4-.19-2.07H12v3.92h5.38a4.6 4.6 0 0 1-2 3.02v2.54h3.24c1.9-1.75 2.98-4.33 2.98-7.41Z" />
      <path fill="#34A853" d="M12 22c2.7 0 4.98-.9 6.63-2.36l-3.24-2.54c-.9.6-2.05.96-3.39.96-2.61 0-4.82-1.76-5.61-4.13H3.04v2.62A10 10 0 0 0 12 22Z" />
      <path fill="#FBBC05" d="M6.39 13.93A6.02 6.02 0 0 1 6.08 12c0-.67.11-1.32.31-1.93V7.45H3.04A10 10 0 0 0 2 12c0 1.63.39 3.17 1.04 4.55l3.35-2.62Z" />
      <path fill="#EA4335" d="M12 5.94c1.47 0 2.79.5 3.83 1.5L18.7 4.56A9.62 9.62 0 0 0 12 2a10 10 0 0 0-8.96 5.45l3.35 2.62C7.18 7.7 9.39 5.94 12 5.94Z" />
    </svg>
  );
}

export default function LoginPage() {
  const [message, setMessage] = useState("");
  const [pending, setPending] = useState(false);
  // SSR buttons must not accept clicks before React owns them (a pre-hydration submit would post natively).
  // Fields stay enabled: typed text survives hydration and password managers skip disabled inputs.
  const [ready, setReady] = useState(false);
  const [locale, setLocale] = useState<Locale>("vi");
  const copy = messages[locale];
  const t = copy.login;
  const googleConfigured = process.env.NEXT_PUBLIC_GOOGLE_AUTH_ENABLED === "true";

  useEffect(() => { setReady(true); }, []);

  useEffect(() => {
    if (new URLSearchParams(window.location.search).has("error")) setMessage(t.genericError);
  }, [t.genericError]);

  async function complete() {
    setPending(true);
    let identityResponse: Response;
    try {
      identityResponse = await fetch("/api/identity/ensure", { method: "POST" });
    } catch {
      setPending(false); setMessage(t.membershipUnavailable); return;
    }
    if (!identityResponse.ok) {
      const error = await identityEnsureErrorFromResponse(identityResponse);
      setPending(false); setMessage(identityEnsureErrorMessage(error, t)); return;
    }
    const invite = new URLSearchParams(window.location.search).get("invite");
    if (invite) {
      const response = await fetch("/api/invites/redeem", {
        method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ token: invite }),
      });
      const result = await response.json();
      if (response.ok && result.conversation_id) {
        window.location.assign(`/?conversation=${encodeURIComponent(result.conversation_id)}`);
        return;
      }
      window.location.assign(`/invite/${encodeURIComponent(invite)}`);
      return;
    }
    const next = new URLSearchParams(window.location.search).get("next");
    window.location.assign(postAuthDestination(null, next));
  }

  async function signInWithGoogle() {
    if (!googleConfigured) return;
    const supabase = createClient();
    if (!supabase) { setMessage(t.missingConfig); return; }
    setPending(true);
    setMessage("");
    const invite = new URLSearchParams(window.location.search).get("invite");
    const next = postAuthContinuation(new URLSearchParams(window.location.search).get("next"));
    const callback = authCallbackUrl(window.location.origin, invite, next);
    const { error } = await supabase.auth.signInWithOAuth({
      provider: "google",
      options: { redirectTo: callback.toString() },
    });
    if (error) { setPending(false); setMessage(error.message); }
  }

  async function signInWithPassword(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    const supabase = createClient();
    if (!supabase) { setMessage(t.missingConfig); return; }
    setPending(true); setMessage("");
    const { error } = await supabase.auth.signInWithPassword({
      email: String(form.get("email")),
      password: String(form.get("password")),
    });
    if (error) { setPending(false); setMessage(error.message); return; }
    await complete();
  }

  return (
    <main className="flex min-h-dvh items-center justify-center bg-desk p-5 text-ink sm:p-8">
      <section className="floating-surface w-full max-w-sm p-6 sm:p-7">
        {/*
          The mark is never raw on a light card. App-icon treatment: a Nền tối
          (#141311) rounded square holding the on-dark artwork, with the
          wordmark set beside it.
        */}
        <div className="mb-7 flex items-center gap-3">
          <span className="atum-tile h-11 w-11 rounded-[13px]">
            <img src="/brand/atum-mark-on-dark.svg" alt="" className="h-[31px] w-[31px]" />
          </span>
          <span className="text-[19px] font-medium tracking-[-0.02em]">Atum</span>
        </div>
        <div className="flex items-start justify-between gap-4">
          <div>
            <h1 className="text-xl font-semibold">{t.title}</h1>
            <p className="mt-1 text-sm leading-5 text-ink-muted">{t.description}</p>
          </div>
          <button type="button" disabled={!ready} onClick={() => setLocale(locale === "vi" ? "en" : "vi")} className="rounded-lg px-2 py-1 text-xs text-ink-muted hover:bg-hover hover:text-ink">
            {copy.languageToggle}
          </button>
        </div>

        <button
          type="button"
          onClick={() => void signInWithGoogle()}
          disabled={!ready || !googleConfigured || pending}
          aria-describedby={!googleConfigured ? "google-unavailable" : undefined}
          className="mt-7 flex h-12 w-full items-center justify-center gap-3 rounded-xl border border-line-strong bg-card px-4 text-sm font-semibold text-ink transition-colors hover:border-ink-muted hover:bg-hover disabled:cursor-not-allowed disabled:border-line disabled:bg-panel disabled:text-ink-muted"
        >
          <GoogleMark />
          {pending ? t.signingIn : t.google}
        </button>
        {!googleConfigured ? <p id="google-unavailable" className="mt-2 text-xs leading-5 text-ink-muted">{t.googleUnavailable}</p> : null}

        <div className="my-5 flex items-center gap-3 text-xs text-ink-muted" aria-hidden>
          <span className="h-px flex-1 bg-line" />
          <span>{t.orEmail}</span>
          <span className="h-px flex-1 bg-line" />
        </div>

        <form onSubmit={signInWithPassword} className="space-y-3">
          <label className="block text-sm font-medium">
            <span className="mb-1.5 block">{t.email}</span>
            <input name="email" type="email" required autoComplete="email" className="h-12 w-full rounded-xl border border-line-strong bg-card px-3 text-ink placeholder:text-ink-muted hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]" />
          </label>
          <label className="block text-sm font-medium">
            <span className="mb-1.5 block">{t.password}</span>
            <input name="password" type="password" required autoComplete="current-password" className="h-12 w-full rounded-xl border border-line-strong bg-card px-3 text-ink placeholder:text-ink-muted hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]" />
          </label>
          <button disabled={!ready || pending} className="h-12 w-full rounded-xl border border-ink bg-ink text-sm font-semibold text-card transition-colors hover:bg-ink-deep disabled:cursor-not-allowed disabled:border-line disabled:bg-panel disabled:text-ink-muted">
            {pending ? t.signingIn : t.signIn}
          </button>
        </form>

        {message ? <p role="alert" className="mt-4 text-sm leading-5 text-danger">{message}</p> : null}

        <p className="mt-5 text-xs leading-5 text-ink-muted">
          {t.legalBefore}
          <a href={TERMS_URL} target="_blank" rel="noreferrer" className="underline underline-offset-2 hover:text-ink">{t.legalTerms}</a>
          {t.legalAnd}
          <a href={PRIVACY_URL} target="_blank" rel="noreferrer" className="underline underline-offset-2 hover:text-ink">{t.legalPrivacy}</a>
          {t.legalAfter}
        </p>
      </section>
    </main>
  );
}
