import { createHash } from "node:crypto";

const SHARED_SOURCE = "shared-untrusted-source";

function parseIpv4(text: string): number[] | null {
  if (!/^\d{1,3}(?:\.\d{1,3}){3}$/u.test(text)) return null;
  const octets = text.split(".").map((part) => Number.parseInt(part, 10));
  return octets.every((octet) => octet <= 255) ? octets : null;
}

/**
 * Expands any textual IPv6 form (compressed `::` anywhere, embedded IPv4 tail) into its eight numeric
 * groups. Returns null for anything that is not a well-formed address, including zone ids.
 */
function parseIpv6(raw: string): number[] | null {
  if (raw.length < 2 || raw.length > 45 || !raw.includes(":")) return null;
  let text = raw.toLowerCase();
  const lastColon = text.lastIndexOf(":");
  const tail = text.slice(lastColon + 1);
  if (tail.includes(".")) {
    const octets = parseIpv4(tail);
    if (!octets) return null;
    text = `${text.slice(0, lastColon + 1)}${((octets[0]! << 8) | octets[1]!).toString(16)}:${((octets[2]! << 8) | octets[3]!).toString(16)}`;
  }
  const halves = text.split("::");
  if (halves.length > 2) return null;
  const groups = (part: string): number[] | null => {
    if (part === "") return [];
    const out: number[] = [];
    for (const group of part.split(":")) {
      if (!/^[0-9a-f]{1,4}$/u.test(group)) return null;
      out.push(Number.parseInt(group, 16));
    }
    return out;
  };
  const head = groups(halves[0]!);
  const rest = halves.length === 2 ? groups(halves[1]!) : [];
  if (!head || !rest) return null;
  if (halves.length === 1) return head.length === 8 ? head : null;
  // `::` stands for at least one all-zero group.
  if (head.length + rest.length > 7) return null;
  return [...head, ...new Array<number>(8 - head.length - rest.length).fill(0), ...rest];
}

/**
 * Rate-limit key for the public /j lookup. Follows the repo's other public edges: the client address
 * comes only from a proxy header the platform controls (never `x-forwarded-for`, which a client can
 * append to), configurable by name, `x-real-ip` by default (Vercel sets it). An absent or unusable
 * value, including any malformed address, falls into one shared bucket, which is stricter, not looser.
 * An address is first expanded to its numeric form, so every textual spelling of the same address (or
 * of two addresses in the same /64) lands in the same bucket: IPv6 is bucketed by its /64, an
 * IPv4-mapped IPv6 address by the IPv4 address it carries. The address is hashed, and no token ever
 * appears in a key.
 */
export function inviteLandingSource(headers: Pick<Headers, "get">, env: Record<string, string | undefined> = process.env): string {
  const configured = env.ATUM_INVITE_LANDING_TRUSTED_PROXY_HEADER?.trim().toLowerCase();
  const name = configured && configured !== "x-forwarded-for" && /^[a-z0-9!#$%&'*+.^_`|~-]+$/u.test(configured)
    ? configured : "x-real-ip";
  const raw = headers.get(name)?.trim().split(",")[0]?.trim() ?? "";
  let normalized = SHARED_SOURCE;
  const v4 = parseIpv4(raw);
  const v6 = v4 ? null : parseIpv6(raw);
  if (v4) normalized = v4.join(".");
  else if (v6) {
    const mapped = v6.slice(0, 5).every((group) => group === 0) && v6[5] === 0xffff;
    normalized = mapped
      ? `${v6[6]! >> 8}.${v6[6]! & 255}.${v6[7]! >> 8}.${v6[7]! & 255}`
      : `v6:${v6.slice(0, 4).map((group) => group.toString(16)).join(":")}`;
  }
  return createHash("sha256").update(`atum.invite-landing\0${normalized}`, "utf8").digest("hex").slice(0, 32);
}
