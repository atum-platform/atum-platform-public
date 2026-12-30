// @vitest-environment node
import { execFileSync } from "node:child_process";
import { createHmac, randomInt } from "node:crypto";
import { createClient } from "@supabase/supabase-js";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { accountMembershipAccess } from "../../src/lib/account-membership-access";
import { ensureAccountMembership, membershipFingerprints } from "../../src/lib/account-membership";
import { authorizeDesktop } from "../../src/lib/desktop-http";

function required(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required`);
  return value;
}

function requireLocalUrl(name: string, value: string) {
  const hostname = new URL(value).hostname;
  if (hostname !== "127.0.0.1" && hostname !== "localhost") {
    throw new Error(`${name} must target local Supabase, received ${hostname}`);
  }
}

function databaseValue(databaseUrl: string, sql: string, variables: Record<string, string>) {
  const variableArgs = Object.entries(variables).flatMap(([name, value]) => ["-v", `${name}=${value}`]);
  return execFileSync("psql", [databaseUrl, "-X", "-t", "-A", "-v", "ON_ERROR_STOP=1", ...variableArgs], {
    encoding: "utf8",
    input: sql,
    stdio: ["pipe", "pipe", "pipe"],
  }).trim();
}

function localUserJwt(userId: string, secret: string) {
  const header = Buffer.from(JSON.stringify({ alg: "HS256", typ: "JWT" })).toString("base64url");
  const payload = Buffer.from(JSON.stringify({
    aud: "authenticated",
    exp: Math.floor(Date.now() / 1000) + 300,
    iat: Math.floor(Date.now() / 1000),
    iss: "supabase-demo",
    role: "authenticated",
    sub: userId,
  })).toString("base64url");
  const signature = createHmac("sha256", secret).update(`${header}.${payload}`).digest("base64url");
  return `${header}.${payload}.${signature}`;
}

describe("account membership real-byte seam", () => {
  it("carries production TypeScript HMAC bytes through PostgREST into bytea", async () => {
    const apiUrl = required("NEXT_PUBLIC_SUPABASE_URL");
    const anonKey = required("NEXT_PUBLIC_SUPABASE_ANON_KEY");
    const serviceKey = required("SUPABASE_SERVICE_ROLE_KEY");
    const jwtSecret = required("ATUM_TEST_JWT_SECRET");
    const databaseUrl = required("ATUM_TEST_DATABASE_URL");
    const originalMembershipFlag = process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
    requireLocalUrl("NEXT_PUBLIC_SUPABASE_URL", apiUrl);
    requireLocalUrl("ATUM_TEST_DATABASE_URL", databaseUrl);
    const rawKey = Buffer.alloc(32, 48).toString("base64url");
    const phone = `+1555${String(randomInt(0, 10_000_000)).padStart(7, "0")}`;
    const email = `seam-${randomInt(100_000, 1_000_000)}@example.test`;
    const password = `Seam-${randomInt(100_000, 1_000_000)}-auth`;
    const service = createClient(apiUrl, serviceKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    let userId: string | null = null;
    let membershipId: string | null = null;

    try {
      const { data: created, error: createError } = await service.auth.admin.createUser({
        email,
        email_confirm: true,
        phone,
        password,
        phone_confirm: true,
      });
      if (createError) throw createError;
      userId = created.user.id;

      // This is the real representation observed from local GoTrue, not a mock.
      expect(created.user.phone).toBe(phone.slice(1));
      const fingerprints = membershipFingerprints(created.user, rawKey);
      expect(fingerprints).not.toHaveProperty("error");
      if ("error" in fingerprints || !fingerprints.phoneFingerprint) throw new Error("Phone fingerprint was not produced");

      const result = await ensureAccountMembership(created.user, service, rawKey);
      expect(result).toHaveProperty("membership.membership_status", "active");
      if (!("membership" in result)) throw new Error(`Membership ensure failed: ${result.error}`);
      membershipId = result.membership.membership_id;

      const authClient = createClient(apiUrl, anonKey, {
        auth: { autoRefreshToken: false, persistSession: false },
      });
      const { data: signedIn, error: signInError } = await authClient.auth.signInWithPassword({
        email,
        password,
      });
      expect(signInError).toBeNull();
      const accessToken = signedIn.session?.access_token;
      if (!accessToken) throw new Error("Local GoTrue did not issue an access token");

      process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = "false";
      const flagOff = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
        headers: { Authorization: `Bearer ${accessToken}` },
      }));
      if (flagOff.response) throw new Error(`Flag-off desktop authorization failed with ${flagOff.response.status}`);
      expect(flagOff.userId).toBe(userId);

      process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = "true";
      const flagOn = await authorizeDesktop(new Request("http://atum.test/api/desktop/v1/session", {
        headers: { Authorization: `Bearer ${accessToken}` },
      }));
      if (flagOn.response) throw new Error(`Flag-on desktop authorization failed with ${flagOn.response.status}`);
      expect(flagOn.userId).toBe(userId);

      const stored = databaseValue(databaseUrl, `
        select encode(identifier.identifier_fingerprint, 'hex') || '|' || octet_length(identifier.identifier_fingerprint)
        from atum.account_membership_identifiers identifier
        join atum.account_memberships membership on membership.id = identifier.membership_id
        where membership.id = :'membership_id'::uuid
          and membership.user_id = :'user_id'::uuid
          and identifier.identifier_kind = 'phone'
          and identifier.status = 'active'
      `, { membership_id: membershipId, user_id: userId });
      expect(stored).toBe(`${fingerprints.phoneFingerprint.slice(2)}|32`);

      const userClient = createClient(apiUrl, anonKey, {
        auth: { autoRefreshToken: false, persistSession: false },
        global: { headers: { authorization: `Bearer ${localUserJwt(userId, jwtSecret)}` } },
      });
      await expect(accountMembershipAccess(userClient)).resolves.toBe("active");
      databaseValue(databaseUrl, `
        insert into atum.handles (user_id, handle, display_name)
        values (
          :'user_id'::uuid,
          'seam-' || left(replace(:'user_id', '-', ''), 12),
          'Membership seam'
        );
        update atum_private.account_membership_runtime_settings
        set data_access_enforced = true
        where singleton;
        select 'enabled';
      `, { user_id: userId });
      const activeRows = await userClient.schema("atum").from("handles")
        .select("user_id").eq("user_id", userId);
      expect(activeRows.error).toBeNull();
      expect(activeRows.data).toEqual([{ user_id: userId }]);

      const { error: retireError } = await service.schema("atum").rpc("retire_account_membership", {
        target_user_id: userId,
        reason_code: "synthetic seam lifecycle",
        stable_idempotency_key: `seam-lifecycle-${membershipId}`,
      });
      expect(retireError).toBeNull();
      await expect(accountMembershipAccess(userClient)).resolves.toBe("inactive");
      const inactiveRows = await userClient.schema("atum").from("handles")
        .select("user_id").eq("user_id", userId);
      expect(inactiveRows.error).toBeNull();
      expect(inactiveRows.data).toEqual([]);
    } finally {
      try {
        if (originalMembershipFlag === undefined) delete process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
        else process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = originalMembershipFlag;
        databaseValue(databaseUrl, `
          update atum_private.account_membership_runtime_settings
          set data_access_enforced = false
          where singleton;
          select 'disabled';
        `, {});
        if (userId && membershipId) {
          const { error } = await service.schema("atum").rpc("retire_account_membership", {
            target_user_id: userId,
            reason_code: "synthetic seam cleanup",
            stable_idempotency_key: `seam-cleanup-${membershipId}`,
          });
          expect.soft(error).toBeNull();
        }
        if (userId) {
          const { error } = await service.auth.admin.deleteUser(userId);
          expect.soft(error).toBeNull();
        }
      } finally {
        if (membershipId) {
          databaseValue(databaseUrl, `
            delete from atum.account_membership_identifiers where membership_id = :'membership_id'::uuid;
            delete from atum.account_memberships where id = :'membership_id'::uuid;
            select 'clean';
          `, { membership_id: membershipId });
        }
        if (userId) {
          // Test-only final cleanup is exact-user scoped and remains safe even if
          // an earlier assertion interrupted the normal retirement sequence.
          databaseValue(databaseUrl, `
            delete from atum.account_membership_identifiers
            where membership_id in (
              select id from atum.account_memberships where user_id = :'user_id'::uuid
            );
            delete from atum.account_memberships where user_id = :'user_id'::uuid;
            delete from auth.users where id = :'user_id'::uuid;
            select 'clean';
          `, { user_id: userId });
        }
      }
    }
  });
});
