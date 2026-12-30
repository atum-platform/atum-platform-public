// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const rpc = vi.hoisted(() => vi.fn(async () => ({ data: { schemaVersion: 1, items: [] }, error: null })));
vi.mock("server-only", () => ({}));
vi.mock("../supabase/service.ts", () => ({ createServiceRoleClient: () => ({ schema: () => ({ rpc }) }) }));

import { runCompanyEmailInvitationSender } from "../company-email-invitation-sender-runtime.ts";

const goodKey = Buffer.alloc(32, 7).toString("base64url");
const env = {
  ATUM_COMPANY_INVITE_MAIL_FROM: "Atum <invites@atumplatform.com>",
  ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID: "AKIAEXAMPLEEXAMPLE1",
  ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY: "example-secret-access-key-value-0000000000",
  ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: "atum-team-space-invites",
  ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY: goodKey,
};

describe("invite mail runtime encryption key", () => {
  beforeEach(() => { rpc.mockClear(); });

  it("claims with a well-formed key", async () => {
    await expect(runCompanyEmailInvitationSender(env)).resolves.toMatchObject({ claimed: 0, deferred: 0 });
    expect(rpc).toHaveBeenCalledTimes(1);
  });

  it("refuses a present-but-malformed key BEFORE claiming anything, so no queued row is touched", async () => {
    for (const key of ["short", `${goodKey}=`, ` ${goodKey}`, Buffer.alloc(31, 7).toString("base64url")]) {
      expect(() => runCompanyEmailInvitationSender({ ...env, ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY: key }))
        .toThrow("invite_mail_encryption_key_invalid");
    }
    expect(rpc).not.toHaveBeenCalled();
  });

  it("stays quiet (not configured) when the key is absent", () => {
    expect(runCompanyEmailInvitationSender({ ...env, ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY: undefined })).toBeNull();
    expect(rpc).not.toHaveBeenCalled();
  });

  it("fails closed without a configuration set: not configured, nothing claimed, rows stay queued", () => {
    for (const set of [undefined, "", "bad name"]) {
      expect(runCompanyEmailInvitationSender({ ...env, ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET: set })).toBeNull();
    }
    expect(rpc).not.toHaveBeenCalled();
  });
});
