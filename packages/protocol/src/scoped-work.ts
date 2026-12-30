import { z } from "zod";

// A turn capability addresses one live conversation. Work targets, endpoints,
// model choices and credentials are never accepted from the agent.
const uuid = z.string().regex(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u);
const id = z.string().regex(/^[^\s\p{Cc}]{1,256}$/u);
const position = z.number().int().nonnegative();
const turn = {
  room: z.string().regex(/^![^\s]{2,511}$/u),
  event: z.string().regex(/^\$[^\s]{1,511}$/u),
  capabilityDigest: z.string().regex(/^[a-f0-9]{64}$/u),
};
const granted = { ...turn, grantId: uuid };

export const ScopedWorkRequest = z.discriminatedUnion("phase", [
  z.strictObject({
    ...turn, phase: z.literal("start"),
    message: z.string().min(1).max(120_000).refine(value => !value.includes("\0")),
  }),
  z.strictObject({ ...granted, phase: z.literal("wait"), timeoutMs: position.max(8000) }),
  z.strictObject({
    ...granted, phase: z.literal("read"),
    view: z.enum(["messages", "activity"]),
    limit: z.number().int().min(1).max(16),
    beforePosition: position.optional(), itemId: id.optional(), textOffset: position.optional(),
  }),
  z.strictObject({ ...granted, phase: z.literal("interrupt") }),
]);
export type ScopedWorkRequest = z.infer<typeof ScopedWorkRequest>;

const target = { threadId: id, runId: id };
export const ScopedWorkStart = z.discriminatedUnion("route", [
  z.strictObject({ route: z.literal("wallet") }),
  z.strictObject({ route: z.literal("work"), grantId: uuid, ...target, inlineWait: z.boolean() }),
]);
const text = { runId: id, text: z.string().max(96_000) };
const status = z.string().regex(/^[a-z_]{1,40}$/u);
export const ScopedWorkResponses = {
  start: ScopedWorkStart,
  wait: z.strictObject({
    ...target, timedOut: z.boolean(), status, nextPosition: position.optional(),
    finalMessage: z.strictObject(text).optional(),
  }),
  read: z.strictObject({
    items: z.array(z.strictObject({
      ...text, type: z.literal("assistant_message"), status: z.literal("completed"),
      itemId: id, nextTextOffset: position.nullish(),
    })).max(16),
    earlierPosition: position.nullish(),
  }),
  interrupt: z.strictObject({ interrupted: z.literal(true) }),
};
