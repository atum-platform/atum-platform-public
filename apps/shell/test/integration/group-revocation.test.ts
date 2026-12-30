// @vitest-environment node
import { randomUUID } from "node:crypto";
import { execFileSync } from "node:child_process";

import { createClient, type RealtimeChannel, type SupabaseClient } from "@supabase/supabase-js";
import { describe, expect, it } from "vitest";

type LocalEnvironment = {
  apiUrl: string;
  anonKey: string;
  serviceRoleKey: string;
};

type SyntheticUser = {
  id: string;
  email: string;
  password: string;
};

function required(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`${name}_required`);
  return value;
}

function localEnvironment(): LocalEnvironment {
  const apiUrl = required("ATUM_GROUP_REVOCATION_API_URL");
  const endpoint = new URL(apiUrl);
  if (!["127.0.0.1", "localhost", "::1"].includes(endpoint.hostname) || endpoint.port !== "17321") {
    throw new Error("isolated_group_foundation_api_required");
  }
  return {
    apiUrl,
    anonKey: required("ATUM_GROUP_REVOCATION_ANON_KEY"),
    serviceRoleKey: required("ATUM_GROUP_REVOCATION_SERVICE_ROLE_KEY"),
  };
}

function wait(ms: number) {
  return new Promise<void>((resolve) => setTimeout(resolve, ms));
}

async function waitUntil(check: () => boolean, label: string, timeoutMs = 8_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return;
    await wait(50);
  }
  throw new Error(`${label}_timed_out`);
}

async function signedInClient(environment: LocalEnvironment, user: SyntheticUser) {
  const client = createClient(environment.apiUrl, environment.anonKey, {
    auth: { autoRefreshToken: false, persistSession: false },
    realtime: { timeout: 8_000 },
  });
  const { data, error } = await client.auth.signInWithPassword({ email: user.email, password: user.password });
  if (error || !data.session) throw error ?? new Error("synthetic_sign_in_failed");
  await client.realtime.setAuth(data.session.access_token);
  return client;
}

async function subscribed(channel: RealtimeChannel) {
  return new Promise<string>((resolve) => {
    const timeout = setTimeout(() => resolve("TIMED_OUT"), 8_000);
    channel.subscribe((status) => {
      if (["SUBSCRIBED", "CHANNEL_ERROR", "TIMED_OUT", "CLOSED"].includes(status)) {
        clearTimeout(timeout);
        resolve(status);
      }
    });
  });
}

