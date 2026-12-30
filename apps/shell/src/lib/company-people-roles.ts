import {
  COMPANY_PEOPLE_ROLES_SCHEMA_VERSION,
  CompanyMemberDescriptionConflictResponseSchema,
  CompanyMemberDescriptionPatchRequestSchema,
  CompanyMemberDescriptionPatchResponseSchema,
  CompanyPeopleRolesResponseSchema,
  type CompanyPeopleRolesErrorCode,
} from "@atum/protocol";
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "./matrix-authority";
import { HttpBodyTooLargeError, readBoundedJson as readBoundedJsonBody } from "./http-body.ts";
import {
  NO_STORE_HEADERS,
  UUID_LOWER_RE,
  asPlainObject as asRecord,
  bearerToken,
  findForbiddenHeader,
  isMissingAdmittedRpcError,
  noStoreJson,
  resolveMatrixTransport,
  validIntrospectedAccessToken,
} from "./http-guards.ts";

export type CompanyPeopleRolesAction = "people-roles" | "description";
export type CompanyPeopleRolesParams = { companyId: string; memberRef?: string };

const UUID_RE = UUID_LOWER_RE;
const MEMBER_REF_RE = /^[A-Za-z0-9_-]{43}$/u;
const MAX_BODY_BYTES = 16_384;
const RESPONSE_HEADERS = NO_STORE_HEADERS;

const STATUS_ERROR_CODE: Record<number, CompanyPeopleRolesErrorCode> = {
  400: "invalid",
  401: "unauthenticated",
  403: "denied",
  404: "not_found",
  413: "too_large",
  429: "rate_limited",
  503: "unavailable",
};

export function companyPeopleRolesErrorResponse(
  status: number,
  code?: CompanyPeopleRolesErrorCode,
  retryAfterSeconds?: number,
): Response {
  const error: CompanyPeopleRolesErrorCode = code ?? STATUS_ERROR_CODE[status] ?? "unavailable";
  return Response.json(
    { schemaVersion: COMPANY_PEOPLE_ROLES_SCHEMA_VERSION, error },
    {
      status,
      headers:
        retryAfterSeconds === undefined
          ? RESPONSE_HEADERS
          : { ...RESPONSE_HEADERS, "Retry-After": String(retryAfterSeconds) },
    },
  );
}

const peopleRolesJson = (body: unknown, status = 200): Response => noStoreJson(body, status, RESPONSE_HEADERS);

type PeopleRolesAdmissionConfig = Pick<
  MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId"
>;

async function readBoundedJson(request: Request, maxBytes: number): Promise<unknown> {
  try {
    return await readBoundedJsonBody(request, maxBytes, {
      checkContentLength: "decimal",
      requireBody: true,
      requireNonEmpty: true,
    });
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new MatrixAuthorityError(413);
    throw new MatrixAuthorityError(400);
  }
}

