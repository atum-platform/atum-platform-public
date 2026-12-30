import "server-only";

import { createHash } from "node:crypto";

import {
  ActionProposalSchema,
  OwnerMemorySelectionSchema,
  ProviderMemoryEnvelopeSchema,
  TurnMemoryRequestSchema,
  TurnAdvisoryRequestSchema,
  TurnRoomRequestSchema,
  TurnSharedGroupRequestSchema,
  TurnRequestSchema,
  canonicalJson,
  specialistEventIsNegotiated,
  serializeActionProposalFingerprintInput,
  type ActionProposal,
  type HandoffPreamble,
  type IntroductionOfferEventPayload,
  type ResourceRef,
  type SharedMemoryEntry,
  type SpecialistEvent,
} from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";

import { DispatchError, remoteTurn } from "@/lib/provider-turn";
import { resolveAppRegistration } from "@/lib/app-registration";

import { isActionOwner } from "@/lib/action-owners";

import { negotiateSpecialistCapabilities } from "./capabilities";
import { collectArtifactResourceRef, ResourceReferenceError } from "./resource-refs";
import { getSpecialistServiceConfig } from "./server";
import { runInternalTroly } from "./troly-adapter";
import { loadTurnContextPolicy } from "./turn-context-policy";

export type SpecialistTurnJob = {
  id: string;
  source_message_id: string;
  conversation_id: string;
  user_id: string;
  app_id: string;
  specialist: string;
  attempts: number;
  lease_token: string;
  invocation_app_version_id: string | null;
};

/** A service-claimed room app turn. The preflight RPC is the only source of its content and identity. */
export type AddressedRoomJob = {
  id: string;
  lease_token: string;
  conversation_id: string;
};

/** A remote-provider slot in a bounded private advisory round. */
export type PrivateAdvisorySpecialistJob = {
  id: string;
  lease_token: string;
  conversation_id: string;
};

type MemoryOriginProjection = {
  entry_id: string;
  source_app_id: string;
  source_app_name: string;
  recorded_at: string;
};

// PostgreSQL caps action_proposals.owner_memory at 64 KiB of binary jsonb.
// Keep 2 KiB of headroom so jsonb's container/key overhead cannot turn a
// host-accepted selection into a transactional reply-persist failure.
export const OWNER_MEMORY_JSON_BUDGET_BYTES = 62 * 1_024;

function ownerMemoryJsonBytes(value: readonly Record<string, unknown>[]): number {
  return Buffer.byteLength(JSON.stringify(value), "utf8");
}

function actionContextTooLargeReply(locale: string): string {
  return locale === "en"
    ? "I couldn't prepare this approval because the complete context evidence exceeds the safety limit. No action was created."
    : "Tôi không thể chuẩn bị phê duyệt này vì bằng chứng ngữ cảnh đầy đủ vượt quá giới hạn an toàn. Không có hành động nào được tạo.";
}

export function mapOwnerMemorySelections(
  sharedMemory: readonly SharedMemoryEntry[],
  projectedOrigins: unknown,
  selectedAt: string,
): Record<string, unknown>[] {
  const baseSelections = sharedMemory.map((entry) => {
    // The frozen TS schema trims and counts UTF-16 code units while the far
    // side validators reject surrounding whitespace and count Unicode scalars.
    // Until I1 reconciles that inherited contract gap, emit only the safe
    // intersection and never persist Zod's transformed content.
    const contentScalarCount = Array.from(entry.content).length;
    if (entry.content !== entry.content.trim()
      || contentScalarCount < 1
      || contentScalarCount > 2_000) {
      throw new DispatchError("shared_context_origin_invalid", false);
    }
    const selection = {
      content: entry.content,
      provenance: {
        source: "owner_memory" as const,
        source_id: entry.entry_id,
        selected_at: selectedAt,
      },
    };
    if (!OwnerMemorySelectionSchema.safeParse(selection).success) {
      throw new DispatchError("shared_context_origin_invalid", false);
    }
    return selection;
  });

  if (projectedOrigins === undefined) {
    if (baseSelections.length === 0) return baseSelections;
    throw new DispatchError("shared_context_origin_invalid", false);
  }
  if (!Array.isArray(projectedOrigins)) throw new DispatchError("shared_context_origin_invalid", false);
  const origins = new Map<string, MemoryOriginProjection>();
  for (const value of projectedOrigins) {
    if (!value || typeof value !== "object" || Array.isArray(value)) {
      throw new DispatchError("shared_context_origin_invalid", false);
    }
    const record = value as Record<string, unknown>;
    const keys = Object.keys(record).sort();
    if (keys.join("\0") !== ["entry_id", "recorded_at", "source_app_id", "source_app_name"].join("\0")
      || typeof record.entry_id !== "string"
      || typeof record.source_app_id !== "string"
      || typeof record.source_app_name !== "string"
      || typeof record.recorded_at !== "string"
      || origins.has(record.entry_id)) {
      throw new DispatchError("shared_context_origin_invalid", false);
    }
    origins.set(record.entry_id, record as MemoryOriginProjection);
  }
  if (origins.size !== sharedMemory.length) throw new DispatchError("shared_context_origin_invalid", false);
  const selections = sharedMemory.map((entry) => {
    const origin = origins.get(entry.entry_id);
    if (!origin) throw new DispatchError("shared_context_origin_invalid", false);
    const selection = {
      content: entry.content,
      provenance: {
        source: "owner_memory",
        source_id: entry.entry_id,
        selected_at: selectedAt,
        source_app_id: origin.source_app_id,
        source_app_name: origin.source_app_name.normalize("NFC"),
        recorded_at: origin.recorded_at,
      },
    };
    const parsed = OwnerMemorySelectionSchema.safeParse(selection);
    if (!parsed.success) throw new DispatchError("shared_context_origin_invalid", false);
    return selection;
  });
  return boundedOwnerMemory(selections);
}

