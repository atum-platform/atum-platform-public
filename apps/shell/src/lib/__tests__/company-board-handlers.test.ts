import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { createCompanyBoardNativeHandlers, companyBoardNativeRoute } from "../company-board-native.ts";
import { createCompanyBoardControllerHandlers, companyBoardControllerRoute } from "../company-board-controller.ts";
import { matrixCompanyWorkspace } from "../matrix-company-workspace.ts";
import { createCompanyProjectReaderHandlersV4, createCompanyProjectReaderHandlersV41 } from "../company-project-reader-v4.ts";
import { MatrixAuthorityError } from "../matrix-authority.ts";

const boardFixture = (name: string) => JSON.parse(readFileSync(
  resolve(process.cwd(), `../../spec/company-board/v1/fixtures/${name}`), "utf8"));
const brainFixture = (name: string) => JSON.parse(readFileSync(
  resolve(process.cwd(), `../../spec/company-project-brain/v4/fixtures/${name}`), "utf8"));
const boardV11Fixture = (name: string) => JSON.parse(readFileSync(
  resolve(process.cwd(), `../../spec/company-board/v1.1/fixtures/${name}`), "utf8"));
const brainV41Fixture = (name: string) => JSON.parse(readFileSync(
  resolve(process.cwd(), `../../spec/company-project-brain/v4.1/fixtures/${name}`), "utf8"));
const actor = "77000000-0000-4000-8000-000000000090";
const company = "77000000-0000-4000-8000-000000000001";
const card = "77000000-0000-4000-8000-000000000010";
const controller = "78000000-0000-4000-8000-000000000090";
const executor = "78000000-0000-4000-8000-000000000020";
const project = "78000000-0000-4000-8000-000000000002";

