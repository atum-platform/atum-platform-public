import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

import {
  assertHtmlFullRenderedLimits,
  collectBotApiMessageLinks,
  formatBotApiText,
  formattedBodyRequiresHtmlFull,
} from "./formatting";

interface ParseModeVector { mode: "HTML" | "Markdown" | "MarkdownV2"; input: string; body?: string; formatted_body?: string; error?: string }
const fixture = JSON.parse(readFileSync("../../packages/protocol/conformance/bot-api-v1.json", "utf8"));
const parseModeVectors = fixture.parse_mode_cases as ParseModeVector[];
const PARSE_ERROR = "Bad Request: can't parse entities";

const full = (input: string) => formatBotApiText(input, "HTML", { htmlFull: true });

describe("Bot API parse modes: html_full flag off is the frozen Telegram subset", () => {
  it.each(parseModeVectors)("is byte-identical with the flag off for $mode $input", (vector) => {
    for (const options of [undefined, {}, { htmlFull: false }]) {
      if (vector.error) expect(() => formatBotApiText(vector.input, vector.mode, options)).toThrow(vector.error);
      else {
        expect(formatBotApiText(vector.input, vector.mode, options))
          .toEqual({ body: vector.body, formattedBody: vector.formatted_body });
      }
    }
  });

  it.each(parseModeVectors)("keeps formatted output with the flag on for $mode $input", (vector) => {
    if (vector.error) {
      expect(() => formatBotApiText(vector.input, vector.mode, { htmlFull: true })).toThrow(vector.error);
      return;
    }
    const rendered = formatBotApiText(vector.input, vector.mode, { htmlFull: true });
    expect(rendered.formattedBody).toBe(vector.formatted_body);
    // html_full only adds link destinations to the plain body ("label (url)").
    const href = vector.mode === "HTML" ? /<a href="([^"]+)">/u.exec(vector.input)?.[1] : undefined;
    expect(rendered.body).toBe(href ? vector.body!.replace(/^(.*)$/su, `$1 (${href})`) : vector.body);
  });

  it.each([
    "<h1>T</h1>", "<p>x</p>", "a<br>b", "<hr>", "<ul><li>a</li></ul>", "<ol start=\"2\"><li>a</li></ol>",
    "<sup>1</sup>", "<sub>2</sub>", "<table><tr><td>a</td></tr></table>", "<details><summary>s</summary>b</details>",
    "<span data-mx-color=\"#ff0000\">r</span>", "<font color=\"#ff0000\">r</font>", "<code class=\"language-ts\">x</code>",
    "<span class=\"tg-spoiler\">s</span>", "<div>d</div>", "<a href=\"https://a.example\" target=\"_blank\">a</a>",
  ])("still rejects %s with the flag off", (input) => {
    expect(() => formatBotApiText(input, "HTML")).toThrow(PARSE_ERROR);
    expect(() => formatBotApiText(input, "HTML", { htmlFull: false })).toThrow(PARSE_ERROR);
  });

  it("never needs html_full for anything the frozen subset emits", () => {
    for (const vector of parseModeVectors) {
      if (!vector.error) expect(formattedBodyRequiresHtmlFull(vector.formatted_body)).toBe(false);
    }
    expect(formattedBodyRequiresHtmlFull(undefined)).toBe(false);
  });
});

