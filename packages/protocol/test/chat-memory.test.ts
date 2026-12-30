import { describe, expect, it } from "vitest";
import {
  CHAT_MEMORY_ADMISSION_DECISIONS,
  CHAT_MEMORY_CONTRACT,
  CHAT_MEMORY_DISPLAY_STATES,
  CHAT_MEMORY_EFFECT_KINDS,
  CHAT_MEMORY_EFFECT_OUTCOMES,
  CHAT_MEMORY_EFFECT_STATES,
  CHAT_MEMORY_ENDPOINT,
  CHAT_MEMORY_ENFORCEMENT_STATES,
  CHAT_MEMORY_ERROR_CODES,
  CHAT_MEMORY_ERROR_STATUS,
  CHAT_MEMORY_FORBIDDEN_COPY_TERMS,
  CHAT_MEMORY_INELIGIBLE_REASONS,
  CHAT_MEMORY_KNOWLEDGE_BASE_STATES,
  CHAT_MEMORY_MAX_SAFE_INT,
  CHAT_MEMORY_ROOM_STATES,
  CHAT_MEMORY_VERSION,
  ChatMemoryErrorResponseSchema,
  ChatMemoryGetQuerySchema,
  ChatMemoryListResponseSchema,
  ChatMemoryPutRequestSchema,
  ChatMemoryRoomResponseSchema,
  deriveChatMemoryDisplayState,
  findForbiddenChatMemoryTerms,
  isProtectedSendAuthorized,
  shouldShowMemoryPausedBadge,
} from "../src/chat-memory.js";
import {
  CHAT_MEMORY_FIXTURES,
  CHAT_MEMORY_POSITIVE_ROOMS,
  type ChatMemoryFixtureKind,
} from "./fixtures/chat-memory-fixtures.js";

const SCHEMA_BY_KIND: Record<
  ChatMemoryFixtureKind,
  { safeParse: (input: unknown) => { success: boolean } }
> = {
  "list.response": ChatMemoryListResponseSchema,
  "room.response": ChatMemoryRoomResponseSchema,
  "put.request": ChatMemoryPutRequestSchema,
  "get.query": ChatMemoryGetQuerySchema,
  "error.response": ChatMemoryErrorResponseSchema,
};

