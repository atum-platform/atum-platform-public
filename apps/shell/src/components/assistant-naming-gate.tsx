"use client";

import { useCallback, useEffect, useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode } from "react";
import { messages, type Locale } from "@/i18n/messages";

/*
 * Trợ lý's first-open gate.
 *
 * Same contract as the Moon intake gate and the same D4 amendment scoping:
 * this is `absolute inset-0` inside the assistant's own chat pane, never
 * `fixed` over the viewport. The roster, nav rail and every other
 * conversation stay live behind it; switching away dismisses it naturally.
 *
 * Unlike Moon's gate this one is SKIPPABLE. Skipping records a DEFLECTION —
 * the naming question was answered, with no name — and the assistant keeps the
 * product name. It used to persist the generated handle as the display name,
 * so a skipping account's assistant read as `hien-sao-6974` in the roster and
 * chat header, marked as though the person had chosen it.
 *
 * Handle generation mirrors the user-handle generator in lib/identity.ts
 * (adjective-noun-4digits over the same Vietnamese-friendly word lists), so
 * assistant handles read like user handles.
 */

const adjectives = ["an", "binh", "sang", "xanh", "vui", "am", "hien", "minh"];
const nouns = ["sen", "mai", "may", "song", "tre", "thong", "sao", "nang"];

function randomItem(items: readonly string[]) {
  return items[Math.floor(Math.random() * items.length)]!;
}

export function generateAssistantHandle() {
  return `${randomItem(adjectives)}-${randomItem(nouns)}-${Math.floor(1000 + Math.random() * 9000)}`;
}