function boundedOwnerMemory(
  selections: Record<string, unknown>[],
): Record<string, unknown>[] {
  if (ownerMemoryJsonBytes(selections) <= OWNER_MEMORY_JSON_BUDGET_BYTES) return selections;
  throw new DispatchError("action_context_too_large", false);
}

async function complete(service: SupabaseClient, job: SpecialistTurnJob): Promise<boolean> {
  const { data, error } = await service.schema("atum").rpc("complete_specialist_turn_job", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
  });
  return !error && data === true;
}

async function persistAndComplete(
  service: SupabaseClient,
  job: SpecialistTurnJob,
  text: string,
  introductionOffer: (IntroductionOfferEventPayload & { requested_categories: readonly string[] }) | null,
  resourceRefs: readonly ResourceRef[],
  action: {
    proposal: ActionProposal;
    requestFingerprint: string;
    locale: string;
    boundedContext: readonly string[];
    ownerMemory: readonly Record<string, unknown>[];
  } | null,
): Promise<boolean> {
  const rpcName = action ? "persist_specialist_turn_reply_with_action" : "persist_specialist_turn_reply";
  const { data, error } = await service.schema("atum").rpc(rpcName, {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
    target_reply_id: crypto.randomUUID(),
    reply_text: text,
    introduction_offer: introductionOffer,
    resource_refs: resourceRefs,
    ...(action ? {
      action_payload: action.proposal,
      target_request_fingerprint: action.requestFingerprint,
      target_locale: action.locale,
      target_bounded_context: action.boundedContext,
      target_owner_memory: action.ownerMemory,
    } : {}),
  });
  if (error?.message?.includes("app_connection_changed")) throw new DispatchError("app_connection_changed", false);
  if (error) throw new DispatchError("reply_persist_failed");
  if (data?.state === "cancelled") throw new DispatchError(typeof data.reason === "string" ? data.reason : "turn_cancelled", false);
  return data?.state === "completed" && typeof data.reply_id === "string";
}

async function persistAppMemoryAndComplete(
  service: SupabaseClient,
  job: SpecialistTurnJob,
  text: string,
  resourceRefs: readonly ResourceRef[],
): Promise<boolean> {
  const { data, error } = await service.schema("atum").rpc("persist_app_memory_turn_reply", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
    target_reply_id: crypto.randomUUID(),
    reply_text: text,
    resource_refs: resourceRefs,
  });
  if (error?.message?.includes("app_connection_changed")) throw new DispatchError("app_connection_changed", false);
  if (error) throw new DispatchError("reply_persist_failed");
  if (data?.state === "cancelled") {
    throw new DispatchError(typeof data.reason === "string" ? data.reason : "changed_during_turn", false);
  }
  return data?.state === "completed" && typeof data.reply_id === "string";
}

async function cancelAppMemoryTurn(service: SupabaseClient, job: SpecialistTurnJob): Promise<void> {
  await service.schema("atum").rpc("cancel_app_memory_turn", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
  });
}

async function loadTurnContext(service: SupabaseClient, job: SpecialistTurnJob): Promise<{
  sharedMemory: SharedMemoryEntry[];
  memoryOrigins: unknown;
  handoff: HandoffPreamble | null;
}> {
  const { data, error } = await service.schema("atum").rpc("load_specialist_turn_context", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
  });
  if (error) throw new DispatchError("shared_context_load_failed");
  if (!data) throw new DispatchError("lease_lost", false);
  if (data.memory_truncated === true) {
    console.warn("specialist shared memory truncated", { jobId: job.id, specialist: job.specialist, limit: 50 });
  }
  return {
    sharedMemory: Array.isArray(data.shared_memory) ? data.shared_memory as SharedMemoryEntry[] : [],
    memoryOrigins: data.memory_origins,
    handoff: data.handoff && typeof data.handoff === "object" ? data.handoff as HandoffPreamble : null,
  };
}

