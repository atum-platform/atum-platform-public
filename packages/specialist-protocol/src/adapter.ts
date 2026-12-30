import { createHash, timingSafeEqual } from "node:crypto";
import { z } from "zod";

import {
  ArtifactEventPayloadSchema,
  DeltaEventPayloadSchema,
  ErrorEventPayloadSchema,
  IntroductionOfferEventPayloadSchema,
  MessageCompleteEventPayloadSchema,
  ProgressEventPayloadSchema,
  TurnRequestSchema,
  TurnMemoryRequestSchema,
  TurnMemoryV2RequestSchema,
  serializeSpecialistEvent,
  type ArtifactEventPayload,
  type DeltaEventPayload,
  type ErrorEventPayload,
  type IntroductionOfferEventPayload,
  type MessageCompleteEventPayload,
  type ProgressEventPayload,
  type SpecialistEvent,
  type TurnRequest,
  type TurnMemoryRequest,
  type TurnMemoryV2Request,
} from "./index.js";

export const ATUM_PROTOCOL_VERSION = "0";
export const ATUM_TURN_MEMORY_PROFILE = "atum.turn-memory/1";
export const ATUM_TURN_MEMORY_V2_PROFILE = "atum.turn-memory/2";

export const ATUM_SSE_HEADERS = Object.freeze({
  "Content-Type": "text/event-stream; charset=utf-8",
  "Cache-Control": "private, no-store, no-transform",
  Connection: "keep-alive",
  "X-Accel-Buffering": "no",
  "Atum-Protocol-Version": ATUM_PROTOCOL_VERSION,
});

export const ATUM_PRIVATE_JSON_HEADERS = Object.freeze({
  "Atum-Protocol-Version": ATUM_PROTOCOL_VERSION,
  "Cache-Control": "private, no-store",
});

function digest(value: string): Buffer {
  return createHash("sha256").update(value, "utf8").digest();
}

/** Compare secrets without leaking their length or mismatch position. */
export function constantTimeSecretEquals(actual: string | null | undefined, expected: string | null | undefined): boolean {
  const actualDigest = digest(actual ?? "");
  const expectedDigest = digest(expected ?? "__atum_missing_expected_secret__");
  return Boolean(actual && expected) && timingSafeEqual(actualDigest, expectedDigest);
}

/** Validate the protocol's shared-secret Authorization header. */
export function isAuthorizedAtumRequest(request: Request, expectedToken: string | null | undefined): boolean {
  const authorization = request.headers.get("authorization");
  const match = authorization?.match(/^Bearer\s+(.+)$/i);
  return constantTimeSecretEquals(match?.[1], expectedToken);
}

export function hasAtumProtocolVersion(request: Request): boolean {
  return request.headers.get("atum-protocol-version") === ATUM_PROTOCOL_VERSION;
}

export type InvalidJsonTurnError = Readonly<{ error: "invalid_json" }>;
export type InvalidTurnError = Readonly<{
  error: "invalid_turn";
  issues: z.core.$ZodIssue[];
}>;
export type TurnRequestParseError = InvalidJsonTurnError | InvalidTurnError;
export type TurnRequestParseResult =
  | Readonly<{ success: true; data: TurnRequest }>
  | Readonly<{ success: false; error: TurnRequestParseError }>;

/** Parse a Turn request while preserving the 400 response shapes used by live adapters. */
export async function parseTurnRequest(request: Request): Promise<TurnRequestParseResult> {
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return { success: false, error: { error: "invalid_json" } };
  }

  const parsed = TurnRequestSchema.safeParse(body);
  if (!parsed.success) {
    return { success: false, error: { error: "invalid_turn", issues: parsed.error.issues } };
  }
  return { success: true, data: parsed.data };
}

export type InvalidTurnMemoryError = Readonly<{
  error: "invalid_turn_memory";
  issues: z.core.$ZodIssue[];
}>;
export type TurnMemoryRequestParseResult =
  | Readonly<{ success: true; data: TurnMemoryRequest }>
  | Readonly<{ success: false; error: InvalidJsonTurnError | InvalidTurnMemoryError }>;

/** Parse the turn-memory v1 request. */
export async function parseTurnMemoryRequest(request: Request): Promise<TurnMemoryRequestParseResult> {
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return { success: false, error: { error: "invalid_json" } };
  }
  const parsed = TurnMemoryRequestSchema.safeParse(body);
  if (!parsed.success) {
    return { success: false, error: { error: "invalid_turn_memory", issues: parsed.error.issues } };
  }
  return { success: true, data: parsed.data };
}

