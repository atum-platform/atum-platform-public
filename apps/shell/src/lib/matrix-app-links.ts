import "server-only";
import { APP_LINK_HTTPS_CALLBACK_ORIGIN, APP_LINK_CALLBACK_PATH_PREFIX, AppLinkConfirmRequestSchema,
  AppLinkConnectRequestSchema, AppSlugSchema } from "@atum/protocol";
import { MatrixAuthorityError, type MatrixAppLinks, type Rpc } from "./matrix-authority";
import { type AppRegistrationResolution } from "./app-registration";
import { linkInitiationStartUrl, mintLinkInitiationTicket, linkInitiationTokenHash } from "./link-initiation";
import { inactiveAppConnection, projectAppConnectionState } from "./app-link-state";
import { UUID_PATTERN } from "./claims";
import { settleAppIdLookup, type AppIdLookup } from "./app-identity-lookup";

function redirectMatchesTransport(redirect: string, transport: "desktop" | "ios"): boolean {
  const ios = redirect.startsWith(`${APP_LINK_HTTPS_CALLBACK_ORIGIN}${APP_LINK_CALLBACK_PATH_PREFIX}`);
  return transport === "ios" ? ios : !ios;
}

// MAS authentication is performed once by matrixDomainHandler. This adapter
// selects product data and calls the same canonical link/outbox authority.
// `deliverLifecycleSoon` starts delivering the lifecycle event a confirm or
// withdrawal just queued, after the response; the app-lifecycle cron is the backstop.
export function matrixAppLinks(rpc: Rpc, resolve: (slug: string) => Promise<AppRegistrationResolution>,
  enabled: () => boolean, knownAppId: AppIdLookup,
  deliverLifecycleSoon: () => void = () => {}): MatrixAppLinks {
  // The link is already committed when this runs, so scheduling trouble must not fail the request.
  const scheduleLifecycleDelivery = () => {
    try { deliverLifecycleSoon(); } catch { console.error("app lifecycle delivery could not be scheduled"); }
  };
  // Identity, not capability (plan 2.6): status and withdrawal work for a disabled,
  // withdrawn or unpinned app. `missing` stays 403 as before; an outage is 503.
  const requireAppId = async (slug: string) => {
    const lookup = await settleAppIdLookup(knownAppId, slug);
    if (lookup.status === "unavailable") throw new MatrixAuthorityError(503);
    if (lookup.status === "missing") throw new MatrixAuthorityError(403);
    return lookup.appId;
  };
  return async (owner, resource, input, transport) => {
    // Rollback stops new enrollment, not an authenticated owner's withdrawal or
    // cleanup read. Turning the entire MAS domain off still disables all routes.
    if (!enabled() && resource.action !== "disconnect" && resource.action !== "connection") throw new MatrixAuthorityError(503);
    if (!AppSlugSchema.safeParse(resource.slug).success) throw new MatrixAuthorityError(400);
    if (resource.action !== "connection") {
      if (!input || typeof input !== "object" || Array.isArray(input)) throw new MatrixAuthorityError(400);
      if (resource.action === "confirm") {
        if (!AppLinkConfirmRequestSchema.safeParse(input).success) throw new MatrixAuthorityError(400);
      } else if (resource.action === "connect") {
        const parsed = AppLinkConnectRequestSchema.safeParse(input);
        if (!parsed.success || !redirectMatchesTransport(parsed.data.redirect_uri, transport)) throw new MatrixAuthorityError(400);
      } else if (Object.keys(input).length !== 0) throw new MatrixAuthorityError(400);
    }
    // Withdrawal must not depend on an active app/version or launch eligibility.
    if (resource.action === "disconnect") {
      const appId = await requireAppId(resource.slug);
      const result = await rpc("matrix_member_disconnect_app_account", { target_principal: owner.principal, target_app_id: appId });
      if (result?.state !== "never_linked" && result?.state !== "unlinked") throw new MatrixAuthorityError(503);
      if (result.state === "unlinked") scheduleLifecycleDelivery();
      return { state: result.state };
    }
    if (resource.action === "connection") {
      const appId = await requireAppId(resource.slug);
      const args = { target_principal: owner.principal, target_app_id: appId };
      const status = await rpc("matrix_app_connection_state", args);
      const connection = status?.state === "unavailable" && status.reason === "app_inactive"
        ? inactiveAppConnection(await rpc("app_owner_link_states", args), appId)
        : projectAppConnectionState(status);
      const initiation = await rpc("matrix_app_link_status", args);
      if ("error" in connection || !initiation) throw new MatrixAuthorityError(503);
      return { connection, initiation, app: { slug: resource.slug } };
    }
    const registration = await resolve(resource.slug);
    if (registration.status !== "ready") throw new MatrixAuthorityError(503);
    const args = { target_principal: owner.principal, target_app_id: registration.appId };
    if (resource.action === "connect") {
      if (!registration.registration.connection?.authorizeUrl) throw new MatrixAuthorityError(403);
      const pair = mintLinkInitiationTicket();
      const authorize_url = linkInitiationStartUrl(pair.ticket, pair.providerAttempt);
      if (!authorize_url) throw new MatrixAuthorityError(503);
      const issued = await rpc("matrix_issue_app_link_initiation_v2", { ...args, candidate_origin: transport,
        candidate_ticket_hash: pair.ticketHash, candidate_provider_attempt_hash: pair.providerAttemptHash,
        candidate_redirect_uri: (input as { redirect_uri: string }).redirect_uri,
        ticket_ttl_seconds: 120, binding_ttl_seconds: 1800 });
      if (typeof issued?.initiation_id !== "string" || !UUID_PATTERN.test(issued.initiation_id)) throw new MatrixAuthorityError(503);
      return { authorize_url, initiation_id: issued.initiation_id };
    }
    if (resource.action === "confirm") {
      const parsed = AppLinkConfirmRequestSchema.parse(input);
      const proof = { ...args, target_initiation_id: parsed.initiation_id,
        candidate_return_code_hash: linkInitiationTokenHash(parsed.return_code) };
      const result = "consent_provenance" in parsed
        ? await rpc("matrix_confirm_app_link_guarded", { ...proof, candidate_origin: transport,
          candidate_disclosure_version: parsed.consent_provenance.chat.disclosure_version,
          candidate_exact_pair_source: parsed.consent_provenance.exact_pair.source })
        : await rpc("matrix_confirm_app_link", proof);
      if (!result?.installation_id || !result?.redeemed_at) throw new MatrixAuthorityError(503);
      // Provider delivery is separate. Do not return "ready" or a launch here.
      scheduleLifecycleDelivery();
      return { status: "confirmed" };
    }
  };
}
