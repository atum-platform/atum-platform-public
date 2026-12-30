import "server-only";

import { buildAddressedMentionPrompt, buildMentionPrompt } from "./mention-frame";

// The route has a 180-second ceiling. Leave time to record a fenced failure.
const MANAGED_MODEL_TIMEOUT_MS = 150_000;

type MentionJob = {
  id: string;
  source_message_id: string;
  conversation_id: string;
  user_id: string;
  mention_owner_user_id: string;
  mention_revision: number;
  lease_token: string;
};

type MentionDeliveryDeps = {
  actorUserId: string;
  accessToken: string;
  requestUrl: string;
  service: any;
  actor: any;
  fetchImpl?: typeof fetch;
  randomUuid?: () => string;
};

type AddressedTurnJob = {
  id: string;
  lease_token: string;
};

/**
 * The queue has one executor. Web cookies and desktop bearer authentication
 * differ only in how they create `actor`; all claim, preflight, reservation,
 * provider, failure, and persistence rules intentionally run here.
 */
export async function deliverMentionJobs(deps: MentionDeliveryDeps) {
  const atum = deps.service.schema("atum") as any;
  const { data: claimed, error: claimError } = await atum.rpc("claim_mention_turn_jobs", {
    target_user_id: deps.actorUserId,
    batch_size: 1,
    lease_seconds: 300,
  });
  if (claimError) return { unavailable: true as const, claimed: 0, completed: 0 };

  const jobs = (Array.isArray(claimed) ? claimed : []) as MentionJob[];
  let completed = 0;
  const fetchImpl = deps.fetchImpl ?? fetch;
  const randomUuid = deps.randomUuid ?? (() => crypto.randomUUID());

  for (const job of jobs) {
    // Cheap preflight avoids spending a managed reservation for a recalled,
    // edited, renamed, or otherwise stale job. The persistence RPC repeats
    // these checks while it owns the job lock; this is only the cost saver.
    const [sourceResult, mentionResult] = await Promise.all([
      atum.from("messages").select("content, recalled_at, version").eq("id", job.source_message_id).maybeSingle(),
      atum.from("message_mentions").select("start_offset, end_offset, mention_token, source_version")
        .eq("message_id", job.source_message_id).eq("conversation_id", job.conversation_id)
        .eq("mentioned_agent", "binh-minh").eq("owner_user_id", job.mention_owner_user_id)
        .eq("revision", job.mention_revision).maybeSingle(),
    ]);
    if (sourceResult.error || mentionResult.error) {
      await atum.rpc("fail_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "preflight_unavailable", retryable: true,
      });
      continue;
    }
    const source = sourceResult.data;
    const mention = mentionResult.data;
    if (!source || !mention || typeof source.content !== "string" || source.recalled_at !== null
      || source.version !== mention.source_version) {
      await atum.rpc("dead_letter_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "mention_revoked",
      });
      continue;
    }
    const sourcePoints = [...source.content];
    if (sourcePoints.slice(mention.start_offset, mention.end_offset).join("") !== mention.mention_token) {
      await atum.rpc("dead_letter_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "mention_revoked",
      });
      continue;
    }

    const { data: reservation, error: reserveError } = await (deps.actor.schema("atum") as any)
      .rpc("reserve_owner_managed_alias", { target_access_alias: "binh-minh" });
    if (reserveError?.message?.includes("owner_managed_exhausted")) {
      await atum.rpc("dead_letter_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "allowance_exhausted",
      });
      continue;
    }
    if (reserveError || !reservation?.reservation_id || !reservation?.claim_id) {
      await atum.rpc("fail_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "metering_unavailable", retryable: true,
      });
      continue;
    }

    let upstream: Response;
    try {
      upstream = await fetchImpl(new URL("/api/managed-model/chat/completions", deps.requestUrl), {
        method: "POST",
        signal: AbortSignal.timeout(MANAGED_MODEL_TIMEOUT_MS),
        headers: {
          authorization: `Bearer ${deps.accessToken}`,
          "content-type": "application/json",
          "x-atum-reservation-id": reservation.reservation_id,
          "x-atum-claim-id": reservation.claim_id,
        },
        body: JSON.stringify({
          model: "binh-minh",
          stream: false,
          messages: buildMentionPrompt({ humanText: source.content }),
        }),
      });
    } catch {
      // A transport exception, including a timeout, may have reached the
      // managed-model route. This finalizer consults its durable billing
      // evidence before releasing an unbilled reservation; HTTP failures are
      // settled by that route itself.
      await atum.rpc("finalize_owner_managed_unbilled_reservation", {
        target_reservation_id: reservation.reservation_id,
        target_subject_id: deps.actorUserId,
        reason: "mention_dispatch_unreachable",
      });
      await atum.rpc("fail_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "provider_unreachable", retryable: true,
      });
      continue;
    }

    const payload = await upstream.json().catch(() => null) as { choices?: { message?: { content?: unknown } }[] } | null;
    const text = payload?.choices?.[0]?.message?.content;
    if (!upstream.ok || typeof text !== "string" || !text.trim()) {
      await atum.rpc("fail_mention_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token, error_code: "provider_failed", retryable: true,
      });
      continue;
    }
    const { data: persisted } = await atum.rpc("persist_mention_turn_reply", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
      target_reply_id: randomUuid(),
      reply_text: text.trim(),
    });
    if (persisted?.state === "completed") completed += 1;
  }

  return { unavailable: false as const, claimed: jobs.length, completed };
}

