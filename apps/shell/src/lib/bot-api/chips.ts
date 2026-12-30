import "server-only";

import { createHash } from "node:crypto";
import type { SupabaseClient } from "@supabase/supabase-js";
import {
  BOT_API_CHIPS_DEFAULT_TTL_MS,
  BOT_API_CHIPS_MAX_BYTES,
  BOT_API_CHIPS_MAX_TTL_MS,
  chipFillGlyph,
  type BotApiChipIcon,
  type BotApiSetChatChipInput,
} from "@atum/protocol/bot-api";

import { resolveAppRegistration, type AppRegistration } from "@/lib/app-registration";
import { appIdentityById } from "@/lib/app-registry";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { BotApiHttpError } from "./errors";

// Reserve headroom for up to 4 server-generated `instance_id` fields so final
// serialized responses remain strictly within BOT_API_CHIPS_MAX_BYTES (4 KiB).
const PRE_STAMP_MAX_BYTES = BOT_API_CHIPS_MAX_BYTES - 256;

export function isBotApiChipsEmitEnabled(
  env: Record<string, string | undefined> = process.env,
): boolean {
  return env.BOT_API_CHIPS_EMIT === "true";
}

export function isBotApiChipRefreshEmitEnabled(
  env: Record<string, string | undefined> = process.env,
): boolean {
  return isBotApiChipsEmitEnabled(env) && env.BOT_API_CHIP_REFRESH_EMIT === "true";
}

export type ApprovedChatChipsSurface =
  | {
      status: "approved";
      appVersionId: string;
      slug: string;
      iosNonCommerceRouteIds: ReadonlySet<string>;
      routeLabelsById: ReadonlyMap<string, { vi: string; en: string }>;
      /** Operator-reviewed per-chip-id labels (`surface.chip_labels`); iOS route chips only. */
      chipLabelInstanceRoutes?: ReadonlyMap<string, string>;
      chipLabelsById?: ReadonlyMap<string, { vi: string; en: string }>;
      /**
       * `atum.bot-api/1.5`: the reviewed icon of each declared item, projected
       * into the shared glyph vocabulary, that an icon-less chip inherits.
       */
      routeIconsById?: ReadonlyMap<string, BotApiChipIcon>;
    }
  | { status: "forbidden" | "unavailable" };

export type ChatChipsSurfaceResolver = (appId: string) => Promise<ApprovedChatChipsSurface>;

/**
 * Digest-verified version approval resolver for `atum.bot-api/1.3` chat chips.
 *
 * Never trusts deployment JSON alone: delegates to `resolveAppRegistration`,
 * which verifies `atum.apps.status === "active"`, `active_version_id`,
 * `app_versions.status === "approved"`, `conformance_status === "passed"`, and
 * exact `manifest_digest === appRegistrationDigest(registration)`.
 */
export async function resolveApprovedChatChipsSurface(
  appId: string,
  suppliedService?: SupabaseClient | null,
  env: Record<string, string | undefined> = process.env,
): Promise<ApprovedChatChipsSurface> {
  const service = suppliedService !== undefined ? suppliedService : createServiceRoleClient();
  if (!service) return { status: "unavailable" };
  // App id to slug is an identity lookup (plan 2.6): any app the database knows, with the
  // bundle as the fallback for `missing` only. An outage is never "no such app".
  const identity = await appIdentityById(appId, service, env);
  if (identity.status === "unavailable") return { status: "unavailable" };
  if (identity.status === "missing") return { status: "forbidden" };
  const slug = identity.value.slug;

  const resolved = await resolveAppRegistration(slug, service, env);
  if (resolved.status === "temporarily_unavailable") return { status: "unavailable" };
  if (resolved.status !== "ready" || resolved.appId !== appId) return { status: "forbidden" };

  const surface = resolved.registration.surface;
  if (!surface || surface.chat_chips !== true) return { status: "forbidden" };

  const routeLabelsById = new Map<string, { vi: string; en: string }>();
  for (const item of [...surface.panel_menu, ...surface.composer_actions]) {
    if (!routeLabelsById.has(item.id)) {
      routeLabelsById.set(item.id, { vi: item.label_vi, en: item.label_en });
    }
    // An iOS variant has no label of its own: it is reviewed under its parent's.
    if (item.ios_route && !routeLabelsById.has(item.ios_route.id)) {
      routeLabelsById.set(item.ios_route.id, { vi: item.label_vi, en: item.label_en });
    }
  }
  const iosNonCommerceRouteIds = new Set<string>(
    (surface.ios_non_commerce_route_ids ?? []).filter((routeId) => routeLabelsById.has(routeId)),
  );

  return {
    status: "approved",
    appVersionId: resolved.appVersionId,
    slug: resolved.registration.specialist.id,
    iosNonCommerceRouteIds,
    routeLabelsById,
    chipLabelInstanceRoutes: new Map(Object.entries(surface.chip_label_instance_routes ?? {})),
    chipLabelsById: new Map(Object.entries(surface.chip_labels ?? {})),
    routeIconsById: declaredRouteIcons(surface),
  };
}

