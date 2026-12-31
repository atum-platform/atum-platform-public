import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { describe, it } from "node:test";
import { hostedCopy, type ConsentView, type CopyBundle } from "../dist/index.js";
import { ATUM_ID_COPY, ATUM_ID_ERROR_CODES } from "../dist/copy/index.js";
import { atumIdViews, renderConsentPage, renderErrorPage } from "../dist/views/index.js";

const base = {
  action: "/interaction/x/decision", switchAction: "/interaction/x/switch", csrf: "csrf-value",
  account_label: "TEST_ONLY_handle", app_label: "Moon",
};
const boxes = (html: string) => [...html.matchAll(/<input type="checkbox"[^>]*>/g)].map(([tag]) => tag);
const names = (html: string) => boxes(html).map(tag => /name="([^"]+)"/.exec(tag)![1]);
const HIDDEN = '<input type="hidden" name="app_connection_version" value="1">';
const v2 = (copy: CopyBundle) => ({ ...copy, versions: { ...copy.versions, app_connection: 2 } });
const both = ["account_terms_version", "app_connection_version"], one = ["app_connection_version"];

for (const locale of ["vi", "en"] as const) {
  const copy = hostedCopy[locale];
  const header = copy.full.consent.header;
  const fill = (text: string) => text.replaceAll("{appName}", "Moon");
  // The bare bundle takes the reduced renderer. Both must make the same decision.
  const { full: _full, legal: _legal, ...bare } = copy;

  describe("Hosted consent view · " + locale, () => {
    const cases: [string, Pick<ConsentView, "needs_ack" | "link_state" | "connection_confirmed">, 1 | 2, string[], string | undefined][] = [
      ["returning linked", { needs_ack: false, link_state: "linked", connection_confirmed: true }, 1, [], header.subtitleReturning],
      ["linked without evidence of consent", { needs_ack: false, link_state: "linked" }, 1, one, undefined],
      ["first link", { needs_ack: true, link_state: "never_linked" }, 1, both, undefined],
      ["first link, terms on record", { needs_ack: false, link_state: "never_linked" }, 1, one, undefined],
      ["reconnect", { needs_ack: false, link_state: "unlinked" }, 1, one, header.subtitleReconnect],
      ["linked without current terms", { needs_ack: true, link_state: "linked" }, 1, both, undefined],
      ["linked, newer connection notice", { needs_ack: false, link_state: "linked", connection_confirmed: true }, 2, one, header.subtitleUpdatedConsent],
      ["unknown state", { needs_ack: false }, 1, one, undefined],
    ];
    for (const [label, state, version, expected, subtitle] of cases) {
      it(label + " shows " + expected.length + " unticked choices", () => {
        for (const bundle of [copy, bare] as CopyBundle[]) {
          const html = atumIdViews.consent({ ...base, ...state }, version === 2 ? v2(bundle) : bundle);
          assert.deepEqual(names(html), expected);
          for (const box of boxes(html)) {
            assert.match(box, / required>$/);
            assert.doesNotMatch(box, /checked/);
          }
          assert.equal(html.includes(HIDDEN), expected.length === 0);
          if (version === 2) assert.match(boxes(html).at(-1)!, /value="2"/);
          assert.match(html, /name="decision" value="deny" formnovalidate/);
          assert.doesNotMatch(html, /<script|\son\w+=|\sstyle=/i);
          assert.doesNotMatch(html, /\{(?:appName|code|handle|atumController|appController|copyVersion)\}/);
        }
        const html = atumIdViews.consent({ ...base, ...state }, version === 2 ? v2(copy) : copy);
        for (const text of Object.values(header).slice(1))
          assert.equal(html.includes(fill(text)), text === subtitle, text);
      });
    }

    it("keeps the one-click card free of legal cards and offers Cancel", () => {
      const html = renderConsentPage({ ...base, needs_ack: false, link_state: "linked", connection_confirmed: true }, copy);
      assert.doesNotMatch(html, /class="card"|class="facts|COUNSEL_PLACEHOLDER/);
      assert.ok(html.includes("<bdi>TEST_ONLY_handle</bdi>"));
      assert.ok(html.includes(">" + fill(copy.full.consent.actions.continue) + "</button>"));
      assert.ok(html.includes(">" + copy.full.consent.actions.cancel + "</button>"));
      assert.ok(html.includes(`name="copy_digest" value="${copy.digest}"`));
      const footer = /<footer>([\s\S]*?)<\/footer>/.exec(html)?.[1] ?? "";
      const legal = copy.legal!;
      for (const text of [legal.atumController, legal.appController, ...Object.values(legal.urls).map(url => `href="${url}"`)])
        assert.ok(footer.includes(text), text);
    });

    it("renders one clean card without 'not shared' bullets and places entities in the muted footer", () => {
      const html = renderConsentPage({ ...base, needs_ack: true, link_state: "never_linked" }, copy);
      const main = /<main>([\s\S]*?)<\/main>/.exec(html)?.[1] ?? "";
      const footer = /<footer>([\s\S]*?)<\/footer>/.exec(html)?.[1] ?? "";
      const folded = [...footer.matchAll(/<details class="more">[\s\S]*?<\/details>/g)].map(([tag]) => tag).join("");
      const openFooter = footer.replace(/<details class="more">[\s\S]*?<\/details>/g, "");
      const { accountTerms, appConnection, receiptNotice } = copy.full.consent;
      const legal = copy.legal!;

      assert.doesNotMatch(html, /class="card"|class="facts|COUNSEL_PLACEHOLDER/);
      assert.equal(html.includes(appConnection.whatIsSharedHeading), false);
      assert.equal(html.includes(appConnection.whatIsNotSharedHeading), false);
      for (const item of appConnection.whatIsNotSharedBullets)
        assert.equal(html.includes(fill(item)), false, item);

      for (const text of [accountTerms.checkboxLabel, appConnection.checkboxLabel, appConnection.whatIsSharedBullets[0]])
        assert.ok(main.includes(fill(text)), text);
      assert.equal(main.includes(legal.atumController), false);
      assert.equal(main.includes(legal.appController), false);

      for (const text of [legal.atumController, legal.appController, ...Object.values(legal.urls).map(url => `href="${url}"`)])
        assert.ok(openFooter.includes(text), text);
      for (const text of [accountTerms.separationNote, accountTerms.preSignupNotice, appConnection.declineConsequence,
        receiptNotice.recordSummary, receiptNotice.withdrawalHint])
        assert.ok(folded.includes(fill(text)), text);
      assert.doesNotMatch(html, /<details[^>]*\sopen/);
    });

    it("matches the copy digest that SQL accepts", () => {
      const sql = readFileSync(new URL("../../../supabase/migrations/0682_atum_id_provider.sql", import.meta.url), "utf8");
      assert.equal(new RegExp("copy_" + locale + " text not null default '([a-f0-9]{64})'").exec(sql)?.[1], copy.digest);
    });

    it("renders every typed error page cleanly with zero unresolved tokens or inline script", () => {
      for (const code of ATUM_ID_ERROR_CODES) {
        const html = renderErrorPage(code, locale, {
          copy: ATUM_ID_COPY,
          appName: "Moon",
          returnUrl: "https://moon.example/",
          retryUrl: "https://moon.example/login",
          switchAccount: { action: "/interaction/x/switch", csrf: "csrf-value" },
          languagePath: "/error",
        });
        assert.doesNotMatch(html, /\{(?:appName|code|handle|atumController|appController|copyVersion)\}/, code);
        assert.doesNotMatch(html, /<script|\son\w+=|\sstyle=/i, code);
        assert.ok(html.includes(code), code);
      }
    });
  });
}
