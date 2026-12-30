import { describe, expect, it, vi } from "vitest";

vi.mock("../matrix-authority.ts", () => ({
  MatrixAuthorityError: class MatrixAuthorityError extends Error {
    constructor(readonly status: number, _body?: unknown, readonly retryAfterSeconds?: number) {
      super(`matrix_${status}`);
    }
  },
}));

import { matrixAliasContacts, CONTACT_HANDLES_MAX } from "../matrix-alias-contacts.ts";

const owner = { issuer: "https://mas.test/", subject: "SUBJECT", principal: "10000000-0000-4000-8000-000000000001" };
const ME = "@user-00000000000000000000000000000001:atum.test";
const POON = "@user-00000000000000000000000000000002:atum.test"; // shares a room, has a handle
const STRANGER = "@user-00000000000000000000000000000003:atum.test"; // has a handle, shares nothing
const TEAMMATE = "@user-00000000000000000000000000000004:atum.test"; // company, no common room
const HIDDEN = "@user-00000000000000000000000000000005:atum.test"; // shares a room, opted out
const NOBODY = "@user-00000000000000000000000000000006:atum.test"; // no handle (or unknown)

interface Row { handle: string | null; linked: boolean }
const rows: Record<string, Row> = {
  [ME]: { handle: "myself", linked: true },
  [POON]: { handle: "poon", linked: false },
  [STRANGER]: { handle: "stranger", linked: false },
  [TEAMMATE]: { handle: "teammate", linked: true },
  [HIDDEN]: { handle: "hidden", linked: false },
  [NOBODY]: { handle: null, linked: false },
};
const rooms: Record<string, string[]> = {
  [ME]: ["!one:atum.test", "!two:atum.test"],
  [POON]: ["!two:atum.test", "!other:atum.test"],
  [STRANGER]: ["!elsewhere:atum.test"],
  [HIDDEN]: ["!one:atum.test"],
  [TEAMMATE]: ["!company:atum.test"],
};

function fixture(options: { caller?: string | null; sql?: (args: Record<string, unknown>) => unknown; discoverable?: Record<string, boolean>;
  rooms?: Record<string, string[]>; now?: () => number; synapse?: (user: string) => Promise<string[]> } = {}) {
  const calls: string[] = [];
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => {
    calls.push(`rpc:${name}`);
    if (options.sql) return options.sql(args);
    const users = args.p_matrix_users as string[];
    return { caller: options.caller === undefined ? ME : options.caller,
      contacts: users.map(matrixUser => ({ matrixUser, ...(rows[matrixUser] ?? { handle: null, linked: false }) })) };
  });
  const mas = {
    userMatrixId: vi.fn(async () => { calls.push("mas:userMatrixId"); return ME; }),
    synapseJoinedRooms: vi.fn(async (user: string) => {
      calls.push(`rooms:${user}`);
      return options.synapse ? options.synapse(user) : (options.rooms ?? rooms)[user] ?? [];
    }),
    userDiscoveryEnabled: vi.fn(async (user: string) => { calls.push(`discovery:${user}`); return (options.discoverable ?? { [HIDDEN]: false })[user] ?? true; }),
  };
  const contacts = matrixAliasContacts({ rpc, mas, ...(options.now ? { now: options.now } : {}) });
  return { calls, rpc, mas, contacts };
}
const handles = (answer: { contacts: Array<{ matrixUser: string; handle: string | null }> }) =>
  Object.fromEntries(answer.contacts.map(c => [c.matrixUser, c.handle]));