/**
 * The reviewed icon of every declared item, keyed by the id a chip names:
 * panel and composer routes (an `ios_route` variant inherits its parent's
 * icon), then route starter chips by their target route, then starter chips by
 * their own id. The first declaration wins. A name outside the shared glyph
 * vocabulary, or App-Review-excluded, is skipped: that chip keeps today's
 * icon-less shape rather than a guessed glyph.
 */
export function declaredRouteIcons(
  surface: Pick<NonNullable<AppRegistration["surface"]>, "panel_menu" | "composer_actions" | "starter_chips">,
): Map<string, BotApiChipIcon> {
  const icons = new Map<string, BotApiChipIcon>();
  const add = (id: string | undefined, name: string | undefined) => {
    if (!id || !name || icons.has(id)) return;
    const glyph = chipFillGlyph(name);
    if (glyph) icons.set(id, glyph);
  };
  for (const item of [...surface.panel_menu, ...surface.composer_actions]) {
    add(item.id, item.icon);
    add(item.ios_route?.id, item.icon);
  }
  for (const starter of surface.starter_chips ?? []) {
    if (starter.action.kind === "route") add(starter.action.route_id, starter.icon);
  }
  for (const starter of surface.starter_chips ?? []) add(starter.id, starter.icon);
  return icons;
}

export function collectChipRouteTargets(
  chips: readonly BotApiSetChatChipInput[],
): Array<{ routeId: string; url: string }> {
  const targets: Array<{ routeId: string; url: string }> = [];
  for (const chip of chips) {
    if ("atum_route" in chip) {
      targets.push({ routeId: chip.atum_route.route_id, url: chip.url });
    }
  }
  return targets;
}

export type StoredChatChipDraft =
  | {
      id: string;
      kind: "reply";
      label: string;
      text: string;
      tone: "neutral" | "accent" | "subtle";
      icon?: string;
      expires_at: number;
      dismissible: boolean;
      lang?: string;
    }
  | {
      id: string;
      kind: "route";
      label: string;
      route_id: string;
      start_param?: string;
      url: string;
      tone: "neutral" | "accent" | "subtle";
      icon?: string;
      expires_at: number;
      dismissible: boolean;
      lang?: string;
    }
  | {
      id: string;
      kind: "url";
      label: string;
      url: string;
      tone: "neutral" | "accent" | "subtle";
      icon?: string;
      expires_at: number;
      dismissible: boolean;
      lang?: string;
    };

export interface ComposedChatChips {
  chips: StoredChatChipDraft[];
  contentSha256: string;
  maxExpiresAtIso: string | null;
}

/**
 * `routeIcons` (from the approved surface) fills `icon` on a chip that omits
 * it: a route chip inherits its `atum_route.route_id` icon, a reply chip the
 * icon of its icon-only `route_id`. An explicit `icon` always wins, and an
 * unresolvable id leaves the chip icon-less, exactly as before, and so does an
 * inherited icon that would push the stored payload over its byte budget. The
 * icon-only `route_id` is never stored; `lang` is stored for the read-time label
 * choice, and only the opt-in read (`p_include_langs`, 0627) returns it: the
 * legacy read strips it, so a rolled-back Shell still decodes every row.
 */
