import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, matrixDomainHandler, type MatrixResource, type Rpc } from "./matrix-authority.ts";
import { matrixWallet, walletCursor } from "./matrix-wallet.ts";

// The wallet routes (G2-01, 0151) as DA composes them: the MAS token is introspected on
// every call, the principal comes only from that, and nothing a client sends can name
// another person's account. These run the shipped handler with CM's module over a
// scripted database of two people, A and B.
const config = { issuer: "https://mas.example/", nativeClientId: "native" };
const A = { issuer: config.issuer, subject: "MAS-A", principal: "15100000-0000-4000-8000-0000000000a1" };
const B = { issuer: config.issuer, subject: "MAS-B", principal: "15100000-0000-4000-8000-0000000000b1" };
const P = 1_000_000;
const ledger: Record<string, { paid: number; promo: number }> = {
  [A.principal]: { paid: 7 * P, promo: 50_000 * P },
  [B.principal]: { paid: 0, promo: 10_000 * P },
};
// 0522's live balance rides on the same read: spend since the last settlement.
const unbilled = (principal: string) => Math.floor((ledger[principal]!.paid + ledger[principal]!.promo) / 5000);
const wallet = (principal: string) => ({ unit: "micro_proton", checkout_open: false, allowance: null,
  balances: { ...ledger[principal]!, earned: 0, held: 0, available: ledger[principal]!.paid + ledger[principal]!.promo },
  unbilled_micro_protons: unbilled(principal),
  spendable_micro_protons: Math.max(0, ledger[principal]!.paid + ledger[principal]!.promo - unbilled(principal)) });
const history = (principal: string) => [{ id: principal.replace(/1$/, "2"), at: "2026-09-29T15:00:00.123456+00:00",
  kind: "grant", status: "completed", amount: ledger[principal]!.promo, reference: null, closed_at: null }];
const now = () => Date.now() / 1000;
const token = (subject: string, patch: Record<string, unknown> = {}) => ({ active: true, client_id: "native",
  token_type: "access_token", scope: "openid", sub: subject, nbf: now() - 10, exp: now() + 300, ...patch });
// What MAS answers for each bearer. Only the two native human tokens are valid here.
const introspection: Record<string, unknown> = {
  "bearer-a": token(A.subject), "bearer-b": token(B.subject),
  // An agent executor's personal session: another client, Matrix scopes, the agent's user.
  "bearer-executor": token("MAS-agent-of-A", { client_id: undefined,
    scope: "urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:ATUM_AGENT_1" }),
  "bearer-browser": token(A.subject, { client_id: "browser" }),
  "bearer-expired": token(A.subject, { exp: now() - 1 }),
  "bearer-future": token(A.subject, { nbf: now() + 60 }),
  "bearer-wide": token(A.subject, { scope: "openid urn:mas:admin" }),
  // The gateway's operator token is not a MAS token at all.
  "bearer-operator": { active: false },
};

function fixture(options: { suspended?: string; wired?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") {
      const who = [A, B].find(p => p.issuer === args.p_issuer && p.subject === args.p_subject);
      if (!who || who.principal === options.suspended) throw new MatrixAuthorityError(403);
      return who;
    }
    if (name === "matrix_wallet") return wallet(String(args.p_owner));
    if (name === "matrix_wallet_history") return history(String(args.p_owner));
    throw new Error(`unexpected ${name}`);
  };
  const mas = {
    async introspect(bearer: string) { calls.push({ name: "introspect", args: {} }); return introspection[bearer] ?? { active: false }; },
    async session() { throw new Error("no session is made for a wallet read"); },
    async agentUser() { throw new Error("no account is made for a wallet read"); },
    async userStatus() { throw new Error("wallet reads never check agent status"); },
  };
  const handle = matrixDomainHandler(config, mas, rpc, undefined, undefined, undefined, undefined, undefined,
    options.wired === false ? undefined : matrixWallet(rpc));
  return { calls, handle };
}
const get = (bearer: string, path = "/wallet", headers: Record<string, string> = {}) =>
  new Request(`https://api.example/api/matrix/v1${path}`, { headers: { authorization: `Bearer ${bearer}`, ...headers } });
const resourceOf = (path: string): MatrixResource => path.startsWith("/wallet/history") ? "wallet-history" : "wallet";
async function call(f: ReturnType<typeof fixture>, request: Request) {
  const response = await f.handle(request, resourceOf(new URL(request.url).pathname.replace("/api/matrix/v1", "")));
  return { status: response.status, body: await response.json(), headers: response.headers };
}
const reads = (f: ReturnType<typeof fixture>) => f.calls.filter(c => c.name.startsWith("matrix_wallet"));

