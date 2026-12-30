import { z } from "zod";
import { WorkDesktopPeerHostClearRequestSchema, companyWorkCanonicalJson, companyWorkSha256Hex } from "@atum/protocol";
import type { Rpc } from "./matrix-authority.ts";

/**
 * The one check behind every request an enrolled Mac signs with its identity key. Each contract keeps its own signed
 * domain, envelope and freshness rule; what they share is here: the body digest, and the registry's current key.
 */
export const deviceIdentityRow = z.object({
  deviceServiceId: WorkDesktopPeerHostClearRequestSchema.shape.deviceServiceId,
  enrollmentEpoch: z.number().int().min(1),
  identityKey: z.string().min(1),
  identityKeyId: z.string().length(43),
  state: z.enum(["active", "revoked"]),
}).strict();
export type DeviceIdentity = z.infer<typeof deviceIdentityRow>;

/** The digest is recomputed from the body the platform received, never trusted from the proof. */
export function signedBodyMatches(body: Record<string, unknown>, digest: string): boolean {
  try {
    return companyWorkSha256Hex(companyWorkCanonicalJson(body)) === digest;
  } catch {
    return false;
  }
}

/**
 * The owner's Mac when it is still enrolled at the epoch it claims and its stored identity key signed the request,
 * else null. A registry failure throws: an outage is never read as a removed Mac.
 */
export async function provenDeviceIdentity(
  rpc: Rpc,
  owner: string,
  claim: { deviceServiceId: string; enrollmentEpoch: number },
  signedBy: (identityKey: string) => boolean,
): Promise<DeviceIdentity | null> {
  const device = deviceIdentityRow.safeParse(await rpc("work_phone_device_identity", {
    p_owner: owner,
    p_device_service: claim.deviceServiceId,
  }));
  return device.success
    && device.data.deviceServiceId === claim.deviceServiceId
    && device.data.state === "active"
    && device.data.enrollmentEpoch === claim.enrollmentEpoch
    && signedBy(device.data.identityKey)
    ? device.data : null;
}
