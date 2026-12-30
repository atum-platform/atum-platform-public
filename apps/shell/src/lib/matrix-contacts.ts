import {
  CONTACTS_SCHEMA_VERSION,
  ContactConflictResponseSchema,
  ContactLimitReachedResponseSchema,
  ContactReadResponseSchema,
  ContactRemoveRequestSchema,
  ContactRemoveResponseSchema,
  ContactSaveRequestSchema,
  ContactSaveResponseSchema,
  ContactUpdateRequestSchema,
  ContactUpdateResponseSchema,
  ContactsListResponseSchema,
  type ContactErrorCode,
} from "@atum/protocol";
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
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "./matrix-authority";

export type ContactsAction = "collection" | "item";
export type ContactsParams = { contactId?: string };

const UUID_RE = UUID_LOWER_RE;
const MAX_BODY_BYTES = 16_384;
const RESPONSE_HEADERS = NO_STORE_HEADERS;

const STATUS_ERROR_CODE: Record<number, ContactErrorCode> = {
  400: "invalid",
  401: "unauthenticated",
  403: "denied",
  404: "not_found",
  413: "too_large",
  429: "rate_limited",
  503: "unavailable",
};

export function contactsErrorResponse(
  status: number,
  code?: ContactErrorCode,
  retryAfterSeconds?: number,
): Response {
  const error: ContactErrorCode = code ?? STATUS_ERROR_CODE[status] ?? "unavailable";
  return Response.json(
    { schemaVersion: CONTACTS_SCHEMA_VERSION, error },
    {
      status,
      headers:
        retryAfterSeconds === undefined
          ? RESPONSE_HEADERS
          : { ...RESPONSE_HEADERS, "Retry-After": String(retryAfterSeconds) },
    },
  );
}

const contactsJson = (body: unknown, status = 200): Response => noStoreJson(body, status, RESPONSE_HEADERS);

type ContactsAdmissionConfig = Pick<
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