async function loadAppMemoryContext(service: SupabaseClient, job: SpecialistTurnJob, allowedCategories: readonly string[]): Promise<{
  subjectId: string;
  installationId: string;
  memory: { state: "supplied" | "not_supplied"; context_id: string; entries: SharedMemoryEntry[] };
}> {
  const { data, error } = await service.schema("atum").rpc("load_app_memory_turn_context", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
    target_allowed_categories: [...allowedCategories],
  });
  if (error) {
    const evidence = [error.message, error.details, error.hint]
      .filter((value): value is string => typeof value === "string")
      .join("\n");
    if (evidence.includes("app_installation_revoked")) throw new DispatchError("app_installation_revoked", false);
    if (evidence.includes("app_version_unavailable") || evidence.includes("app_memory_version_unavailable")) throw new DispatchError("app_version_unavailable", false);
    if (evidence.includes("app_memory_categories_changed") || evidence.includes("app_memory_context_snapshot_missing")) throw new DispatchError("app_context_invalid", false);
    if (evidence.includes("app_identity_changed")) throw new DispatchError("app_identity_changed", false);
    throw new DispatchError("app_context_load_failed");
  }
  if (!data) throw new DispatchError("lease_lost", false);
  const subjectId = typeof data.subject_id === "string" ? data.subject_id : "";
  const installationId = typeof data.installation_id === "string" ? data.installation_id : "";
  const memory = ProviderMemoryEnvelopeSchema.safeParse(data.memory);
  if (!memory.success) throw new DispatchError("app_context_invalid", false);
  return { subjectId, installationId, memory: memory.data };
}

const EXACT_PAIRWISE_SUBJECT = /^ps_[A-Za-z0-9_-]{43}$/u;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

async function loadLinkedAppSubject(service: SupabaseClient, job: SpecialistTurnJob): Promise<{
  subjectId: string;
  installationId: string;
} | null> {
  const { data, error } = await service.schema("atum").rpc("prepare_app_connection_turn", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
  });
  if (error) throw new DispatchError("linked_subject_load_failed");
  // Absence and withdrawal are different authorities. The legacy resolver
  // returns null for both, which could revive a revoked account via protocol 0.
  if (data?.state === "never_linked") return null;
  if (data?.state === "unlinked") throw new DispatchError("app_not_linked", false);
  if (data?.reason === "app_connection_changed" || data?.reason === "turn_cancelled"
    || data?.reason === "app_unavailable") throw new DispatchError(data.reason, false);
  if (data?.state !== "linked") throw new DispatchError("linked_subject_load_failed");
  const subjectId = typeof data.pairwise_subject === "string" ? data.pairwise_subject : "";
  const installationId = typeof data.installation_id === "string" ? data.installation_id : "";
  if (!EXACT_PAIRWISE_SUBJECT.test(subjectId) || !UUID.test(installationId)
    || !Number.isSafeInteger(data.link_epoch) || data.link_epoch < 1) {
    throw new DispatchError("linked_subject_invalid", false);
  }
  return { subjectId, installationId };
}

async function fail(service: SupabaseClient, job: SpecialistTurnJob, error: unknown): Promise<void> {
  const dispatchError = error instanceof DispatchError ? error : new DispatchError("turn_failed");
  await service.schema("atum").rpc("fail_specialist_turn_job", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
    error_code: dispatchError.code,
    retryable: dispatchError.retryable,
  });
}