describe("company board native handlers", () => {
  it("carries exact list/card/command contract bytes and server-derived actor authority", async () => {
    const rpc = vi.fn(async (name: string, _args: Record<string, unknown>) => name === "company_board_view" ? boardFixture("board.response.json")
      : name === "company_board_list" ? boardFixture("page-empty.response.json")
      : name === "company_board_card_read" ? boardFixture("card-human.response.json")
        : boardFixture("command.response.json"));
    const handlers = createCompanyBoardNativeHandlers(actor, rpc);
    await expect(handlers.view(company)).resolves.toEqual(boardFixture("board.response.json"));
    await expect(handlers.list(company, boardFixture("list.request.json"))).resolves.toEqual(boardFixture("page-empty.response.json"));
    await expect(handlers.card(company, card)).resolves.toEqual(boardFixture("card-human.response.json"));
    await expect(handlers.command(company, boardFixture("accept.request.json"))).resolves.toEqual(boardFixture("command.response.json"));
    expect(rpc.mock.calls[0]?.[1]).toMatchObject({ p_actor: actor, p_company: company });
    expect(rpc.mock.calls[3]?.[1]).not.toHaveProperty("actor");
  });

  it("rejects client-supplied actor/scope fields before SQL", async () => {
    const rpc = vi.fn(); const handlers = createCompanyBoardNativeHandlers(actor, rpc);
    await expect(handlers.command(company, boardFixture("command-authority.request.json"))).rejects.toThrow();
    expect(rpc).not.toHaveBeenCalled();
  });

  it("serves private no-store responses through the Board route seam", async () => {
    const rpc = vi.fn(async (name: string) => name === "company_board_view"
      ? boardFixture("board.response.json") : boardFixture("page-empty.response.json"));
    const route = companyBoardNativeRoute({ issuer: "https://mas.invalid", subject: "OWNER", principal: actor }, rpc);
    const response = await route(new Request(`https://api.invalid/board?due=all&includeArchived=false`), company, []);
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const revision = await route(new Request("https://api.invalid/board/revision"), company, ["revision"]);
    expect(revision.status).toBe(200);
    expect(await revision.json()).toEqual(boardFixture("board.response.json"));
    expect(rpc).toHaveBeenLastCalledWith("company_board_view", { p_actor: actor, p_company: company });
  });

  it("mounts Board 1.1 in the shared native company route table", async () => {
    const expected = boardV11Fixture("page.response.json");
    const rpc = vi.fn(async (name: string) => {
      expect(name).toBe("company_board_list_v11");
      return expected;
    });
    const workspace = matrixCompanyWorkspace(rpc, true, false, undefined, undefined, undefined,
      undefined, undefined, undefined, { enabled: () => true });
    const response = await workspace(
      { issuer: "https://mas.invalid", subject: "OWNER", principal: actor },
      new Request(`https://api.invalid/companies/${company}/board?due=all&includeArchived=false&priority=high&limit=100`, {
        headers: { "x-atum-company-board": "1.1" },
      }),
      { kind: "company", action: "board-list", id: company },
    );
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual(expected);
  });

  it("advertises execution independently and derives the execution actor from authentication", async () => {
    const identity = { issuer: "https://mas.invalid", subject: "OWNER", principal: actor };
    const rpc = vi.fn(async () => ({ assignToAgent: true, categories: [], agentIds: [] }));
    const capability = new Request("https://api.invalid/board/execution-capability");
    const off = await companyBoardNativeRoute(identity, rpc)(capability, company, ["execution-capability"]);
    expect(await off.json()).toMatchObject({ assignToAgent: false });
    expect(rpc).not.toHaveBeenCalled();

    const route = companyBoardNativeRoute(identity, rpc, true);
    const on = await route(capability, company, ["execution-capability"]);
    expect(await on.json()).toMatchObject({ assignToAgent: true });
    expect(rpc).toHaveBeenCalledWith("company_board_execution_capability", { p_actor: actor, p_company: company });

    const intent = { operation: "assign", dispatchId: card, agentId: executor, cardRevision: 1, category: "research" };
    const post = (body: unknown) => new Request("https://api.invalid/board/cards/card/executions",
      { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
    const path = ["cards", card, "executions"];
    expect((await route(post(intent), company, path)).status).toBe(200);
    expect(rpc).toHaveBeenLastCalledWith("company_board_execution_human",
      { p_actor: actor, p_company: company, p_card: card, p_input: intent });
    expect((await route(post({ ...intent, actor: executor }), company, path)).status).toBe(400);
    expect(rpc).toHaveBeenCalledTimes(2);
  });

  it("maps malformed native request bytes to 400 before SQL", async () => {
    const rpc = vi.fn();
    const route = companyBoardNativeRoute({ issuer: "https://mas.invalid", subject: "OWNER", principal: actor }, rpc);
    const response = await route(new Request("https://api.invalid/board?includeArchived=maybe"), company, []);
    expect(response.status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });
});

describe("company board controller handlers", () => {
  it("implements work/evidence/reminders/reminder and keeps verified event facts private", async () => {
    const verifier = { verify: vi.fn(async () => ({ trusted: true })) };
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "company_board_work") return boardFixture("work.response.json");
      if (name === "company_board_evidence") {
        expect(args.p_verified_event).toEqual({ trusted: true });
        return boardFixture("evidence.response.json");
      }
      if (name === "company_board_reminders") return boardFixture("reminder-work.response.json");
      return boardFixture("reminder-commit.response.json");
    });
    const handlers = createCompanyBoardControllerHandlers(controller, "c".repeat(64), rpc, verifier);
    await expect(handlers.work(null)).resolves.toEqual(boardFixture("work.response.json"));
    await expect(handlers.evidence(boardFixture("evidence.request.json"))).resolves.toEqual(boardFixture("evidence.response.json"));
    await expect(handlers.reminders(null)).resolves.toEqual(boardFixture("reminder-work.response.json"));
    await expect(handlers.reminder(boardFixture("reminder-commit.request.json"))).resolves.toEqual(boardFixture("reminder-commit.response.json"));
    expect(verifier.verify).toHaveBeenCalledOnce();
  });

  it("rejects forbidden controller authority fields before verification", async () => {
    const verifier = { verify: vi.fn() }; const rpc = vi.fn();
    const handlers = createCompanyBoardControllerHandlers(controller, "c".repeat(64), rpc, verifier);
    await expect(handlers.evidence(boardFixture("evidence-authority.request.json"))).rejects.toThrow();
    expect(verifier.verify).not.toHaveBeenCalled(); expect(rpc).not.toHaveBeenCalled();
  });

  it("refuses browser cookies at the controller boundary", async () => {
    const route = companyBoardControllerRoute(vi.fn(), { verify: vi.fn() });
    const response = await route(new Request("https://api.invalid/company-board/work", { headers: {
      "x-atum-controller": controller, authorization: `Bearer ${"A".repeat(43)}`, cookie: "session=x",
    } }), ["work"]);
    expect(response.status).toBe(403);
  });

  it("maps malformed controller request bytes to 400 before verification", async () => {
    const verifier = { verify: vi.fn() }; const rpc = vi.fn();
    const route = companyBoardControllerRoute(rpc, verifier);
    const response = await route(new Request("https://api.invalid/company-board/evidence", {
      method: "POST", headers: { "content-type": "application/json", "x-atum-controller": controller,
        authorization: `Bearer ${"A".repeat(43)}` }, body: "{}",
    }), ["evidence"]);
    expect(response.status).toBe(400);
    expect(verifier.verify).not.toHaveBeenCalled(); expect(rpc).not.toHaveBeenCalled();
  });
});