/**
 * Executes the additive addressed ledger. Its preflight RPC is the only read
 * of source text: it fences the lease and returns no history, identity, or
 * target metadata to the model worker.
 */
export async function deliverAddressedMentionJobs(deps: MentionDeliveryDeps) {
  const atum = deps.service.schema("atum") as any;
  const { data: claimed, error: claimError } = await atum.rpc("claim_addressed_turn_jobs", {
    target_user_id: deps.actorUserId,
    batch_size: 1,
    lease_seconds: 300,
  });
  if (claimError) return { unavailable: true as const, claimed: 0, completed: 0 };

  const jobs = (Array.isArray(claimed) ? claimed : []) as AddressedTurnJob[];
  let completed = 0;
  const fetchImpl = deps.fetchImpl ?? fetch;
  const randomUuid = deps.randomUuid ?? (() => crypto.randomUUID());

  for (const job of jobs) {
    const { data: preflight, error: preflightError } = await atum.rpc("preflight_addressed_turn_job", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
    });
    if (preflightError) {
      await atum.rpc("fail_addressed_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token,
        error_code: "preflight_unavailable", retryable: true,
      });
      continue;
    }
    // Null and terminal replies are durable outcomes decided by the preflight
    // RPC. They must not reserve model capacity or be retried by this worker.
    const content = preflight && typeof preflight === "object" && typeof preflight.content === "string"
      ? preflight.content : null;
    // Direct rows remain the legacy `{content}` preflight. A negotiated room
    // assistant row may additionally carry the explicit quote that its sender
    // consented to share. Do not read any context outside that fenced payload.
    const quotedContent = preflight && typeof preflight === "object"
      && (preflight as { context_policy?: unknown }).context_policy === "addressed_only"
      && typeof (preflight as { quoted_content?: unknown }).quoted_content === "string"
      ? (preflight as { quoted_content: string }).quoted_content : null;
    if (!content || !content.trim()) continue;

    const { data: reservation, error: reserveError } = await (deps.actor.schema("atum") as any)
      .rpc("reserve_owner_managed_alias", { target_access_alias: "binh-minh" });
    if (reserveError?.message?.includes("owner_managed_exhausted")) {
      await atum.rpc("fail_addressed_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token,
        error_code: "allowance_exhausted", retryable: false,
      });
      continue;
    }
    if (reserveError || !reservation?.reservation_id || !reservation?.claim_id) {
      await atum.rpc("fail_addressed_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token,
        error_code: "metering_unavailable", retryable: true,
      });
      continue;
    }

    let upstream: Response;
    try {
      upstream = await fetchImpl(new URL("/api/managed-model/chat/completions", deps.requestUrl), {
        method: "POST",
        signal: AbortSignal.timeout(MANAGED_MODEL_TIMEOUT_MS),
        headers: {
          authorization: `Bearer ${deps.accessToken}`,
          "content-type": "application/json",
          "x-atum-reservation-id": reservation.reservation_id,
          "x-atum-claim-id": reservation.claim_id,
        },
        body: JSON.stringify({
          model: "binh-minh",
          stream: false,
          messages: buildAddressedMentionPrompt({ humanText: content, quotedContent }),
        }),
      });
    } catch {
      await atum.rpc("finalize_owner_managed_unbilled_reservation", {
        target_reservation_id: reservation.reservation_id,
        target_subject_id: deps.actorUserId,
        reason: "addressed_dispatch_unreachable",
      });
      await atum.rpc("fail_addressed_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token,
        error_code: "provider_unreachable", retryable: true,
      });
      continue;
    }

    const payload = await upstream.json().catch(() => null) as { choices?: { message?: { content?: unknown } }[] } | null;
    const text = payload?.choices?.[0]?.message?.content;
    if (!upstream.ok || typeof text !== "string" || !text.trim()) {
      await atum.rpc("fail_addressed_turn_job", {
        target_job_id: job.id, target_lease_token: job.lease_token,
        error_code: "provider_failed", retryable: true,
      });
      continue;
    }
    const { data: persisted } = await atum.rpc("persist_addressed_turn_reply", {
      target_job_id: job.id,
      target_lease_token: job.lease_token,
      target_reply_id: randomUuid(),
      reply_text: text.trim(),
    });
    if (persisted?.state === "completed") completed += 1;
  }
  return { unavailable: false as const, claimed: jobs.length, completed };
}

/**
 * One shared bearer worker drains both ledgers on every request. Each queue
 * claims one job, keeping both old and new work moving while capping the call
 * at two paid model invocations.
 */
export async function deliverMentionQueues(deps: MentionDeliveryDeps) {
  const [legacy, addressed] = await Promise.all([
    deliverMentionJobs(deps),
    deliverAddressedMentionJobs(deps),
  ]);
  return {
    unavailable: legacy.unavailable && addressed.unavailable,
    claimed: legacy.claimed + addressed.claimed,
    completed: legacy.completed + addressed.completed,
  };
}
