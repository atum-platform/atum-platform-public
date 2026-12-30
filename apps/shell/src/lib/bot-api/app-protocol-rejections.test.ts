import { readdirSync, readFileSync } from "node:fs";

import { BOT_API_REJECTION_RULES, classifyBotApiRejection } from "@atum-platform/app-protocol";
import { describe, expect, it } from "vitest";

// The frozen rejection table in @atum-platform/app-protocol must list every 4xx
// description the Bot API can return to an app. This scans the handler sources
// for description literals, so a new or reworded description fails here until
// the table (and its version) is updated in the same review.

const DIR = "src/lib/bot-api";
const STATUS_BY_PREFIX: ReadonlyArray<readonly [string, number]> = [
  ["Bad Request", 400], ["Unauthorized", 401], ["Forbidden", 403], ["Not Found", 404],
  ["Method Not Allowed", 405], ["Conflict", 409], ["Too Many Requests", 429],
];
const PREFIXES = STATUS_BY_PREFIX.map(([prefix]) => prefix).join("|");
// Returned only on host or operator routes, never in reply to an app's bot token.
const HOST_ONLY: ReadonlyMap<string, string> = new Map([
  ["Bad Request", "admin and host JSON bodies (handlers.ts requestJson and handleAdmin*)"],
  ["Forbidden: bot is not available", "0629 refusal on the host ingress route (errors.ts mapRpcError)"],
  ["Forbidden: sender is not admitted", "0629 refusal on the host ingress route (errors.ts mapRpcError)"],
  ["Conflict: lease lost", "webhook and outbound lease completion by host workers (errors.ts mapRpcError)"],
]);

interface Found { text: string; template: boolean; file: string }

function descriptions(): Found[] {
  const found: Found[] = [];
  const files = readdirSync(DIR).filter((file) => file.endsWith(".ts") && !file.endsWith(".test.ts"));
  for (const file of files) {
    const source = readFileSync(`${DIR}/${file}`, "utf8");
    for (const match of source.matchAll(new RegExp(`"((?:${PREFIXES})(?::[^"\\n]*)?)"`, "gu"))) {
      found.push({ text: match[1]!, template: false, file });
    }
    for (const match of source.matchAll(new RegExp(`\`((?:${PREFIXES}):[^\`\\n]*)\``, "gu"))) {
      found.push({ text: match[1]!, template: match[1]!.includes("${"), file });
    }
  }
  return found;
}

const statusOf = (text: string): number => STATUS_BY_PREFIX.find(([prefix]) => text.startsWith(prefix))![1];
const templatePattern = (text: string): RegExp =>
  new RegExp(`^${text.split(/\$\{[^}]*\}/u).map((part) => part.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&")).join(".+")}$`, "u");
const templateHead = (text: string): string => text.slice(0, text.indexOf("${"));

describe("Bot API rejection-reason table", () => {
  const found = descriptions();

  it("finds the description literals it guards", () => {
    expect(found.some((entry) => entry.text === "Bad Request: BUTTON_ROUTE_INVALID")).toBe(true);
    expect(found.some((entry) => entry.text === "Bad Request: can't parse entities")).toBe(true);
  });

  it.each(found.map((entry) => [`${entry.file}: ${entry.text}`, entry] as const))("lists %s", (_label, entry) => {
    if (HOST_ONLY.has(entry.text)) return;
    const status = statusOf(entry.text);
    if (!entry.template) {
      expect(classifyBotApiRejection(status, entry.text), entry.text).toBeDefined();
      return;
    }
    const head = templateHead(entry.text);
    const prefixRule = BOT_API_REJECTION_RULES.some((rule) => rule.match === "prefix" && rule.status === status && rule.description === head);
    const pattern = templatePattern(entry.text);
    const exactRule = BOT_API_REJECTION_RULES.some((rule) => rule.match === "exact" && rule.status === status && pattern.test(rule.description));
    expect(prefixRule || exactRule, entry.text).toBe(true);
  });

  it.each(BOT_API_REJECTION_RULES.map((rule) => [`${rule.status} ${rule.description}`, rule] as const))(
    "has a Shell source for %s",
    (_label, rule) => {
      expect(statusOf(rule.description)).toBe(rule.status);
      const produced = rule.match === "exact"
        ? found.some((entry) => entry.text === rule.description
          || (entry.template && templatePattern(entry.text).test(rule.description)))
        : found.some((entry) => (entry.template ? templateHead(entry.text) : entry.text).startsWith(rule.description)
          && (entry.template ? templateHead(entry.text) === rule.description : entry.text.length > rule.description.length));
      expect(produced, rule.description).toBe(true);
    },
  );
});