describe("company project brain v4 handlers", () => {
  it("implements negotiated v4 work, receipt and summary interfaces", async () => {
    const rpc = vi.fn(async (name: string) => name === "company_project_reader_work_v4"
      ? brainFixture("work.response.json") : name === "company_project_reader_receipt_commit_v4"
        ? brainFixture("receipt.response.json") : brainFixture("summary-commit.response.json"));
    const handlers = createCompanyProjectReaderHandlersV4(controller, "c".repeat(64), rpc);
    await expect(handlers.work(null)).resolves.toEqual(brainFixture("work.response.json"));
    await expect(handlers.receipt(executor, brainFixture("receipt-channel.request.json"))).resolves.toEqual(brainFixture("receipt.response.json"));
    await expect(handlers.summary(executor, brainFixture("summary-commit.request.json"))).resolves.toEqual(brainFixture("summary-commit.response.json"));
  });

  it("rejects stale summary echo bytes on reader summary commit", async () => {
    const controllerRpc = vi.fn(async () => ({ ...brainFixture("summary-commit.response.json"), boardRevision: 99 }));
    const controllerHandlers = createCompanyProjectReaderHandlersV4(controller, "c".repeat(64), controllerRpc);
    await expect(controllerHandlers.summary(executor, brainFixture("summary-commit.request.json"))).rejects.toThrow();
  });
});


describe("company board 1.1 reminder facts", () => {
  it("serves v1.1 only when negotiated and keeps the v1 RPC untouched", async () => {
    const calls: string[] = [];
    const rpc = vi.fn(async (name: string) => {
      calls.push(name);
      return name === "company_board_reminders_v11" ? boardV11Fixture("reminder-work.response.json")
        : name === "company_board_reminders" ? boardFixture("reminder-work.response.json")
          : boardV11Fixture("reminder-commit.response.json");
    });
    const route = companyBoardControllerRoute(rpc, { verify: vi.fn() });
    const auth = { "x-atum-controller": controller, authorization: `Bearer ${"A".repeat(43)}`,
      "content-type": "application/json" };
    const negotiated = await route(new Request("https://api.invalid/company-board/reminders", {
      headers: { ...auth, "x-atum-company-board": "1.1" },
    }), ["reminders"]);
    expect(negotiated.status).toBe(200);
    expect((await negotiated.json()).items[0].claim).toMatchObject({ leaseToken: "A".repeat(43) });
    expect(calls).toEqual(["company_board_reminders_v11"]);

    const legacy = await route(new Request("https://api.invalid/company-board/reminders", {
      headers: auth,
    }), ["reminders"]);
    expect(legacy.status).toBe(200);
    expect((await legacy.json()).items[0]).not.toHaveProperty("claim");
    expect(calls).toEqual(["company_board_reminders_v11", "company_board_reminders"]);

    const unknown = await route(new Request("https://api.invalid/company-board/reminders", {
      headers: { ...auth, "x-atum-company-board": "2" },
    }), ["reminders"]);
    expect(unknown.status).toBe(400);
  });

  it("requires the claim on v1.1 commit and leaks no task facts on denial", async () => {
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "company_board_reminder_commit_v11") {
        expect(args.p_input).toMatchObject({ claimGeneration: 2, claimToken: "A".repeat(43) });
        throw new MatrixAuthorityError(403);
      }
      return boardV11Fixture("reminder-commit.response.json");
    });
    const route = companyBoardControllerRoute(rpc, { verify: vi.fn() });
    const response = await route(new Request("https://api.invalid/company-board/reminders", {
      method: "POST",
      headers: { "x-atum-controller": controller, authorization: `Bearer ${"A".repeat(43)}`,
        "content-type": "application/json", "x-atum-company-board": "1.1" },
      body: JSON.stringify(boardV11Fixture("reminder-commit.request.json")),
    }), ["reminders"]);
    expect(response.status).toBe(403);
    const text = await response.text();
    expect(text.includes("Send launch")).toBe(false);
    expect(text).toBe(JSON.stringify({ schemaVersion: 1, error: { code: "denied" } }));
  });
});