describe("Bot API parse_mode HTML with html_full", () => {
  it("renders headings as their own lines", () => {
    expect(full("<h1>Title</h1>Body\n<h3>Sub</h3>more")).toEqual({
      body: "Title\nBody\nSub\nmore",
      formattedBody: "<h1>Title</h1>Body\n<h3>Sub</h3>more",
    });
  });

  it("renders paragraphs, line breaks and rules", () => {
    expect(full("<p>One</p><p>Two<br>lines</p><hr><p>End</p>")).toEqual({
      body: "One\nTwo\nlines\n---\nEnd",
      formattedBody: "<p>One</p><p>Two<br>lines</p><hr><p>End</p>",
    });
    expect(full("a<br/>b<br />c<hr/>")).toEqual({ body: "a\nb\nc\n---", formattedBody: "a<br>b<br>c<hr>" });
  });

  it("renders unordered and ordered lists (with start) as bullet / number lines", () => {
    expect(full("Steps:<ol start=\"3\">\n  <li>one</li>\n  <li>two</li>\n</ol>Done")).toEqual({
      body: "Steps:\n3. one\n4. two\nDone",
      formattedBody: "Steps:<ol start=\"3\"><li>one</li><li>two</li></ol>Done",
    });
    expect(full("<ul><li>a</li><li>b</li></ul>")).toEqual({
      body: "• a\n• b",
      formattedBody: "<ul><li>a</li><li>b</li></ul>",
    });
  });

  it("indents nested lists and keeps item paragraphs on the marker line", () => {
    expect(full("<ul><li>a<ol><li>x</li><li>y</li></ol></li><li><p>b</p></li></ul>")).toEqual({
      body: "• a\n  1. x\n  2. y\n• b",
      formattedBody: "<ul><li>a<ol><li>x</li><li>y</li></ol></li><li><p>b</p></li></ul>",
    });
  });

  it("renders tables as caption and pipe-separated rows", () => {
    expect(full(
      "<table><caption>Q1</caption><thead><tr><th>Name</th><th>Score</th></tr></thead>"
      + "<tbody>\n<tr><td>Ada</td><td>9</td></tr>\n<tr><td>Bo</td><td>7</td></tr>\n</tbody></table>",
    )).toEqual({
      body: "Q1\nName | Score\nAda | 9\nBo | 7",
      formattedBody: "<table><caption>Q1</caption><thead><tr><th>Name</th><th>Score</th></tr></thead>"
        + "<tbody><tr><td>Ada</td><td>9</td></tr><tr><td>Bo</td><td>7</td></tr></tbody></table>",
    });
  });

  it("renders nested tables inside list items", () => {
    expect(full("<ul><li>t<table><tr><td>1</td><td>2</td></tr></table></li></ul>").body).toBe("• t\n1 | 2");
  });

  it("renders details/summary, sup/sub and div", () => {
    expect(full("<details><summary>More</summary>Hidden text</details>")).toEqual({
      body: "More\nHidden text",
      formattedBody: "<details><summary>More</summary>Hidden text</details>",
    });
    expect(full("x<sup>2</sup> H<sub>2</sub>O <div>block</div>")).toEqual({
      body: "x2 H2O \nblock",
      formattedBody: "x<sup>2</sup> H<sub>2</sub>O <div>block</div>",
    });
  });

  it("validates and canonicalizes span colours, spoilers and deprecated font", () => {
    expect(full("<span data-mx-color=\"#FF0000\" data-mx-bg-color=\"#00ff00\">c</span>").formattedBody)
      .toBe("<span data-mx-color=\"#ff0000\" data-mx-bg-color=\"#00ff00\">c</span>");
    expect(full("<font color=\"#123abc\">f</font>")).toEqual({
      body: "f",
      formattedBody: "<span data-mx-color=\"#123abc\">f</span>",
    });
    expect(full("<span class=\"tg-spoiler\">s</span>").formattedBody).toBe("<span data-mx-spoiler>s</span>");
    expect(full("<span data-mx-spoiler>s</span>").formattedBody).toBe("<span data-mx-spoiler>s</span>");
    expect(full("<span data-mx-spoiler=\"plot &amp; ending\">s</span>").formattedBody)
      .toBe("<span data-mx-spoiler=\"plot &amp; ending\">s</span>");
  });

  it("admits only language-* classes on code and target on links", () => {
    expect(full("<pre><code class=\"language-python\">print(1)</code></pre>")).toEqual({
      body: "print(1)",
      formattedBody: "<pre><code class=\"language-python\">print(1)</code></pre>",
    });
    expect(full("<a href=\"https://a.example/x\" target=\"_blank\">a</a>").formattedBody)
      .toBe("<a href=\"https://a.example/x\" target=\"_blank\">a</a>");
  });

  it("keeps links inside headings, list items and table cells", () => {
    expect(full("<h2><a href=\"https://a.example\">A</a></h2><ul><li><a href=\"https://b.example\">B</a></li></ul>"
      + "<table><tr><td><a href=\"https://c.example\">C</a></td></tr></table>")).toEqual({
      body: "A (https://a.example)\n• B (https://b.example)\nC (https://c.example)",
      formattedBody: "<h2><a href=\"https://a.example\">A</a></h2><ul><li><a href=\"https://b.example\">B</a></li></ul>"
        + "<table><tr><td><a href=\"https://c.example\">C</a></td></tr></table>",
    });
  });

  it.each([
    ["unknown tag", "<marquee>x</marquee>"],
    ["img is not admitted", "<img src=\"mxc://example.org/abc\">"],
    ["script", "<script>x</script>"],
    ["event handler attribute", "<p onclick=\"x()\">x</p>"],
    ["attribute on attribute-less tag", "<p class=\"x\">x</p>"],
    ["named colour", "<span data-mx-color=\"red\">x</span>"],
    ["short hex colour", "<span data-mx-color=\"#fff\">x</span>"],
    ["css style", "<span style=\"color:red\">x</span>"],
    ["font colour twice", "<font color=\"#000000\" data-mx-color=\"#ffffff\">x</font>"],
    ["other span class", "<span class=\"big\">x</span>"],
    ["maths", "<div data-mx-maths=\"x\">x</div>"],
    ["non-numeric ol start", "<ol start=\"a\"><li>x</li></ol>"],
    ["non-language code class", "<code class=\"hljs\">x</code>"],
    ["link target", "<a href=\"https://a.example\" target=\"_new\">x</a>"],
    ["javascript link", "<a href=\"javascript:alert(1)\" target=\"_blank\">x</a>"],
    ["duplicate attribute", "<span data-mx-color=\"#000000\" data-mx-color=\"#000000\">x</span>"],
    ["unquoted value", "<ol start=3><li>x</li></ol>"],
    ["valueless attribute", "<ol start><li>x</li></ol>"],
    ["self-closing non-void", "<p/>"],
    ["closing void", "a</br>"],
    ["li outside a list", "<li>x</li>"],
    ["text directly in a list", "<ul>x<li>y</li></ul>"],
    ["td outside a row", "<table><td>x</td></table>"],
    ["inline tag directly in a row", "<table><tr><b>x</b></tr></table>"],
    ["summary outside details", "<summary>x</summary>"],
    ["unclosed", "<p>x"],
    ["mismatched", "<ul><li>x</ul></li>"],
    ["blockquote attribute", "<blockquote expandable>x</blockquote>"],
    ["telegram custom emoji", "<tg-emoji emoji-id=\"1\">x</tg-emoji>"],
  ])("rejects %s with can't parse entities", (_name, input) => {
    expect(() => full(input)).toThrow(PARSE_ERROR);
  });

  it("enforces Matrix's 100-level nesting limit", () => {
    expect(() => full(`${"<b>".repeat(100)}x${"</b>".repeat(100)}`)).not.toThrow();
    expect(() => full(`${"<b>".repeat(101)}x${"</b>".repeat(101)}`)).toThrow(PARSE_ERROR);
  });

  it("flags formatted bodies that need html_full", () => {
    for (const input of ["<p>x</p>", "a<br>b", "<ol start=\"2\"><li>x</li></ol>", "<code class=\"language-ts\">x</code>",
      "<a href=\"https://a.example\" target=\"_blank\">a</a>", "<span data-mx-color=\"#000000\">x</span>"]) {
      expect(formattedBodyRequiresHtmlFull(full(input).formattedBody)).toBe(true);
    }
    for (const input of ["<b>x</b>", "<tg-spoiler>s</tg-spoiler>", "<span class=\"tg-spoiler\">x</span>", "<a href=\"https://a.example\">a</a>", "<pre><code>c</code></pre>"]) {
      expect(formattedBodyRequiresHtmlFull(full(input).formattedBody)).toBe(false);
    }
  });
});

