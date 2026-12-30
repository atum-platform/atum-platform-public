import "server-only";

import type { SupabaseClient, User } from "@supabase/supabase-js";

const adjectives = ["an", "binh", "sang", "xanh", "vui", "am", "hien", "minh"];
const nouns = ["sen", "mai", "may", "song", "tre", "thong", "sao", "nang"];

export function userDisplayName(user: User) {
  const metadata = user.user_metadata as Record<string, unknown>;
  for (const key of ["display_name", "full_name", "name"]) {
    const value = metadata[key];
    if (typeof value === "string" && value.trim()) return value.trim().slice(0, 80);
  }
  const phoneTail = user.phone?.replace(/\D/g, "").slice(-4);
  return phoneTail ? `Bạn ${phoneTail}` : "Người dùng Atum";
}

function randomItem(items: string[]) {
  return items[Math.floor(Math.random() * items.length)]!;
}

export async function ensureIdentity(user: User, service: SupabaseClient) {
  const atum = service.schema("atum");
  const { data: existing, error: loadError } = await atum
    .from("handles")
    .select("user_id, handle, display_name, phone_discoverable, display_name_customized")
    .eq("user_id", user.id)
    .maybeSingle();
  if (loadError) return { error: "identity_load_failed" as const };
  const displayName = userDisplayName(user);
  if (existing) {
    // A name the person set themselves (0077 `display_name_customized`) is
    // theirs; auth metadata only seeds a name that was never chosen.
    if (existing.display_name !== displayName && existing.display_name_customized !== true) {
      const { data, error } = await atum.from("handles").update({ display_name: displayName }).eq("user_id", user.id)
        .select("user_id, handle, display_name, phone_discoverable").single();
      return error ? { error: "identity_update_failed" as const } : { identity: data };
    }
    return { identity: existing };
  }

  for (let attempt = 0; attempt < 8; attempt += 1) {
    const handle = `${randomItem(adjectives)}-${randomItem(nouns)}-${Math.floor(1000 + Math.random() * 9000)}`;
    const { data, error } = await atum.from("handles").insert({ user_id: user.id, handle, display_name: displayName })
      .select("user_id, handle, display_name, phone_discoverable").single();
    if (!error) return { identity: data };
    if (error.code !== "23505") return { error: "identity_create_failed" as const };
  }
  return { error: "handle_collision" as const };
}
