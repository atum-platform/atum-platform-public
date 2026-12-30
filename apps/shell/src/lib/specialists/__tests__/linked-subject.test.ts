// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const USER_ID = "33333333-3333-4333-8333-333333333333";
const APP_ID = "44444444-4444-4444-8444-444444444444";
const INSTALLATION_ID = "55555555-5555-4555-8555-555555555555";
const SUBJECT_ID = `ps_${"a".repeat(43)}`;

const state = vi.hoisted(() => ({
  configured: true,
  throws: false,
  app: { id: "44444444-4444-4444-8444-444444444444" } as { id: string } | null,
  appError: null as { message: string } | null,
  link: null as Record<string, unknown> | null,
  linkError: null as { message: string } | null,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => {
    if (state.throws) throw new Error("configuration mismatch");
    if (!state.configured) return null;
    return {
      schema: () => ({
        from: () => {
          const builder = {
            select: () => builder,
            eq: () => builder,
            maybeSingle: async () => ({ data: state.app, error: state.appError }),
          };
          return builder;
        },
        rpc: async (name: string, args: { target_user_id: string; target_app_id: string }) => {
          expect(name).toBe("app_connection_state");
          expect(args).toEqual({ target_user_id: USER_ID, target_app_id: APP_ID });
          return { data: state.link ? { connection_required: false, link_epoch: 1, ...state.link } : null, error: state.linkError };
        },
      }),
    };
  },
}));

import {
  resolveLinkedSpecialistSubject,
  resolveRequiredLinkedSpecialistSubject,
} from "../linked-subject";

describe("linked specialist subject resolution", () => {
  beforeEach(() => {
    state.configured = true;
    state.throws = false;
    state.app = { id: APP_ID };
    state.appError = null;
    state.link = null;
    state.linkError = null;
    process.env.ATUM_LINKED_SPECIALIST_SUBJECTS_ENABLED = "true";
    process.env.ATUM_LINKED_SPECIALIST_SUBJECT_USER_IDS = USER_ID;
  });

  afterEach(() => {
    delete process.env.ATUM_LINKED_SPECIALIST_SUBJECTS_ENABLED;
    delete process.env.ATUM_LINKED_SPECIALIST_SUBJECT_USER_IDS;
  });

  it("uses the pairwise subject for a settled account link", async () => {
    state.link = { state: "linked", pairwise_subject: SUBJECT_ID, installation_id: INSTALLATION_ID };
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: true,
      subjectId: SUBJECT_ID,
      installationId: INSTALLATION_ID,
      linked: true,
    });
  });

  it("preserves legacy use only with positive never-linked authority outside the cohort", async () => {
    state.link = { state: "never_linked" };
    process.env.ATUM_LINKED_SPECIALIST_SUBJECTS_ENABLED = "false";
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: true,
      subjectId: USER_ID,
      installationId: null,
      linked: false,
    });
  });

  it("fails closed when an enabled cohort user has no active link", async () => {
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });
  });

  it("never downgrades an explicitly unlinked account to the Atum UUID", async () => {
    state.link = { state: "unlinked", link_epoch: 2 };
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });
  });

  it.each([
    { state: "unlinked" },
    { state: "never_linked", connection_required: true, available: true, readiness: "not_linked" },
    { state: "linked", connection_required: true, available: true, readiness: "pending", pairwise_subject: SUBJECT_ID, installation_id: INSTALLATION_ID },
  ])("refuses withdrawal and incomplete explicit connection outside the old cohort", async link => {
    process.env.ATUM_LINKED_SPECIALIST_SUBJECTS_ENABLED = "false";
    state.link = link;
    expect(await resolveLinkedSpecialistSubject(USER_ID, "moon")).toEqual({ ok: false, error: "linked_subject_unavailable" });
  });

  it("normalizes missing and throwing service configuration", async () => {
    state.configured = false;
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "server_not_configured",
    });
    state.configured = true;
    state.throws = true;
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "server_not_configured",
    });
  });

  it("fails closed on registry, RPC, or malformed authority results", async () => {
    state.appError = { message: "database unavailable" };
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });

    state.appError = null;
    state.linkError = { message: "rpc unavailable" };
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });

    state.linkError = null;
    state.link = { state: "linked", pairwise_subject: USER_ID, installation_id: INSTALLATION_ID };
    await expect(resolveLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });
  });

  it("requires a settled pairwise subject even outside the legacy rollout cohort", async () => {
    process.env.ATUM_LINKED_SPECIALIST_SUBJECTS_ENABLED = "false";
    await expect(resolveRequiredLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });
    state.link = { state: "linked", pairwise_subject: SUBJECT_ID, installation_id: INSTALLATION_ID };
    await expect(resolveRequiredLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: true,
      subjectId: SUBJECT_ID,
      installationId: INSTALLATION_ID,
      linked: true,
    });
  });

  it("never accepts the platform user UUID on the strict provider surface", async () => {
    state.link = { state: "linked", pairwise_subject: USER_ID, installation_id: INSTALLATION_ID };
    await expect(resolveRequiredLinkedSpecialistSubject(USER_ID, "moon")).resolves.toEqual({
      ok: false,
      error: "linked_subject_unavailable",
    });
  });
});