describe("collectBotApiMessageLinks", () => {
  it("finds bare URLs in plain text, trimming trailing punctuation", () => {
    expect(collectBotApiMessageLinks({ body: "See https://a.example/x, and (https://b.example/y). http://c.example!" }))
      .toEqual(["https://a.example/x", "https://b.example/y", "http://c.example"]);
    expect(collectBotApiMessageLinks({ body: "no links here" })).toEqual([]);
    expect(collectBotApiMessageLinks({ body: "https://en.example/wiki/A_(b)" })).toEqual(["https://en.example/wiki/A_(b)"]);
  });

  it("orders inline links and bare URLs as read, skipping code and link labels", () => {
    const rendered = formatBotApiText(
      "x https://bare.example/1 <a href=\"https://link.example/2\">https://label.example/no</a> "
      + "<code>https://code.example/no</code> <pre>https://pre.example/no</pre> <b>https://bold.example/3</b>",
      "HTML",
    );
    expect(collectBotApiMessageLinks(rendered)).toEqual([
      "https://bare.example/1",
      "https://link.example/2",
      "https://bold.example/3",
    ]);
  });

  it("reads Markdown links and html_full structures", () => {
    expect(collectBotApiMessageLinks(formatBotApiText("Read [docs](https://docs.example/a?x=1)", "Markdown")))
      .toEqual(["https://docs.example/a?x=1"]);
    expect(collectBotApiMessageLinks(full("<ul><li>https://one.example</li><li><a href=\"https://two.example\">2</a></li></ul>")))
      .toEqual(["https://one.example", "https://two.example"]);
  });
});

