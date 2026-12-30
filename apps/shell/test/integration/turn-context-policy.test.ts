// @vitest-environment node
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { fileURLToPath } from "node:url";

import { createClient } from "@supabase/supabase-js";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { loadTurnContextPolicy } from "../../src/lib/specialists/turn-context-policy";

function localSupabase() {
  const repositoryRoot = fileURLToPath(new URL("../../../../", import.meta.url));
  const raw = execFileSync("pnpm", ["exec", "supabase", "status", "-o", "env"], {
    cwd: repositoryRoot,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  const values = Object.fromEntries(raw.split("\n").flatMap((line) => {
    const match = line.match(/^([A-Z0-9_]+)="?(.*?)"?$/u);
    return match ? [[match[1], match[2]]] : [];
  }));
  const apiUrl = values.API_URL;
  const serviceRoleKey = values.SERVICE_ROLE_KEY;
  if (!apiUrl || !serviceRoleKey) throw new Error("local_supabase_status_incomplete");
  const endpoint = new URL(apiUrl);
  if (!["127.0.0.1", "localhost", "::1"].includes(endpoint.hostname)
    || !["55321", "55322"].includes(endpoint.port)) {
    throw new Error("local_supabase_endpoint_required");
  }
  return { apiUrl, serviceRoleKey };
}

describe("turn-context policy PostgREST relation seam", () => {
  it("embeds a real owner/specialist pair and fails closed for an unknown conversation", async () => {
    const { apiUrl, serviceRoleKey } = localSupabase();
    const service = createClient(apiUrl, serviceRoleKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    const atum = service.schema("atum");
    const nonce = randomUUID();
    const email = `atum-turn-context-${nonce}@example.test`;
    let ownerId: string | null = null;
    let conversationId: string | null = null;

    try {
      const { data: created, error: createError } = await service.auth.admin.createUser({
        email,
        password: `TurnContext-${nonce}`,
        email_confirm: true,
      });
      if (createError) throw createError;
      ownerId = created.user.id;

      const { error: handleError } = await atum.from("handles").insert({
        user_id: ownerId,
        handle: `tc-${nonce.replaceAll("-", "").slice(0, 20)}`,
        display_name: "Turn context seam",
      });
      if (handleError) throw handleError;

      // 0036 revokes the raw service-role entry point; its service wrapper
      // invokes ensure_specialist_conversation internally and preserves the
      // production conversation/participant write path.
      const { data: ensured, error: ensureError } = await atum.rpc("ensure_user_specialist_conversation", {
        owner_id: ownerId,
        specialist_id: "troly",
        specialist_name: "Trợ lý",
      });
      if (ensureError || typeof ensured !== "string") throw ensureError ?? new Error("specialist_conversation_not_created");
      conversationId = ensured;

      const embedded = await atum.from("conversations")
        .select("*, conversation_participants(*)")
        .eq("id", conversationId)
        .maybeSingle();
      expect(embedded.error).toBeNull();
      expect(embedded.data?.id).toBe(conversationId);
      expect(embedded.data?.conversation_participants).toHaveLength(2);
      expect(embedded.data?.conversation_participants).toEqual(expect.arrayContaining([
        expect.objectContaining({ participant_type: "user", user_id: ownerId, specialist: null }),
        expect.objectContaining({ participant_type: "specialist", user_id: null, specialist: "troly" }),
      ]));

      await expect(loadTurnContextPolicy(service, {
        conversationId,
        userId: ownerId,
        specialist: "troly",
      })).resolves.toBe("owner_only");

      const unknownConversationId = randomUUID();
      const unknown = await atum.from("conversations")
        .select("*, conversation_participants(*)")
        .eq("id", unknownConversationId)
        .maybeSingle();
      expect(unknown.error).toBeNull();
      expect(unknown.data).toBeNull();
      await expect(loadTurnContextPolicy(service, {
        conversationId: unknownConversationId,
        userId: ownerId,
        specialist: "troly",
      })).resolves.toBe("addressed_only");
    } finally {
      if (conversationId) {
        const { error } = await atum.from("conversations").delete().eq("id", conversationId);
        expect.soft(error).toBeNull();
      }
      if (ownerId) {
        const { error } = await service.auth.admin.deleteUser(ownerId);
        expect.soft(error).toBeNull();
      }
    }
  });
});
