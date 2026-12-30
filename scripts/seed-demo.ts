/**
 * Development-only Nhân Duyên seed.
 *
 * Node 22.18+ can execute this dependency-free TypeScript file directly.
 * The script uses the service role through Supabase's server-side HTTP APIs;
 * never expose SUPABASE_SERVICE_ROLE_KEY to the shell or commit it.
 */

const supabaseUrl = (process.env.SUPABASE_URL ?? process.env.NEXT_PUBLIC_SUPABASE_URL ?? "").replace(/\/$/, "");
const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY ?? "";
const environment = process.env.ATUM_ENVIRONMENT;
const demoPassword = process.env.ATUM_DEMO_PASSWORD ?? "atum-demo-only-2026";

if (!supabaseUrl || !serviceRoleKey) {
  throw new Error("Set SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY before running the demo seed.");
}
if (environment !== "development" || process.env.NODE_ENV === "production") {
  throw new Error("Demo seed refused: ATUM_ENVIRONMENT must be development and NODE_ENV must not be production.");
}

const hostname = new URL(supabaseUrl).hostname;
const localHost = hostname === "localhost" || hostname === "127.0.0.1" || hostname === "::1";
if (!localHost && process.env.ATUM_ALLOW_REMOTE_DEMO_SEED !== "true") {
  throw new Error("Remote demo seed refused. Set ATUM_ALLOW_REMOTE_DEMO_SEED=true only for a confirmed non-production Supabase project.");
}

const serviceHeaders = {
  apikey: serviceRoleKey,
  Authorization: `Bearer ${serviceRoleKey}`,
  "Content-Type": "application/json",
};

async function request(path, options = {}) {
  const response = await fetch(`${supabaseUrl}${path}`, {
    ...options,
    headers: { ...serviceHeaders, ...(options.headers ?? {}) },
  });
  const text = await response.text();
  const body = text ? JSON.parse(text) : null;
  if (!response.ok) {
    throw new Error(`${options.method ?? "GET"} ${path} failed (${response.status}): ${text}`);
  }
  return body;
}

async function findUser(email) {
  const result = await request("/auth/v1/admin/users?page=1&per_page=1000");
  return result.users.find((user) => user.email === email) ?? null;
}

async function ensureUser(email, displayName) {
  const existing = await findUser(email);
  if (existing) return existing;
  return request("/auth/v1/admin/users", {
    method: "POST",
    body: JSON.stringify({
      email,
      password: demoPassword,
      email_confirm: true,
      user_metadata: { display_name: displayName, atum_demo: true },
    }),
  });
}

async function insert(table, rows, upsert = false) {
  return request(`/rest/v1/${table}`, {
    method: "POST",
    headers: {
      "Content-Profile": "atum",
      Prefer: `${upsert ? "resolution=merge-duplicates," : ""}return=representation`,
    },
    body: JSON.stringify(rows),
  });
}

async function main() {
  const linh = await ensureUser("linh.demo@atum.local", "Linh");
  const an = await ensureUser("an.demo@atum.local", "An");
  const conversationId = "d0000000-0000-4000-8000-000000000001";
  const [conversation] = await insert("conversations", { id: conversationId, user_id: linh.id }, true);

  await insert("conversation_participants", [
    { id: "d0000000-0000-4000-8000-000000000011", conversation_id: conversationId, participant_type: "user", user_id: linh.id, display_name: "Linh" },
    { id: "d0000000-0000-4000-8000-000000000012", conversation_id: conversationId, participant_type: "user", user_id: an.id, display_name: "An" },
  ], true);

  await insert("messages", [
    { id: "d0000000-0000-4000-8000-000000000021", conversation_id: conversationId, sender_type: "user", sender_id: linh.id, content: "Chào An, rất vui được Nhân Duyên kết nối tụi mình." },
    { id: "d0000000-0000-4000-8000-000000000022", conversation_id: conversationId, sender_type: "user", sender_id: an.id, content: "Chào Linh! Mình cũng rất vui. Cuối tuần này bạn có rảnh uống cà phê không?" },
    { id: "d0000000-0000-4000-8000-000000000023", conversation_id: conversationId, sender_type: "user", sender_id: linh.id, content: "Có đó — sáng Chủ nhật nhé?" },
  ], true);

  console.log(`Seeded demo conversation ${conversation.id}`);
  console.log("Demo users: linh.demo@atum.local and an.demo@atum.local");
}

void main().catch((error) => {
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
});
