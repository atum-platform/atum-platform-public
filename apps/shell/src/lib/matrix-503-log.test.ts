import assert from "node:assert/strict";
import { test } from "node:test";
import { controllerRoute, failureFields, formatMasRetry, formatMatrix503, isUnavailableReason, publishesUnavailableReason, resourceRoute,
  unavailableReasonOf } from "./matrix-503-log.ts";

test("only a closed reason ever comes out of a failure, whatever the failure carried", () => {
  for (const error of [undefined, null, 42, "mas_unavailable", {}, { reason: 7 }, { reason: "Bearer secret-token" },
    { reason: "cloud_answering" }, new Error("private SQL text"), Object.assign(new Error("x"), { reason: "no_such_reason" })])
    assert.equal(unavailableReasonOf(error), "internal");
  for (const reason of ["mas_unavailable", "binding_invalid", "store_unavailable", "not_configured"])
    assert.equal(unavailableReasonOf(Object.assign(new Error("matrix_503"), { reason })), reason);
  assert.equal(isUnavailableReason("internal"), true);
  assert.equal(isUnavailableReason("response_invalid"), true);
  assert.equal(isUnavailableReason("group_budget_unavailable"), false);
});

test("a route label comes from fixed route names and never from an ID, slug or hash", () => {
  assert.equal(resourceRoute("lease"), "lease");
  assert.equal(resourceRoute("wallet-history"), "wallet-history");
  assert.equal(resourceRoute({ kind: "agent", id: "17200000-0000-4000-8000-000000000002", action: "definition" }), "agent.definition");
  assert.equal(resourceRoute({ kind: "app-proxy", slug: "moon", action: "executor" }), "app-proxy.executor");
  assert.equal(resourceRoute({ kind: "agent", id: "x", action: "skill", sha256: "a".repeat(64) }), "agent.skill");
  for (const odd of [undefined, null, 3, "", "Has Space", "x\nlease", { kind: "Bad Kind" }, { action: "x" }, "a".repeat(80)])
    assert.equal(resourceRoute(odd), "unknown");
  assert.equal(controllerRoute(["lease"]), "controller/lease");
  assert.equal(controllerRoute(["executors", "17200000-0000-4000-8000-000000000002", "discovery", "store"]),
    "controller/executors/:id/discovery/store");
  assert.equal(controllerRoute(["executors", "SECRET_TOKEN_123", "session"]), "controller/executors/:x/session");
  assert.equal(controllerRoute(["a", "b", "c", "d", "e", "f", "g", "h"]).split("/").length, 7);
});

test("a lowercase segment a caller invents is not a route word; the controllers' own words are", () => {
  // Lowercase, hyphenated and short: it passed the old shape test and went into the log verbatim.
  assert.equal(controllerRoute(["executors", "bearer-abcdefghijklmnop", "session"]), "controller/executors/:x/session");
  assert.equal(controllerRoute(["acme-corp", "lease"]), "controller/:x/lease");
  assert.equal(controllerRoute(["company-project-readers", "work"]), "controller/company-project-readers/work");
  assert.equal(controllerRoute(["company-channel-rooms", "assignment"]), "controller/company-channel-rooms/assignment");
  for (const word of ["lease", "invocations", "session", "identity", "trust", "files", "agent", "devices", "occurrences", "cursors", "proactive"])
    assert.equal(controllerRoute(["executors", "17200000-0000-4000-8000-000000000002", word]), `controller/executors/:id/${word}`);
});

test("the structural line is one flat line whatever its fields hold", () => {
  assert.equal(formatMatrix503({ route: "lease", reason: "mas_unavailable", ms: 1234.4 }), "atum_matrix_503 route=lease reason=mas_unavailable ms=1234");
  assert.equal(formatMatrix503({ route: "controller/executors/:id/session", reason: "store_unavailable", ms: 0 }),
    "atum_matrix_503 route=controller/executors/:id/session reason=store_unavailable ms=0");
  const hostile = formatMatrix503({ route: "lease\nBearer abc", reason: "mas unavailable; token=abc", ms: Number.NaN });
  assert.equal(hostile, "atum_matrix_503 route=unknown reason=internal ms=0");
  assert.equal(formatMatrix503({ route: "x", reason: "internal", ms: -5 }), "atum_matrix_503 route=x reason=internal ms=0");
  assert.ok(!formatMatrix503({ route: "lease", reason: "internal", ms: 1 }).includes("\n"));
});

test("only the Mac's executor routes publish a reason in the body; the phone's routes do not", () => {
  for (const route of ["lease", "invocation", "executor", "agent-identity", "group-notice", "local-executor-capabilities"])
    assert.equal(publishesUnavailableReason(route), true);
  for (const route of ["me", "assistant", "agents", "wallet", "cloud-status", "pet-roaming"]) assert.equal(publishesUnavailableReason(route), false);
  assert.equal(publishesUnavailableReason({ kind: "agent", id: "x", action: "definition" }), false);
  assert.equal(publishesUnavailableReason(undefined), false);
});

