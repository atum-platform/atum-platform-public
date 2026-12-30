import {
  CHAT_MEMORY_MAX_SAFE_INT,
  CHAT_MEMORY_VERSION,
  type ChatMemoryErrorResponse,
  type ChatMemoryListResponse,
  type ChatMemoryPutRequest,
  type ChatMemoryRoom,
} from "@atum/protocol/chat-memory";

/**
 * Shared positive and negative fixtures for `atum.chat-memory/1` (§9.1, T6.12).
 * Consumed by Desktop (C1), Mobile (C2), and Shell (P2a–P2d) test suites.
 */

export type ChatMemoryFixtureKind =
  | "list.response"
  | "room.response"
  | "put.request"
  | "get.query"
  | "error.response";

export interface ChatMemoryFixtureCase {
  readonly name: string;
  readonly kind: ChatMemoryFixtureKind;
  readonly expect: "accept" | "reject";
  readonly input: unknown;
  readonly note: string;
}

const ROOM_PRIMARY = "!personal1:chat.atumplatform.com";
const ROOM_SECOND_AGENT = "!personal2:chat.atumplatform.com";
const ROOM_COMPANY_COS = "!companycos1:chat.atumplatform.com";
const ROOM_UNBOUND_TOPIC = "!topic1:chat.atumplatform.com";
const ROOM_TOMBSTONED = "!oldroom1:chat.atumplatform.com";

export const CHAT_MEMORY_POSITIVE_ROOMS = Object.freeze({
  absentRow: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "included",
    generation: 0,
    enforcement: "confirmed",
    knowledgeBase: "none",
  } satisfies ChatMemoryRoom,

  absentRowCapabilityFalse: {
    roomId: ROOM_SECOND_AGENT,
    eligible: true,
    capability: { enforced: false },
    state: "included",
    generation: 0,
    enforcement: "confirmed",
    knowledgeBase: "none",
  } satisfies ChatMemoryRoom,

  excludedApplyingReconciling: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "excluded",
    generation: 1,
    enforcement: "applying",
    knowledgeBase: "reconciling",
  } satisfies ChatMemoryRoom,

  excludedConfirmedPurged: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "excluded",
    generation: 1,
    enforcement: "confirmed",
    knowledgeBase: "purged",
  } satisfies ChatMemoryRoom,

  excludedNoBrainRowNone: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "excluded",
    generation: 1,
    enforcement: "confirmed",
    knowledgeBase: "none",
  } satisfies ChatMemoryRoom,

  excludedCapabilityDropped: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: false },
    state: "excluded",
    generation: 1,
    enforcement: "confirmed",
    knowledgeBase: "purged",
  } satisfies ChatMemoryRoom,

  resumingTurningOff: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "resuming",
    generation: 2,
    enforcement: "confirmed",
    knowledgeBase: "purged",
  } satisfies ChatMemoryRoom,

  resumedIncluded: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "included",
    generation: 3,
    enforcement: "confirmed",
    resumedAtMs: 1797159600000,
    knowledgeBase: "purged",
  } satisfies ChatMemoryRoom,

  maxSafeIntBounds: {
    roomId: ROOM_PRIMARY,
    eligible: true,
    capability: { enforced: true },
    state: "included",
    generation: CHAT_MEMORY_MAX_SAFE_INT,
    enforcement: "confirmed",
    resumedAtMs: CHAT_MEMORY_MAX_SAFE_INT,
    knowledgeBase: "purged",
  } satisfies ChatMemoryRoom,

  ineligibleNoBinding: {
    roomId: ROOM_UNBOUND_TOPIC,
    eligible: false,
    ineligibleReason: "no_verified_binding",
    capability: { enforced: false },
    state: "included",
    generation: 0,
    enforcement: "confirmed",
    knowledgeBase: "none",
  } satisfies ChatMemoryRoom,

  ineligibleCompanyCos: {
    roomId: ROOM_COMPANY_COS,
    eligible: false,
    ineligibleReason: "company_cos_room",
    capability: { enforced: false },
    state: "included",
    generation: 0,
    enforcement: "confirmed",
    knowledgeBase: "none",
  } satisfies ChatMemoryRoom,

  ineligibleTombstoned: {
    roomId: ROOM_TOMBSTONED,
    eligible: false,
    ineligibleReason: "room_tombstoned",
    capability: { enforced: false },
    state: "excluded",
    generation: 4,
    enforcement: "confirmed",
    knowledgeBase: "purged",
  } satisfies ChatMemoryRoom,
});