export type TurnMemoryV2RequestParseResult =
  | Readonly<{ success: true; data: TurnMemoryV2Request }>
  | Readonly<{ success: false; error: InvalidJsonTurnError | InvalidTurnMemoryError }>;

/** Parse the explicit guest/linked direct-turn successor without widening v1. */
export async function parseTurnMemoryV2Request(request: Request): Promise<TurnMemoryV2RequestParseResult> {
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return { success: false, error: { error: "invalid_json" } };
  }
  const parsed = TurnMemoryV2RequestSchema.safeParse(body);
  if (!parsed.success) {
    return { success: false, error: { error: "invalid_turn_memory", issues: parsed.error.issues } };
  }
  return { success: true, data: parsed.data };
}

export function turnRequestErrorResponse(error: TurnRequestParseError): Response {
  return Response.json(error, { status: 400 });
}

export function unauthorizedAtumResponse(): Response {
  return Response.json({ error: "unauthorized" }, { status: 401 });
}

export function unsupportedAtumProtocolResponse(status: 400 | 426 = 426): Response {
  return Response.json(
    { error: "unsupported_protocol_version", supported: Number(ATUM_PROTOCOL_VERSION) },
    { status },
  );
}

/** Return user-specific protocol JSON with the contract's version/cache headers. */
export function privateAtumJsonResponse(body: unknown, init: ResponseInit = {}): Response {
  const headers = new Headers(init.headers);
  for (const [name, value] of Object.entries(ATUM_PRIVATE_JSON_HEADERS)) headers.set(name, value);
  return Response.json(body, { ...init, headers });
}

export const IntakeFieldNameSchema = z.string().regex(
  /^[a-z][a-z0-9_]*$/,
  "intake field names must be lowercase snake_case identifiers",
);

export const IntakeStatusResponseSchema = z.object({
  complete: z.boolean(),
  missing: z.array(IntakeFieldNameSchema),
}).strict().superRefine((value, context) => {
  if (value.complete && value.missing.length > 0) {
    context.addIssue({
      code: "custom",
      path: ["missing"],
      message: "complete intake responses cannot contain missing fields",
    });
  }
  if (new Set(value.missing).size !== value.missing.length) {
    context.addIssue({
      code: "custom",
      path: ["missing"],
      message: "missing intake fields must be unique",
    });
  }
});

export const IntakeSubmissionResponseSchema = z.object({
  complete: z.literal(true),
  profile: z.record(z.string(), z.unknown()).optional(),
}).strict();

export type IntakeFieldName = z.infer<typeof IntakeFieldNameSchema>;
export type IntakeStatusResponse = z.infer<typeof IntakeStatusResponseSchema>;
export type IntakeSubmissionResponse = z.infer<typeof IntakeSubmissionResponseSchema>;

export type AtumSseController = Readonly<{
  enqueue: (chunk: Uint8Array) => void;
}>;

/** Framework-neutral typed SSE writer for a Route Handler ReadableStream. */
export class AtumSseWriter {
  readonly #controller: AtumSseController;
  readonly #encoder = new TextEncoder();

  constructor(controller: AtumSseController) {
    this.#controller = controller;
  }

  send(event: SpecialistEvent): void {
    this.#controller.enqueue(this.#encoder.encode(serializeSpecialistEvent(event)));
  }

  typing(): void {
    this.send({ event: "typing", data: {} });
  }

  delta(data: DeltaEventPayload): void {
    this.send({ event: "delta", data: DeltaEventPayloadSchema.parse(data) });
  }

  messageComplete(data: MessageCompleteEventPayload): void {
    this.send({ event: "message.complete", data: MessageCompleteEventPayloadSchema.parse(data) });
  }

  artifact(data: ArtifactEventPayload): void {
    this.send({ event: "artifact", data: ArtifactEventPayloadSchema.parse(data) });
  }

  introductionOffer(data: IntroductionOfferEventPayload): void {
    this.send({ event: "introduction.offer", data: IntroductionOfferEventPayloadSchema.parse(data) });
  }

  progress(data: ProgressEventPayload): void {
    this.send({ event: "progress", data: ProgressEventPayloadSchema.parse(data) });
  }

  error(data: ErrorEventPayload): void {
    this.send({ event: "error", data: ErrorEventPayloadSchema.parse(data) });
  }
}
