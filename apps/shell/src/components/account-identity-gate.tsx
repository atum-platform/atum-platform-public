"use client";

import { useCallback, useEffect, useState, type ReactNode } from "react";
import { messages, type Locale } from "@/i18n/messages";
import {
  identityEnsureErrorFromResponse,
  identityEnsureErrorMessage,
  type IdentityEnsureError,
} from "@/lib/identity-ensure-errors";
import { createClient } from "@/lib/supabase/client";

type GateState =
  | { phase: "loading"; error: null }
  | { phase: "ready"; error: null }
  | { phase: "error"; error: IdentityEnsureError };

export function identityNextPath(search: string) {
  const next = new URLSearchParams(search).get("next");
  if (!next?.startsWith("/") || next === "/") return null;
  try {
    const origin = "https://atum.invalid";
    const target = new URL(next, origin);
    if (target.origin !== origin || target.pathname === "/") return null;
    return `${target.pathname}${target.search}${target.hash}`;
  } catch {
    return null;
  }
}

export function identityMembershipCheckUnavailable(search: string) {
  return new URLSearchParams(search).get("membership_check") === "unavailable"
    && identityNextPath(search) !== null;
}

export function AccountIdentityGate({ children }: { children: ReactNode }) {
  const [state, setState] = useState<GateState>({ phase: "loading", error: null });
  const [locale, setLocale] = useState<Locale>("vi");
  const [signingOut, setSigningOut] = useState(false);
  const copy = messages[locale];

  useEffect(() => {
    const savedLocale = window.localStorage.getItem("atum.locale");
    if (savedLocale === "vi" || savedLocale === "en") setLocale(savedLocale);
  }, []);

  const ensureIdentity = useCallback(async () => {
    setState({ phase: "loading", error: null });
    try {
      const response = await fetch("/api/identity/ensure", { method: "POST" });
      if (!response.ok) {
        setState({ phase: "error", error: await identityEnsureErrorFromResponse(response) });
        return;
      }
      const next = identityNextPath(window.location.search);
      if (next) {
        window.location.replace(next);
        return;
      }
      setState({ phase: "ready", error: null });
    } catch {
      setState({ phase: "error", error: "membership_sync_failed" });
    }
  }, []);

  useEffect(() => {
    if (identityMembershipCheckUnavailable(window.location.search)) {
      setState({ phase: "error", error: "membership_sync_failed" });
      return;
    }
    void ensureIdentity();
  }, [ensureIdentity]);

  const retryIdentity = useCallback(() => {
    if (identityMembershipCheckUnavailable(window.location.search)) {
      const next = identityNextPath(window.location.search);
      if (next) {
        window.location.replace(next);
        return;
      }
    }
    void ensureIdentity();
  }, [ensureIdentity]);

  const signOut = useCallback(async () => {
    setSigningOut(true);
    const auth = createClient();
    if (auth) await auth.auth.signOut().catch(() => undefined);
    window.location.assign("/login");
  }, []);

  if (state.phase === "ready") return children;
  const message = state.phase === "error"
    ? identityEnsureErrorMessage(state.error, copy.login)
    : copy.login.membershipPreparing;
  const retryable = state.phase === "error"
    && (state.error === "membership_sync_failed" || state.error === "membership_configuration_missing");
  return (
    <main className="flex min-h-dvh items-center justify-center bg-desk p-5 text-ink">
      <section className="floating-surface w-full max-w-sm p-6 text-center" aria-live="polite">
        <span className="atum-tile mx-auto h-11 w-11 rounded-[13px]">
          <img src="/brand/atum-mark-on-dark.svg" alt="" className="h-[31px] w-[31px]" />
        </span>
        <p className="mt-5 text-sm leading-6" role={state.phase === "error" ? "alert" : "status"}>{message}</p>
        {state.phase === "error" && state.error === "unauthorized" ? (
          <a href="/login" className="mt-5 inline-block rounded-xl bg-ink px-4 py-2 text-sm font-semibold text-white">
            {copy.login.signIn}
          </a>
        ) : retryable ? (
          <button type="button" onClick={retryIdentity} className="mt-5 rounded-xl bg-ink px-4 py-2 text-sm font-semibold text-white">
            {copy.shell.retry}
          </button>
        ) : state.phase === "error" ? (
          <button type="button" disabled={signingOut} onClick={() => void signOut()} className="mt-5 rounded-xl bg-ink px-4 py-2 text-sm font-semibold text-white disabled:opacity-60">
            {copy.login.signOut}
          </button>
        ) : null}
      </section>
    </main>
  );
}
