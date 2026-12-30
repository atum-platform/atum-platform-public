"use client";

import { useCallback, useEffect, useRef, useState, type FormEvent, type KeyboardEvent } from "react";
import { messages, type Locale } from "@/i18n/messages";
import { Avatar } from "@/components/identity";
import type { IntakeFieldName, SpecialistConfig } from "@/lib/specialists/config";

type Phase = "loading" | "form" | "error";
type IntakeValues = Record<IntakeFieldName, string>;
type FieldErrors = Partial<Record<IntakeFieldName, string>>;

const emptyValues: IntakeValues = {
  preferred_name: "",
  dob: "",
  birth_time: "",
  birth_city: "",
  gender: "",
};

const intakeFields = new Set<IntakeFieldName>(["preferred_name", "dob", "birth_time", "birth_city", "gender"]);

export const INTAKE_REQUIRED_EVENT = "atum:intake-required";

export function signalIntakeRequired(specialist: string) {
  window.dispatchEvent(new CustomEvent(INTAKE_REQUIRED_EVENT, { detail: { specialist } }));
}

export function IntakeGate({ specialist, userId, locale, authConfigured, onComplete }: {
  specialist: SpecialistConfig;
  userId: string | null;
  locale: Locale;
  authConfigured: boolean;
  onComplete: () => void;
}) {
  const [phase, setPhase] = useState<Phase>("loading");
  const [values, setValues] = useState<IntakeValues>(emptyValues);
  const [fieldErrors, setFieldErrors] = useState<FieldErrors>({});
  const [formError, setFormError] = useState("");
  const [pending, setPending] = useState(false);
  const [entered, setEntered] = useState(false);
  const dialogRef = useRef<HTMLElement | null>(null);
  const priorFocusRef = useRef<HTMLElement | null>(null);
  const closeTimerRef = useRef<number | null>(null);
  const t = messages[locale].intake;

  const closeGate = useCallback(() => {
    setEntered(false);
    const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    closeTimerRef.current = window.setTimeout(onComplete, reducedMotion ? 0 : 220);
  }, [onComplete]);

  const loadStatus = useCallback(async (signal?: AbortSignal) => {
    if (!authConfigured || !userId) {
      if (!authConfigured) setPhase("error");
      return;
    }
    setPhase("loading");
    setFormError("");
    try {
      const response = await fetch(`/api/specialists/${encodeURIComponent(specialist.id)}/intake?user_id=${encodeURIComponent(userId)}`, {
        cache: "no-store",
        ...(signal ? { signal } : {}),
      });
      const body = await response.json().catch(() => null) as { complete?: boolean } | null;
      if (!response.ok || typeof body?.complete !== "boolean") {
        setPhase("error");
        return;
      }
      if (body.complete) {
        closeGate();
        return;
      }
      setPhase("form");
    } catch (error) {
      if (!(error instanceof DOMException && error.name === "AbortError")) setPhase("error");
    }
  }, [authConfigured, closeGate, specialist.id, userId]);

  useEffect(() => {
    const controller = new AbortController();
    void loadStatus(controller.signal);
    return () => controller.abort();
  }, [loadStatus]);

  useEffect(() => {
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
    const firstControl = dialog.querySelector<HTMLElement>("input, select, button:not([disabled])");
    (firstControl ?? dialog).focus();
  }, [phase]);

  function focusFirstInvalid() {
    window.requestAnimationFrame(() => dialogRef.current?.querySelector<HTMLElement>("[aria-invalid='true']")?.focus());
  }

  function trapFocus(event: KeyboardEvent<HTMLElement>) {
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      return;
    }
    if (event.key !== "Tab") return;
    const focusable = [...(dialogRef.current?.querySelectorAll<HTMLElement>(
      "button:not([disabled]), input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex='-1'])",
    ) ?? [])].filter((element) => !element.hasAttribute("hidden"));
    if (focusable.length === 0) { event.preventDefault(); dialogRef.current?.focus(); return; }
    const first = focusable[0]!;
    const last = focusable.at(-1)!;
    if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last.focus(); }
    else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first.focus(); }
  }

  function updateField(name: IntakeFieldName, value: string) {
    setValues((current) => ({ ...current, [name]: value }));
    setFieldErrors((current) => ({ ...current, [name]: undefined }));
    setFormError("");
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const missing = Object.fromEntries(
      specialist.intake!.fields.filter((field) => !values[field.name].trim()).map((field) => [field.name, t.required]),
    ) as FieldErrors;
    if (Object.keys(missing).length > 0) { setFieldErrors(missing); focusFirstInvalid(); return; }

    setPending(true);
    setFieldErrors({});
    setFormError("");
    try {
      const response = await fetch(`/api/specialists/${encodeURIComponent(specialist.id)}/intake`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(values),
      });
      const body = await response.json().catch(() => null) as { complete?: boolean; error?: string; field?: string } | null;
      if (response.ok && body?.complete === true) {
        closeGate();
        return;
      }
      if (body?.field && intakeFields.has(body.field as IntakeFieldName)) {
        setFieldErrors({ [body.field]: body.error || t.submitFailed });
        focusFirstInvalid();
      } else {
        setFormError(body?.error || t.submitFailed);
      }
    } catch {
      setFormError(t.submitFailed);
    } finally {
      setPending(false);
    }
  }

  const fieldLabel: Record<IntakeFieldName, string> = {
    preferred_name: t.preferredName,
    dob: t.dob,
    birth_time: t.birthTime,
    birth_city: t.birthCity,
    gender: t.gender,
  };

  return (
    <div className={`absolute inset-0 z-40 flex items-center justify-center bg-ink-deep/45 p-0 backdrop-blur-sm transition-opacity duration-200 motion-reduce:transition-none sm:p-5 ${entered ? "opacity-100" : "opacity-0"}`}>
      <section
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby="intake-title"
        aria-describedby="intake-description"
        aria-busy={phase === "loading" || pending}
        tabIndex={-1}
        onKeyDown={trapFocus}
        className={`flex h-full w-full flex-col overflow-hidden bg-card text-ink shadow-[var(--lifted-shadow)] transition-[opacity,transform] duration-200 ease-[cubic-bezier(.2,.8,.2,1)] motion-reduce:transition-none sm:h-auto sm:max-h-[min(90dvh,760px)] sm:max-w-xl sm:rounded-[20px] sm:border sm:border-line ${entered ? "translate-y-0 scale-100 opacity-100" : "translate-y-3 scale-[.985] opacity-0"}`}
      >
        <header className="shrink-0 px-5 pb-5 pt-6 sm:px-7">
          <div className="flex items-center gap-3">
            {/*
              One verified badge implementation across the app: the corner
              overlay from shell-layout, on the --verify token. This header
              previously carried a second, brighter gold (raw bg-amber-400).
            */}
            <Avatar
              size={48}
              accent={specialist.accent ?? null}
              src={specialist.avatarSrc ?? null}
              glyph={specialist.avatar ?? null}
              verifiedLabel={specialist.verified ? messages[locale].shell.verified : null}
              ringClass="ring-card"
            />
            <div className="min-w-0">
              <p className="label">{t.eyebrow}</p>
              <p className="mt-1 font-semibold">{specialist.name}</p>
              {specialist.subtitle ? <p className="text-[11px] italic text-ink-muted">{specialist.subtitle[locale]}</p> : null}
            </div>
          </div>
          <h2 id="intake-title" className="mt-5 text-xl font-semibold tracking-[-0.02em]">{t.title(specialist.name)}</h2>
          <p id="intake-description" className="mt-1.5 text-[13px] leading-[1.6] text-ink-soft">{t.description}</p>
        </header>

        <div className="flex-1 overflow-y-auto px-5 py-5 sm:px-7 sm:py-6">
          {phase === "loading" ? (
            <div role="status" className="flex min-h-48 flex-col items-center justify-center text-center">
              <span aria-hidden className="history-loader-dot mb-3" />
              <p className="text-sm text-ink-muted">{t.loading}</p>
            </div>
          ) : null}
          {phase === "error" ? (
            <div role="alert" className="flex min-h-48 flex-col items-center justify-center text-center">
              <p className="max-w-sm text-sm leading-6 text-ink-muted">{t.loadFailed}</p>
              <button type="button" onClick={() => void loadStatus()} className="mt-4 h-11 rounded-xl border border-line-strong px-5 text-sm font-semibold hover:bg-hover">{t.retry}</button>
            </div>
          ) : null}
          {phase === "form" ? (
            <form id="specialist-intake-form" onSubmit={submit} noValidate className="grid grid-cols-1 gap-4 sm:grid-cols-2">
              {specialist.intake!.fields.map((field) => {
                const error = fieldErrors[field.name];
                const errorId = `intake-${field.name}-error`;
                const wide = field.name === "preferred_name" || field.name === "birth_city";
                return (
                  <label key={field.name} className={`block text-sm font-medium ${wide ? "sm:col-span-2" : ""}`}>
                    <span className="mb-1.5 block">{fieldLabel[field.name]}</span>
                    {field.type === "select" ? (
                      <select
                        name={field.name}
                        value={values[field.name]}
                        onChange={(event) => updateField(field.name, event.target.value)}
                        aria-invalid={Boolean(error)}
                        aria-describedby={error ? errorId : undefined}
                        className={`h-12 w-full rounded-xl border bg-card px-3 ${error ? "border-danger ring-2 ring-red-100" : "border-line-strong hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]"}`}
                      >
                        <option value="">{t.genderPlaceholder}</option>
                        {field.options?.map((option) => <option key={option.value} value={option.value}>{option.label[locale]}</option>)}
                      </select>
                    ) : (
                      <input
                        name={field.name}
                        type={field.type}
                        value={values[field.name]}
                        onChange={(event) => updateField(field.name, event.target.value)}
                        autoComplete={field.name === "preferred_name" ? "name" : field.name === "birth_city" ? "address-level2" : "off"}
                        placeholder={field.name === "preferred_name" ? t.preferredNamePlaceholder : field.name === "birth_city" ? t.birthCityPlaceholder : undefined}
                        aria-invalid={Boolean(error)}
                        aria-describedby={error ? errorId : undefined}
                        className={`h-12 w-full rounded-xl border bg-card px-3 ${error ? "border-danger ring-2 ring-red-100" : "border-line-strong hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]"}`}
                      />
                    )}
                    {error ? <span id={errorId} className="mt-1.5 block text-xs leading-5 text-danger">{error}</span> : null}
                  </label>
                );
              })}
              {formError ? <p role="alert" className="text-sm leading-5 text-danger sm:col-span-2">{formError}</p> : null}
            </form>
          ) : null}
        </div>

        {phase === "form" ? (
          <footer className="shrink-0 border-t border-line bg-card px-5 py-4 sm:px-7">
            <button form="specialist-intake-form" disabled={pending} className="h-12 w-full rounded-xl bg-ink text-sm font-semibold text-card shadow-[var(--bubble-shadow)] hover:bg-ink-deep hover:shadow-[var(--lifted-shadow)] disabled:bg-panel disabled:text-ink-muted disabled:shadow-none">
              {pending ? t.submitting : t.submit}
            </button>
          </footer>
        ) : null}
      </section>
    </div>
  );
}
