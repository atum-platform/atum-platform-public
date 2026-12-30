import {
  COMPANY_FUNDING_WIRE_HEADER,
  COMPANY_FUNDING_WIRE_VALUE,
} from "@atum/protocol";

/**
 * The actions `POST /api/matrix/v1/companies/{companyId}/{action}` serves; any
 * other answers 404 before authentication. The shell middleware must admit each
 * one, which middleware.matrix-routes.test.ts checks member by member.
 */
export const MATRIX_COMPANY_ROUTE_ACTIONS: ReadonlySet<string> = new Set<string>([
  "invite", "accept", "remove-member", "leave", "create-project", "project-member", "funding",
  "role-change", "policy", "invitations", "set-avatar",
]);

export function hasCompanyFundingV2(request: Request): boolean {
  return request.headers.get(COMPANY_FUNDING_WIRE_HEADER) === COMPANY_FUNDING_WIRE_VALUE;
}

export function companyFundingNotFound(): Response {
  return new Response('{"error":"matrix_404"}', {
    status: 404,
    headers: {
      "Cache-Control": "no-store",
      "Content-Type": "application/json",
      "Referrer-Policy": "no-referrer",
      "X-Content-Type-Options": "nosniff",
      Vary: COMPANY_FUNDING_WIRE_HEADER,
    },
  });
}
