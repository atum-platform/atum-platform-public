/**
 * The durable addressed-mentions carrier. This is deliberately a small
 * structural parser: authorization, current assistant names, and target
 * availability belong to the database enqueue RPC.
 */
export const ADDRESSED_MENTIONS_CONTRACT = "atum.addressed-mentions/1";
export const ADDRESSED_MENTION_CARDINALITY = 8;

export type AddressedMentionTarget =
  | { type: "assistant"; id: string }
  | { type: "specialist"; id: string };

export type AddressedMention = {
  target: AddressedMentionTarget;
  revision: number;
  start_offset: number;
  end_offset: number;
};

export type AddressedMentions = {
  contract: typeof ADDRESSED_MENTIONS_CONTRACT;
  targets: AddressedMention[];
};

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SPECIALIST_PATTERN = /^[a-z][a-z0-9-]{0,63}$/;

function object(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function exactKeys(value: Record<string, unknown>, expected: readonly string[]): boolean {
  const keys = Object.keys(value);
  return keys.length === expected.length && keys.every((key) => expected.includes(key));
}

function target(value: unknown): AddressedMentionTarget | null {
  if (!object(value) || !exactKeys(value, ["type", "id"])) return null;
  if (value.type === "assistant" && typeof value.id === "string" && UUID_PATTERN.test(value.id)) {
    return { type: "assistant", id: value.id };
  }
  if (value.type === "specialist" && typeof value.id === "string" && SPECIALIST_PATTERN.test(value.id)) {
    return { type: "specialist", id: value.id };
  }
  return null;
}

/**
 * Parses the explicit carrier without interpreting a target's name. Repeated
 * target identities are intentional: one selected assistant can occur at
 * more than one span, and the server coalesces that to one delivery job.
 */
export function parseAddressedMentions(value: unknown): AddressedMentions | null {
  if (!object(value) || !exactKeys(value, ["contract", "targets"])
    || value.contract !== ADDRESSED_MENTIONS_CONTRACT || !Array.isArray(value.targets)
    || value.targets.length < 1 || value.targets.length > ADDRESSED_MENTION_CARDINALITY) return null;

  const parsed: AddressedMention[] = [];
  let previousEnd = -1;
  for (const item of value.targets) {
    if (!object(item) || !exactKeys(item, ["target", "revision", "start_offset", "end_offset"])) return null;
    const parsedTarget = target(item.target);
    const revision = item.revision;
    const start = item.start_offset;
    const end = item.end_offset;
    if (!parsedTarget || typeof revision !== "number" || typeof start !== "number" || typeof end !== "number"
      || !Number.isSafeInteger(revision) || !Number.isSafeInteger(start) || !Number.isSafeInteger(end)) return null;
    if (revision < 1 || start < 0 || end <= start || start < previousEnd) return null;
    parsed.push({
      target: parsedTarget,
      revision,
      start_offset: start,
      end_offset: end,
    });
    previousEnd = end;
  }
  return { contract: ADDRESSED_MENTIONS_CONTRACT, targets: parsed };
}

/** Offsets are Unicode code points in the final, trimmed durable content. */
export function mentionsFitContent(mentions: AddressedMentions, content: string): boolean {
  const length = [...content.trim()].length;
  return mentions.targets.every((mention) => mention.end_offset <= length);
}