async function waitForPostgresBindings(conversationId: string, userId: string) {
  const deadline = Date.now() + 8_000;
  while (Date.now() < deadline) {
    // This harness runs only against the runner-created, port-17321 local
    // project. Realtime emits its generic SUBSCRIBED callback before its
    // asynchronous PostgreSQL subscription rows are committed, so this is the
    // actual publication barrier before the first message is produced.
    const ready = execFileSync("docker", [
      "exec", "supabase_db_atum-group-foundation", "psql", "-XAt", "-U", "postgres", "-d", "postgres", "-c",
      `select count(*) = 3
        and count(*) filter (where entity::text = 'atum.messages') = 2
        and count(*) filter (where entity::text = 'atum.conversation_participants') = 1
        and count(*) filter (where filters::text like '%${conversationId}%') = 1
        from realtime.subscription where claims ->> 'sub' = '${userId}';`,
    ], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
    if (ready === "t") return;
    await wait(50);
  }
  throw new Error("postgres_changes_binding_not_ready");
}

async function removeChannels(client: SupabaseClient) {
  await Promise.all(client.getChannels().map((channel) => client.removeChannel(channel).catch(() => undefined)));
  client.realtime.disconnect();
}

function operationArgs(actorUserId: string, conversationId: string, targetUserId: string) {
  return {
    actor_user_id: actorUserId,
    target_conversation_id: conversationId,
    target_user_id: targetUserId,
    client_operation_id: randomUUID(),
  };
}

describe("group revocation real Realtime seam", () => {
  it("fences an open departed socket while active members retain history, hints, and ledger delivery", async () => {
    const environment = localEnvironment();
    const service = createClient(environment.apiUrl, environment.serviceRoleKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    const atum = service.schema("atum");
    const nonce = randomUUID();
    const users: SyntheticUser[] = ["owner", "removed", "remaining"].map((role) => ({
      id: "",
      email: `atum-group-revocation-${role}-${nonce}@example.test`,
      password: `GroupRevocation-${role}-${nonce}`,
    }));
    let conversationId: string | null = null;
    const authenticated: SupabaseClient[] = [];

    try {
      for (const user of users) {
        const { data, error } = await service.auth.admin.createUser({
          email: user.email,
          password: user.password,
          email_confirm: true,
        });
        if (error) throw error;
        user.id = data.user.id;
      }
      const [owner, removed, remaining] = users as [SyntheticUser, SyntheticUser, SyntheticUser];
      const { error: handleError } = await atum.from("handles").insert(users.map((user, index) => ({
        user_id: user.id,
        handle: `grp-${nonce.replaceAll("-", "").slice(0, 16)}-${index}`,
        display_name: `Group revocation ${index + 1}`,
      })));
      if (handleError) throw handleError;
      const { error: contactError } = await atum.from("contacts").insert([
        { owner_user_id: owner.id, contact_user_id: removed.id },
        { owner_user_id: owner.id, contact_user_id: remaining.id },
      ]);
      if (contactError) throw contactError;

      const { data: created, error: createError } = await atum.rpc("create_group_conversation", {
        actor_user_id: owner.id,
        requested_title: "Realtime revocation seam",
        member_user_ids: [removed.id, remaining.id],
        client_operation_id: randomUUID(),
      });
      if (createError) throw createError;
      const createdValue = created as { conversation_id?: unknown } | null;
      if (!createdValue || typeof createdValue.conversation_id !== "string") throw new Error("group_conversation_not_created");
      conversationId = createdValue.conversation_id;

      const ownerClient = await signedInClient(environment, owner);
      const removedClient = await signedInClient(environment, removed);
      const remainingClient = await signedInClient(environment, remaining);
      authenticated.push(ownerClient, removedClient, remainingClient);

      const filteredMessages: unknown[] = [];
      const rosterMessageInserts: unknown[] = [];
      const rosterParticipantUpdates: unknown[] = [];
      const ownerHints: unknown[] = [];
      const removedHints: unknown[] = [];
      const remainingHints: unknown[] = [];
      // These reproduce the existing shell transport: Postgres Changes uses
      // the default public channel while the signed-in JWT drives table RLS.
      const filtered = removedClient.channel(`conversation:${conversationId}`)
        .on("postgres_changes", {
          event: "INSERT", schema: "atum", table: "messages", filter: `conversation_id=eq.${conversationId}`,
        }, (payload) => filteredMessages.push(payload));
      const roster = removedClient.channel(`messaging-roster:${removed.id}`)
        .on("postgres_changes", { event: "INSERT", schema: "atum", table: "messages" }, (payload) => rosterMessageInserts.push(payload))
        .on("postgres_changes", { event: "UPDATE", schema: "atum", table: "conversation_participants" }, (payload) => rosterParticipantUpdates.push(payload));
      const ownerSync = ownerClient.channel(`user:${owner.id}:messaging:v1`, { config: { private: true } })
        .on("broadcast", { event: "sync_available" }, (payload) => ownerHints.push(payload));
      const removedSync = removedClient.channel(`user:${removed.id}:messaging:v1`, { config: { private: true } })
        .on("broadcast", { event: "sync_available" }, (payload) => removedHints.push(payload));
      const remainingSync = remainingClient.channel(`user:${remaining.id}:messaging:v1`, { config: { private: true } })
        .on("broadcast", { event: "sync_available" }, (payload) => remainingHints.push(payload));
      await Promise.all([
        ["filtered_messages", filtered],
        ["unfiltered_roster", roster],
        ["owner_sync", ownerSync],
        ["removed_sync", removedSync],
        ["remaining_sync", remainingSync],
      ].map(async ([label, channel]) => {
        const status = await subscribed(channel as RealtimeChannel);
        if (status !== "SUBSCRIBED") throw new Error(`subscription_${label}_${status}`);
      }));
      await waitForPostgresBindings(conversationId, removed.id);

      const beforeId = randomUUID();
      const before = await atum.rpc("desktop_send_message", {
        actor_user_id: owner.id,
        target_conversation_id: conversationId,
        requested_client_message_id: beforeId,
        message_content: "history before removal",
        message_locale: "en",
        target_reply_to_message_id: null,
        target_attachment_ids: [],
        normalized_request_fingerprint: "a".repeat(64),
      });
      if (before.error) throw before.error;
      const beforeSent = before.data as { message?: { id?: unknown } } | null;
      const beforeMessageId = beforeSent?.message?.id;
      if (typeof beforeMessageId !== "string") throw new Error("group_history_message_not_created");
      const preRemovalRead = await removedClient.schema("atum").from("messages")
        .select("id").eq("id", beforeMessageId);
      expect(preRemovalRead.error).toBeNull();
      expect(preRemovalRead.data).toEqual([{ id: beforeMessageId }]);
      await waitUntil(() => filteredMessages.length > 0, "pre_removal_filtered_message_delivery");
      await waitUntil(() => rosterMessageInserts.length > 0, "pre_removal_roster_message_delivery");

      // Groups never use the direct-conversation Broadcast/Presence transports,
      // even while this member is still active.
      for (const topic of [`conversation:${conversationId}:live`, `conversation:${conversationId}:typing:v1`]) {
        const legacy = removedClient.channel(topic, {
          config: { private: true, broadcast: { self: false }, presence: { key: removed.id } },
        });
        expect(await subscribed(legacy)).not.toBe("SUBSCRIBED");
      }

      const removedResult = await atum.rpc("remove_group_participant", operationArgs(owner.id, conversationId, removed.id));
      if (removedResult.error) throw removedResult.error;
      await wait(250);
      filteredMessages.length = 0;
      rosterMessageInserts.length = 0;
      rosterParticipantUpdates.length = 0;
      ownerHints.length = 0;
      removedHints.length = 0;
      remainingHints.length = 0;

      const afterId = randomUUID();
      const after = await atum.rpc("desktop_send_message", {
        actor_user_id: owner.id,
        target_conversation_id: conversationId,
        requested_client_message_id: afterId,
        message_content: "history after removal",
        message_locale: "en",
        target_reply_to_message_id: null,
        target_attachment_ids: [],
        normalized_request_fingerprint: "b".repeat(64),
      });
      if (after.error) throw after.error;
      const sent = after.data as { message?: { id?: unknown } } | null;
      const afterMessageId = sent?.message?.id;
      if (typeof afterMessageId !== "string") throw new Error("group_message_not_created");

      await waitUntil(() => ownerHints.length > 0 && remainingHints.length > 0, "active_sync_hints");
      await wait(750);
      expect(removedHints).toEqual([]);
      expect(filteredMessages).toEqual([]);
      expect(rosterMessageInserts).toEqual([]);
      expect(rosterParticipantUpdates).toEqual([]);

      const { data: ledger, error: ledgerError } = await atum.from("messaging_change_ledger")
        .select("user_id")
        .eq("conversation_id", conversationId)
        .eq("entity", "message")
        .eq("entity_id", afterMessageId);
      if (ledgerError) throw ledgerError;
      expect((ledger ?? []).map((entry) => entry.user_id).sort()).toEqual([owner.id, remaining.id].sort());

      // The actual roster channel also carries unfiltered participant UPDATEs.
      // Removing another current member creates such an event after the
      // departed subscriber has lost its membership.
      const remainingRemoved = await atum.rpc("remove_group_participant", operationArgs(owner.id, conversationId, remaining.id));
      if (remainingRemoved.error) throw remainingRemoved.error;
      await wait(750);
      expect(rosterParticipantUpdates).toEqual([]);

      const rejoined = await atum.rpc("add_group_participant", operationArgs(owner.id, conversationId, removed.id));
      if (rejoined.error) throw rejoined.error;
      const history = await removedClient.schema("atum").from("messages")
        .select("id").eq("conversation_id", conversationId).in("id", [beforeMessageId, afterMessageId]);
      expect(history.error).toBeNull();
      expect((history.data ?? []).map((message) => message.id).sort()).toEqual([beforeMessageId, afterMessageId].sort());
    } finally {
      await Promise.all(authenticated.map((client) => removeChannels(client)));
      if (conversationId) {
        const { error } = await atum.from("conversations").delete().eq("id", conversationId);
        expect.soft(error).toBeNull();
      }
      for (const user of users) {
        if (!user.id) continue;
        const { error } = await service.auth.admin.deleteUser(user.id);
        expect.soft(error).toBeNull();
      }
    }
  }, 30_000);
});
