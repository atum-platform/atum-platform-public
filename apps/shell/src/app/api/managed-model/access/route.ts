import "server-only";

import { createClient } from "@supabase/supabase-js";
import { NextResponse } from "next/server";

import { authorizeDesktop, desktopNoStoreHeaders } from "@/lib/desktop-http";
import { isManagedAccessAlias, managedAccessAlias } from "@/lib/managed-model-edge";
import { getSupabaseConfig } from "@/lib/supabase/config";

export const runtime = "nodejs";
export const maxDuration = 30;

type JsonRecord = Record<string, unknown>;

function isRecord(value: unknown): value is JsonRecord {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function boundedString(value: unknown, maximum: number): string | null {
  return typeof value === "string" && value.length > 0 && value.length <= maximum ? value : null;
}

/** Current funding authority is exclusively the Proton wallet. */
export function projectManagedAccessState(value: unknown, expectedAccessAlias?: string): JsonRecord | null {
  if (!isRecord(value) || value.billing_currency !== "protons") return null;
  const state = boundedString(value.state, 32);
  const accessAlias = boundedString(value.access_alias, 64);
  if (!state || !accessAlias || !isManagedAccessAlias(accessAlias)
      || (expectedAccessAlias && accessAlias !== expectedAccessAlias)) return null;
  const base = { state, access_alias: accessAlias, billing_currency: "protons" };
  if (state === "denied") return { ...base,
    ...(["funding_required", "model_reserved"].includes(String(value.reason)) ? { reason: value.reason } : {}) };
  if (state === "model_unavailable") return base;
  if (!["ready", "insufficient_funds", "service_paused"].includes(state)) return null;
  const aliasVersion = boundedString(value.alias_version, 128);
  const numericKeys = ["available_protons", "held_protons", "next_quote_protons"] as const;
  const numbers = Object.fromEntries(numericKeys.map(key => [key, value[key]]));
  if (!aliasVersion || Object.values(numbers).some(number => typeof number !== "number"
      || !Number.isFinite(number) || number < 0 || number > Number.MAX_SAFE_INTEGER)) return null;
  const displayName = boundedString(value.display_name, 80);
  const displayVersion = boundedString(value.display_version, 16);
  return { ...base, alias_version: aliasVersion,
    ...(displayName && displayVersion ? { display_name: displayName, display_version: displayVersion } : {}), ...numbers };
}

export async function GET(request: Request) {
  const authorization = await authorizeDesktop(request);
  if (authorization.response) return authorization.response;

  const requestedAlias = new URL(request.url).searchParams.get("model") ?? managedAccessAlias;
  if (!isManagedAccessAlias(requestedAlias)) {
    return NextResponse.json({ error: "managed_model_unavailable" }, { status: 404, headers: desktopNoStoreHeaders });
  }

  const config = getSupabaseConfig();
  if (!config) {
    return NextResponse.json(
      { error: "managed_model_unavailable" },
      { status: 503, headers: desktopNoStoreHeaders },
    );
  }

  const bearer = createClient(config.url, config.anonKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
    global: { headers: { Authorization: `Bearer ${authorization.token}` } },
  });
  const { data, error } = await (bearer.schema("atum") as any).rpc("owner_managed_access_state_for_alias", {
    target_access_alias: requestedAlias,
  });

  if (error) {
    const code = error.message === "authentication_required" || /jwt.*expired|expired.*jwt/i.test(error.message)
      ? "authentication_expired"
      : "managed_model_unavailable";
    return NextResponse.json(
      { error: code },
      { status: code === "authentication_expired" ? 401 : 503, headers: desktopNoStoreHeaders },
    );
  }

  const state = projectManagedAccessState(data, requestedAlias);
  if (!state) {
    return NextResponse.json(
      { error: "managed_model_unavailable" },
      { status: 503, headers: desktopNoStoreHeaders },
    );
  }

  return NextResponse.json(state, { status: 200, headers: desktopNoStoreHeaders });
}