describe("handles for people you already know", () => {
  it("answers a shared-room contact, the caller and a company teammate, and discoverable strangers", async () => {
    const f = fixture();
    const answer = await f.contacts(owner, { matrixUsers: [ME, POON, STRANGER, TEAMMATE, HIDDEN, NOBODY] });
    expect(answer.contacts.map(c => c.matrixUser)).toEqual([ME, POON, STRANGER, TEAMMATE, HIDDEN, NOBODY]);
    expect(handles(answer)).toEqual({ [ME]: "myself", [POON]: "poon", [STRANGER]: "stranger", [TEAMMATE]: "teammate", [HIDDEN]: null, [NOBODY]: null });
    for (const contact of answer.contacts) expect(Object.keys(contact).sort()).toEqual(["handle", "matrixUser"]);
  });

  it("enriches discoverable strangers but withholds opted-out and unknown identities", async () => {
    const f = fixture();
    const answer = await f.contacts(owner, { matrixUsers: [STRANGER, HIDDEN, NOBODY] });
    expect(handles(answer)).toEqual({ [STRANGER]: "stranger", [HIDDEN]: null, [NOBODY]: null });
    expect(JSON.stringify(answer)).not.toMatch(/linked|roomId/u);
  });

  it("checks discovery only for unlinked allocated identities, never a null handle", async () => {
    const f = fixture();
    await f.contacts(owner, { matrixUsers: [ME, TEAMMATE, NOBODY] });
    expect(f.mas.synapseJoinedRooms).not.toHaveBeenCalled();
    expect(f.mas.userMatrixId).not.toHaveBeenCalled();
    const g = fixture();
    await g.contacts(owner, { matrixUsers: [POON, NOBODY] });
    expect(g.calls.filter(c => c.startsWith("rooms:") || c.startsWith("discovery:")).sort())
      .toEqual([`discovery:${POON}`]);
  });

  it("checks discovery for a stranger without requiring a shared room", async () => {
    const f = fixture();
    await f.contacts(owner, { matrixUsers: [STRANGER, TEAMMATE] });
    expect(f.mas.userDiscoveryEnabled).toHaveBeenCalledExactlyOnceWith(STRANGER);
  });

  it("can enrich names before the caller's Matrix ID is recorded", async () => {
    const f = fixture({ caller: null });
    expect(handles(await f.contacts(owner, { matrixUsers: [POON] }))).toEqual({ [POON]: "poon" });
    expect(f.mas.userMatrixId).not.toHaveBeenCalled();
  });

  it("uses discoverability instead of shared rooms", async () => {
    const f = fixture({ rooms: {} });
    expect(handles(await f.contacts(owner, { matrixUsers: [POON, HIDDEN] }))).toEqual({ [POON]: "poon", [HIDDEN]: null });
  });

  it("validates before doing anything: bound, grammar, duplicates, shape", async () => {
    const f = fixture();
    const accepted = vi.fn();
    const ids = Array.from({ length: CONTACT_HANDLES_MAX + 1 }, (_, n) => `@user-${n.toString(16).padStart(32, "0")}:atum.test`);
    for (const input of [null, [], {}, { matrixUsers: [] }, { matrixUsers: ids }, { matrixUsers: [POON, POON] },
      { matrixUsers: ["poon"] }, { matrixUsers: ["@Poon:atum.test"] }, { matrixUsers: [7] }, { matrixUsers: POON },
      { matrixUsers: [POON], assistantId: "x" }, { matrixUsers: [`@${"a".repeat(260)}:atum.test`] }]) {
      await expect(f.contacts(owner, input, accepted)).rejects.toMatchObject({ status: 400 });
    }
    expect(accepted).not.toHaveBeenCalled();
    expect(f.rpc).not.toHaveBeenCalled();
    await expect(f.contacts(owner, { matrixUsers: ids.slice(0, CONTACT_HANDLES_MAX) }, accepted)).resolves.toBeDefined();
    expect(accepted).toHaveBeenCalledOnce();
  });

  it("passes the signed-in owner and never a client-named one", async () => {
    const f = fixture();
    await f.contacts(owner, { matrixUsers: [POON] });
    expect(f.rpc).toHaveBeenCalledWith("alias_directory_contacts", { p_owner: owner.principal, p_matrix_users: [POON] });
  });

  it("surfaces a spent budget and an unreadable source as errors, never as null handles", async () => {
    // The domain's rpc wrapper already maps PT429 (0405); a MatrixAuthorityError passes through unchanged.
    const { MatrixAuthorityError } = await import("../matrix-authority.ts");
    const spent = fixture({ sql: () => { throw new MatrixAuthorityError(429, undefined, 120); } });
    await expect(spent.contacts(owner, { matrixUsers: [POON] })).rejects.toMatchObject({ status: 429, retryAfterSeconds: 120 });
    const broken = fixture({ sql: () => { throw new Error("database down"); } });
    await expect(broken.contacts(owner, { matrixUsers: [POON] })).rejects.toMatchObject({ status: 503 });
    const down = fixture();
    down.mas.userDiscoveryEnabled.mockRejectedValueOnce(new Error("discovery unavailable"));
    await expect(down.contacts(owner, { matrixUsers: [POON] })).rejects.toMatchObject({ status: 503 });
    const noSynapse = matrixAliasContacts({ rpc: async (_n, a) => ({ caller: ME,
      contacts: (a.p_matrix_users as string[]).map(matrixUser => ({ matrixUser, handle: "poon", linked: false })) }),
      mas: { userMatrixId: async () => ME } as never });
    await expect(noSynapse(owner, { matrixUsers: [POON] })).rejects.toMatchObject({ status: 503 });
  });

  it("refuses an answer from SQL outside the contract", async () => {
    for (const bad of [null, [], { caller: null }, { caller: null, contacts: [] },
      { caller: null, contacts: [{ matrixUser: STRANGER, handle: null, linked: false }] },
      { caller: null, contacts: [{ matrixUser: POON, handle: "Poon", linked: false }] },
      { caller: null, contacts: [{ matrixUser: POON, handle: null, linked: "yes" }] },
      { caller: null, contacts: [{ matrixUser: POON, handle: null, linked: false, principal: "x" }] },
      { caller: "not-a-user", contacts: [{ matrixUser: POON, handle: null, linked: false }] }]) {
      const f = fixture({ sql: () => bad });
      await expect(f.contacts(owner, { matrixUsers: [POON] })).rejects.toMatchObject({ status: 503 });
    }
  });

  it("reuses a discovery read for a minute and no longer", async () => {
    let clock = 1_000;
    const f = fixture({ now: () => clock });
    await f.contacts(owner, { matrixUsers: [POON] });
    await f.contacts(owner, { matrixUsers: [POON] });
    expect(f.mas.userDiscoveryEnabled).toHaveBeenCalledTimes(1);
    clock += 60_001;
    await f.contacts(owner, { matrixUsers: [POON] });
    expect(f.mas.userDiscoveryEnabled).toHaveBeenCalledTimes(2);
  });
});
