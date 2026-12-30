import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";
import { z } from "zod";
import { isAdminUser } from "../admin";
import { readBoundedJson } from "../http-body";
import { NO_STORE_CONTENT_JSON_HEADERS as noStore } from "../http-guards";
import { readPendingLookPackReviews, reviewLookPack, withdrawLookPack } from "./repository";

const UUID = z.string().uuid();
const ReviewSchema = z.object({
  pack_id: UUID,
  version: z.number().int().positive().max(2_147_483_647),
  decision: z.enum(["approve", "reject"]),
  reason: z.enum(["imagery_not_allowed", "imagery_misleading", "imagery_quality"]).optional(),
}).strict().superRefine((value, context) => {
  if ((value.decision === "reject") !== (value.reason !== undefined)) {
    context.addIssue({ code: "custom", path: ["reason"], message: "reason is required exactly for rejection" });
  }
});
const WithdrawSchema = z.object({ pack_id: UUID }).strict();

export interface LookPackOperatorDependencies {
  auth: { auth: { getUser(): Promise<{ data: { user: { id: string } | null } }> } } | null;
  service: SupabaseClient | null;
  adminIds?: string;
}

function json(body: unknown, status = 200) { return new Response(JSON.stringify(body), { status, headers: noStore }); }
function mutationFailure(error: unknown, conflict: "review_failed" | "withdraw_failed") {
  const code = error !== null && typeof error === "object" && "code" in error ? (error as { code?: unknown }).code : null;
  if (code === "P0002") return json({ error: "not_found" }, 404);
  if (code === "PT409") return json({ error: conflict }, 409);
  return json({ error: "temporarily_unavailable" }, 503);
}
async function operator(dependencies: LookPackOperatorDependencies) {
  if (!dependencies.auth || !dependencies.service) return { response: json({ error: "temporarily_unavailable" }, 503) } as const;
  const { data: { user } } = await dependencies.auth.auth.getUser();
  if (!user || !isAdminUser(user.id, dependencies.adminIds)) return { response: json({ error: "not_found" }, 404) } as const;
  return { service: dependencies.service, actor: `admin:${user.id}` } as const;
}
async function boundedJson(request: Request) {
  if (request.headers.get("content-type") !== "application/json"
    || request.headers.get("origin") !== new URL(request.url).origin) return null;
  try {
    return await readBoundedJson(request, 4_096, { checkContentLength: "numeric" });
  } catch {
    return null;
  }
}

export async function listLookPackReviews(dependencies: LookPackOperatorDependencies) {
  const context = await operator(dependencies);
  if ("response" in context) return context.response;
  try { return json({ reviews: await readPendingLookPackReviews(context.service) }); }
  catch { return json({ error: "temporarily_unavailable" }, 503); }
}

export async function applyLookPackReview(request: Request, dependencies: LookPackOperatorDependencies) {
  const context = await operator(dependencies);
  if ("response" in context) return context.response;
  const parsed = ReviewSchema.safeParse(await boundedJson(request));
  if (!parsed.success) return json({ error: "invalid_request" }, 400);
  try {
    return json(await reviewLookPack(context.service, context.actor, {
      packId: parsed.data.pack_id, version: parsed.data.version, decision: parsed.data.decision,
      ...(parsed.data.reason ? { reason: parsed.data.reason } : {}),
    }));
  } catch (error) { return mutationFailure(error, "review_failed"); }
}

export async function applyLookPackWithdraw(request: Request, dependencies: LookPackOperatorDependencies) {
  const context = await operator(dependencies);
  if ("response" in context) return context.response;
  const parsed = WithdrawSchema.safeParse(await boundedJson(request));
  if (!parsed.success) return json({ error: "invalid_request" }, 400);
  try { return json(await withdrawLookPack(context.service, context.actor, parsed.data.pack_id)); }
  catch (error) { return mutationFailure(error, "withdraw_failed"); }
}