export const CHAT_MEMORY_POSITIVE_LIST_RESPONSES = Object.freeze({
  empty: {
    v: CHAT_MEMORY_VERSION,
    revision: 0,
    rooms: [],
  } satisfies ChatMemoryListResponse,

  mixedTwoAgentsPerRoomCapability: {
    v: CHAT_MEMORY_VERSION,
    revision: 5,
    rooms: [
      CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
      CHAT_MEMORY_POSITIVE_ROOMS.absentRowCapabilityFalse,
    ],
  } satisfies ChatMemoryListResponse,

  maxSafeRevision: {
    v: CHAT_MEMORY_VERSION,
    revision: CHAT_MEMORY_MAX_SAFE_INT,
    rooms: [CHAT_MEMORY_POSITIVE_ROOMS.maxSafeIntBounds],
  } satisfies ChatMemoryListResponse,
});

export const CHAT_MEMORY_POSITIVE_PUT_REQUESTS = Object.freeze({
  enableFirstTime: {
    v: CHAT_MEMORY_VERSION,
    roomId: ROOM_PRIMARY,
    excluded: true,
    expectedGeneration: 0,
    requestId: "11111111-1111-4111-8111-111111111111",
  } satisfies ChatMemoryPutRequest,

  disableFromExcluded: {
    v: CHAT_MEMORY_VERSION,
    roomId: ROOM_PRIMARY,
    excluded: false,
    expectedGeneration: 1,
    requestId: "22222222-2222-4222-8222-222222222222",
  } satisfies ChatMemoryPutRequest,

  maxSafeExpectedGeneration: {
    v: CHAT_MEMORY_VERSION,
    roomId: ROOM_PRIMARY,
    excluded: true,
    expectedGeneration: CHAT_MEMORY_MAX_SAFE_INT,
    requestId: "33333333-3333-4333-8333-333333333333",
  } satisfies ChatMemoryPutRequest,
});

export const CHAT_MEMORY_POSITIVE_ERRORS = Object.freeze({
  invalid: {
    error: "invalid",
    message: "malformed request payload",
  } satisfies ChatMemoryErrorResponse,

  unauthorized: {
    error: "unauthorized",
  } satisfies ChatMemoryErrorResponse,

  notOwnerRoom: {
    error: "not_owner_room",
  } satisfies ChatMemoryErrorResponse,

  generationConflict: {
    error: "generation_conflict",
    room: CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
  } satisfies ChatMemoryErrorResponse,

  enforcementUnavailable: {
    error: "enforcement_unavailable",
    message: "runtime capability not observed for current binding",
  } satisfies ChatMemoryErrorResponse,

  ineligible: {
    error: "ineligible",
    reason: "no_verified_binding",
    room: CHAT_MEMORY_POSITIVE_ROOMS.ineligibleNoBinding,
  } satisfies ChatMemoryErrorResponse,

  ineligibleWithoutRoom: {
    error: "ineligible",
    reason: "company_cos_room",
  } satisfies ChatMemoryErrorResponse,

  unavailable: {
    error: "unavailable",
  } satisfies ChatMemoryErrorResponse,
});

