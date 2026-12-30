"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { messages, type Locale } from "@/i18n/messages";
import { createClient } from "@/lib/supabase/client";
import { LINK_INITIATION_HINT_COOKIE, MATRIX_LINK_HINT_COOKIE } from "@/lib/link-initiation-constants";
import { isMatrixLinkReturnUrl } from "@/lib/matrix-link-return";
import {
  claimResumeFromInspection,
  clearClaimResume,
  loadClaimResume,
  markClaimResumeRedeemed,
  navigateToClaimLogin,
  navigateToClaimReturn,
  parseClaimCompletion,
  saveClaimResume,
} from "@/lib/claims/browser";

const CLAIM_PROFILE = "atum.claims/1";
const CLAIM_TOKEN_PATTERN = /^[A-Za-z0-9_-]{43,128}$/u;

type Phase = "checking" | "signin" | "ready" | "connecting" | "connected" | "membership" | "wrong-account" | "unusable" | "unavailable" | "return-unavailable" | "native-return";
type Claim = { claim_id: string; expires_at: string; app: { display_name: string } };

async function completeClaim(claimId: string, csrf: string) {
  let response: Response;
  try {
    response = await fetch("/api/identity/claims/complete", {
      method: "POST",
      cache: "no-store",
      headers: { "content-type": "application/json", "x-atum-claim-csrf": csrf },
      body: JSON.stringify({ claim_id: claimId }),
    });
  } catch {
    return { status: 0, body: null };
  }
  if (!response.ok) return { status: response.status, body: null };
  try {
    return { status: response.status, body: parseClaimCompletion(await response.json()) };
  } catch {
    return { status: response.status, body: null };
  }
}

type AutomaticConnectResult =
  | { phase: "ready" | "signin" | "membership" | "wrong-account" | "unusable" | "return-unavailable" }
  | { phase: "connected"; returnUri: string; auto: boolean };

async function automaticConnect(claimId: string, csrf: string): Promise<AutomaticConnectResult> {
  if (!document.cookie.split("; ").includes(`${LINK_INITIATION_HINT_COOKIE}=1`)) {
    return { phase: "ready" };
  }
  let response: Response;
  try {
    response = await fetch("/api/identity/claims/auto-connect", {
      method: "POST",
      cache: "no-store",
      headers: { "x-atum-claim-csrf": csrf },
    });
  } catch {
    return { phase: "ready" };
  }
  const body = await response.json().catch(() => null) as {
    status?: unknown;
    error?: unknown;
  } | null;
  if (!response.ok) {
    if (response.status === 401) return { phase: "signin" };
    if (response.status === 403 && body?.error === "membership_inactive") return { phase: "membership" };
    if (response.status === 409 && body?.status === "wrong_account") return { phase: "wrong-account" };
    if (response.status === 410) {
      clearClaimResume(window.sessionStorage);
      return { phase: "unusable" };
    }
    // Missing, stale, superseded, malformed, and temporarily unavailable
    // initiations fall back to the explicit recovery control. The claim stays
    // pending and no successful connection is implied.
    return { phase: "ready" };
  }
  // Middleware redirects and non-JSON upstream responses can resolve as 2xx
  // after fetch follows them. Only the route's explicit success contract may
  // move the tab into redeemed state.
  if (body?.status !== "redeemed") return { phase: "ready" };
  markClaimResumeRedeemed(window.sessionStorage, claimId);
  const completion = await completeClaim(claimId, csrf);
  if (!completion.body || completion.body.claim_id !== claimId) {
    return { phase: "return-unavailable" };
  }
  return {
    phase: "connected",
    returnUri: completion.body.return_uri,
    auto: completion.body.auto,
  };
}

/**
 * atum.claims/1 redemption entry point.
 *
 * The app appends `#<claim_token>` to this clean URL. The fragment is removed
 * from history synchronously, before it is validated and before any network
 * call, and it is never placed in a query string, a log line, or React state
 * that outlives the exchange. If cleanup fails, nothing is rendered and no
 * exchange happens.
 */