export async function processSpecialistTurnJob(service: SupabaseClient, job: SpecialistTurnJob): Promise<"completed" | "failed"> {
  try {
    const serviceConfig = await getSpecialistServiceConfig(job.specialist, service, job.invocation_app_version_id);
    if (!serviceConfig || serviceConfig.appId !== job.app_id) throw new DispatchError("specialist_not_configured", false);
    const specialist = serviceConfig.specialist;
    const profile = serviceConfig.registration.ordinaryProfile;
    if (!profile) throw new DispatchError("specialist_direct_unsupported", false);
    const consentedMemory = serviceConfig.registration.memoryContext === "consented";

    const atum = service.schema("atum");
    const [{ data: source }, { data: participants }, { data: handle }, { data: existingReply }] = await Promise.all([
      atum.from("messages").select("id, content, sender_type, sender_id, created_at, recalled_at, metadata")
        .eq("id", job.source_message_id).eq("conversation_id", job.conversation_id).maybeSingle(),
      atum.from("conversation_participants").select("participant_type, user_id, specialist")
        .eq("conversation_id", job.conversation_id),
      atum.from("handles").select("display_name").eq("user_id", job.user_id).maybeSingle(),
      atum.from("messages").select("id, content").eq("conversation_id", job.conversation_id)
        .eq("sender_type", "specialist").eq("sender_id", job.specialist)
        .contains("metadata", { turn_id: job.source_message_id }).limit(1).maybeSingle(),
    ]);
    const userMember = participants?.some((row) => row.participant_type === "user" && row.user_id === job.user_id);
    const specialistMember = participants?.some((row) => row.participant_type === "specialist" && row.specialist === job.specialist);
    if (!source || source.sender_type !== "user" || source.sender_id !== job.user_id || source.recalled_at || !userMember || !specialistMember) {
      throw new DispatchError("turn_cancelled", false);
    }
    if (existingReply) {
      if (!await complete(service, job)) throw new DispatchError("lease_lost", false);
      return "completed";
    }

    const contextPolicy = await loadTurnContextPolicy(service, {
      conversationId: job.conversation_id, userId: job.user_id, specialist: job.specialist,
    });
    if (contextPolicy === "unavailable") throw new DispatchError("context_policy_unavailable");
    // None of the remote provider contracts currently proves that an
    // authenticated room turn cannot retrieve the member's account memory.
    // Reject before link authority, private-context loaders, or any request.
    if (contextPolicy === "addressed_only" && serviceConfig.kind !== "internal") {
      throw new DispatchError("specialist_room_unsupported", false);
    }
    const actionOwner = isActionOwner(job.user_id);
    const actionsEnabled = contextPolicy === "owner_only" && !consentedMemory && process.env.ATUM_ACTIONS_ENABLED === "true"
      && actionOwner
      && job.invocation_app_version_id !== null;
    const capabilities = negotiateSpecialistCapabilities(specialist, { actionsEnabled });
    const linkedSubject = serviceConfig.kind === "remote" ? await loadLinkedAppSubject(service, job) : null;
    if (profile === "atum.turn-memory/1" && !linkedSubject) throw new DispatchError("app_not_linked", false);
    if (profile === "atum.turn/1" && linkedSubject) throw new DispatchError("specialist_profile_unavailable", false);
    // The legacy context loader records every returned entry as accessed. Do
    // not call it for the pairwise profile until a bounded loader can record
    // exactly the <=8 entries actually sent under the new memory contract.
    const sharedContext = contextPolicy === "addressed_only" || consentedMemory || linkedSubject ? null : await loadTurnContext(service, job);
    const appMemoryContext = consentedMemory ? await loadAppMemoryContext(service, job, specialist.sharedMemoryCategories) : null;
    const locale = source.metadata?.locale === "en" ? "en" : "vi";
    const displayName = handle?.display_name || (locale === "en" ? "Atum user" : "Người dùng Atum");
    const turn = consentedMemory && appMemoryContext
      ? TurnMemoryRequestSchema.parse({
          profile: "atum.turn-memory/1",
          turn_id: job.source_message_id,
          conversation_id: job.conversation_id,
          subject: {
            subject_id: appMemoryContext.subjectId,
            installation_id: appMemoryContext.installationId,
            locale,
            display_name: displayName,
          },
          message: { text: source.content, attachments: [] },
          context: { channel: "atum", client: "web", capabilities, memory: appMemoryContext.memory, handoff: null },
        })
      : linkedSubject
        ? TurnMemoryRequestSchema.parse({
            profile: "atum.turn-memory/1",
            turn_id: job.source_message_id,
            conversation_id: job.conversation_id,
            subject: {
              subject_id: linkedSubject.subjectId,
              installation_id: linkedSubject.installationId,
              locale,
              display_name: displayName,
            },
            message: { text: source.content, attachments: [] },
            context: {
              channel: "atum", client: "web", capabilities,
              memory: { state: "not_supplied", context_id: job.id, entries: [] },
              handoff: null,
            },
          })
      : TurnRequestSchema.parse({
          protocol: 0,
          turn_id: job.source_message_id,
          conversation_id: job.conversation_id,
          user: { id: job.user_id, locale, display_name: displayName },
          message: { text: source.content, attachments: [] },
          context: {
            channel: "atum", client: "web", capabilities,
            memory_context_id: job.id,
            shared_memory: sharedContext?.sharedMemory ?? [],
            handoff: sharedContext?.handoff ?? null,
          },
        });
    if (consentedMemory && serviceConfig.kind === "internal") throw new DispatchError("app_remote_service_required", false);
    const events = serviceConfig.kind === "internal"
      ? runInternalTroly({
          request: TurnRequestSchema.parse(turn),
          messageId: job.source_message_id,
          triggerCreatedAt: source.created_at,
          service,
          contextPolicy,
          actionOwner,
          actionsEnabled,
        })
      : remoteTurn(serviceConfig, turn, profile === "atum.turn-memory/1");

    let terminal = false;
    let streamedText = "";
    let completedText: string | null = null;
    let introductionOffer: (IntroductionOfferEventPayload & { requested_categories: readonly string[] }) | null = null;
    let introductionOfferSeen = false;
    let resourceRefs: ResourceRef[] = [];
    let actionProposal: ActionProposal | null = null;
    for await (const event of events) {
      if (terminal) throw new DispatchError("event_after_terminal", false);
      if (!specialistEventIsNegotiated(event, capabilities)) throw new DispatchError("unnegotiated_capability_event", false);
      if (event.event === "action.request") {
        if (actionProposal) throw new DispatchError("duplicate_action_proposal", false);
        actionProposal = ActionProposalSchema.parse(event.data);
      }
      if (event.event === "intake_required") throw new DispatchError("intake_required", false);
      if (event.event === "introduction.offer") {
        if (introductionOfferSeen) throw new DispatchError("duplicate_introduction_offer", false);
        introductionOfferSeen = true;
        const resolution = event.data.target === specialist.id ? null
          : await resolveAppRegistration(event.data.target, service);
        const target = resolution?.status === "ready" && resolution.registration.ordinaryProfile
          ? resolution.specialist : null;
        if (!target) {
          console.warn("specialist introduction offer ignored", {
            jobId: job.id,
            specialist: specialist.id,
            target: event.data.target,
            reason: "target_not_live",
          });
          continue;
        }
        introductionOffer = { ...event.data, requested_categories: target.sharedMemoryCategories };
      }
      if (event.event === "artifact") {
        try {
          resourceRefs = collectArtifactResourceRef(resourceRefs, event.data);
        } catch (error) {
          if (error instanceof ResourceReferenceError) throw new DispatchError(error.code, false);
          throw error;
        }
      }
      if (event.event === "delta") streamedText += event.data.text;
      if (event.event === "message.complete") {
        if (!event.data.text.trim()) throw new DispatchError("empty_terminal_text", false);
        if (streamedText && streamedText !== event.data.text) throw new DispatchError("canonical_text_mismatch", false);
        terminal = true;
        completedText = event.data.text;
      }
      if (event.event === "error") {
        terminal = true;
        throw new DispatchError(event.data.code, event.data.retryable);
      }
    }
    if (!terminal || completedText === null) throw new DispatchError("incomplete_turn");
    // The database holds the job row lock while validating the fencing token,
    // inserting the one canonical turn reply, and marking the job complete.
    // A lease cannot expire into a second side effect between those steps.
    let durableAction: Parameters<typeof persistAndComplete>[5] = null;
    if (actionProposal && !consentedMemory && sharedContext && "user" in turn) {
      if (!job.invocation_app_version_id) throw new DispatchError("action_app_version_unavailable", false);
      const canonical = serializeActionProposalFingerprintInput(job.id, job.invocation_app_version_id, actionProposal);
      const selectedAt = new Date().toISOString();
      try {
        const ownerMemory = mapOwnerMemorySelections(
          sharedContext.sharedMemory,
          sharedContext.memoryOrigins,
          selectedAt,
        );
        durableAction = {
          proposal: actionProposal,
          requestFingerprint: createHash("sha256").update(canonical).digest("hex"),
          locale: turn.user.locale,
          boundedContext: [source.content],
          ownerMemory,
        };
      } catch (error) {
        if (!(error instanceof DispatchError) || error.code !== "action_context_too_large") throw error;
        console.warn("specialist action withheld", { jobId: job.id, reason: error.code });
        completedText = actionContextTooLargeReply(turn.user.locale);
      }
    }
    if (consentedMemory) {
      const current = await resolveAppRegistration(job.specialist, service);
      if (current.status !== "ready" || current.appVersionId !== job.invocation_app_version_id) {
        await cancelAppMemoryTurn(service, job);
        throw new DispatchError("changed_during_turn", false);
      }
      if (!await persistAppMemoryAndComplete(service, job, completedText, resourceRefs)) throw new DispatchError("lease_lost", false);
    } else if (!await persistAndComplete(service, job, completedText, introductionOffer, resourceRefs, durableAction)) {
      throw new DispatchError("lease_lost", false);
    }
    return "completed";
  } catch (error) {
    console.error("specialist turn failed", {
      jobId: job.id,
      specialist: job.specialist,
      attempt: job.attempts,
      code: error instanceof DispatchError ? error.code : "turn_failed",
    });
    await fail(service, job, error);
    return "failed";
  }
}

