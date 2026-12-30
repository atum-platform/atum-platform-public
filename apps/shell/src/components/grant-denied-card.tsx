"use client";

import { useEffect, useId, useState } from "react";

import { DeferredStatus } from "./deferred-status";

export type GrantDeniedCardCopy = {
  grantDenied: (app: string) => string;
  grantAppAccess: (app: string) => string;
  grantNotNow: string;
  grantOffline: string;
};

export function GrantDeniedCard({ turnKey, messageElementId, appName, copy, onGrant }: {
  turnKey: string;
  messageElementId: string;
  appName: string;
  copy: GrantDeniedCardCopy;
  onGrant: () => void;
}) {
  const [dismissed, setDismissed] = useState(false);
  const [online, setOnline] = useState(() => typeof navigator === "undefined" || navigator.onLine !== false);
  const [announcementRevision, setAnnouncementRevision] = useState(0);
  const offlineId = useId();

  useEffect(() => setDismissed(false), [turnKey]);
  useEffect(() => {
    const markOnline = () => setOnline(true);
    const markOffline = () => setOnline(false);
    window.addEventListener("online", markOnline);
    window.addEventListener("offline", markOffline);
    return () => {
      window.removeEventListener("online", markOnline);
      window.removeEventListener("offline", markOffline);
    };
  }, []);

  if (dismissed) return null;
  return (
    <section className="mt-2 rounded-[var(--r-card)] border border-line bg-sunk p-3 text-xs leading-relaxed text-ink">
      <p>{copy.grantDenied(appName)}</p>
      {!online ? <p id={offlineId} className="mt-2 text-ink-muted">{copy.grantOffline}</p> : null}
      <DeferredStatus message={online ? copy.grantDenied(appName) : `${copy.grantDenied(appName)} ${copy.grantOffline}`} revision={announcementRevision} />
      <div className="mt-3 flex flex-wrap gap-2">
        <button
          type="button"
          aria-disabled={!online}
          aria-describedby={!online ? offlineId : undefined}
          onClick={() => { if (online) onGrant(); else setAnnouncementRevision((current) => current + 1); }}
          className="min-h-11 rounded-lg border border-line-strong bg-card px-3 font-semibold aria-disabled:opacity-50"
        >
          {copy.grantAppAccess(appName)}
        </button>
        <button
          type="button"
          onClick={() => {
            setDismissed(true);
            window.requestAnimationFrame(() => document.getElementById(messageElementId)?.focus());
          }}
          className="min-h-11 rounded-lg px-3 font-semibold text-ink-muted"
        >
          {copy.grantNotNow}
        </button>
      </div>
    </section>
  );
}