describe("html_full R2 fixes", () => {
  it("decodes href entities once in html_full and keeps the frozen raw behaviour off", () => {
    const input = "<a href=\"https://docs.example/a?lang=en&amp;view=full\">Docs</a>";
    const on = full(input);
    expect(on.formattedBody).toBe("<a href=\"https://docs.example/a?lang=en&amp;view=full\">Docs</a>");
    expect(collectBotApiMessageLinks(on)).toEqual(["https://docs.example/a?lang=en&view=full"]);
    expect(new URL(collectBotApiMessageLinks(on)[0]!).searchParams.get("view")).toBe("full");
    expect(full("<a href=\"https://docs.example/?a=1&amp;b=2\" target=\"_blank\">x</a>").formattedBody)
      .toBe("<a href=\"https://docs.example/?a=1&amp;b=2\" target=\"_blank\">x</a>");
    // Flag off: the frozen path validates and re-escapes the raw value, unchanged.
    expect(formatBotApiText(input, "HTML").formattedBody)
      .toBe("<a href=\"https://docs.example/a?lang=en&amp;amp;view=full\">Docs</a>");
  });

  it("keeps link destinations in the plain body as label (url)", () => {
    expect(full("Read <a href=\"https://docs.example/a\">Docs</a> now").body).toBe("Read Docs (https://docs.example/a) now");
    expect(full("<a href=\"https://docs.example/a\">https://docs.example/a</a>").body).toBe("https://docs.example/a");
    expect(full("<a href=\"https://docs.example/a\"></a>").body).toBe("https://docs.example/a");
    expect(full("<ul><li><a href=\"mailto:a@b.example\">Mail</a></li></ul>").body).toBe("• Mail (mailto:a@b.example)");
    expect(formatBotApiText("Read <a href=\"https://docs.example/a\">Docs</a>", "HTML").body).toBe("Read Docs");
  });

  it.each(["constructor", "__proto__", "toString", "hasOwnProperty", "valueOf"])(
    "rejects the inherited key <%s> with can't parse entities",
    (name) => {
      expect(() => full(`<${name}>x</${name}>`)).toThrow(PARSE_ERROR);
      expect(() => full(`<ul><${name}>x</${name}></ul>`)).toThrow(PARSE_ERROR);
      // Inside a parent the inherited key used to reach `.has` on a function (TypeError, a 500).
      expect(() => full(`<p><${name}>x</${name}></p>`)).toThrow(PARSE_ERROR);
      expect(() => full(`<details><${name}>x</${name}></details>`)).toThrow(PARSE_ERROR);
      expect(() => full(`x</${name}>`)).toThrow(PARSE_ERROR);
    },
  );

  it("refuses final bodies past the Telegram and publisher limits", () => {
    expect(() => assertHtmlFullRenderedLimits({ body: "x".repeat(4096), formattedBody: "y".repeat(16_384) }, "message")).not.toThrow();
    expect(() => assertHtmlFullRenderedLimits({ body: "x".repeat(4097) }, "message")).toThrow("Bad Request: message is too long");
    expect(() => assertHtmlFullRenderedLimits({ body: "x", formattedBody: "y".repeat(16_385) }, "message"))
      .toThrow("Bad Request: message is too long");
    expect(() => assertHtmlFullRenderedLimits({ body: "x".repeat(1025) }, "caption")).toThrow("Bad Request: caption is too long");
  });
});

