import { z } from "zod";

export const WORK_DESKTOP_PEER_CONTRACT = "atum.work-desktop-peer/1";
export const WORK_DESKTOP_PEER_ASSERTION_TYP = "atum-work-desktop-peer+jwt";
export const WORK_DESKTOP_PEER_LIMITS = {
  maxRouteEpoch: 999_999_999,
  maxHostTtlMs: 3_600_000,
  assertionTtlSeconds: 90,
  allowedEndpointSuffixes: [".atumplatform.com", ".trycloudflare.com"],
} as const;

// Match the original bytes. URL normalization would hide explicit :443, paths and userinfo.
export function isAllowedWorkDesktopPeerEndpoint(value: string): boolean {
  if (!value.startsWith("https://")) return false;
  const host = value.slice(8);
  return host.length <= 253
    && WORK_DESKTOP_PEER_LIMITS.allowedEndpointSuffixes.some(suffix => host.endsWith(suffix))
    && URL.canParse(value) && new URL(value).origin === value
    && host.split(".").every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/u.test(label));
}

export const WorkDesktopPeerEndpointSchema = z.string().refine(isAllowedWorkDesktopPeerEndpoint);
const uuid = z.string().regex(/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u);
const epoch = z.int().nonnegative();
const route = z.int().min(1).max(WORK_DESKTOP_PEER_LIMITS.maxRouteEpoch);
const host = {
  routeEpoch: route,
  environmentId: uuid,
  endpoint: WorkDesktopPeerEndpointSchema,
  expiresAtMs: z.int().positive(),
};

export const WorkDesktopPeerHostSetRequestSchema = z.strictObject({
  operation: z.literal("work_desktop_peer_host_set"), deviceServiceId: uuid, ...host,
});
export const WorkDesktopPeerHostSetResponseSchema = z.strictObject({
  ok: z.literal(true), deviceServiceId: uuid, enrollmentEpoch: epoch, ...host,
});
export const WorkDesktopPeerHostClearRequestSchema = z.strictObject({
  operation: z.literal("work_desktop_peer_host_clear"), deviceServiceId: uuid,
});
export const WorkDesktopPeerHostClearResponseSchema = z.strictObject({
  ok: z.literal(true), cleared: z.boolean(),
});
export const WorkDesktopPeersReadRequestSchema = z.strictObject({
  operation: z.literal("work_desktop_peers_read"), deviceServiceId: uuid,
});
export const WorkDesktopPeerEntrySchema = z.strictObject({
  deviceServiceId: uuid,
  displayName: z.string().min(1),
  enrollmentEpoch: epoch,
  livenessState: z.enum(["online", "sleeping", "offline"]),
  lastSeenAt: z.iso.datetime().nullable(),
  reachable: z.boolean(),
  endpoint: host.endpoint.nullable(),
  environmentId: uuid.nullable(),
  routeEpoch: route.nullable(),
  expiresAtMs: host.expiresAtMs.nullable(),
}).refine(peer => {
  const advertised = peer.endpoint !== null;
  return [peer.environmentId, peer.routeEpoch, peer.expiresAtMs].every(value => (value !== null) === advertised)
    && peer.reachable === (advertised && peer.livenessState === "online");
});
export const WorkDesktopPeersReadResponseSchema = z.strictObject({
  revision: z.string().min(1), peers: z.array(WorkDesktopPeerEntrySchema),
});
export const WorkDesktopPeerAssertionMintRequestSchema = z.strictObject({
  operation: z.literal("work_desktop_peer_assertion_mint"), deviceServiceId: uuid, targetDeviceServiceId: uuid,
});
export const WorkDesktopPeerAssertionMintResponseSchema = z.strictObject({
  assertion: z.string().regex(/^[\w-]+\.[\w-]+\.[\w-]+$/u),
  expiresAt: z.int().positive(),
  endpoint: host.endpoint,
  environmentId: uuid,
  targetDeviceServiceId: uuid,
  targetEnrollmentEpoch: epoch,
  targetRouteEpoch: route,
});
export const WorkDesktopPeerRequestSchema = z.discriminatedUnion("operation", [
  WorkDesktopPeerHostSetRequestSchema, WorkDesktopPeerHostClearRequestSchema,
  WorkDesktopPeersReadRequestSchema, WorkDesktopPeerAssertionMintRequestSchema,
]);

export const WorkDesktopPeerAssertionClaimsSchema = z.strictObject({
  iss: z.string().refine(value => value.startsWith("https://") && URL.canParse(value) && new URL(value).origin === value),
  aud: z.string(),
  sub: uuid,
  iat: epoch,
  exp: epoch,
  jti: uuid,
  caller: z.strictObject({ id: uuid, epoch }),
  target: z.strictObject({ id: uuid, epoch, route }),
  env: uuid,
}).refine(c => c.aud === "atum-work-desktop-peer:" + c.target.id && c.caller.id !== c.target.id
  && c.exp - c.iat === WORK_DESKTOP_PEER_LIMITS.assertionTtlSeconds);

export type WorkDesktopPeerHostSetRequest = z.infer<typeof WorkDesktopPeerHostSetRequestSchema>;
export type WorkDesktopPeerHostSetResponse = z.infer<typeof WorkDesktopPeerHostSetResponseSchema>;
export type WorkDesktopPeerHostClearRequest = z.infer<typeof WorkDesktopPeerHostClearRequestSchema>;
export type WorkDesktopPeerHostClearResponse = z.infer<typeof WorkDesktopPeerHostClearResponseSchema>;
export type WorkDesktopPeersReadRequest = z.infer<typeof WorkDesktopPeersReadRequestSchema>;
export type WorkDesktopPeersReadResponse = z.infer<typeof WorkDesktopPeersReadResponseSchema>;
export type WorkDesktopPeerEntry = z.infer<typeof WorkDesktopPeerEntrySchema>;
export type WorkDesktopPeerAssertionMintRequest = z.infer<typeof WorkDesktopPeerAssertionMintRequestSchema>;
export type WorkDesktopPeerAssertionMintResponse = z.infer<typeof WorkDesktopPeerAssertionMintResponseSchema>;
export type WorkDesktopPeerAssertionClaims = z.infer<typeof WorkDesktopPeerAssertionClaimsSchema>;