async function failAddressedRoomJob(service: SupabaseClient, job: AddressedRoomJob, error: unknown): Promise<void> {
  const dispatchError = error instanceof DispatchError ? error : new DispatchError("turn_failed");
  await service.schema("atum").rpc("fail_addressed_turn_job", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
    error_code: dispatchError.code,
    retryable: dispatchError.retryable,
  });
}

/**
 * Executes a group specialist job.  This deliberately does not share the
 * legacy specialist runner: that runner may load a profile, memory, history,
 * handoff, or host capabilities. The room preflight is the complete authority
 * and the strict room envelope is the only body sent upstream.
 */
export async function processAddressedRoomJob(service: SupabaseClient, job: AddressedRoomJob): Promise<"completed" | "failed"> {
  try {
    const atum = service.schema("atum") as any;
    const { data: preflight, error: preflightError } = await atum.rpc("preflight_addressed_turn_job", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
    });
    if (preflightError) throw new DispatchError("preflight_unavailable");
    // A null result is a terminal result already recorded by the preflight
    // fence; it must never result in an upstream request or retry.
    if (preflight === null) return "completed";
    if (!preflight || typeof preflight !== "object" || Array.isArray(preflight)) {
      throw new DispatchError("room_preflight_invalid", false);
    }
    const value = preflight as Record<string, unknown>;
    if (value.target_type !== "specialist" || typeof value.specialist_id !== "string"
      || typeof value.app_id !== "string" || !["addressed_only", "shared_group"].includes(String(value.context_policy))
      || (value.invocation_kind !== "mention" && value.invocation_kind !== "reply")
      || !value.subject || typeof value.subject !== "object" || Array.isArray(value.subject)) {
      throw new DispatchError("room_preflight_invalid", false);
    }
    const { data: pinned, error: pinError } = await atum.from("addressed_turn_jobs")
      .select("invocation_app_version_id, app_id").eq("id", job.id).eq("lease_token", job.lease_token).maybeSingle();
    if (pinError || !pinned || pinned.app_id !== value.app_id || !pinned.invocation_app_version_id) throw new DispatchError("room_version_unavailable", false);
    const serviceConfig = await getSpecialistServiceConfig(value.specialist_id, service, pinned.invocation_app_version_id);
    // Room turns are available only to remote apps with the room protocol.
    // In particular, never route a room job through Troly's internal path.
    if (!serviceConfig || serviceConfig.kind !== "remote") throw new DispatchError("specialist_room_unsupported", false);
    let request: ReturnType<typeof TurnRoomRequestSchema.parse> | ReturnType<typeof TurnSharedGroupRequestSchema.parse>;
    try {
      request = (value.context_policy === "shared_group" ? TurnSharedGroupRequestSchema : TurnRoomRequestSchema).parse({
        profile: value.context_policy === "shared_group" ? "atum.turn-room/2" : "atum.turn-room/1",
        turn_id: job.id,
        conversation_id: job.conversation_id,
        subject: value.subject,
        invocation: { kind: value.invocation_kind, text: value.content },
        quote: value.quoted_content === null ? null : { text: value.quoted_content },
        context: {
          channel: "atum",
          client: "desktop",
          room: value.context_policy === "shared_group" ? { policy: "shared_group", history: value.history } : { policy: "addressed_only" },
          capabilities: { version: 1, enabled: [] },
        },
      });
    } catch {
      throw new DispatchError("room_preflight_invalid", false);
    }

    let terminal = false;
    let streamedText = "";
    let completedText: string | null = null;
    const emptyCapabilities = { version: 1 as const, enabled: [] };
    for await (const event of remoteTurn(serviceConfig, request, true)) {
      if (terminal || !specialistEventIsNegotiated(event, emptyCapabilities)) {
        throw new DispatchError("unnegotiated_capability_event", false);
      }
      if (event.event === "delta") streamedText += event.data.text;
      if (event.event === "message.complete") {
        if (!event.data.text.trim() || (streamedText && streamedText !== event.data.text)) {
          throw new DispatchError("canonical_text_mismatch", false);
        }
        terminal = true;
        completedText = event.data.text;
      }
      if (event.event === "error") {
        terminal = true;
        throw new DispatchError(event.data.code, event.data.retryable);
      }
    }
    if (!terminal || completedText === null) throw new DispatchError("incomplete_turn");
    const { data, error } = await atum.rpc("persist_addressed_turn_reply", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
      target_reply_id: crypto.randomUUID(),
      reply_text: completedText,
    });
    if (error?.message?.includes("app_connection_changed")) throw new DispatchError("app_connection_changed", false);
  if (error) throw new DispatchError("reply_persist_failed");
    if (data?.state === "cancelled") throw new DispatchError(typeof data.reason === "string" ? data.reason : "turn_cancelled", false);
    if (data?.state !== "completed") throw new DispatchError("lease_lost", false);
    return "completed";
  } catch (error) {
    console.error("room specialist turn failed", {
      jobId: job.id,
      code: error instanceof DispatchError ? error.code : "turn_failed",
    });
    await failAddressedRoomJob(service, job, error);
    return "failed";
  }
}

