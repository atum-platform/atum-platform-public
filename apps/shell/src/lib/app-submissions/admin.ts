import "server-only";

import { AppIntakeReviewRequestSchema, AppIntakeSubmissionStateSchema } from "@atum-platform/app-protocol";
import { z } from "zod";
import { isAdminUser } from "../admin";
import { IntakeHttpError, UUID_PATTERN, intakeJson, readCappedJson, respondToFailure, zodIssues } from "./http";
import { intakeRpc, withoutReplayed, type IntakeRpcClient } from "./rpc";
import { generateDeveloperToken } from "./tokens";

/**
 * Operator routes, in the look-pack operator pattern (`look-packs/operator.ts`): the actor is
 * `admin:<user id>` from the verified admin session, never from the body; a non-admin sees
 * `not_found`; a mutation needs a same-origin JSON body. `operator_label` is an optional,
 * separate field that never authorizes anything (§2.15).
 */
export interface AdminIntakeDependencies {
  auth: { auth: { getUser(): Promise<{ data: { user: { id: string } | null } }> } } | null;
  service: IntakeRpcClient | null;
  adminIds?: string;
}

const ADMIN_BODY_MAX_BYTES = 4_096;
const label = z.string().trim().min(3).max(200).optional();
const utcMillis = z.string().regex(/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/u);
const DeveloperRequestSchema = z.object({
  principal: z.string().regex(UUID_PATTERN),
  state: z.enum(["active", "suspended"]).optional(),
  operator_label: label,
}).strict();
const TokenRequestSchema = z.object({
  expires_at: utcMillis.nullable().optional(),
  operator_label: label,
  rotate: z.object({
    predecessor_key_id: z.string().regex(/^[A-Za-z0-9]{12}$/u),
    revoke_predecessor_at: utcMillis.nullable().optional(),
  }).strict().optional(),
}).strict();
const RevokeRequestSchema = z.object({ operator_label: label }).strict();

async function operator(dependencies: AdminIntakeDependencies) {
  if (!dependencies.auth || !dependencies.service) throw new IntakeHttpError("temporarily_unavailable");
  const { data: { user } } = await dependencies.auth.auth.getUser();
  if (!user || !isAdminUser(user.id, dependencies.adminIds)) throw new IntakeHttpError("not_found");
  return { client: dependencies.service, actor: `admin:${user.id.toLowerCase()}` };
}

async function adminBody<T>(request: Request, schema: z.ZodType<T>): Promise<T> {
  if (request.headers.get("origin") !== new URL(request.url).origin) {
    throw new IntakeHttpError("invalid_request", { issues: [{ path: "origin", message: "same-origin request required" }] });
  }
  const body = await readCappedJson(request, ADMIN_BODY_MAX_BYTES);
  if (!body.ok) throw body.error;
  const parsed = schema.safeParse(body.value);
  if (!parsed.success) throw new IntakeHttpError("invalid_request", { issues: zodIssues(parsed.error) });
  return parsed.data;
}

async function guarded(handler: () => Promise<Response>): Promise<Response> {
  try { return await handler(); } catch (error) { return respondToFailure(error); }
}

/** `GET /api/admin/apps/submissions[?state=&limit=]` */
export function adminListSubmissions(request: Request, dependencies: AdminIntakeDependencies) {
  return guarded(async () => {
    const { client } = await operator(dependencies);
    const query = new URL(request.url).searchParams;
    const unknown = [...query.keys()].filter((key) => key !== "state" && key !== "limit");
    const state = query.get("state");
    const limit = query.has("limit") ? Number(query.get("limit")) : 100;
    if (unknown.length || (state !== null && !AppIntakeSubmissionStateSchema.safeParse(state).success)
      || !Number.isInteger(limit) || limit < 1 || limit > 100) {
      throw new IntakeHttpError("invalid_request", { issues: [{ path: "query", message: "state must be a submission state; limit 1-100" }] });
    }
    const submissions = await intakeRpc<unknown[]>(client, "app_submission_admin_list", { p_state: state, p_limit: limit });
    return intakeJson({ submissions });
  });
}