export function AssistantNamingGate({ locale, defaultAvatar, onComplete }: {
  locale: Locale;
  /* The assistant's current face, rendered as-is inside the avatar well. */
  defaultAvatar: ReactNode;
  onComplete: (profile: { name: string; handle: string; avatarSrc: string | null }) => void;
}) {
  const t = messages[locale].assistantNaming;
  const [name, setName] = useState("");
  // Random values must not be generated during SSR: the server/client values
  // differ and force React to discard the hydrated naming dialog.
  const [handle, setHandle] = useState("");
  const [pending, setPending] = useState(false);
  const [formError, setFormError] = useState("");
  const [entered, setEntered] = useState(false);
  const dialogRef = useRef<HTMLElement | null>(null);
  const priorFocusRef = useRef<HTMLElement | null>(null);
  const closeTimerRef = useRef<number | null>(null);

  const close = useCallback((profile: { name: string; handle: string; avatarSrc: string | null }) => {
    setEntered(false);
    const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    closeTimerRef.current = window.setTimeout(() => onComplete(profile), reducedMotion ? 0 : 220);
  }, [onComplete]);

  useEffect(() => {
    setHandle(generateAssistantHandle());
    priorFocusRef.current = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const frame = window.requestAnimationFrame(() => setEntered(true));
    return () => {
      window.cancelAnimationFrame(frame);
      if (closeTimerRef.current !== null) window.clearTimeout(closeTimerRef.current);
      priorFocusRef.current?.focus();
    };
  }, []);

  useEffect(() => {
    const dialog = dialogRef.current;
    if (!dialog) return;
    (dialog.querySelector<HTMLElement>("input, button:not([disabled])") ?? dialog).focus();
  }, []);

  // Escape is swallowed: the gate is dismissed by submitting or skipping, or
  // by navigating to another conversation — never by the key alone.
  function trapFocus(event: KeyboardEvent<HTMLElement>) {
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      return;
    }
    if (event.key !== "Tab") return;
    const focusable = [...(dialogRef.current?.querySelectorAll<HTMLElement>(
      "button:not([disabled]), input:not([disabled]), [tabindex]:not([tabindex='-1'])",
    ) ?? [])].filter((element) => !element.hasAttribute("hidden"));
    if (focusable.length === 0) { event.preventDefault(); dialogRef.current?.focus(); return; }
    const first = focusable[0]!;
    const last = focusable.at(-1)!;
    if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last.focus(); }
    else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first.focus(); }
  }

  async function persist(finalName: string, skipped = false) {
    if (!finalName && !skipped) return;
    setPending(true);
    setFormError("");
    try {
      /*
       * TODO(backend): only `assistant_name` has a server home today. The
       * unique bot handle and the custom avatar are being added separately —
       * they are shown here and returned to the shell, but deliberately not
       * sent, so nothing claims to have been saved that was not.
       */
      const response = await fetch("/api/assistant/profile", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(skipped ? { skipped: true } : { assistant_name: finalName }),
      }).catch(() => null);
      if (!response?.ok) {
        setFormError(t.submitFailed);
        setPending(false);
        return;
      }
    } catch {
      setFormError(t.submitFailed);
      setPending(false);
      return;
    }
    // TODO(backend): avatarSrc stays null until the upload endpoint lands.
    close({ name: finalName, handle, avatarSrc: null });
  }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const chosen = name.trim();

    // An empty field is not a name. It used to fall back to the generated
    // handle, which reached the roster as though the person had chosen it —
    // the same defect as the old skip path, by a second route.
    void (chosen ? persist(chosen) : persist("", true));
  }

  return (
    <div className={`absolute inset-0 z-40 flex items-center justify-center bg-ink-deep/45 p-0 backdrop-blur-sm transition-opacity duration-200 motion-reduce:transition-none sm:p-5 ${entered ? "opacity-100" : "opacity-0"}`}>
      <section
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby="assistant-naming-title"
        aria-describedby="assistant-naming-description"
        aria-busy={pending}
        tabIndex={-1}
        onKeyDown={trapFocus}
        className={`flex h-full w-full flex-col overflow-hidden bg-card text-ink shadow-[var(--lifted-shadow)] transition-[opacity,transform] duration-200 ease-[var(--ease)] motion-reduce:transition-none sm:h-auto sm:max-h-[min(90dvh,720px)] sm:max-w-md sm:rounded-[var(--r-surface)] sm:border sm:border-line ${entered ? "translate-y-0 scale-100 opacity-100" : "translate-y-3 scale-[.985] opacity-0"}`}
      >
        <header className="shrink-0 px-6 pb-5 pt-6 sm:px-7">
          <p className="label">{t.eyebrow}</p>
          <h2 id="assistant-naming-title" className="mt-2 text-xl font-semibold tracking-[-0.02em]">{t.title}</h2>
          <p id="assistant-naming-description" className="mt-1.5 text-[13px] leading-[1.6] text-ink-soft">{t.description}</p>
        </header>

        <form id="assistant-naming-form" onSubmit={submit} noValidate className="flex-1 overflow-y-auto px-6 pb-2 sm:px-7">
          <div className="flex items-center gap-3.5">
            <span className="grid h-14 w-14 shrink-0 place-items-center overflow-hidden rounded-[18px] bg-avatar text-ink-muted">
              {defaultAvatar}
            </span>
            <div className="min-w-0">
              <p className="text-[13px] font-medium">{t.avatarLabel}</p>
              <p className="mt-0.5 text-[11px] text-ink-faint">{t.avatarHint}</p>
              {/*
                TODO(backend): wire to the assistant avatar upload endpoint.
                Disabled rather than hidden so the affordance is visible and
                honest about not being ready.
              */}
              <button type="button" disabled className="mt-1.5 h-7 rounded-[var(--r-sm)] border border-line-strong bg-card px-2.5 text-[11px] font-medium text-ink-faint">
                {t.changeAvatar}
              </button>
            </div>
          </div>

          <label className="mt-5 block text-[13px] font-medium">
            <span className="mb-1.5 block">{t.nameLabel}</span>
            <input
              name="assistant_name"
              value={name}
              onChange={(event) => { setName(event.target.value); setFormError(""); }}
              maxLength={80}
              autoComplete="off"
              placeholder={t.namePlaceholder}
              className="h-11 w-full rounded-[var(--r-control)] border border-line-strong bg-card px-3 text-sm font-normal placeholder:text-ink-faint hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]"
            />
          </label>

          <div className="mt-4">
            <p className="text-[13px] font-medium">{t.handleLabel}</p>
            <div className="mt-1.5 flex items-center gap-2">
              <span className="flex h-11 min-w-0 flex-1 items-center rounded-[var(--r-control)] border border-line bg-panel px-3 font-mono text-[13px] text-ink-soft">
                <span className="truncate">@{handle || "…"}</span>
              </span>
              {/*
                TODO(backend): regeneration is local until the uniqueness
                check exists server-side; the shown handle is a proposal.
              */}
              <button
                type="button"
                disabled={!handle}
                onClick={() => setHandle(generateAssistantHandle())}
                className="h-11 shrink-0 rounded-[var(--r-control)] border border-line-strong bg-card px-3 text-[12px] font-medium text-ink-soft hover:bg-panel hover:text-ink"
              >
                {t.regenerateHandle}
              </button>
            </div>
            <p className="mt-1.5 text-[11px] leading-[1.5] text-ink-faint">{t.handleHint}</p>
          </div>

          {formError ? <p role="alert" className="mt-4 text-[12px] leading-[1.5] text-danger">{formError}</p> : null}
        </form>

        <footer className="shrink-0 px-6 py-5 sm:px-7">
          <button
            form="assistant-naming-form"
            disabled={pending || !handle}
            className="h-11 w-full rounded-[var(--r-control)] bg-ink text-[13px] font-semibold text-card shadow-[var(--shadow-tile)] hover:bg-ink-deep disabled:bg-avatar disabled:text-ink-faint disabled:shadow-none"
          >
            {pending ? t.submitting : t.submit}
          </button>
          {/* Skipping answers the question without naming anything. */}
          <button
            type="button"
            disabled={pending}
            onClick={() => void persist("", true)}
            className="mt-2 h-10 w-full rounded-[var(--r-control)] text-[12px] font-medium text-ink-muted hover:bg-hover hover:text-ink"
          >
            {t.skip}
          </button>
        </footer>
      </section>
    </div>
  );
}