async function failPrivateAdvisoryJob(
  service: SupabaseClient,
  job: PrivateAdvisorySpecialistJob,
  error: unknown,
): Promise<void> {
  const dispatchError = error instanceof DispatchError ? error : new DispatchError("turn_failed");
  await service.schema("atum").rpc("fail_private_advisory_turn_job", {
    target_job_id: job.id,
    target_lease_token: job.lease_token,
    error_code: dispatchError.code,
    retryable: dispatchError.retryable,
  });
}

/**
 * Executes only a specialist-owned advisory slot. The preflight projection is
 * authoritative: advisory turns never load a provider memory blob, a local
 * profile, or an inherited room context.
 */
export async function processPrivateAdvisorySpecialistJob(
  service: SupabaseClient,
  job: PrivateAdvisorySpecialistJob,
): Promise<"completed" | "failed"> {
  try {
    const atum = service.schema("atum") as any;
    const { data: preflight, error: preflightError } = await atum.rpc("preflight_private_advisory_turn_job", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
    });
    // A stale source, changed audience, or changed link is cancelled by the
    // preflight fence. It is not a provider failure and must not retry.
    if (preflightError) throw new DispatchError("preflight_unavailable");
    if (preflight === null) return "completed";
    if (!preflight || typeof preflight !== "object" || Array.isArray(preflight)) {
      throw new DispatchError("advisory_preflight_invalid", false);
    }
    const value = preflight as Record<string, unknown>;
    if (typeof value.conversation_id !== "string" || typeof value.turn_id !== "string"
      || !value.request || typeof value.request !== "object" || Array.isArray(value.request)
      || !value.round || typeof value.round !== "object" || Array.isArray(value.round)
      || !value.subject || typeof value.subject !== "object" || Array.isArray(value.subject)
      || !value.context || typeof value.context !== "object" || Array.isArray(value.context)
      || !value.target || typeof value.target !== "object" || Array.isArray(value.target)) {
      throw new DispatchError("advisory_preflight_invalid", false);
    }
    const target = value.target as Record<string, unknown>;
    if (target.type !== "specialist" || typeof target.id !== "string" || typeof value.audience_revision !== "number") {
      throw new DispatchError("advisory_preflight_invalid", false);
    }
    const { data: pinned, error: pinError } = await atum.from("private_advisory_turn_jobs")
      .select("invocation_app_version_id, app_id").eq("id", job.id).eq("lease_token", job.lease_token).maybeSingle();
    if (pinError || !pinned?.invocation_app_version_id) throw new DispatchError("advisory_version_unavailable", false);
    const serviceConfig = await getSpecialistServiceConfig(target.id, service, pinned.invocation_app_version_id);
    if (!serviceConfig || serviceConfig.kind !== "remote" || serviceConfig.appId !== pinned.app_id) {
      throw new DispatchError("specialist_advisory_unsupported", false);
    }
    const specialist = serviceConfig.specialist;
    // Advisory actions need a distinct owner/app-version execution authority.
    // This path deliberately negotiates durable artifacts and embeds only.
    const capabilities = negotiateSpecialistCapabilities(specialist, { actionsEnabled: false });
    let request: ReturnType<typeof TurnAdvisoryRequestSchema.parse>;
    try {
      request = TurnAdvisoryRequestSchema.parse({
        profile: "atum.turn-advisory/1",
        turn_id: value.turn_id,
        conversation_id: value.conversation_id,
        subject: value.subject,
        request: value.request,
        round: value.round,
        context: {
          channel: "atum",
          client: "desktop",
          mode: "private_advisory",
          audience_revision: value.audience_revision,
          advisor: { kind: "specialist", id: target.id },
          context_revision: (value.context as Record<string, unknown>).context_revision,
          invalidations: (value.context as Record<string, unknown>).invalidations,
          messages: (value.context as Record<string, unknown>).messages,
          watermark: (value.context as Record<string, unknown>).watermark,
          capabilities,
        },
      });
    } catch {
      throw new DispatchError("advisory_preflight_invalid", false);
    }
    const canonicalRequest = canonicalJson(request);
    const { data: frozenRequest, error: freezeError } = await atum.rpc("freeze_private_advisory_turn_request", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
      request_payload: JSON.parse(canonicalRequest),
      request_digest: createHash("sha256").update(canonicalRequest).digest("hex"),
    });
    if (freezeError || !frozenRequest) throw new DispatchError("request_freeze_failed");
    try {
      request = TurnAdvisoryRequestSchema.parse(frozenRequest);
    } catch {
      throw new DispatchError("advisory_request_snapshot_invalid", false);
    }

    let terminal = false;
    let streamedText = "";
    let completedText: string | null = null;
    let resourceRefs: ResourceRef[] = [];
    for await (const event of remoteTurn(serviceConfig, request, true)) {
      if (terminal || !specialistEventIsNegotiated(event, capabilities)) {
        throw new DispatchError("unnegotiated_capability_event", false);
      }
      if (event.event === "artifact") {
        try {
          resourceRefs = collectArtifactResourceRef(resourceRefs, event.data);
        } catch (error) {
          if (error instanceof ResourceReferenceError) throw new DispatchError(error.code, false);
          throw error;
        }
      }
      if (event.event === "delta") streamedText += event.data.text;
      if (event.event === "message.complete") {
        if (!event.data.text.trim() || (streamedText && streamedText !== event.data.text)) {
          throw new DispatchError("canonical_text_mismatch", false);
        }
        terminal = true;
        completedText = event.data.text;
      }
      if (event.event === "error") {
        terminal = true;
        throw new DispatchError(event.data.code, event.data.retryable);
      }
    }
    if (!terminal || completedText === null) throw new DispatchError("incomplete_turn");
    const { data, error } = await atum.rpc("persist_private_advisory_turn_reply", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
      target_reply_id: crypto.randomUUID(),
      reply_text: completedText,
      resource_refs: resourceRefs,
    });
    if (error?.message?.includes("app_connection_changed")) throw new DispatchError("app_connection_changed", false);
  if (error) throw new DispatchError("reply_persist_failed");
    if (data?.state === "cancelled") throw new DispatchError(typeof data.reason === "string" ? data.reason : "turn_cancelled", false);
    if (data?.state !== "completed") throw new DispatchError("lease_lost", false);
    return "completed";
  } catch (error) {
    console.error("private advisory specialist turn failed", {
      jobId: job.id,
      code: error instanceof DispatchError ? error.code : "turn_failed",
    });
    await failPrivateAdvisoryJob(service, job, error);
    return "failed";
  }
}

