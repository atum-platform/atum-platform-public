import assert from "node:assert/strict";
import { test } from "node:test";
import fixtures from "./__fixtures__/company-workspace-theme-v1.json" with { type: "json" };
import { themeInput, themePalette, themeRgb, themeSummary } from "./company-workspace-theme.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { matrixCompanyWorkspace } from "./matrix-company-workspace.ts";

const { set, reset, derived, neutral, off } = fixtures;
const id = derived.companyId;
const url = "https://api.example/api/matrix/v1/companies/" + id;
const actor = { issuer: "https://mas.example", subject: "owner", principal: "06580000-0000-4000-8000-000000000001" };
const seed = set.swatches[1]!;

// Independent WCAG check on the bytes clients paint, including the selected row.
function y(color: string) {
  assert.match(color, /^#[a-f0-9]{6}$/);
  const linear = (i: number) => {
    const c = parseInt(color.slice(i, i + 2), 16) / 255;
    return c < 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * linear(1) + 0.7152 * linear(3) + 0.0722 * linear(5);
}

function pair(a: string, b: string, ratio = 4.5) {
  const x = y(a), z = y(b);
  assert.ok((Math.max(x, z) + 0.05) / (Math.min(x, z) + 0.05) >= ratio, a + " / " + b);
}

function check(tokens: ReturnType<typeof themePalette>) {
  for (const key of ["light", "dark"] as const) {
    // Contract paints plus canonical atum-app desktop grounds (--atum-bg-high/bg/bg-low)
    // and text (--atum-ink/ink-soft/ink-muted).
    const [grounds, texts] = key === "light"
      ? [["#ffffff", "#f6f7f9", "#fbfbfc", "#f4f5f7", "#eef0f3"],
        ["#1b1d22", "#3b3f47", "#545963", "#5f646d"]]
      : [["#18191d", "#101114", "#1e2025", "#17181c", "#121316"],
        ["#f4f5f7", "#ecedf0", "#d9dbe0", "#adb4c0", "#9da2ab"]];
    const m = tokens[key];
    pair(m.onAccent, m.accent);
    for (const bg of [...grounds, m.accentSoft]) pair(m.accentText, bg);
    for (const bg of [m.sidebarWash, m.accentSoft]) for (const text of texts) pair(text, bg);
    for (const bg of grounds) pair(m.focusRing, bg, 3);
    pair(m.focusRing, m.accent, 3);
  }
}

test("all hues and lightness/chroma limits meet painted-pair contrast in both modes", () => {
  for (let h = 0; h <= 360; h++) {
    for (const l of [0, 0.15, 0.55, 0.93, 1]) {
      for (const c of [0.04, 0.18, 0.4]) check(themePalette({ l, c, h }));
    }
  }
  assert.deepEqual(themePalette(null), fixtures.neutralPalette);
  check(fixtures.neutralPalette);
});

test("closed set/reset inputs, finite swatches, and neutral fallbacks", () => {
  for (const patch of [
    { swatches: Array(5).fill(seed) }, { selection: -1 }, { selection: 2 }, { selection: 0.1 },
    { selection: 4, swatches: [] }, { action: "reset" }, { requestId: "" }, { requestId: "x".repeat(129) },
    { requestId: "https://example.org" }, { expectedAvatarRevision: -1 }, { expectedThemeRevision: 1.5 },
    { expectedThemeRevision: 2 ** 53 }, { theme_tokens: {} }, { theme_updated_by: actor.principal },
    { actor: actor.principal }, { style: "var(--css)" }, { url: "https://example.org" },
  ]) assert.equal(themeInput.safeParse({ ...set, ...patch }).success, false);
  for (const patch of [{ l: -0.1 }, { l: 1.1 }, { c: -0.1 }, { c: 0.41 }, { h: -1 }, { h: 361 },
    { l: NaN }, { c: Infinity }, { h: -Infinity }, { c: "0.05" }, { l: null }, { css: "url(x)" },
    { url: "https://example.org" }, { accent: "#112233" }, { h: "#000000" }]) {
    assert.equal(themeInput.safeParse({ ...set, swatches: [{ ...seed, ...patch }, seed] }).success, false);
  }
  for (const body of [reset, { ...set, expectedAvatarRevision: 0 }, { ...set, swatches: [] },
    ...[{ c: 0 }, { c: 0.039 }, { l: 0.14 }, { l: 0.94 }].map(patch =>
      ({ ...set, swatches: [seed, { ...seed, ...patch }] }))]) {
    assert.equal(themeRgb(themeInput.parse(body)), null);
  }
  assert.deepEqual(themePalette(seed), derived.theme.tokens);
  assert.deepEqual(themeRgb(themeInput.parse(set)),
    [17262,16777215,29108,14807551,37091,15989247,8833279,1579293,37862,1517622,28591,1317666]);
});

function workspace(rpc: Rpc, admin = true) {
  const no = () => false;
  return matrixCompanyWorkspace(rpc, true, false, undefined, undefined, undefined, undefined, {
    adminEnabled: () => admin, channelAdmissionSupported: no, companyConversationsSupported: no,
    channelAdmissionEnabled: no, companyConversationsEnabled: no, roomControllerReady: no,
    inviteLinkPepper: () => undefined, inviteLinkOrigin: () => "https://api.example",
  });
}
const command = { kind: "company", action: "workspace-theme", id } as const;
const put = (body: unknown) => new Request(url + "/theme", { method: "PUT",
  headers: { "content-type": "application/json" }, body: JSON.stringify(body) });

test("owner/admin PUT sends only verified actor, validated request and server RGB, and GET reads the same summary", async () => {
  for (const [body, result, subject] of [[set, derived, "owner"], [reset, off, "admin"]] as const) {
    const user = { ...actor, subject, principal: subject === "admin" ? actor.principal.replace(/1$/, "2") : actor.principal };
    const handle = workspace(async (name, args) => {
      const write = name === "company_workspace_theme_write";
      if (!write) assert.equal(name, "company_workspace_theme_read");
      assert.deepEqual(args, { p_actor: user.principal, p_company: id,
        ...(write ? { p_input: body, p_rgb: themeRgb(themeInput.parse(body)) } : {}) });
      return result;
    });
    for (const request of [put(body), new Request(url + "/theme")]) {
      const response = await handle(user, request, command);
      assert.equal(response.status, 200);
      assert.equal(response.headers.get("Cache-Control"), "no-store");
      assert.deepEqual(await response.json(), result);
    }
  }
});

test("denials, stale logo and competing theme return only safe errors", async () => {
  for (const subject of ["member", "outsider"]) {
    const response = await workspace(async () => { throw new MatrixAuthorityError(403); })(
      { ...actor, subject }, put(set), command);
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), fixtures["403"]);
  }
  for (const body of [{ ...set, expectedThemeRevision: 1 }, { ...set, expectedAvatarRevision: 2 }]) {
    const response = await workspace(async (_, args) => {
      assert.deepEqual(args.p_input, body);
      return fixtures["409"];
    })(actor, put(body), command);
    assert.equal(response.status, 409);
    assert.deepEqual(await response.json(), fixtures["409"]);
  }
  let calls = 0;
  const forbidden = async () => { calls++; return derived; };
  assert.equal((await workspace(forbidden, false)(actor, put(set), command)).status, 503);
  for (const body of [{ ...set, tokens: {} }, { ...reset, swatches: [] }, { ...set, actor: "me" }])
    assert.equal((await workspace(forbidden)(actor, put(body), command)).status, 400);
  assert.equal(calls, 0);
});