test("each person reads their own wallet, for the principal their own token resolves to", async () => {
  for (const [bearer, who] of [["bearer-a", A], ["bearer-b", B]] as const) {
    const f = fixture();
    const result = await call(f, get(bearer));
    assert.equal(result.status, 200);
    assert.equal(result.body.balances.available, wallet(who.principal).balances.available);
    assert.equal(result.headers.get("cache-control"), "no-store");
    assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_wallet"]);
    assert.deepEqual(reads(f).map(c => c.args), [{ p_owner: who.principal }]);
    const page = fixture();
    const activity = await call(page, get(bearer, "/wallet/history"));
    assert.equal(activity.status, 200);
    assert.deepEqual(reads(page).map(c => c.args.p_owner), [who.principal]);
    assert.ok(!JSON.stringify([result.body, activity.body]).includes((who === A ? B : A).principal));
  }
});

test("a principal named in the query is refused before the database; one in a header is ignored", async () => {
  for (const path of [`/wallet?principal=${B.principal}`, `/wallet?p_owner=${B.principal}`, `/wallet?account=${B.principal}`,
    `/wallet/history?principal=${B.principal}`, `/wallet/history?limit=10&owner=${B.principal}`]) {
    const f = fixture();
    assert.equal((await call(f, get("bearer-a", path))).status, 400, path);
    assert.equal(reads(f).length, 0, `${path} never reaches the ledger`);
  }
  for (const header of ["x-atum-principal", "x-atum-owner", "x-forwarded-user"]) {
    const f = fixture();
    const result = await call(f, get("bearer-a", "/wallet", { [header]: B.principal }));
    assert.equal(result.status, 200);
    assert.deepEqual(reads(f).map(c => c.args), [{ p_owner: A.principal }], `${header} names no one`);
  }
});

test("a body or another method is refused after authentication and before the ledger", async () => {
  for (const method of ["POST", "PUT", "DELETE"]) {
    for (const [bearer, status] of [["bearer-a", 400], ["bearer-operator", 401]] as const) {
      const f = fixture();
      const response = await f.handle(new Request("https://api.example/api/matrix/v1/wallet", { method,
        headers: { authorization: `Bearer ${bearer}`, "content-type": "application/json" },
        body: JSON.stringify({ principal: B.principal }) }), "wallet");
      // Authentication first: an unauthenticated caller learns nothing about the route.
      assert.equal(response.status, status, `${method} ${bearer}`);
      assert.deepEqual(f.calls.map(c => c.name), status === 400 ? ["introspect", "matrix_resolve_principal"] : ["introspect"]);
    }
  }
});

test("tokens that are not A's live native domain token are 401 and never reach the database", async () => {
  for (const bearer of ["bearer-executor", "bearer-browser", "bearer-expired", "bearer-future", "bearer-wide", "bearer-operator", "unknown"]) {
    for (const path of ["/wallet", "/wallet/history"]) {
      const f = fixture();
      const result = await call(f, get(bearer, path, { "x-atum-principal": A.principal }));
      assert.equal(result.status, 401, `${bearer} ${path}`);
      assert.deepEqual(f.calls.map(c => c.name), ["introspect"], `${bearer} ${path}`);
    }
  }
  const missing = fixture();
  assert.equal((await missing.handle(new Request("https://api.example/api/matrix/v1/wallet"), "wallet")).status, 401);
  assert.equal(missing.calls.length, 0);
});

test("a browser origin, a suspended person and an unwired wallet are refused without reading it", async () => {
  const browser = fixture();
  assert.equal((await call(browser, get("bearer-a", "/wallet", { origin: "https://evil.example" }))).status, 403);
  assert.equal(browser.calls.length, 0);
  const suspended = fixture({ suspended: A.principal });
  assert.equal((await call(suspended, get("bearer-a"))).status, 403);
  assert.deepEqual(suspended.calls.map(c => c.name), ["introspect", "matrix_resolve_principal"]);
  const unwired = fixture({ wired: false });
  assert.equal((await call(unwired, get("bearer-a"))).status, 503);
  assert.deepEqual(unwired.calls.map(c => c.name), ["introspect", "matrix_resolve_principal"], "503 only after authentication");
  const unwiredStranger = fixture({ wired: false });
  assert.equal((await call(unwiredStranger, get("bearer-operator"))).status, 401, "an unauthenticated caller can't tell wired from unwired");
  assert.deepEqual(unwiredStranger.calls.map(c => c.name), ["introspect"]);
});