export async function claimSpecialistTurnJobs(service: SupabaseClient, batchSize = 3): Promise<SpecialistTurnJob[]> {
  const { data, error } = await service.schema("atum").rpc("claim_specialist_turn_jobs", {
    batch_size: batchSize,
    lease_seconds: 150,
  });
  if (error) throw new Error("specialist_turn_claim_failed", { cause: error });
  return (data ?? []) as SpecialistTurnJob[];
}

/** Only the service cron drains room specialist jobs; owned assistant jobs retain user-bearer billing authority. */
export async function claimAddressedRoomJobs(service: SupabaseClient, batchSize = 3): Promise<AddressedRoomJob[]> {
  const { data, error } = await service.schema("atum").rpc("claim_addressed_room_jobs", {
    batch_size: batchSize,
    lease_seconds: 150,
  });
  if (error) throw new Error("addressed_room_claim_failed", { cause: error });
  return (data ?? []) as AddressedRoomJob[];
}

/** The cron runner must never claim owner-run assistant slots. */
export async function claimPrivateAdvisorySpecialistJobs(
  service: SupabaseClient,
  batchSize = 3,
  scope?: { ownerUserId: string; conversationId?: string },
): Promise<PrivateAdvisorySpecialistJob[]> {
  const { data, error } = await service.schema("atum").rpc("claim_private_advisory_specialist_jobs", {
    batch_size: batchSize,
    lease_seconds: 150,
    ...(scope ? { requested_owner_user_id: scope.ownerUserId, requested_conversation_id: scope.conversationId ?? null } : {}),
  });
  if (error) throw new Error("private_advisory_turn_claim_failed", { cause: error });
  return (data ?? []) as PrivateAdvisorySpecialistJob[];
}