describe("atum.chat-memory/1 contract schemas and shared fixtures (P0 / T6.12)", () => {
  it("pins contract identity, version, endpoint, safe integer bound, and HTTP error status map", () => {
    expect(CHAT_MEMORY_CONTRACT).toBe("atum.chat-memory/1");
    expect(CHAT_MEMORY_VERSION).toBe(1);
    expect(CHAT_MEMORY_ENDPOINT).toBe("/api/matrix/v1/chat-memory");
    expect(CHAT_MEMORY_MAX_SAFE_INT).toBe(Number.MAX_SAFE_INTEGER);
    expect(CHAT_MEMORY_ERROR_STATUS).toEqual({
      invalid: 400,
      unauthorized: 401,
      not_owner_room: 403,
      generation_conflict: 409,
      enforcement_unavailable: 409,
      ineligible: 422,
      unavailable: 503,
    });
  });

  it("matches expected accept/reject verdict on EVERY shared positive and negative fixture", () => {
    const positiveCount = CHAT_MEMORY_FIXTURES.filter((f) => f.expect === "accept").length;
    const negativeCount = CHAT_MEMORY_FIXTURES.filter((f) => f.expect === "reject").length;
    expect(positiveCount).toBeGreaterThanOrEqual(25);
    expect(negativeCount).toBeGreaterThanOrEqual(24);

    for (const fixture of CHAT_MEMORY_FIXTURES) {
      const schema = SCHEMA_BY_KIND[fixture.kind];
      const result = schema.safeParse(fixture.input);
      if (fixture.expect === "accept") {
        expect(result.success, `expected accept for fixture '${fixture.name}' (${fixture.note})`).toBe(true);
      } else {
        expect(result.success, `expected reject for fixture '${fixture.name}' (${fixture.note})`).toBe(false);
      }
    }
  });

  it("enforces §12 privacy wording boundary across all contract enums, error codes, and fixture strings", () => {
    const allContractTokens: string[] = [
      CHAT_MEMORY_CONTRACT,
      CHAT_MEMORY_ENDPOINT,
      ...CHAT_MEMORY_ROOM_STATES,
      ...CHAT_MEMORY_ENFORCEMENT_STATES,
      ...CHAT_MEMORY_KNOWLEDGE_BASE_STATES,
      ...CHAT_MEMORY_INELIGIBLE_REASONS,
      ...CHAT_MEMORY_ERROR_CODES,
      ...CHAT_MEMORY_DISPLAY_STATES,
      ...CHAT_MEMORY_EFFECT_KINDS,
      ...CHAT_MEMORY_EFFECT_STATES,
      ...CHAT_MEMORY_EFFECT_OUTCOMES,
      ...CHAT_MEMORY_ADMISSION_DECISIONS,
    ];

    for (const token of allContractTokens) {
      expect(
        findForbiddenChatMemoryTerms(token),
        `contract token '${token}' violated §12 forbidden terms`,
      ).toEqual([]);
    }

    // Also verify every positive fixture payload contains zero forbidden terms.
    for (const fixture of CHAT_MEMORY_FIXTURES.filter((f) => f.expect === "accept")) {
      const serialized = JSON.stringify(fixture.input);
      expect(
        findForbiddenChatMemoryTerms(serialized),
        `fixture '${fixture.name}' violated §12 forbidden terms`,
      ).toEqual([]);
    }

    // Verify the guard itself detects every §12 forbidden term cleanly.
    for (const forbidden of CHAT_MEMORY_FORBIDDEN_COPY_TERMS) {
      expect(findForbiddenChatMemoryTerms(`Chat is ${forbidden} now`)).toContain(forbidden);
      expect(findForbiddenChatMemoryTerms(`code_${forbidden.replace(/ /g, "_")}_mode`)).toContain(
        forbidden,
      );
    }
  });

  it("enforces §9.2 display badge and display-state projection rules", () => {
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged)).toBe(true);
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.excludedNoBrainRowNone)).toBe(true);

    // Badge hidden while applying, resuming, included, ineligible, or capability dropped.
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.excludedApplyingReconciling)).toBe(false);
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.resumingTurningOff)).toBe(false);
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.resumedIncluded)).toBe(false);
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.absentRow)).toBe(false);
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.excludedCapabilityDropped)).toBe(false);
    expect(shouldShowMemoryPausedBadge(CHAT_MEMORY_POSITIVE_ROOMS.ineligibleTombstoned)).toBe(false);

    expect(deriveChatMemoryDisplayState(CHAT_MEMORY_POSITIVE_ROOMS.absentRow)).toBe("off");
    expect(deriveChatMemoryDisplayState(CHAT_MEMORY_POSITIVE_ROOMS.excludedApplyingReconciling)).toBe("turning_on");
    expect(deriveChatMemoryDisplayState(CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged)).toBe("on");
    expect(deriveChatMemoryDisplayState(CHAT_MEMORY_POSITIVE_ROOMS.resumingTurningOff)).toBe("turning_off");
    expect(deriveChatMemoryDisplayState(CHAT_MEMORY_POSITIVE_ROOMS.excludedCapabilityDropped)).toBe("refused");
    expect(deriveChatMemoryDisplayState(CHAT_MEMORY_POSITIVE_ROOMS.ineligibleCompanyCos)).toBe("ineligible");
  });

  it("enforces §9.2 exact-generation send authority (T6.4, T6.5, T6.6, T6.13)", () => {
    const confirmed = CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged;

    // Exact match passes.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: confirmed.generation,
        room: confirmed,
      }),
    ).toBe(true);

    // T6.4: newer generation (even if again excluded and confirmed!) MUST hold.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: 1,
        room: { ...confirmed, generation: 4 },
      }),
    ).toBe(false);

    // T6.4 / T6.5: resuming or included MUST hold.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: 2,
        room: CHAT_MEMORY_POSITIVE_ROOMS.resumingTurningOff,
      }),
    ).toBe(false);
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: 3,
        room: CHAT_MEMORY_POSITIVE_ROOMS.resumedIncluded,
      }),
    ).toBe(false);

    // Applying MUST hold.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: 1,
        room: CHAT_MEMORY_POSITIVE_ROOMS.excludedApplyingReconciling,
      }),
    ).toBe(false);

    // T6.6: capability dropped MUST hold.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: 1,
        room: CHAT_MEMORY_POSITIVE_ROOMS.excludedCapabilityDropped,
      }),
    ).toBe(false);

    // Different roomId (e.g. successor room) MUST hold.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: "!successor:chat.atumplatform.com",
        expectedGeneration: 1,
        room: confirmed,
      }),
    ).toBe(false);

    // Generation 0 is never a valid protected send generation.
    expect(
      isProtectedSendAuthorized({
        expectedRoomId: confirmed.roomId,
        expectedGeneration: 0,
        room: CHAT_MEMORY_POSITIVE_ROOMS.absentRow,
      }),
    ).toBe(false);
  });
});
