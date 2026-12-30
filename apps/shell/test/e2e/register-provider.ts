import { execFileSync } from "node:child_process";
import { createHash, randomUUID, randomBytes } from "node:crypto";

/** Local fixture setup only. Production links use the existing claim protocol. */
export function registerWorkspaceProvider({ databaseUrl, ownerId, appId, manifestDigest, baseUrl, token }: { databaseUrl: string; ownerId: string; appId: string; manifestDigest: string; baseUrl: string; token: string }) {
  const database = new URL(databaseUrl);
  const provider = new URL(baseUrl);
  if (!["localhost", "127.0.0.1"].includes(database.hostname)
    || provider.protocol !== "http:" || provider.hostname !== "127.0.0.1") {
    throw new Error("workspace_fixture_requires_loopback");
  }
  const versionId = randomUUID();
  const variables = {
    app: appId, owner: ownerId, version: versionId, origin: provider.origin,
    digest: manifestDigest, token_hash: createHash("sha256").update(token).digest("hex"),
    external: randomBytes(32).toString("base64url"),
    claim_token_hash: randomBytes(32).toString("hex"),
  };
  try { execFileSync("psql", [databaseUrl, "-X", "-q", "-v", "ON_ERROR_STOP=1",
    ...Object.entries(variables).flatMap(([key, value]) => ["-v", `${key}=${value}`])], {
    encoding: "utf8", stdio: ["pipe", "pipe", "pipe"],
    input: `begin;
      -- The browser has not yet run its account bootstrap. Seed the verified
      -- local fixture membership before claiming its app; preserve existing
      -- suspended/deleted rows rather than resuming them implicitly.
      insert into atum.account_memberships(user_id,status,email_verified)
      select id,'active',true from auth.users where id=:'owner'::uuid and email_confirmed_at is not null
        on conflict(user_id) do nothing;
      insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
        manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
      values(:'version'::uuid,:'app'::uuid,'workspace-e2e-' || :'version','remote',:'origin',0,
        :'digest',repeat('e',64),'approved','passed',repeat('f',64));
      update atum.apps set active_version_id=:'version'::uuid,status='active',connection_required=true,launch_policy='linked_only'
        where id=:'app'::uuid;
      insert into atum.app_service_credentials(app_id,direction,secret_hash,scopes)
      values(:'app'::uuid,'platform_to_app',:'token_hash',array['invoke'])
        on conflict(secret_hash) do nothing;
      insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
      values(:'app'::uuid,:'version'::uuid,'https://workspace.example.test/linked');
      select atum.configure_app_launch_eligibility(:'app'::uuid,true,'local workspace fixture',true);
      select atum.set_app_launch_cohort_member(:'app'::uuid,:'owner'::uuid,true,'local workspace fixture');
      with claim as (
        select (atum.create_app_claim(:'app'::uuid,:'version'::uuid,:'external',
          'workspace-create-' || :'version',600,'https://workspace.example.test/linked',
          :'claim_token_hash',repeat('5',64))->>'claim_id')::uuid as id
        where not exists(select 1 from atum.app_account_links l
          join atum.app_installations i on i.id=l.installation_id
          where i.app_id=:'app'::uuid and i.user_id=:'owner'::uuid and l.authority_state='active')
      ) select atum.redeem_app_claim(id,:'owner'::uuid,'workspace-redeem-' || :'version',repeat('6',64)) from claim;
      -- The stub has no external account store. Its ready fixture receipt is
      -- explicit; the separate provider seam exercises real delivery bytes.
      update atum.app_claim_lifecycle_outbox event set delivered_at=clock_timestamp()
        from atum.app_installations i where event.installation_id=i.id
        and i.app_id=:'app'::uuid and i.user_id=:'owner'::uuid and event.delivered_at is null;
      commit;`,
  }); } catch (error) {
    const detail = String(error && typeof error === "object" && "stderr" in error ? error.stderr : "").split("\n").filter(line => line.startsWith("ERROR:")).join(" ");
    throw new Error(`workspace_fixture_registration_failed: ${detail}`);
  }
  return versionId;
}
