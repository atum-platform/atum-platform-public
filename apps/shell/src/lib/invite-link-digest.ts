import { createHmac } from "node:crypto";

/** The keyed digest the database stores for an invite bearer (company-workspace/1.2). Null on a bad pepper. */
export function inviteLinkTokenDigest(token: string, pepper: string | undefined): string | null {
  if (pepper === undefined || Buffer.byteLength(pepper, "utf8") < 32 || /[\r\n\0]/.test(pepper)) return null;
  return createHmac("sha256", pepper).update(`atum.company-workspace/1.2\0${token}`, "utf8").digest("hex");
}