export function matrixContacts(
  config: ContactsAdmissionConfig,
  mas: Pick<MasAuthority, "introspect">,
  rpc: Rpc,
  enabled: () => boolean = () => process.env.ATUM_MATRIX_CONTACTS_ENABLED === "true",
) {
  const native = nativeDomainAdmission(config);

  return async (
    request: Request,
    action: ContactsAction,
    params: ContactsParams = {},
  ): Promise<Response> => {
    try {
      if (!enabled()) return contactsErrorResponse(404, "not_found");

      if (findForbiddenHeader(request.headers)) return contactsErrorResponse(403, "denied");

      const token = bearerToken(request);
      if (!token) return contactsErrorResponse(401, "unauthenticated");

      if (action === "item" && (!params.contactId || !UUID_RE.test(params.contactId))) {
        return contactsErrorResponse(404, "not_found");
      }
      if (new URL(request.url).search) return contactsErrorResponse(400, "invalid");

      const allowedMethods = action === "collection" ? ["GET", "POST"] : ["GET", "PATCH", "DELETE"];
      if (!allowedMethods.includes(request.method)) {
        return new Response(null, {
          status: 405,
          headers: { ...RESPONSE_HEADERS, Allow: allowedMethods.join(", ") },
        });
      }

      const introspected = validIntrospectedAccessToken(await mas.introspect(token), native.issuer, Date.now() / 1000);
      if (!introspected) {
        return contactsErrorResponse(401, "unauthenticated");
      }

      const transport = resolveMatrixTransport(config, introspected.client_id);
      if (!transport) return contactsErrorResponse(403, "denied");

      const identity = introspectedRequestIdentity(
        introspected,
        native,
        token,
        request.headers.get("x-atum-matrix-authorization"),
      );

      // Parse and strictly validate mutating bodies before calling the database.
      let saveInput: ReturnType<typeof ContactSaveRequestSchema.safeParse> | undefined;
      let updateInput: ReturnType<typeof ContactUpdateRequestSchema.safeParse> | undefined;
      let removeInput: ReturnType<typeof ContactRemoveRequestSchema.safeParse> | undefined;

      if (action === "collection" && request.method === "POST") {
        saveInput = ContactSaveRequestSchema.safeParse(await readBoundedJson(request, MAX_BODY_BYTES));
        if (!saveInput.success) return contactsErrorResponse(400, "invalid");
      } else if (action === "item" && request.method === "PATCH") {
        updateInput = ContactUpdateRequestSchema.safeParse(await readBoundedJson(request, MAX_BODY_BYTES));
        if (!updateInput.success) return contactsErrorResponse(400, "invalid");
      } else if (action === "item" && request.method === "DELETE") {
        removeInput = ContactRemoveRequestSchema.safeParse(await readBoundedJson(request, MAX_BODY_BYTES));
        if (!removeInput.success) return contactsErrorResponse(400, "invalid");
      }

      // 0680 single-RPC path with wrapper-scoped 42883/PGRST202 fallback to 2-RPC legacy path.
      const callContacts = async (
        admittedArgs: Record<string, unknown>,
        legacyRpc: string,
        legacyArgsForOwner: (ownerPrincipal: string) => Record<string, unknown>,
      ): Promise<Record<string, unknown> | null> => {
        try {
          return asRecord(await rpc("matrix_contacts_admitted", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
            ...admittedArgs,
          }));
        } catch (error) {
          if (!isMissingAdmittedRpcError("matrix_contacts_admitted", error)) throw error;
        }
        const owner = asRecord(
          await rpc("matrix_resolve_principal", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
          }),
        );
        const ownerPrincipal = typeof owner?.principal === "string" ? owner.principal : null;
        if (!ownerPrincipal || !UUID_RE.test(ownerPrincipal)) {
          return null;
        }
        return asRecord(await rpc(legacyRpc, legacyArgsForOwner(ownerPrincipal)));
      };

      if (action === "collection" && request.method === "GET") {
        const result = await callContacts(
          { p_operation: "list" },
          "contact_list",
          (ownerPrincipal) => ({ p_owner: ownerPrincipal }),
        );
        if (!result || result.outcome !== "ok") return contactsErrorResponse(503, "unavailable");
        const wire = ContactsListResponseSchema.safeParse({
          schemaVersion: CONTACTS_SCHEMA_VERSION,
          bookRevision: result.bookRevision,
          contacts: result.contacts,
        });
        if (!wire.success) return contactsErrorResponse(503, "unavailable");
        return contactsJson(wire.data, 200);
      }

      if (action === "item" && request.method === "GET") {
        const result = await callContacts(
          { p_operation: "read", p_contact_id: params.contactId },
          "contact_read",
          (ownerPrincipal) => ({ p_owner: ownerPrincipal, p_contact_id: params.contactId }),
        );
        if (!result) return contactsErrorResponse(503, "unavailable");
        if (result.outcome === "not_found") return contactsErrorResponse(404, "not_found");
        if (result.outcome !== "ok") return contactsErrorResponse(503, "unavailable");
        const wire = ContactReadResponseSchema.safeParse({
          schemaVersion: CONTACTS_SCHEMA_VERSION,
          bookRevision: result.bookRevision,
          contact: result.contact,
        });
        if (!wire.success) return contactsErrorResponse(503, "unavailable");
        return contactsJson(wire.data, 200);
      }

      if (action === "collection" && request.method === "POST" && saveInput?.success) {
        const result = await callContacts(
          {
            p_operation: "save",
            p_expected_revision: saveInput.data.expectedBookRevision,
            p_subject_mxid: saveInput.data.subject.matrixUser,
            p_alias: saveInput.data.alias ?? null,
            p_relationship: saveInput.data.relationship ?? null,
            p_note: saveInput.data.note ?? null,
            p_via: transport,
          },
          "contact_save",
          (ownerPrincipal) => ({
            p_owner: ownerPrincipal,
            p_expected_book_revision: saveInput.data.expectedBookRevision,
            p_subject_mxid: saveInput.data.subject.matrixUser,
            p_alias: saveInput.data.alias ?? null,
            p_relationship: saveInput.data.relationship ?? null,
            p_note: saveInput.data.note ?? null,
            p_via: transport,
          }),
        );
        if (!result) return contactsErrorResponse(503, "unavailable");
        if (result.outcome === "ok") {
          const wire = ContactSaveResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            bookRevision: result.bookRevision,
            contact: result.contact,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 201);
        }
        if (result.outcome === "conflict") {
          const wire = ContactConflictResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            error: "conflict",
            scope: result.scope,
            current: result.current,
            bookRevision: result.bookRevision,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 409);
        }
        if (result.outcome === "limit_reached") {
          const wire = ContactLimitReachedResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            error: "limit_reached",
            limit: result.limit,
            bookRevision: result.bookRevision,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 409);
        }
        if (result.outcome === "subject_unavailable") {
          return contactsErrorResponse(404, "subject_unavailable");
        }
        return contactsErrorResponse(503, "unavailable");
      }

      if (action === "item" && request.method === "PATCH" && updateInput?.success) {
        const patch: Record<string, string | null> = {};
        if (updateInput.data.alias !== undefined) patch.alias = updateInput.data.alias;
        if (updateInput.data.relationship !== undefined) patch.relationship = updateInput.data.relationship;
        if (updateInput.data.note !== undefined) patch.note = updateInput.data.note;

        const result = await callContacts(
          {
            p_operation: "update",
            p_contact_id: params.contactId,
            p_expected_revision: updateInput.data.expectedRevision,
            p_patch: patch,
            p_via: transport,
          },
          "contact_update",
          (ownerPrincipal) => ({
            p_owner: ownerPrincipal,
            p_contact_id: params.contactId,
            p_expected_revision: updateInput.data.expectedRevision,
            p_patch: patch,
            p_via: transport,
          }),
        );
        if (!result) return contactsErrorResponse(503, "unavailable");
        if (result.outcome === "ok") {
          const wire = ContactUpdateResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            bookRevision: result.bookRevision,
            contact: result.contact,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 200);
        }
        if (result.outcome === "conflict") {
          const wire = ContactConflictResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            error: "conflict",
            scope: result.scope,
            current: result.current,
            bookRevision: result.bookRevision,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 409);
        }
        if (result.outcome === "not_found") {
          return contactsErrorResponse(404, "not_found");
        }
        return contactsErrorResponse(503, "unavailable");
      }

      if (action === "item" && request.method === "DELETE" && removeInput?.success) {
        const result = await callContacts(
          {
            p_operation: "remove",
            p_contact_id: params.contactId,
            p_expected_revision: removeInput.data.expectedRevision,
          },
          "contact_remove",
          (ownerPrincipal) => ({
            p_owner: ownerPrincipal,
            p_contact_id: params.contactId,
            p_expected_revision: removeInput.data.expectedRevision,
          }),
        );
        if (!result) return contactsErrorResponse(503, "unavailable");
        if (result.outcome === "ok") {
          const wire = ContactRemoveResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            bookRevision: result.bookRevision,
            contactId: result.contactId,
            removed: result.removed,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 200);
        }
        if (result.outcome === "conflict") {
          const wire = ContactConflictResponseSchema.safeParse({
            schemaVersion: CONTACTS_SCHEMA_VERSION,
            error: "conflict",
            scope: result.scope,
            current: result.current,
            bookRevision: result.bookRevision,
          });
          if (!wire.success) return contactsErrorResponse(503, "unavailable");
          return contactsJson(wire.data, 409);
        }
        if (result.outcome === "not_found") {
          return contactsErrorResponse(404, "not_found");
        }
        return contactsErrorResponse(503, "unavailable");
      }

      return contactsErrorResponse(503, "unavailable");
    } catch (error) {
      if (error instanceof MatrixAuthorityError) {
        // Conflicts must always carry typed `current` from SQL; never emit a bare 409.
        const status = error.status === 409 ? 503 : error.status;
        return contactsErrorResponse(status, undefined, error.retryAfterSeconds);
      }
      return contactsErrorResponse(503, "unavailable");
    }
  };
}