export const CHAT_MEMORY_FIXTURES: readonly ChatMemoryFixtureCase[] = Object.freeze([
  // ── Positive fixtures ────────────────────────────────────────────────────
  {
    name: "list.empty",
    kind: "list.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_LIST_RESPONSES.empty,
    note: "Owner with no policy rows",
  },
  {
    name: "list.mixed_per_room_capability",
    kind: "list.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_LIST_RESPONSES.mixedTwoAgentsPerRoomCapability,
    note: "T6.6: Two rooms under one owner with distinct per-room capability",
  },
  {
    name: "list.max_safe_revision",
    kind: "list.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_LIST_RESPONSES.maxSafeRevision,
    note: "Upper bound 2^53 - 1 for revision, generation, and resumedAtMs",
  },
  {
    name: "room.absent_row",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.absentRow,
    note: "Single-room GET for a room with no policy row (generation 0)",
  },
  {
    name: "room.excluded_applying_reconciling",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.excludedApplyingReconciling,
    note: "ON requested with open effect and pending knowledge-base purge",
  },
  {
    name: "room.excluded_confirmed_purged",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
    note: "ON confirmed with knowledge-base copy purged",
  },
  {
    name: "room.excluded_no_0259_none",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.excludedNoBrainRowNone,
    note: "T1.9: ON without 0259 row reports knowledgeBase 'none'",
  },
  {
    name: "room.excluded_capability_dropped",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.excludedCapabilityDropped,
    note: "T6.6: Excluded room whose runtime was replaced drops capability",
  },
  {
    name: "room.resuming_turning_off",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.resumingTurningOff,
    note: "Phase 1 OFF state: resuming is reported explicitly and not protected",
  },
  {
    name: "room.resumed_included",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.resumedIncluded,
    note: "Phase 2 OFF state: included with display-only resumedAtMs",
  },
  {
    name: "room.ineligible_no_binding",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.ineligibleNoBinding,
    note: "Unbound room reports ineligible with no_verified_binding",
  },
  {
    name: "room.ineligible_company_cos",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.ineligibleCompanyCos,
    note: "Company Chief-of-Staff room is ineligible",
  },
  {
    name: "room.ineligible_tombstoned_excluded",
    kind: "room.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ROOMS.ineligibleTombstoned,
    note: "T6.10: Tombstoned predecessor keeps its excluded row while ineligible for new toggles",
  },
  {
    name: "put.enable_first_time",
    kind: "put.request",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
    note: "First ON request with expectedGeneration 0",
  },
  {
    name: "put.disable_from_excluded",
    kind: "put.request",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_PUT_REQUESTS.disableFromExcluded,
    note: "OFF request with matching generation",
  },
  {
    name: "put.max_safe_generation",
    kind: "put.request",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_PUT_REQUESTS.maxSafeExpectedGeneration,
    note: "PUT expectedGeneration at exact 2^53 - 1 bound",
  },
  {
    name: "get.query_absent_room_id",
    kind: "get.query",
    expect: "accept",
    input: {},
    note: "List GET without roomId",
  },
  {
    name: "get.query_canonical_room_id",
    kind: "get.query",
    expect: "accept",
    input: { roomId: ROOM_PRIMARY },
    note: "Single-room GET with canonical Matrix room ID",
  },
  {
    name: "error.invalid",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.invalid,
    note: "400 invalid error envelope",
  },
  {
    name: "error.unauthorized",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.unauthorized,
    note: "401 unauthorized error envelope",
  },
  {
    name: "error.not_owner_room",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.notOwnerRoom,
    note: "403 not_owner_room error envelope",
  },
  {
    name: "error.generation_conflict",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.generationConflict,
    note: "409 generation_conflict carrying authoritative current Room",
  },
  {
    name: "error.enforcement_unavailable",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.enforcementUnavailable,
    note: "409 enforcement_unavailable when per-room capability is absent",
  },
  {
    name: "error.ineligible_with_room",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.ineligible,
    note: "422 ineligible with reason and Room",
  },
  {
    name: "error.ineligible_without_room",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.ineligibleWithoutRoom,
    note: "422 ineligible with reason only",
  },
  {
    name: "error.unavailable",
    kind: "error.response",
    expect: "accept",
    input: CHAT_MEMORY_POSITIVE_ERRORS.unavailable,
    note: "503 unavailable error envelope",
  },

  // ── Negative fixtures ────────────────────────────────────────────────────
  {
    name: "put.reject_owner_field",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      owner: "00000000-0000-4000-8000-000000000001",
    },
    note: "T6.7: Client body carrying owner field MUST be rejected",
  },
  {
    name: "put.reject_room_alias",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      roomId: "#alias:chat.atumplatform.com",
    },
    note: "T6.9: Matrix room alias is not a canonical room ID",
  },
  {
    name: "put.reject_whitespace_room_id",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      roomId: "!bad room:chat.atumplatform.com",
    },
    note: "Room ID containing whitespace is rejected",
  },
  {
    name: "put.reject_version_2",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      v: 2,
    },
    note: "Unsupported contract version is rejected",
  },
  {
    name: "put.reject_negative_generation",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      expectedGeneration: -1,
    },
    note: "Negative expectedGeneration is rejected",
  },
  {
    name: "put.reject_unsafe_integer_generation",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      expectedGeneration: CHAT_MEMORY_MAX_SAFE_INT + 1,
    },
    note: "Integer exceeding 2^53 - 1 is rejected",
  },
  {
    name: "put.reject_float_generation",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      expectedGeneration: 1.5,
    },
    note: "Non-integer expectedGeneration is rejected",
  },
  {
    name: "put.reject_invalid_request_id",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      requestId: "not-a-uuid",
    },
    note: "Non-UUID requestId is rejected",
  },
  {
    name: "put.reject_uppercase_request_id",
    kind: "put.request",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_PUT_REQUESTS.enableFirstTime,
      requestId: "11111111-1111-4111-8111-11111111111A",
    },
    note: "Non-canonical uppercase UUID requestId is rejected",
  },
  {
    name: "get.reject_room_alias",
    kind: "get.query",
    expect: "reject",
    input: { roomId: "#general:chat.atumplatform.com" },
    note: "GET query rejects room alias",
  },
  {
    name: "get.reject_extra_query_key",
    kind: "get.query",
    expect: "reject",
    input: { roomId: ROOM_PRIMARY, owner: "00000000-0000-4000-8000-000000000001" },
    note: "GET query rejects unknown owner parameter",
  },
  {
    name: "room.reject_eligible_with_ineligible_reason",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.absentRow,
      ineligibleReason: "no_verified_binding",
    },
    note: "Eligible room must not carry ineligibleReason",
  },
  {
    name: "room.reject_ineligible_without_reason",
    kind: "room.response",
    expect: "reject",
    input: {
      roomId: ROOM_UNBOUND_TOPIC,
      eligible: false,
      capability: { enforced: false },
      state: "included",
      generation: 0,
      enforcement: "confirmed",
      knowledgeBase: "none",
    },
    note: "Ineligible room must provide ineligibleReason",
  },
  {
    name: "room.reject_generation_zero_excluded",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
      generation: 0,
    },
    note: "generation 0 represents an absent row and cannot be excluded",
  },
  {
    name: "room.reject_resumed_at_while_excluded",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
      resumedAtMs: 1797159600000,
    },
    note: "resumedAtMs is forbidden when state is excluded",
  },
  {
    name: "room.reject_resumed_at_while_resuming",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.resumingTurningOff,
      resumedAtMs: 1797159600000,
    },
    note: "resumedAtMs is forbidden when state is resuming",
  },
  {
    name: "room.reject_applying_while_included",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.resumedIncluded,
      enforcement: "applying",
    },
    note: "enforcement applying is only valid while excluded",
  },
  {
    name: "room.reject_missing_capability",
    kind: "room.response",
    expect: "reject",
    input: {
      roomId: ROOM_PRIMARY,
      eligible: true,
      state: "included",
      generation: 0,
      enforcement: "confirmed",
      knowledgeBase: "none",
    },
    note: "Per-room capability object is required",
  },
  {
    name: "room.reject_extra_field",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.absentRow,
      resumeToken: "s999_0",
    },
    note: "Internal SQL/collector fields must never leak into Room wire shape",
  },
  {
    name: "room.reject_unsafe_resumed_at_ms",
    kind: "room.response",
    expect: "reject",
    input: {
      ...CHAT_MEMORY_POSITIVE_ROOMS.resumedIncluded,
      resumedAtMs: CHAT_MEMORY_MAX_SAFE_INT + 1,
    },
    note: "resumedAtMs exceeding 2^53 - 1 is rejected",
  },
  {
    name: "list.reject_duplicate_room_id",
    kind: "list.response",
    expect: "reject",
    input: {
      v: CHAT_MEMORY_VERSION,
      revision: 2,
      rooms: [
        CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
        CHAT_MEMORY_POSITIVE_ROOMS.excludedConfirmedPurged,
      ],
    },
    note: "List response must not contain duplicate roomIds",
  },
  {
    name: "list.reject_unsafe_revision",
    kind: "list.response",
    expect: "reject",
    input: {
      v: CHAT_MEMORY_VERSION,
      revision: CHAT_MEMORY_MAX_SAFE_INT + 1,
      rooms: [],
    },
    note: "List revision exceeding 2^53 - 1 is rejected",
  },
  {
    name: "error.reject_generation_conflict_without_room",
    kind: "error.response",
    expect: "reject",
    input: {
      error: "generation_conflict",
    },
    note: "409 generation_conflict must carry the current Room",
  },
  {
    name: "error.reject_ineligible_without_reason",
    kind: "error.response",
    expect: "reject",
    input: {
      error: "ineligible",
    },
    note: "422 ineligible must carry a canonical reason",
  },
  {
    name: "error.reject_unknown_error_code",
    kind: "error.response",
    expect: "reject",
    input: {
      error: "unknown_failure",
    },
    note: "Unrecognized error code is rejected",
  },
]);
