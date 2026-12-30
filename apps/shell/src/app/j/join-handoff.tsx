"use client";

import { useEffect, useState } from "react";

import type { InviteLanguage } from "@/lib/invite-landing-copy";
import { resolveJoin, type JoinLookup } from "@/lib/invite-join";

import { JoinView } from "./join-view";

/**
 * Reads the bearer from `location.hash` (or the legacy `/j/<token>` path, which it rewrites to the
 * fragment form at once) after hydration, keeps it in memory only, and shows the join card. The
 * token is never sent anywhere except the body of the POST lookup and the `atum://` link.
 */
export function JoinHandoff({ initialLanguage, origin }: { initialLanguage: InviteLanguage; origin: string }) {
  const [language, setLanguage] = useState(initialLanguage);
  const [state, setState] = useState<{ token: string | null; landing: JoinLookup | "reading" }>({ token: null, landing: "reading" });
  useEffect(() => {
    let live = true;
    void resolveJoin({
      location: { hash: window.location.hash, pathname: window.location.pathname },
      replaceUrl: (url) => window.history.replaceState(null, "", url),
    }).then((next) => { if (live) setState(next); });
    return () => { live = false; };
  }, []);
  return <JoinView language={language} landing={state.landing} token={state.token} origin={origin} onLanguage={setLanguage} />;
}