describe("html_full R3 fixes", () => {
  it("decodes each entity exactly once in html_full, leaving the frozen path unchanged", () => {
    const link = full("<a href=\"https://docs.example/?a=1&#38;amp;b=2\">x</a>");
    expect(link.formattedBody).toBe("<a href=\"https://docs.example/?a=1&amp;amp;b=2\">x</a>");
    expect(link.body).toBe("x (https://docs.example/?a=1&amp;b=2)");
    expect(collectBotApiMessageLinks(link)).toEqual(["https://docs.example/?a=1&amp;b=2"]);
    expect(full("a &#38;amp; b &#x26;lt; c").body).toBe("a &amp; b &lt; c");
    expect(full("<span data-mx-spoiler=\"x &#38;amp; y\">s</span>").formattedBody)
      .toBe("<span data-mx-spoiler=\"x &amp;amp; y\">s</span>");
    // Frozen path: chained decoding, byte-identical to v1.1.
    expect(formatBotApiText("a &#38;amp; b", "HTML")).toEqual({ body: "a & b", formattedBody: "a &amp; b" });
  });

  it.each([
    ["lone high surrogate (hex)", "x &#xD800; y"],
    ["lone low surrogate (decimal)", "x &#57343; y"],
    ["past U+10FFFF", "x &#x110000; y"],
    ["surrogate in href", "<a href=\"https://docs.example/&#xD800;\">x</a>"],
    ["surrogate in spoiler reason", "<span data-mx-spoiler=\"&#xDC00;\">x</span>"],
  ])("refuses %s with can't parse entities", (_name, input) => {
    expect(() => full(input)).toThrow(PARSE_ERROR);
  });

  it("still decodes valid astral references", () => {
    expect(full("&#x1F600; &#128512;").body).toBe("\u{1F600} \u{1F600}");
  });

  it("refuses an empty or blank projected body with Telegram's wording", () => {
    expect(() => assertHtmlFullRenderedLimits(full("<br>"), "message")).toThrow("Bad Request: message text is empty");
    expect(() => assertHtmlFullRenderedLimits(full("<p> </p>"), "message")).toThrow("Bad Request: message text is empty");
    expect(() => assertHtmlFullRenderedLimits(full("<br><br>"), "caption")).toThrow("Bad Request: caption is empty");
    expect(() => assertHtmlFullRenderedLimits(full("<hr>"), "message")).not.toThrow();
  });
});