test("stale, cross-company and malformed success payloads fail closed", async () => {
  for (const result of [neutral, off, { ...derived, companyId: actor.principal },
    { ...derived, theme: { ...derived.theme, seed } }, { ...derived, theme: { ...derived.theme,
      tokens: { ...derived.theme.tokens, light: { ...derived.theme.tokens.light, accent: "url(x)" } } } }]) {
    assert.equal((await workspace(async () => result)(actor, put(set), command)).status, 503);
  }
  assert.equal(themeSummary.safeParse({ ...off.theme, tokens: derived.theme.tokens }).success, false);
});

test("legacy and 1.1 detail stay exact by default, opt-in adds only company.theme", async () => {
  const reviewId = "c1c00001-0000-4000-8000-000000000001";
  for (const v11 of [false, true]) {
    const company = { id: reviewId, displayName: "Atum Review Team", role: "admin", authorityGeneration: 1 };
    const snapshot = { schemaVersion: v11 ? 2 : 1, company, projects: [], members: v11 ? [{
      memberRef: "x".repeat(43), role: "admin", state: "active", self: true, handle: null, displayName: null,
    }] : [], ...(v11 ? { defaultChannelId: null } : {}) };
    for (const optIn of [false, true]) {
      const headers = new Headers();
      if (v11) headers.set("Atum-Company-Wire", "1.1");
      if (optIn) headers.set("Atum-Company-Theme", "1");
      const calls: string[] = [];
      const response = await workspace(async name => {
        calls.push(name);
        return name === "company_workspace_theme_read" ? { ...neutral, companyId: reviewId } : snapshot;
      })(actor, new Request(url.replace(id, reviewId), { headers }), { ...command, id: reviewId, action: "read" });
      assert.deepEqual(await response.json(), optIn ? { ...snapshot, company: { ...company, theme: neutral.theme } } : snapshot);
      assert.equal(calls.length, optIn ? 2 : 1);
    }
  }
});
