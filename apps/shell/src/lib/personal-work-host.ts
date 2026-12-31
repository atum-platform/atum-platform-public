import { createHash, createPublicKey, randomBytes, verify } from "node:crypto";
import { canonicalJson, PERSONAL_ADMISSION_PROFILE as profile, PersonalHostSchema } from "@atum/protocol";
import { z } from "zod";

const hash = (value: string) => createHash("sha256").update(value);
const challenge = z.strictObject({
  challenge: z.string().regex(/^[0-9a-f]{64}$/u),
  connectionId: PersonalHostSchema.shape.environmentId,
});
const response = z.strictObject({
  host: PersonalHostSchema,
  signature: z.string().regex(/^[A-Za-z0-9_-]{86}$/u),
});
type Host = z.infer<typeof PersonalHostSchema>;
type Challenge = z.infer<typeof challenge>;

/** A trusted local reference to one authenticated Work transport. Enrollment is
 * resolved independently. Never construct this object from a request or tool. */
export interface PersonalWorkConnection {
  readonly connectionId: string;
  readonly environmentId: string;
  readonly environmentKeyPem: string;
  current(): boolean;
  probe(input: Readonly<Challenge>, signal: AbortSignal): Promise<unknown>;
}

export function personalLaunchFingerprint(host: Host, connectionId: string, inputDigest: string,
  providerBindingSha256: string): string {
  return hash(canonicalJson({ profile, host, connectionId, inputDigest, providerBindingSha256 })).digest("hex");
}

/** Pure byte check for the personal host. 0641 hashes the normalized PEM text.
 * The company relay's binary key digest belongs to a different contract. */
export function verifyPersonalProbe(pin: Pick<PersonalWorkConnection, "environmentId" | "environmentKeyPem">,
  input: Challenge, value: unknown): Host | null {
  try {
    const request = challenge.parse(input);
    const { host, signature } = response.parse(value);
    const key = createPublicKey(pin.environmentKeyPem);
    const pem = key.export({ format: "pem", type: "spki" }).toString().trim();
    if (key.asymmetricKeyType !== "ed25519" || pem !== pin.environmentKeyPem ||
        host.environmentId !== pin.environmentId || hash(pem).digest("hex") !== host.environmentKeySha256) return null;
    const sig = Buffer.from(signature, "base64url");
    const bytes = profile + ":probe\n" + canonicalJson({ ...request, host });
    return sig.toString("base64url") === signature && verify(null, hash(bytes).digest(), key, sig)
      ? Object.freeze(host) : null;
  } catch {
    return null;
  }
}

/** Re-prove possession before each phase. No command, message, provider or
 * receipt is included in the probe. Do not hold a database lock on network I/O. */
export async function probePersonalWork(peer: PersonalWorkConnection) {
  const { connectionId, environmentId, environmentKeyPem } = peer;
  const current = () => peer.connectionId === connectionId && peer.environmentId === environmentId &&
    peer.environmentKeyPem === environmentKeyPem && peer.current() === true;
  if (!current()) return null;
  const input = Object.freeze(challenge.parse({ connectionId, challenge: randomBytes(32).toString("hex") }));
  const control = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const limit = new Promise<null>(resolve => {
      timer = setTimeout(() => { control.abort(); resolve(null); }, 3000);
    });
    const value = await Promise.race([peer.probe(input, control.signal), limit]);
    if (!value || !current()) return null;
    const host = verifyPersonalProbe({ environmentId, environmentKeyPem }, input, value);
    if (!host) return null;
    return { host, connectionId, current, workPrincipal: "personal-document:" + host.environmentId };
  } finally {
    clearTimeout(timer);
  }
}