test("a returned 503 leaves one line with its body's closed reason; other statuses leave none", async () => {
  const { lineFor503Response, reasonOfResponse } = await import("./matrix-503-log.ts");
  const reply = (body: unknown, status: number) => new Response(JSON.stringify(body), { status });
  const seen: Array<Record<string, unknown>> = [];
  const report = (_event: "atum_matrix_503", fields: Record<string, unknown>) => { seen.push(fields); };
  const named = reply({ error: "matrix_503", details: { reason: "mas_unavailable" } }, 503);
  assert.equal(await lineFor503Response(named, "controller/x", performance.now(), report), named);
  assert.deepEqual(await named.json(), { error: "matrix_503", details: { reason: "mas_unavailable" } }); // body still readable
  assert.equal(seen.length, 1);
  assert.equal(seen[0]!.route, "controller/x"); assert.equal(seen[0]!.reason, "mas_unavailable");
  await lineFor503Response(reply({ error: "matrix_503" }, 503), "controller/y", performance.now(), report);
  assert.equal(seen[1]!.reason, "internal");
  await lineFor503Response(new Response("not json", { status: 503 }), "controller/z", performance.now(), report);
  assert.equal(seen[2]!.reason, "internal");
  await lineFor503Response(reply({ error: "matrix_403" }, 403), "controller/w", performance.now(), report);
  await lineFor503Response(reply({ ok: true }, 200), "controller/w", performance.now(), report);
  assert.equal(seen.length, 3);
  assert.equal(await reasonOfResponse(reply({ details: { reason: "Bearer secret" } }, 503)), "internal");
  // A plain lowercase code outside the closed set is no reason either (it used to pass the shape test).
  for (const reason of ["unavailable", "capacity_unavailable", "acme_corp_private", 7, null])
    assert.equal(await reasonOfResponse(reply({ details: { reason } }, 503)), "internal");
  assert.equal(await reasonOfResponse(reply({ details: { reason: "not_configured" } }, 503)), "not_configured");
  await lineFor503Response(reply({ error: "matrix_503", details: { reason: "acme_corp_private" } }, 503), "controller/v", performance.now(), report);
  assert.equal(seen[3]!.reason, "internal");
  await lineFor503Response(named, "controller/x", performance.now(), () => { throw Error("diagnostics down"); }); // never throws
});

test("the controller's 503 body names only the closed vocabulary; the cloud contract's own reasons are untouched", async () => {
  const { cloudFailure } = await import("./matrix-cloud-domain.ts");
  const { CloudAuthorityError } = await import("./cloud-execution-authority.ts");
  const reasonOf = async (response: Response) => ((await response.json()) as { details?: { reason?: string } }).details?.reason;
  // The shared helpers' bare "unavailable" is the catch-all on the closed-reason routes...
  assert.equal(await reasonOf(cloudFailure(new CloudAuthorityError(503, "unavailable"), true)), "internal");
  assert.equal(await reasonOf(cloudFailure(new CloudAuthorityError(503, "store_unavailable"), true)), "store_unavailable");
  // ...and stays the owner routes' published reason, with their bare 503 unchanged for the phone.
  assert.equal(await reasonOf(cloudFailure(new CloudAuthorityError(503, "unavailable"))), "unavailable");
  assert.equal(await reasonOf(cloudFailure(new CloudAuthorityError(503))), undefined);
  assert.equal(cloudFailure(new CloudAuthorityError(503, "capacity_unavailable"), true).headers.get("Retry-After"), "5");
});

test("a 503 caused by MAS adds phase, kind and attempt; anything outside the closed shapes is dropped", () => {
  assert.equal(formatMatrix503({ route: "lease", reason: "mas_unavailable", ms: 2200, phase: "token", kind: "timeout", attempt: 2 }),
    "atum_matrix_503 route=lease reason=mas_unavailable ms=2200 phase=token kind=timeout attempt=2");
  assert.equal(formatMatrix503({ route: "me", reason: "mas_unavailable", ms: 5, phase: "admin", kind: "http_503", attempt: 1 }),
    "atum_matrix_503 route=me reason=mas_unavailable ms=5 phase=admin kind=http_503 attempt=1");
  for (const [phase, kind] of [["Bearer abc", "timeout"], ["token", "private detail"], ["token", "http_99"], ["", ""], ["introspect", 7]] as const)
    assert.equal(formatMatrix503({ route: "lease", reason: "mas_unavailable", ms: 1, phase, kind: kind as string, attempt: 2 }),
      "atum_matrix_503 route=lease reason=mas_unavailable ms=1");
  assert.equal(formatMatrix503({ route: "lease", reason: "mas_unavailable", ms: 1 }), "atum_matrix_503 route=lease reason=mas_unavailable ms=1");
});

test("only a mas_unavailable 503 carries a failure, and the retry line has the same closed shape", () => {
  const failure = { phase: "admin", kind: "timeout", attempt: 2 };
  assert.deepEqual(failureFields("mas_unavailable", failure), failure);
  for (const reason of ["store_unavailable", "binding_invalid", "not_configured", "internal"]) assert.deepEqual(failureFields(reason, failure), {});
  assert.deepEqual(failureFields("mas_unavailable", undefined), {});
  assert.equal(formatMasRetry({ phase: "token", kind: "timeout" }), "atum_mas_retry phase=token kind=timeout");
  assert.equal(formatMasRetry({ phase: "Bearer x", kind: "secret" }), "atum_mas_retry phase=unknown kind=unknown");
});