export default function ClaimRedemptionPage() {
  const [locale, setLocale] = useState<Locale>("vi");
  const [phase, setPhase] = useState<Phase>("checking");
  const [claim, setClaim] = useState<Claim | null>(null);
  const [signedIn, setSignedIn] = useState(false);
  const [returnUri, setReturnUri] = useState("");
  const [switchingAccount, setSwitchingAccount] = useState(false);
  const csrf = useRef("");
  const exchanged = useRef(false);
  const copy = messages[locale].claimLink;

  useEffect(() => {
    const saved = window.localStorage.getItem("atum.locale");
    if (saved === "vi" || saved === "en") setLocale(saved);
  }, []);

  useEffect(() => {
    if (exchanged.current) return;
    exchanged.current = true;

    const fragment = window.location.hash;
    let token = "";
    if (fragment && fragment !== "#") {
      token = fragment.slice(1);
      try {
        window.history.replaceState(
          window.history.state ?? null,
          "",
          `${window.location.pathname}${window.location.search}`,
        );
      } catch {
        setPhase("unusable");
        return;
      }
      if (window.location.hash && window.location.hash !== "#") {
        setPhase("unusable");
        return;
      }
    }
    void (async () => {
      // The hint chooses presentation only. The provider-attested attempt binds
      // the claim; native confirmation requires the browser's loopback return.
      if (document.cookie.split("; ").includes(`${MATRIX_LINK_HINT_COOKIE}=1`)) {
        clearClaimResume(window.sessionStorage);
        if (!token) { setPhase("native-return"); return; }
        if (!CLAIM_TOKEN_PATTERN.test(token)) { setPhase("unusable"); return; }
        try {
          const response = await fetch("/api/identity/claims/matrix-handoff", {
            method: "POST", cache: "no-store", headers: { "content-type": "application/json" },
            body: JSON.stringify({ claim_token: token }),
          });
          const body = await response.json().catch(() => null);
          if (response.ok && isMatrixLinkReturnUrl(body?.redirect)) {
            setPhase("native-return");
            navigateToClaimReturn(window.location, body.redirect);
          } else setPhase("unavailable");
        } catch { setPhase("unavailable"); }
        return;
      }
      const settleSignedInClaim = async (claimId: string, claimCsrf: string) => {
        const automatic = await automaticConnect(claimId, claimCsrf);
        if (automatic.phase === "connected") {
          setReturnUri(automatic.returnUri);
          setPhase("connected");
          if (automatic.auto) navigateToClaimReturn(window.location, automatic.returnUri);
          return;
        }
        if (automatic.phase === "signin") setSignedIn(false);
        if (automatic.phase === "unusable") clearClaimResume(window.sessionStorage);
        setPhase(automatic.phase);
      };
      const session = await createClient()?.auth.getUser();
      const hasUser = Boolean(session?.data.user);
      if (!token) {
        const resume = loadClaimResume(window.sessionStorage);
        if (!resume) {
          setPhase("unusable");
          return;
        }
        csrf.current = resume.csrf;
        setClaim({
          claim_id: resume.claim_id,
          expires_at: resume.expires_at,
          app: { display_name: resume.app_display_name },
        });
        setSignedIn(hasUser);
        if (hasUser) {
          const completion = await completeClaim(resume.claim_id, resume.csrf);
          if (completion.body?.claim_id === resume.claim_id) {
            setReturnUri(completion.body.return_uri);
            setPhase("connected");
            if (completion.body.auto) navigateToClaimReturn(window.location, completion.body.return_uri);
            return;
          }
          if (completion.status === 401) {
            setSignedIn(false);
            setPhase("signin");
            return;
          }
          if (completion.status === 409 || resume.redeemed_at_ms !== null) {
            setPhase("return-unavailable");
            return;
          }
        }
        if (hasUser) await settleSignedInClaim(resume.claim_id, resume.csrf);
        else setPhase("signin");
        return;
      }
      if (!CLAIM_TOKEN_PATTERN.test(token)) {
        clearClaimResume(window.sessionStorage);
        setPhase("unusable");
        return;
      }
      // A newly presented token supersedes any prior tab-local continuation.
      // Clear first so a failed inspection can never resume the wrong claim.
      clearClaimResume(window.sessionStorage);
      let response: Response;
      try {
        response = await fetch("/api/identity/claims/inspect", {
          method: "POST",
          cache: "no-store",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ profile: CLAIM_PROFILE, claim_token: token }),
        });
      } catch {
        setPhase("unavailable");
        return;
      }
      if (response.status >= 500 || response.status === 429) {
        setPhase("unavailable");
        return;
      }
      if (!response.ok) {
        setPhase("unusable");
        return;
      }
      const body = await response.json() as Partial<Claim>;
      csrf.current = response.headers.get("x-atum-claim-csrf") ?? "";
      const resume = claimResumeFromInspection({
        claim_id: body.claim_id,
        app_display_name: body.app?.display_name,
        expires_at: body.expires_at,
        csrf: csrf.current,
      });
      if (!resume) {
        clearClaimResume(window.sessionStorage);
        setPhase("unusable");
        return;
      }
      const saved = saveClaimResume(window.sessionStorage, resume);
      if (!hasUser && !saved) {
        setPhase("unavailable");
        return;
      }
      setClaim({
        claim_id: resume.claim_id,
        expires_at: resume.expires_at,
        app: { display_name: resume.app_display_name },
      });
      setSignedIn(hasUser);
      if (hasUser) await settleSignedInClaim(resume.claim_id, resume.csrf);
      else setPhase("signin");
    })();
  }, []);

  const confirm = useCallback(() => {
    if (!claim) return;
    setPhase("connecting");
    void (async () => {
      let response: Response;
      try {
        response = await fetch("/api/identity/claims/redeem", {
          method: "POST",
          cache: "no-store",
          headers: { "content-type": "application/json", "x-atum-claim-csrf": csrf.current },
          body: JSON.stringify({
            profile: CLAIM_PROFILE,
            claim_id: claim.claim_id,
            confirmation: true,
            idempotency_key: `redeem-${claim.claim_id}`,
          }),
        });
      } catch {
        setPhase("unavailable");
        return;
      }
      const body = await response.json().catch(() => null) as {
        status?: unknown;
        error?: unknown;
      } | null;
      if (response.ok && body?.status === "redeemed") {
        markClaimResumeRedeemed(window.sessionStorage, claim.claim_id);
        const completion = await completeClaim(claim.claim_id, csrf.current);
        if (!completion.body || completion.body.claim_id !== claim.claim_id) {
          setPhase("return-unavailable");
          return;
        }
        setReturnUri(completion.body.return_uri);
        setPhase("connected");
        if (completion.body.auto) navigateToClaimReturn(window.location, completion.body.return_uri);
        return;
      }
      if (response.ok) {
        setPhase("unavailable");
        return;
      }
      if (response.status === 401) {
        // The claim possession binding is still valid; require the user to
        // authenticate again and preserve explicit confirmation after return.
        setSignedIn(false);
        setPhase("signin");
        return;
      }
      if (response.status === 503 || response.status === 429) {
        setPhase("unavailable");
      } else {
        if (response.status === 403) {
          if (body?.error === "membership_inactive") {
            // Root owns idempotent membership/identity bootstrap and returns
            // here through `next`; keep the bounded tab continuation intact.
            setPhase("membership");
            return;
          }
        }
        clearClaimResume(window.sessionStorage);
        setPhase("unusable");
      }
    })();
  }, [claim]);

  const appName = claim?.app.display_name ?? "";

  const switchAccount = useCallback(() => {
    if (!csrf.current || switchingAccount) return;
    setSwitchingAccount(true);
    void (async () => {
      try {
        const response = await fetch("/api/identity/claims/account-switch", {
          method: "POST",
          cache: "no-store",
          headers: { "x-atum-claim-csrf": csrf.current },
        });
        if (!response.ok) {
          setSwitchingAccount(false);
          setPhase("unavailable");
          return;
        }
        navigateToClaimLogin(window.location);
      } catch {
        setSwitchingAccount(false);
        setPhase("unavailable");
      }
    })();
  }, [switchingAccount]);

  return (
    <main className="mx-auto flex min-h-dvh max-w-md flex-col justify-center gap-4 p-6">
      <h1 className="text-lg font-semibold">{copy.title}</h1>
      {phase === "native-return" && <p aria-live="polite" className="text-sm">{copy.nativeReturn}</p>}
      {phase === "checking" && <p aria-live="polite" className="text-sm opacity-70">{copy.checking}</p>}
      {phase === "unusable" && <p className="text-sm opacity-70">{copy.unusable}</p>}
      {phase === "unavailable" && <p className="text-sm opacity-70">{copy.unavailable}</p>}
      {phase === "return-unavailable" && <p className="text-sm opacity-70">{copy.returnUnavailable}</p>}
      {phase === "wrong-account" && (
        <>
          <p className="text-sm opacity-70">{copy.wrongAccount}</p>
          <button
            type="button"
            disabled={switchingAccount}
            onClick={switchAccount}
            className="rounded-md border px-4 py-2 text-sm disabled:opacity-60"
          >
            {copy.switchAccount}
          </button>
        </>
      )}
      {phase === "membership" && (
        <>
          <p className="text-sm opacity-70">{copy.membershipRequired}</p>
          <a href="/?next=%2Flink%2Fclaim" className="rounded-md border px-4 py-2 text-center text-sm">
            {copy.finishSetup}
          </a>
        </>
      )}
      {phase === "connected" && (
        <>
          <p aria-live="polite" className="text-sm">{copy.connected(appName)}</p>
          {returnUri && (
            <a href={returnUri} rel="noreferrer" className="rounded-md border px-4 py-2 text-center text-sm">
              {copy.returnToApp(appName)}
            </a>
          )}
        </>
      )}
      {(phase === "signin" || phase === "ready" || phase === "connecting") && claim && (
        <>
          <p className="text-sm">{copy.prompt(appName)}</p>
          <p className="text-xs opacity-70">{copy.detail}</p>
          {signedIn ? (
            <button
              type="button"
              onClick={confirm}
              disabled={phase === "connecting"}
              className="rounded-md border px-4 py-2 text-sm"
            >
              {phase === "connecting" ? copy.connecting : copy.connect}
            </button>
          ) : (
            // The claim stays pending; signing in returns here and the sealed
            // possession binding is still the one this exchange established.
            <a href="/login?next=%2Flink%2Fclaim" className="rounded-md border px-4 py-2 text-center text-sm">
              {copy.signIn}
            </a>
          )}
          <a
            href="/"
            onClick={() => clearClaimResume(window.sessionStorage)}
            className="text-center text-xs opacity-70"
          >
            {copy.cancel}
          </a>
        </>
      )}
    </main>
  );
}