export function companyPeopleRoles(
  config: PeopleRolesAdmissionConfig,
  mas: Pick<MasAuthority, "introspect">,
  rpc: Rpc,
  enabled: () => boolean = () =>
    process.env.ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED === "true",
) {
  const native = nativeDomainAdmission(config);

  return async (
    request: Request,
    action: CompanyPeopleRolesAction,
    params: CompanyPeopleRolesParams,
  ): Promise<Response> => {
    try {
      if (!enabled()) return companyPeopleRolesErrorResponse(404, "not_found");

      if (findForbiddenHeader(request.headers)) return companyPeopleRolesErrorResponse(403, "denied");

      const token = bearerToken(request);
      if (!token) {
        return companyPeopleRolesErrorResponse(401, "unauthenticated");
      }

      if (!UUID_RE.test(params.companyId)) {
        return companyPeopleRolesErrorResponse(404, "not_found");
      }
      if (action === "description" && (!params.memberRef || !MEMBER_REF_RE.test(params.memberRef))) {
        return companyPeopleRolesErrorResponse(404, "not_found");
      }
      if (new URL(request.url).search) {
        return companyPeopleRolesErrorResponse(400, "invalid");
      }

      const allowedMethods = action === "people-roles" ? ["GET"] : ["PATCH"];
      if (!allowedMethods.includes(request.method)) {
        return new Response(null, {
          status: 405,
          headers: { ...RESPONSE_HEADERS, Allow: allowedMethods.join(", ") },
        });
      }

      const introspected = validIntrospectedAccessToken(await mas.introspect(token), native.issuer, Date.now() / 1000);
      if (!introspected) {
        return companyPeopleRolesErrorResponse(401, "unauthenticated");
      }

      const transport = resolveMatrixTransport(config, introspected.client_id);
      if (!transport) return companyPeopleRolesErrorResponse(403, "denied");

      const identity = introspectedRequestIdentity(
        introspected,
        native,
        token,
        request.headers.get("x-atum-matrix-authorization"),
      );

      let patchInput:
        | ReturnType<typeof CompanyMemberDescriptionPatchRequestSchema.safeParse>
        | undefined;
      if (action === "description" && request.method === "PATCH") {
        patchInput = CompanyMemberDescriptionPatchRequestSchema.safeParse(
          await readBoundedJson(request, MAX_BODY_BYTES),
        );
        if (!patchInput.success) {
          return companyPeopleRolesErrorResponse(400, "invalid");
        }
        if (
          patchInput.data.reportsTo !== undefined &&
          patchInput.data.reportsTo !== null &&
          patchInput.data.reportsTo === params.memberRef
        ) {
          return companyPeopleRolesErrorResponse(400, "invalid");
        }
      }

      const callPeopleRoles = async (
        admittedArgs: Record<string, unknown>,
        legacyRpc: string,
        legacyArgsForActor: (actorPrincipal: string) => Record<string, unknown>,
      ): Promise<Record<string, unknown> | null> => {
        try {
          return asRecord(await rpc("company_people_roles_admitted", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
            p_company: params.companyId,
            ...admittedArgs,
          }));
        } catch (error) {
          if (!isMissingAdmittedRpcError("company_people_roles_admitted", error)) throw error;
        }
        const actor = asRecord(
          await rpc("matrix_resolve_principal", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
          }),
        );
        const actorPrincipal = typeof actor?.principal === "string" ? actor.principal : null;
        if (!actorPrincipal || !UUID_RE.test(actorPrincipal)) {
          return null;
        }
        return asRecord(await rpc(legacyRpc, legacyArgsForActor(actorPrincipal)));
      };

      if (action === "people-roles" && request.method === "GET") {
        const result = await callPeopleRoles(
          { p_operation: "read" },
          "company_people_roles_read",
          (actorPrincipal) => ({
            p_actor: actorPrincipal,
            p_company: params.companyId,
          }),
        );
        if (!result || result.outcome !== "ok") {
          return companyPeopleRolesErrorResponse(503, "unavailable");
        }
        const wire = CompanyPeopleRolesResponseSchema.safeParse({
          schemaVersion: COMPANY_PEOPLE_ROLES_SCHEMA_VERSION,
          companyId: result.companyId,
          viewer: result.viewer,
          snapshotDigest: result.snapshotDigest,
          people: result.people,
        });
        if (!wire.success) {
          return companyPeopleRolesErrorResponse(503, "unavailable");
        }
        return peopleRolesJson(wire.data, 200);
      }

      if (action === "description" && request.method === "PATCH" && patchInput?.success) {
        const patch: Record<string, string | null> = {};
        if (patchInput.data.title !== undefined) patch.title = patchInput.data.title;
        if (patchInput.data.reportsTo !== undefined) patch.reportsTo = patchInput.data.reportsTo;

        const result = await callPeopleRoles(
          {
            p_operation: "write",
            p_member_ref: params.memberRef,
            p_expected_revision: patchInput.data.expectedRevision,
            p_patch: patch,
          },
          "company_member_description_write",
          (actorPrincipal) => ({
            p_actor: actorPrincipal,
            p_company: params.companyId,
            p_member_ref: params.memberRef,
            p_expected_revision: patchInput.data.expectedRevision,
            p_patch: patch,
          }),
        );
        if (!result) return companyPeopleRolesErrorResponse(503, "unavailable");
        if (result.outcome === "ok") {
          const wire = CompanyMemberDescriptionPatchResponseSchema.safeParse({
            schemaVersion: COMPANY_PEOPLE_ROLES_SCHEMA_VERSION,
            companyId: result.companyId,
            description: result.description,
          });
          if (!wire.success) return companyPeopleRolesErrorResponse(503, "unavailable");
          return peopleRolesJson(wire.data, 200);
        }
        if (result.outcome === "conflict") {
          const wire = CompanyMemberDescriptionConflictResponseSchema.safeParse({
            schemaVersion: COMPANY_PEOPLE_ROLES_SCHEMA_VERSION,
            error: "conflict",
            scope: result.scope,
            current: result.current,
          });
          if (!wire.success) return companyPeopleRolesErrorResponse(503, "unavailable");
          return peopleRolesJson(wire.data, 409);
        }
        if (result.outcome === "not_found") {
          return companyPeopleRolesErrorResponse(404, "not_found");
        }
        return companyPeopleRolesErrorResponse(503, "unavailable");
      }

      return companyPeopleRolesErrorResponse(503, "unavailable");
    } catch (error) {
      if (error instanceof MatrixAuthorityError) {
        // Conflicts must always carry typed `current` from SQL; never emit a bare 409.
        const status = error.status === 409 ? 503 : error.status;
        return companyPeopleRolesErrorResponse(status, undefined, error.retryAfterSeconds);
      }
      return companyPeopleRolesErrorResponse(503, "unavailable");
    }
  };
}
