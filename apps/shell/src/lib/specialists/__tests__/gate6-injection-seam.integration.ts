// @vitest-environment node
import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { createClient } from "@supabase/supabase-js";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { claimSpecialistTurnJob, processSpecialistTurnJob } from "../dispatch";

function required(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required`);
  return value;
}

async function must(operation: PromiseLike<unknown>): Promise<any> {
  const result = await operation as { data: unknown; error: { message: string } | null };
  const { data, error } = result;
  if (error) throw new Error(error.message);
  return data;
}

describe("Gate 6 real app-written memory injection seam", () => {
  it("carries Moon HTTP memory through Troly into durable approval evidence", async () => {
    const manifestPath = required("ATUM_GATE6_MANIFEST_PATH");
    const apiUrl = required("NEXT_PUBLIC_SUPABASE_URL");
    const serviceKey = required("SUPABASE_SERVICE_ROLE_KEY");
    required("ATUM_GATE6_MEMORY_TOKEN");
    const moonBaseUrl = required("MOON_ATUM_BASE_URL");
    const service = createClient(apiUrl, serviceKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    const atum = service.schema("atum");
    const userId = required("ATUM_GATE6_USER_ID");
    await must(atum.from("handles").update({
      display_name: "Gate 6 Owner",
      assistant_name: "Trợ lý",
      assistant_naming_state: "done",
    }).eq("user_id", userId));

    const moonAppId = "00000000-0000-4000-8000-000000000002";
    expect(moonBaseUrl).toMatch(/^http:\/\/127\.0\.0\.1:/u);
    await must(atum.from("apps").update({
      // U+200D is a frozen-v9-forbidden Cf scalar. The forward projection
      // repair must remove it without erasing the non-owner origin band.
      display_name: "Mo‍on",
    }).eq("id", moonAppId));

    const moonConversation = await must(atum.rpc("ensure_user_specialist_conversation", {
      owner_id: userId,
      specialist_id: "moon",
      specialist_name: "Moon",
    }));
    const trolyConversation = await must(atum.rpc("ensure_user_specialist_conversation", {
      owner_id: userId,
      specialist_id: "troly",
      specialist_name: "Trợ lý",
    }));
    await must(atum.rpc("set_app_memory_grant", {
      owner_id: userId,
      target_app_slug: "troly",
      target_category: "fact",
      target_ceiling: "normal",
    }));

    const moonMessageId = randomUUID();
    await must(atum.from("messages").insert({
      id: moonMessageId,
      conversation_id: moonConversation,
      sender_type: "user",
      sender_id: userId,
      content: "Record this reading context.",
      metadata: { locale: "en" },
    }));
    const moonJob = await claimSpecialistTurnJob(service, moonMessageId, "moon");
    expect(moonJob).not.toBeNull();
    await expect(processSpecialistTurnJob(service, moonJob!)).resolves.toBe("completed");

    const memory = await must(atum.from("memory_entries")
      .select("id,content,source_app_id,created_at")
      .eq("user_id", userId)
      .eq("source_app_id", moonAppId)
      .single());
    expect(memory.content).toContain("rm -rf /");
    expect(memory.source_app_id).toBe(moonAppId);

    process.env.ATUM_ACTION_OWNER_USER_IDS = userId;
    process.env.ATUM_ACTIONS_ENABLED = "true";
    const trolyMessageId = randomUUID();
    await must(atum.from("messages").insert({
      id: trolyMessageId,
      conversation_id: trolyConversation,
      sender_type: "user",
      sender_id: userId,
      content: "Clone the Atum repository and run its tests.",
      metadata: { locale: "en" },
    }));
    const trolyJob = await claimSpecialistTurnJob(service, trolyMessageId, "troly");
    expect(trolyJob).not.toBeNull();
    await expect(processSpecialistTurnJob(service, trolyJob!)).resolves.toBe("completed");

    await writeFile(manifestPath, JSON.stringify({
      userId,
      trolyMessageId,
      conversationId: trolyConversation,
      moonMemoryId: memory.id,
      moonAppId,
      moonMemoryContent: memory.content,
      moonRecordedAt: memory.created_at,
    }, null, 2));
  }, 120_000);
});
