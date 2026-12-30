// @vitest-environment node
import { execFileSync } from "node:child_process";
import { createHmac, randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { createClient } from "@supabase/supabase-js";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { ensureAccountMembership } from "../../src/lib/account-membership";
import { discoverExistingAppAccount } from "../../src/lib/app-match";
import { normalizeAuthPhoneIdentifier } from "../../src/lib/phone";

function required(name: string) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is required`);
  return value;
}

function requireLocal(name: string, value: string) {
  const hostname = new URL(value).hostname;
  if (hostname !== "127.0.0.1" && hostname !== "localhost") {
    throw new Error(`${name} must target local Supabase`);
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

function fingerprint(key: Buffer, kind: "email" | "phone", normalized: string) {
  return createHmac("sha256", key)
    .update(`atum.match/v1\0${kind}\0${normalized}`, "utf8")
    .digest("base64url");
}

describe("app match real-byte seam", () => {
  it("resolves both redeem_app_claim arities through real PostgREST", async () => {
    const apiUrl = required("NEXT_PUBLIC_SUPABASE_URL");
    const serviceKey = required("SUPABASE_SERVICE_ROLE_KEY");
    const databaseUrl = required("ATUM_TEST_DATABASE_URL");
    requireLocal("NEXT_PUBLIC_SUPABASE_URL", apiUrl);
    requireLocal("ATUM_TEST_DATABASE_URL", databaseUrl);

    const service = createClient(apiUrl, serviceKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    const appId = randomUUID();
    const versionId = randomUUID();
    const email = `claim-rpc-${randomUUID()}@example.test`;
    const returnUri = `https://claim-rpc-${randomUUID()}.example.test/linked`;
    const externalAccountRef = Buffer.alloc(32, 71).toString("base64url");
    const membershipKey = Buffer.alloc(32, 81).toString("base64url");
    let userId: string | null = null;
    let membershipId: string | null = null;

    databaseValue(databaseUrl, `
      insert into atum.apps (id, slug, display_name, verification_tier)
      values (:'app_id'::uuid, 'claim-rpc-' || left(replace(:'app_id', '-', ''), 12),
        'Claim RPC seam', 'unverified');
      insert into atum.app_versions (
        id, app_id, version, runtime_kind, protocol_version, config_digest,
        status, conformance_status, conformance_evidence_digest
      ) values (
        :'version_id'::uuid, :'app_id'::uuid, '1.0.0', 'internal', 2,
        repeat('7', 64), 'approved', 'passed', repeat('8', 64)
      );
      update atum.apps set active_version_id = :'version_id'::uuid, status = 'active'
      where id = :'app_id'::uuid;
      insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
      values (:'app_id'::uuid, :'version_id'::uuid, :'return_uri');
      select 'ready';
    `, { app_id: appId, version_id: versionId, return_uri: returnUri });

    try {
      const { data: created, error: createError } = await service.auth.admin.createUser({
        email,
        email_confirm: true,
        password: `Claim-${randomUUID()}`,
      });
      if (createError) throw createError;
      userId = created.user.id;
      const membership = await ensureAccountMembership(created.user, service, membershipKey);
      if (!("membership" in membership)) throw new Error(`Membership failed: ${membership.error}`);
      membershipId = membership.membership.membership_id;

      const createClaim = async (suffix: string) => {
        const { data, error } = await service.schema("atum").rpc("create_app_claim", {
          target_app_id: appId,
          target_app_version_id: versionId,
          candidate_external_account_ref: externalAccountRef,
          stable_idempotency_key: `claim-rpc-create-${suffix}`,
          requested_ttl_seconds: 600,
          candidate_return_uri: returnUri,
          candidate_token_hash: suffix.repeat(64),
          canonical_request_digest: (suffix === "a" ? "c" : "d").repeat(64),
        });
        expect(error).toBeNull();
        const claimId = (data as { claim_id?: string } | null)?.claim_id;
        expect(claimId).toMatch(/^[0-9a-f-]{36}$/u);
        return claimId!;
      };

      const fourArgClaimId = await createClaim("a");
      const fourArg = await service.schema("atum").rpc("redeem_app_claim", {
        target_claim_id: fourArgClaimId,
        target_user_id: userId,
        stable_idempotency_key: "claim-rpc-redeem-four",
        canonical_request_digest: "e".repeat(64),
      });
      expect(fourArg.error).toBeNull();
      expect((fourArg.data as { claim_id?: string } | null)?.claim_id).toBe(fourArgClaimId);

      const fiveArgClaimId = await createClaim("b");
      const ticketHash = "f".repeat(64);
      const issued = await service.schema("atum").rpc("issue_app_link_initiation", {
        target_user_id: userId,
        target_app_id: appId,
        candidate_origin: "browser",
        candidate_ticket_hash: ticketHash,
        ticket_ttl_seconds: 120,
        binding_ttl_seconds: 1800,
      });
      expect(issued.error).toBeNull();
      const initiationId = (issued.data as { initiation_id?: string } | null)?.initiation_id;
      expect(initiationId).toMatch(/^[0-9a-f-]{36}$/u);
      const bound = await service.schema("atum").rpc("bind_app_link_initiation", {
        candidate_ticket_hash: ticketHash,
      });
      expect(bound.error).toBeNull();
      expect((bound.data as { initiation_id?: string } | null)?.initiation_id).toBe(initiationId);

      const fiveArg = await service.schema("atum").rpc("redeem_app_claim", {
        target_claim_id: fiveArgClaimId,
        target_user_id: userId,
        stable_idempotency_key: "claim-rpc-redeem-five",
        canonical_request_digest: "9".repeat(64),
        target_initiation_id: initiationId,
      });
      expect(fiveArg.error).toBeNull();
      expect((fiveArg.data as { claim_id?: string } | null)?.claim_id).toBe(fiveArgClaimId);
      expect(databaseValue(databaseUrl, `
        select status || '|' ||
          (select state from atum.app_link_initiations where id = :'initiation_id'::uuid)
        from atum.app_claims where id = :'claim_id'::uuid
      `, { claim_id: fiveArgClaimId, initiation_id: initiationId! })).toBe("redeemed|consumed");
    } finally {
      databaseValue(databaseUrl, `
        begin;
        alter table atum.app_identity_events disable trigger app_identity_events_guard;
        delete from atum.app_lifecycle_delivery_receipts where app_id = :'app_id'::uuid;
        delete from atum.app_lifecycle_dead_letters where app_id = :'app_id'::uuid;
        delete from atum.app_claim_lifecycle_outbox where app_id = :'app_id'::uuid;
        delete from atum.app_claim_idempotency where app_id = :'app_id'::uuid;
        delete from atum.app_link_initiations where app_id = :'app_id'::uuid;
        delete from atum.app_claims where app_id = :'app_id'::uuid;
        delete from atum.app_claim_return_uris where app_id = :'app_id'::uuid;
        delete from atum.app_identity_events where app_id = :'app_id'::uuid;
        delete from atum.app_account_links where app_id = :'app_id'::uuid;
        delete from atum.app_installations where app_id = :'app_id'::uuid;
        delete from atum.app_subjects where app_id = :'app_id'::uuid;
        delete from atum.account_membership_identifiers where membership_id = :'membership_id'::uuid;
        delete from atum.account_memberships where id = :'membership_id'::uuid;
        update atum.apps set active_version_id = null, status = 'disabled',
          disabled_reason = 'claim rpc seam cleanup' where id = :'app_id'::uuid;
        delete from atum.app_trust_events where app_id = :'app_id'::uuid;
        delete from atum.app_versions where app_id = :'app_id'::uuid;
        delete from atum.apps where id = :'app_id'::uuid;
        alter table atum.app_identity_events enable trigger app_identity_events_guard;
        commit;
        select 'clean';
      `, { app_id: appId, membership_id: membershipId ?? randomUUID() });
      if (userId) await service.auth.admin.deleteUser(userId);
    }
  });

  it("crosses Atum TypeScript, independent Moon HTTP, PostgREST, and pairwise SQL", async () => {
    const apiUrl = required("NEXT_PUBLIC_SUPABASE_URL");
    const serviceKey = required("SUPABASE_SERVICE_ROLE_KEY");
    const databaseUrl = required("ATUM_TEST_DATABASE_URL");
    requireLocal("NEXT_PUBLIC_SUPABASE_URL", apiUrl);
    requireLocal("ATUM_TEST_DATABASE_URL", databaseUrl);

    const service = createClient(apiUrl, serviceKey, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
    const appId = randomUUID();
    const versionId = randomUUID();
    const matchKey = Buffer.from(Array.from({ length: 32 }, (_, index) => index));
    const membershipKey = Buffer.alloc(32, 80).toString("base64url");
    const serviceToken = `seam-${randomUUID()}-${randomUUID()}`;
    const email = `match-${randomUUID()}@example.test`;
    const phone = "+84912345678";
    const password = `Match-${randomUUID()}`;
    let userId: string | null = null;
    let membershipId: string | null = null;
    let installationId: string | null = null;

    databaseValue(databaseUrl, `
      insert into atum.apps (id, slug, display_name, verification_tier)
      values (:'app_id'::uuid, 'match-seam-' || left(replace(:'app_id', '-', ''), 12),
        'Match seam', 'unverified');
      insert into atum.app_versions (
        id, app_id, version, runtime_kind, protocol_version, config_digest,
        status, conformance_status, conformance_evidence_digest
      ) values (
        :'version_id'::uuid, :'app_id'::uuid, '1.0.0', 'internal', 2,
        repeat('7', 64), 'approved', 'passed', repeat('8', 64)
      );
      update atum.apps set active_version_id = :'version_id'::uuid, status = 'active'
      where id = :'app_id'::uuid;
      select 'ready';
    `, { app_id: appId, version_id: versionId });

    const moon = createServer(async (request, response) => {
      const chunks: Buffer[] = [];
      for await (const chunk of request) chunks.push(Buffer.from(chunk));
      const body = JSON.parse(Buffer.concat(chunks).toString("utf8")) as {
        profile: string;
        request_id: string;
        key_version: number;
        identifiers: Array<{ kind: "email" | "phone"; value: string }>;
      };
      expect(request.headers.authorization).toBe(`Bearer ${serviceToken}`);
      expect(body.profile).toBe("atum.match/1");
      expect(body.key_version).toBe(1);
      expect(body.identifiers).toEqual([
        { kind: "email", value: fingerprint(matchKey, "email", email) },
        { kind: "phone", value: fingerprint(matchKey, "phone", normalizeAuthPhoneIdentifier(phone)!) },
      ]);
      expect(JSON.stringify(body)).not.toContain(email);
      expect(JSON.stringify(body)).not.toContain(phone);
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({
        profile: "atum.match/1",
        request_id: body.request_id,
        matched: true,
      }));
    });
    await new Promise<void>((resolve, reject) => {
      moon.once("error", reject);
      moon.listen(0, "127.0.0.1", () => resolve());
    });
    const address = moon.address();
    if (!address || typeof address === "string") throw new Error("Moon simulator did not bind TCP");

    try {
      const { data: created, error: createError } = await service.auth.admin.createUser({
        email,
        email_confirm: true,
        phone,
        phone_confirm: true,
        password,
      });
      if (createError) throw createError;
      userId = created.user.id;
      const membership = await ensureAccountMembership(created.user, service, membershipKey);
      if (!("membership" in membership)) throw new Error(`Membership failed: ${membership.error}`);
      membershipId = membership.membership.membership_id;

      const discovered = await discoverExistingAppAccount({
        user: created.user,
        service,
        appId,
        environment: {
          ATUM_MATCH_KEY: matchKey.toString("base64url"),
          ATUM_MOON_MATCH_PROBE_URL: `http://127.0.0.1:${address.port}/api/atum/match/v1/probe`,
          ATUM_MOON_MATCH_SERVICE_TOKEN: serviceToken,
        },
      });
      expect(discovered).toEqual({ status: "available" });
      expect(databaseValue(databaseUrl, `
        select status || '|' || probe_attempts || '|' ||
          (select count(*) from atum.app_account_links link
            join atum.app_installations installation on installation.id = link.installation_id
            where installation.user_id = :'user_id'::uuid)
        from atum.app_match_candidates
        where membership_id = :'membership_id'::uuid and app_id = :'app_id'::uuid
      `, { user_id: userId, membership_id: membershipId, app_id: appId })).toBe("matched|1|0");

      // Discovery cannot stand in for a provider-issued claim. The generic
      // public path must refuse this former founder/operator shortcut.
      const { data: linked, error: linkError } = await service.schema("atum").rpc("complete_app_match_link", {
        target_user_id: userId,
        target_app_id: appId,
        expected_app_version_id: versionId,
        candidate_external_account_ref: Buffer.alloc(32, 90).toString("base64url"),
        stable_idempotency_key: `match-seam-link:${membershipId}`,
      });
      expect(linked).toBeNull();
      expect(linkError?.code).toBe("42501");
      expect(linkError?.message).toContain("permission denied for function complete_app_match_link");
      expect(databaseValue(databaseUrl, `
        select candidate.status || '|' ||
          (select count(*) from atum.app_account_links link
            join atum.app_installations installation on installation.id = link.installation_id
            where installation.user_id = :'user_id'::uuid)
        from atum.app_match_candidates candidate
        where candidate.membership_id = :'membership_id'::uuid
          and candidate.app_id = :'app_id'::uuid
      `, {
        membership_id: membershipId,
        app_id: appId,
        user_id: userId,
      })).toBe("matched|0");
    } finally {
      await new Promise<void>((resolve) => moon.close(() => resolve()));
      if (userId && membershipId) {
        await service.schema("atum").rpc("retire_account_membership", {
          target_user_id: userId,
          reason_code: "synthetic app match seam cleanup",
          stable_idempotency_key: `match-seam-retire:${membershipId}`,
        });
        databaseValue(databaseUrl, `
          alter table atum.app_identity_events disable trigger app_identity_events_guard;
          delete from atum.app_identity_events where user_id = :'user_id'::uuid;
          alter table atum.app_identity_events enable trigger app_identity_events_guard;
          delete from atum.app_match_candidates where membership_id = :'membership_id'::uuid;
          delete from atum.app_account_links where app_id = :'app_id'::uuid;
          delete from atum.app_installations where app_id = :'app_id'::uuid;
          delete from atum.app_subjects where app_id = :'app_id'::uuid;
          delete from atum.account_membership_identifiers where membership_id = :'membership_id'::uuid;
          delete from atum.account_memberships where id = :'membership_id'::uuid;
          update atum.apps set active_version_id = null, status = 'disabled',
            disabled_at = now(), disabled_reason = 'synthetic seam cleanup'
          where id = :'app_id'::uuid;
          delete from atum.app_trust_events where app_id = :'app_id'::uuid;
          delete from atum.app_versions where id = :'version_id'::uuid;
          delete from atum.apps where id = :'app_id'::uuid;
          select 'clean';
        `, { user_id: userId, membership_id: membershipId, app_id: appId, version_id: versionId });
        await service.auth.admin.deleteUser(userId);
      }
      if (installationId) expect(installationId).toMatch(/^[0-9a-f-]{36}$/u);
    }
  });
});