/** `GET /api/admin/apps/submissions/{id}`: the full record, manifest and file metadata. */
export function adminReadSubmission(id: string, dependencies: AdminIntakeDependencies) {
  return guarded(async () => {
    const { client } = await operator(dependencies);
    if (!UUID_PATTERN.test(id)) throw new IntakeHttpError("not_found");
    return intakeJson({ submission: await intakeRpc(client, "app_submission_admin_read", { p_submission: id }) });
  });
}

/** `POST /api/admin/apps/submissions/{id}/review` (C1a `AppIntakeReviewRequestSchema`). */
export function adminReviewSubmission(request: Request, id: string, dependencies: AdminIntakeDependencies) {
  return guarded(async () => {
    const { client, actor } = await operator(dependencies);
    if (!UUID_PATTERN.test(id)) throw new IntakeHttpError("not_found");
    const review = await adminBody(request, AppIntakeReviewRequestSchema);
    const result = await intakeRpc<Record<string, unknown>>(client, "app_submission_review", {
      p_admin: actor,
      p_operator_label: review.operator_label ?? null,
      p_submission: id,
      p_decision: review.decision,
      p_reason: review.reason ?? null,
    });
    return intakeJson({ submission: withoutReplayed(result).body });
  });
}

/** `POST /api/admin/apps/developers`: registers a principal as a developer; `state` suspends or restores. */
export function adminUpsertDeveloper(request: Request, dependencies: AdminIntakeDependencies) {
  return guarded(async () => {
    const { client, actor } = await operator(dependencies);
    const input = await adminBody(request, DeveloperRequestSchema);
    const created = await intakeRpc<{ principal: string; state: string; created_at: string; replayed: boolean }>(client,
      "app_developer_create", { p_admin: actor, p_operator_label: input.operator_label ?? null, p_principal: input.principal });
    let state = created.state;
    if (input.state && input.state !== state) {
      state = (await intakeRpc<{ state: string }>(client, "app_developer_set_state", {
        p_admin: actor, p_operator_label: input.operator_label ?? null, p_principal: input.principal, p_state: input.state,
      })).state;
    }
    return intakeJson({ developer: { principal: created.principal, state, created_at: created.created_at } },
      created.replayed ? 200 : 201);
  });
}

/**
 * `POST /api/admin/apps/developers/{principal}/tokens`: issues a token, or rotates one with
 * `rotate` (the predecessor stays valid until `revoke_predecessor_at`, at most 24 hours, or
 * is revoked at once). The clear token is in this response only; the database keeps its digest.
 */
export function adminIssueDeveloperToken(request: Request, principal: string, dependencies: AdminIntakeDependencies) {
  return guarded(async () => {
    const { client, actor } = await operator(dependencies);
    if (!UUID_PATTERN.test(principal)) throw new IntakeHttpError("not_found");
    const input = await adminBody(request, TokenRequestSchema);
    const credential = generateDeveloperToken();
    const common = {
      p_admin: actor,
      p_operator_label: input.operator_label ?? null,
      p_principal: principal,
      p_key_id: credential.keyId,
      p_digest: credential.digest,
      p_expires_at: input.expires_at ?? null,
    };
    const token = input.rotate
      ? await intakeRpc(client, "app_developer_token_rotate", {
          ...common,
          p_predecessor_key_id: input.rotate.predecessor_key_id,
          p_revoke_predecessor_at: input.rotate.revoke_predecessor_at ?? null,
        })
      : await intakeRpc(client, "app_developer_token_issue", common);
    return intakeJson({ token: credential.token, credential: token }, 201);
  });
}

/** `POST /api/admin/apps/tokens/{key_id}/revoke` */
export function adminRevokeDeveloperToken(request: Request, keyId: string, dependencies: AdminIntakeDependencies) {
  return guarded(async () => {
    const { client, actor } = await operator(dependencies);
    if (!/^[A-Za-z0-9]{12}$/u.test(keyId)) throw new IntakeHttpError("not_found");
    const input = await adminBody(request, RevokeRequestSchema);
    const result = await intakeRpc<Record<string, unknown>>(client, "app_developer_token_revoke",
      { p_admin: actor, p_operator_label: input.operator_label ?? null, p_key_id: keyId });
    return intakeJson({ credential: withoutReplayed(result).body });
  });
}
