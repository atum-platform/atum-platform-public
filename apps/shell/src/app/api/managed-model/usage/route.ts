import "server-only";

import { createClient } from "@supabase/supabase-js";
import { NextResponse } from "next/server";

import { authorizeDesktop, desktopNoStoreHeaders } from "@/lib/desktop-http";
import { isManagedAccessAlias } from "@/lib/managed-model-edge";
import { managedServingModelName } from "@/lib/managed-model-display";
import { getSupabaseConfig } from "@/lib/supabase/config";

export const runtime = "nodejs";
export const maxDuration = 30;

const TURN_STATES = new Set([
  "reserved",
  "dispatched",
  "settled",
  "reconciliation_pending",
  "expired",
  "corrected",
  "revoked",
]);

const DEFAULT_LIMIT = 20;
const MAX_LIMIT = 50;

type JsonRecord = Record<string, unknown>;

function isRecord(value: unknown): value is JsonRecord {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function boundedString(value: unknown, maximum: number): string | null {
  return typeof value === "string" && value.length > 0 && value.length <= maximum ? value : null;
}

function nonnegativeSafeInteger(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

/**
 * Project one caller-owned turn onto the stable client shape. Fails closed on
 * any malformed field so a database drift never leaks an unexpected value.
 */
export function projectManagedUsageTurn(value: unknown): JsonRecord | null {
  if (!isRecord(value)) return null;

  const reservationId = boundedString(value.reservation_id, 64);
  const accessAlias = value.access_alias;
  const status = boundedString(value.status, 32);
  const startedAt = boundedString(value.started_at, 64);

  if (!reservationId || !isManagedAccessAlias(accessAlias) || !status || !TURN_STATES.has(status) || !startedAt) {
    return null;
  }

  const counters = ["quoted_microcredits", "provider_calls", "prompt_tokens", "cache_hit_tokens", "completion_tokens"] as const;
  const numbers: JsonRecord = {};
  for (const key of counters) {
    const number = nonnegativeSafeInteger(value[key]);
    if (number === null) return null;
    numbers[key] = number;
  }

  let actual: number | null = null;
  if (value.actual_microcredits !== undefined && value.actual_microcredits !== null) {
    actual = nonnegativeSafeInteger(value.actual_microcredits);
    if (actual === null) return null;
  }

  let settledAt: string | null = null;
  if (value.settled_at !== undefined && value.settled_at !== null) {
    settledAt = boundedString(value.settled_at, 64);
    if (!settledAt) return null;
  }

  return {
    reservation_id: reservationId,
    access_alias: accessAlias,
    display_name: managedServingModelName(value.provider_model),
    status,
    actual_microcredits: actual,
    ...numbers,
    started_at: startedAt,
    settled_at: settledAt,
  };
}

export function projectManagedUsageHistory(value: unknown): JsonRecord[] | null {
  if (!Array.isArray(value) || value.length > MAX_LIMIT) return null;
  const turns: JsonRecord[] = [];
  for (const entry of value) {
    const turn = projectManagedUsageTurn(entry);
    if (!turn) return null;
    turns.push(turn);
  }
  return turns;
}

function requestedLimit(request: Request): number {
  const raw = new URL(request.url).searchParams.get("limit");
  const parsed = raw === null ? DEFAULT_LIMIT : Number.parseInt(raw, 10);
  if (!Number.isSafeInteger(parsed)) return DEFAULT_LIMIT;
  return Math.min(MAX_LIMIT, Math.max(1, parsed));
}

export async function GET(request: Request) {
  const authorization = await authorizeDesktop(request);
  if (authorization.response) return authorization.response;

  const config = getSupabaseConfig();
  if (!config) {
    return NextResponse.json({ error: "managed_model_unavailable" }, { status: 503, headers: desktopNoStoreHeaders });
  }

  const bearer = createClient(config.url, config.anonKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
    global: { headers: { Authorization: `Bearer ${authorization.token}` } },
  });
  const { data, error } = await (bearer.schema("atum") as any).rpc("owner_managed_usage_history", {
    target_limit: requestedLimit(request),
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

  const turns = projectManagedUsageHistory(data);
  if (!turns) {
    return NextResponse.json({ error: "managed_model_unavailable" }, { status: 503, headers: desktopNoStoreHeaders });
  }

  return NextResponse.json({ turns }, { status: 200, headers: desktopNoStoreHeaders });
}