describe("company board complete 1.1 handlers", () => {
  it("negotiates every native 1.1 projection while the default route stays on frozen v1 RPCs", async () => {
    const card11 = boardV11Fixture("card.response.json");
    const applied = { schemaVersion: 1, state: "applied", duplicate: false,
      eventId: "77000000-0000-4000-8000-000000000024", card: card11 };
    const calls: string[] = [];
    const rpc = vi.fn(async (name: string) => {
      calls.push(name);
      if (name === "company_board_list_v11") return boardV11Fixture("page.response.json");
      if (name === "company_board_card_read_v11") return card11;
      if (name === "company_board_command_v11") return applied;
      if (name === "company_board_search_v11") return boardV11Fixture("search.response.json");
      if (name === "company_board_activity_v11") return boardV11Fixture("activity.response.json");
      if (name === "company_board_list") return boardFixture("page-empty.response.json");
      throw Error(`unexpected ${name}`);
    });
    const route = companyBoardNativeRoute(
      { issuer: "https://mas.invalid", subject: "OWNER", principal: actor }, rpc);
    const v11 = { "x-atum-company-board": "1.1" };

    expect((await route(new Request(
      "https://api.invalid/board?due=all&includeArchived=false&priority=high&limit=100", { headers: v11 }),
    company, [])).status).toBe(200);
    expect((await (await route(new Request(`https://api.invalid/board/cards/${card}`, { headers: v11 }),
      company, ["cards", card])).json()).priority).toBe("high");
    expect((await route(new Request(
      `https://api.invalid/board/cards/${card}/activity?limit=50`, { headers: v11 }),
    company, ["cards", card, "activity"])).status).toBe(200);
    expect((await route(new Request(
      "https://api.invalid/board/search?query=launch%20draft&limit=25&due=all&includeArchived=false",
      { headers: v11 }), company, ["search"])).status).toBe(200);
    expect((await route(new Request("https://api.invalid/board/commands", { method: "POST",
      headers: { ...v11, "content-type": "application/json" },
      body: JSON.stringify(boardV11Fixture("checklist.request.json")) }), company, ["commands"])).status).toBe(200);

    const legacy = await route(new Request(
      "https://api.invalid/board?due=all&includeArchived=false"), company, []);
    expect(legacy.status).toBe(200);
    expect((await legacy.json()).cards).toEqual([]);
    expect(calls).toEqual(["company_board_list_v11", "company_board_card_read_v11",
      "company_board_activity_v11", "company_board_search_v11", "company_board_command_v11",
      "company_board_list"]);
  });

  it("rejects 1.1-only native routes and fields without explicit negotiation", async () => {
    const rpc = vi.fn();
    const route = companyBoardNativeRoute(
      { issuer: "https://mas.invalid", subject: "OWNER", principal: actor }, rpc);
    expect((await route(new Request("https://api.invalid/board/search?query=launch"),
      company, ["search"])).status).toBe(400);
    expect((await route(new Request("https://api.invalid/board?due=all&includeArchived=false&priority=urgent"),
      company, [])).status).toBe(400);
    expect(rpc).not.toHaveBeenCalled();
  });

  it("keeps evidence verification and attention claim commits on the controller boundary", async () => {
    const verifier = { verify: vi.fn(async () => ({ trusted: true })) };
    const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
      if (name === "company_board_evidence_v11") {
        expect(args.p_verified_event).toEqual({ trusted: true });
        return boardFixture("evidence.response.json");
      }
      if (name === "company_board_notifications_v11") return boardV11Fixture("notification-work.response.json");
      if (name === "company_board_notification_commit_v11") {
        expect(args.p_input).toMatchObject({ recipientMemberRef: "A".repeat(43), claimGeneration: 3 });
        return boardV11Fixture("notification-commit.response.json");
      }
      throw Error(`unexpected ${name}`);
    });
    const route = companyBoardControllerRoute(rpc, verifier);
    const auth = { "x-atum-controller": controller, authorization: `Bearer ${"A".repeat(43)}`,
      "x-atum-company-board": "1.1" };
    const evidence = await route(new Request("https://api.invalid/company-board/evidence", {
      method: "POST", headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify(boardV11Fixture("evidence.request.json")),
    }), ["evidence"]);
    expect(evidence.status).toBe(200);
    const work = await route(new Request("https://api.invalid/company-board/notifications", { headers: auth }),
      ["notifications"]);
    expect(work.status).toBe(200);
    expect((await work.json()).items[0]).toMatchObject({
      target: { kind: "board_attention", memberRef: "A".repeat(43) },
      recipient: { muted: false, dnd: false, preferenceSource: "company_default" },
    });
    const commit = await route(new Request("https://api.invalid/company-board/notifications", {
      method: "POST", headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify(boardV11Fixture("notification-commit.request.json")),
    }), ["notifications"]);
    expect(commit.status).toBe(200);
    expect(verifier.verify).toHaveBeenCalledOnce();

    const legacy = await route(new Request("https://api.invalid/company-board/notifications", {
      headers: { "x-atum-controller": controller, authorization: `Bearer ${"A".repeat(43)}` },
    }), ["notifications"]);
    expect(legacy.status).toBe(400);
  });
});