/** One already-authorized slot per HTTP lifetime; subsequent desktop polls
 * continue the finite round. Database leases serialize concurrent wakeups. */
export async function dispatchNextPrivateAdvisorySpecialist(
  service: SupabaseClient,
  ownerUserId: string,
  conversationId?: string,
): Promise<"completed" | "failed" | "empty"> {
  const [job] = await claimPrivateAdvisorySpecialistJobs(service, 1, { ownerUserId, ...(conversationId ? { conversationId } : {}) });
  return job ? processPrivateAdvisorySpecialistJob(service, job) : "empty";
}

export async function claimSpecialistTurnJob(
  service: SupabaseClient,
  messageId: string,
  specialist: string,
): Promise<SpecialistTurnJob | null> {
  const { data, error } = await service.schema("atum").rpc("claim_specialist_turn_job", {
    target_message_id: messageId,
    target_specialist: specialist,
    lease_seconds: 150,
  });
  if (error) throw new Error("specialist_turn_claim_failed", { cause: error });
  return (data?.[0] ?? null) as SpecialistTurnJob | null;
}

export async function dispatchSpecialistSourceMessage(
  service: SupabaseClient,
  messageId: string,
  specialist: string,
): Promise<"completed" | "failed" | "already_claimed"> {
  const job = await claimSpecialistTurnJob(service, messageId, specialist);
  return job ? processSpecialistTurnJob(service, job) : "already_claimed";
}
