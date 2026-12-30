import { execFileSync } from "node:child_process";
import { createClient, type User } from "@supabase/supabase-js";

const USERS = [
  { email: "atum-alice@example.test", password: "Atum-test-alice-2026!", handle: "atum-alice", name: "Atum Alice" },
  { email: "atum-bob@example.test", password: "Atum-test-bob-2026!", handle: "atum-bob", name: "Atum Bob" },
  { email: "atum-carol@example.test", password: "Atum-test-carol-2026!", handle: "atum-carol", name: "Atum Carol" },
  { email: "atum-dave@example.test", password: "Atum-test-dave-2026!", handle: "atum-dave", name: "Atum Dave" },
  { email: "atum-erin@example.test", password: "Atum-test-erin-2026!", handle: "atum-erin", name: "Atum Erin" },
] as const;

function localStatus() {
  const workdir = process.env.SUPABASE_TEST_WORKDIR;
  const args = ["status", "-o", "env", ...(workdir ? ["--workdir", workdir] : [])];
  const raw = execFileSync("supabase", args, { encoding: "utf8" });
  return Object.fromEntries(raw.split("\n").flatMap((line) => {
    const match = line.match(/^([A-Z0-9_]+)="?(.*?)"?$/);
    return match ? [[match[1], match[2]]] : [];
  }));
}

async function findUserByEmail(email: string) {
  for (let page = 1; page <= 10; page += 1) {
    const { data, error } = await service.auth.admin.listUsers({ page, perPage: 100 });
    if (error) throw error;
    const user = data.users.find((candidate) => candidate.email === email);
    if (user) return user;
    if (data.users.length < 100) return null;
  }
  return null;
}

async function ensureUser(spec: (typeof USERS)[number]): Promise<User> {
  const existing = await findUserByEmail(spec.email);
  if (existing) {
    const { data, error } = await service.auth.admin.updateUserById(existing.id, {
      password: spec.password,
      email_confirm: true,
      user_metadata: { display_name: spec.name },
    });
    if (error) throw error;
    return data.user;
  }
  const { data, error } = await service.auth.admin.createUser({
    email: spec.email,
    password: spec.password,
    email_confirm: true,
    user_metadata: { display_name: spec.name },
  });
  if (error) throw error;
  return data.user;
}

const status = localStatus();
const apiUrl = status.API_URL;
const serviceRoleKey = status.SERVICE_ROLE_KEY;
if (!apiUrl || !serviceRoleKey || !/^http:\/\/(127\.0\.0\.1|localhost):/.test(apiUrl)) {
  throw new Error("Local Supabase is not running. Run pnpm db:start first.");
}

const service = createClient(apiUrl, serviceRoleKey, {
  auth: { autoRefreshToken: false, persistSession: false },
});
const [alice, bob, carol, dave, erin] = await Promise.all([
  ensureUser(USERS[0]),
  ensureUser(USERS[1]),
  ensureUser(USERS[2]),
  ensureUser(USERS[3]),
  ensureUser(USERS[4]),
]);
const atum = service.schema("atum");

const { error: handlesError } = await atum.from("handles").upsert(
  [alice, bob, carol, dave, erin].map((user, index) => ({
    user_id: user.id,
    handle: USERS[index]!.handle,
    display_name: USERS[index]!.name,
  })),
);
if (handlesError) throw handlesError;

const { error: contactsError } = await atum.from("contacts").upsert([
  { owner_user_id: alice.id, contact_user_id: bob.id },
  { owner_user_id: alice.id, contact_user_id: carol.id },
  { owner_user_id: alice.id, contact_user_id: dave.id },
  { owner_user_id: bob.id, contact_user_id: alice.id },
  { owner_user_id: bob.id, contact_user_id: dave.id },
  { owner_user_id: bob.id, contact_user_id: erin.id },
  { owner_user_id: carol.id, contact_user_id: alice.id },
  { owner_user_id: dave.id, contact_user_id: alice.id },
  { owner_user_id: erin.id, contact_user_id: bob.id },
]);
if (contactsError) throw contactsError;

const { data: conversationId, error: conversationError } = await atum.rpc("ensure_direct_conversation", {
  owner_id: alice.id,
  contact_id: bob.id,
});
if (conversationError || typeof conversationId !== "string") {
  throw conversationError ?? new Error("Could not create the integration conversation");
}

process.stdout.write(
  `Integration users ready: ${alice.id}, ${bob.id}, ${carol.id}, ${dave.id}, ${erin.id}; conversation ${conversationId}\n`,
);