export function composeStoredChatChips(
  chips: readonly BotApiSetChatChipInput[],
  nowMs: number = Date.now(),
  routeIcons: ReadonlyMap<string, BotApiChipIcon> = new Map(),
): ComposedChatChips {
  const stored: StoredChatChipDraft[] = [];
  const inheritedIcons: Array<BotApiChipIcon | undefined> = [];
  const hashable: unknown[] = [];
  let maxExpiresAtMs: number | null = null;

  for (const chip of chips) {
    let expiresAtMs: number;
    if (chip.expires_at !== undefined) {
      if (chip.expires_at <= nowMs || chip.expires_at > nowMs + BOT_API_CHIPS_MAX_TTL_MS) {
        throw new BotApiHttpError(400, "Bad Request: invalid parameters");
      }
      expiresAtMs = chip.expires_at;
    } else {
      expiresAtMs = nowMs + BOT_API_CHIPS_DEFAULT_TTL_MS;
    }
    if (maxExpiresAtMs === null || expiresAtMs > maxExpiresAtMs) {
      maxExpiresAtMs = expiresAtMs;
    }

    const iconRouteId = "atum_route" in chip ? chip.atum_route.route_id
      : "atum_reply" in chip ? chip.route_id : undefined;
    inheritedIcons.push(chip.icon ? undefined : iconRouteId ? routeIcons.get(iconRouteId) : undefined);
    const base = {
      id: chip.id,
      label: chip.text,
      tone: chip.tone ?? ("neutral" as const),
      ...(chip.icon ? { icon: chip.icon } : {}),
      expires_at: expiresAtMs,
      dismissible: chip.dismissible ?? false,
      ...(chip.lang ? { lang: chip.lang } : {}),
    };

    // The stored row is bound to the approved app version, so hashing the
    // input (not the filled icon) is exact. The 1.5 keys join the digest only
    // when present, so every pre-1.5 payload keeps its digest.
    const hashBase = {
      id: chip.id,
      label: chip.text,
      tone: chip.tone ?? "neutral",
      icon: chip.icon ?? null,
      explicit_expires_at: chip.expires_at ?? null,
      dismissible: chip.dismissible ?? false,
      ...(chip.lang ? { lang: chip.lang } : {}),
      ...("atum_reply" in chip && chip.route_id ? { icon_route_id: chip.route_id } : {}),
    };

    if ("atum_route" in chip) {
      stored.push({
        ...base,
        kind: "route",
        route_id: chip.atum_route.route_id,
        ...(chip.atum_route.start_param ? { start_param: chip.atum_route.start_param } : {}),
        url: chip.url,
      });
      hashable.push({
        ...hashBase,
        kind: "route",
        route_id: chip.atum_route.route_id,
        start_param: chip.atum_route.start_param ?? null,
        url: chip.url,
      });
    } else if ("atum_reply" in chip) {
      const replyText = chip.atum_reply.text ?? chip.text;
      stored.push({
        ...base,
        kind: "reply",
        text: replyText,
      });
      hashable.push({
        ...hashBase,
        kind: "reply",
        text: replyText,
      });
    } else {
      stored.push({
        ...base,
        kind: "url",
        url: chip.url,
      });
      hashable.push({
        ...hashBase,
        kind: "url",
        url: chip.url,
      });
    }
  }

  let serializedBytes = Buffer.byteLength(JSON.stringify(stored), "utf8");
  if (serializedBytes > PRE_STAMP_MAX_BYTES) {
    throw new BotApiHttpError(400, "Bad Request: chips payload is too large");
  }
  // A filled icon is a server convenience, never a reason to refuse a write the
  // app sized to the budget: each inherited icon is added, in chip order, only
  // while the stored payload stays within it; otherwise that chip stays icon-less.
  inheritedIcons.forEach((icon, index) => {
    if (!icon) return;
    const filled = { ...stored[index]!, icon };
    const grownBytes = serializedBytes
      - Buffer.byteLength(JSON.stringify(stored[index]), "utf8")
      + Buffer.byteLength(JSON.stringify(filled), "utf8");
    if (grownBytes > PRE_STAMP_MAX_BYTES) return;
    stored[index] = filled;
    serializedBytes = grownBytes;
  });

  const contentSha256 = createHash("sha256").update(JSON.stringify(hashable)).digest("hex");
  return {
    chips: stored,
    contentSha256,
    maxExpiresAtIso: maxExpiresAtMs !== null ? new Date(maxExpiresAtMs).toISOString() : null,
  };
}
