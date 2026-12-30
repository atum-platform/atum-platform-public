// Compare the published legacy profile bytes with the real Shell handler. No SQL,
// network, auth configuration or Shell install is needed for this projection.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { mock } from "node:test";

const lib = new URL("../apps/shell/src/lib/", import.meta.url);
function unused() { throw new Error("unexpected lookup in legacy company-capabilities"); }
class MatrixAuthorityError extends Error {
  constructor(status) { super(); this.status = status; }
}
mock.module(new URL("matrix-authority.ts", lib), { exports: { MatrixAuthorityError } });
mock.module(new URL("matrix-company-store.ts", lib), { exports: { companyStore: unused } });
mock.module(new URL("team-space-wave2.ts", lib), { exports: { teamSpaceWave2: unused } });
const { matrixCompanyWorkspace } = await import(new URL("matrix-company-workspace.ts", lib));
const disabled = { enabled: () => false };
const workspace = matrixCompanyWorkspace(unused, true, false, disabled, disabled, disabled, disabled, {
  adminEnabled: () => true, channelAdmissionSupported: () => true, companyConversationsSupported: () => true,
  channelAdmissionEnabled: () => true, companyConversationsEnabled: () => false, roomControllerReady: () => true,
  inviteLinkPepper: () => "capability-fixture-only-00000000000000000", inviteLinkOrigin: () => "https://example.test",
  emailInvitations: { enabled: () => true, deliveryConfigured: () => true, autoClaimState: () => "verification_required" },
});
const file = new URL("../spec/mobile-native-api/v1.7/fixtures/vectors/company-capabilities-f1-f4.vectors.json", import.meta.url);
const legacy = JSON.parse(readFileSync(file, "utf8")).cases.filter((c) => c.companyWorkHeader === null);
assert.equal(legacy.length, 8);
for (const c of legacy) {
  const headers = new Headers();
  if (c.wireHeader !== null) headers.set("Atum-Company-Wire", c.wireHeader);
  if (c.companyInvitesHeader !== null) headers.set("Atum-Company-Invites", c.companyInvitesHeader);
  const response = await workspace(
    { issuer: "https://mas.example", subject: "owner", principal: "27700000-0000-4000-8000-0000000000a1" },
    new Request("https://api.example/api/matrix/v1/company-capabilities", { headers }),
    { kind: "company", action: "company-capabilities" },
  );
  assert.equal(response.status, c.status, c.id);
  const bytes = Buffer.from(await response.arrayBuffer());
  assert.deepEqual(bytes, Buffer.from(JSON.stringify(c.body)), c.id);
  assert.equal(createHash("sha256").update(bytes).digest("hex"), c.compactJsonSha256, c.id);
}
console.log("COMPANY_WORK_LEGACY_CAPABILITIES_OK profiles=" + legacy.length);