describe("company project brain 4.1 handlers", () => {
  it("exposes the snapshot, checkpoint and exact file grant under one controller binding", async () => {
    const snapshotRequest = brainV41Fixture("snapshot.request.json");
    const checkpointRequest = brainV41Fixture("checkpoint.request.json");
    const grantRequest = brainV41Fixture("file-grant.request.json");
    const v41Executor = snapshotRequest.executorId;
    const companyId = snapshotRequest.companyId;
    const projectId = snapshotRequest.projectId;
    const rpc = vi.fn(async (name: string) => {
      if (name === "company_project_reader_snapshot_v41") return brainV41Fixture("snapshot.response.json");
      if (name === "company_project_reader_checkpoint_read_v41") return brainV41Fixture("checkpoint.response.json");
      if (name === "company_project_reader_file_grant_v4") return {
        schemaVersion: 4, sourceId: brainV41Fixture("file-grant.request.json").sourceId,
        file: brainV41Fixture("file-grant.request.json").file,
        downloadGrantId: "77000000-0000-4000-8000-000000000090",
        expiresAt: Math.floor(Date.now() / 1000) + 60,
      };
      throw Error(`unexpected ${name}`);
    });
    const handlers = createCompanyProjectReaderHandlersV41(controller, "c".repeat(64), rpc,
      () => "https://drive.atum.example/");
    await expect(handlers.projectSnapshot(v41Executor, snapshotRequest))
      .resolves.toMatchObject({ displayName: "Launch", companyId, projectId });
    await expect(handlers.sourceCheckpoint(v41Executor, checkpointRequest))
      .resolves.toMatchObject({ state: "caught_up", observedStreamPosition: 12345 });
    await expect(handlers.fileGrant(v41Executor, grantRequest))
      .resolves.toMatchObject({ state: "ready", serverUrl: "https://drive.atum.example",
        downloadGrant: { expiresAtMs: expect.any(Number) } });
  });

  it("refuses a snapshot for another executor or another company binding", async () => {
    const rpc = vi.fn(async () => brainV41Fixture("snapshot.response.json"));
    const handlers = createCompanyProjectReaderHandlersV41(controller, "c".repeat(64), rpc);
    const request = brainV41Fixture("snapshot.request.json");
    await expect(handlers.projectSnapshot(executor, { ...request, executorId: project })).rejects.toThrow();
    expect(rpc).not.toHaveBeenCalled();
  });
});