test("every call introspects again: a token revoked between two reads stops the second", async () => {
  const f = fixture();
  assert.equal((await call(f, get("bearer-a"))).status, 200);
  const saved = introspection["bearer-a"];
  introspection["bearer-a"] = { active: false };
  try {
    assert.equal((await call(f, get("bearer-a"))).status, 401);
  } finally { introspection["bearer-a"] = saved; }
  assert.equal(f.calls.filter(c => c.name === "introspect").length, 2);
  assert.equal(reads(f).length, 1);
});

test("history pages pass only the page the client may name", async () => {
  const f = fixture();
  const before = walletCursor({ at: "2026-09-29T15:00:00.123456+00:00", id: "15100000-0000-4000-8000-0000000000a9" });
  assert.equal((await call(f, get("bearer-a", `/wallet/history?limit=2&before=${before}`))).status, 200);
  assert.deepEqual(reads(f).map(c => c.args), [{ p_owner: A.principal, p_limit: 3,
    p_before_at: "2026-09-29T15:00:00.123456+00:00", p_before_id: "15100000-0000-4000-8000-0000000000a9" }]);
});

test("wallet routes negotiate exact legacy bytes or v1.3 totals using only the explicit header", async () => {
  for (const projection of [undefined, "1.2", "1.3"]) {
    const f=fixture();
    const response=await f.handle(get("bearer-a","/wallet",projection ? {"X-Atum-Wallet-Projection":projection} : {}),"wallet");
    assert.equal(response.status,200);
    const b=wallet(A.principal).balances;
    assert.equal(await response.text(),JSON.stringify({unit:"micro_proton",balances:projection==="1.3"
      ? {available:b.available,held:b.held} : {available:b.available,paid:b.paid,earned:0,promo:b.promo,held:b.held},
      allowance:null,checkoutOpen:false}));
  }
});

test("v1.4 adds the live balance to the ordinary shape and nothing else moves", async () => {
  const legacy=await call(fixture(),get("bearer-a"));
  const live=await call(fixture(),get("bearer-a","/wallet",{"X-Atum-Wallet-Projection":"1.4"}));
  assert.equal(live.status,200);
  const b=wallet(A.principal);
  assert.deepEqual(live.body,{unit:"micro_proton",
    balances:{available:b.balances.available,paid:b.balances.paid,earned:0,promo:b.balances.promo,held:0},
    spendableMicroProtons:b.spendable_micro_protons,unbilledMicroProtons:b.unbilled_micro_protons,
    allowance:null,checkoutOpen:false});
  assert.ok(!("unbilledMicroProtons" in legacy.body));
  assert.equal(live.body.balances.available,legacy.body.balances.available);
});

test("v1.4 against a database without 0522 reports no projection instead of guessing", async () => {
  const stripe=async (name: string, args: Record<string, unknown>) => {
    const w=wallet(String(args.p_owner));
    return { unit: w.unit, checkout_open: w.checkout_open, allowance: w.allowance, balances: w.balances };
  };
  const calls: Array<{ name: string; args: Record<string, unknown> }>=[];
  const rpc: Rpc = async (name,args) => { calls.push({name,args});
    if (name === "matrix_resolve_principal") return A;
    return stripe(name,args); };
  const mas={ async introspect(){ return token(A.subject); }, async session(){ throw new Error("unused"); },
    async agentUser(){ throw new Error("unused"); }, async userStatus(){ throw new Error("unused"); } };
  const handle=matrixDomainHandler(config,mas,rpc,undefined,undefined,undefined,undefined,undefined,matrixWallet(rpc));
  const live=await handle(get("bearer-a","/wallet",{"X-Atum-Wallet-Projection":"1.4"}),"wallet");
  const body=await live.json();
  assert.equal(live.status,200);
  assert.equal(body.spendableMicroProtons,null);
  assert.equal(body.unbilledMicroProtons,null);
  assert.deepEqual(body.balances,wallet(A.principal).balances);
});
test("wallet routes clamp legacy debt and recovered buckets, while opted-in totals stay signed", async () => {
  const original=ledger[A.principal]!;
  try {
    for(const [paid,promo] of [[60,-100],[60,-40],[-40,60]]) {
      ledger[A.principal]={paid:paid!,promo:promo!};
      for(const totals of [false,true]) {
        const response=await call(fixture(),get("bearer-a","/wallet",totals?{"X-Atum-Wallet-Projection":"1.3"}:{}));
        assert.equal(response.status,200);
        const available=paid!+promo!;
        assert.deepEqual(response.body.balances,totals ? {available,held:0} :
          {available:Math.max(0,available),paid:available>0&&paid!>0?available:0,earned:0,
           promo:available>0&&promo!>0?available:0,held:0});
      }
    }
  } finally { ledger[A.principal]=original; }
});
