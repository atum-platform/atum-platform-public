import assert from "node:assert/strict";
import test from "node:test";

import { selectWorkspacePresentationResource } from "./workspace-presentation.ts";

const first = {
  kind: "artifact" as const,
  resource_id: "report-1",
  type: "report",
  title: "First report",
  status: "ready" as const,
};
const second = {
  ...first,
  resource_id: "report-2",
  title: "Second report",
};

test("typed presentation intent selects the last exact requested resource", () => {
  assert.equal(selectWorkspacePresentationResource([
    { ...first, presentation: { intent: "open" } },
    { ...second, presentation: { intent: "open" } },
  ], false)?.resource_id, "report-2");
});

test("resources stay passive without typed intent or the Moon compatibility fallback", () => {
  assert.equal(selectWorkspacePresentationResource([first, second], false), null);
});

test("the explicit Moon compatibility fallback selects the last exact resource", () => {
  assert.equal(selectWorkspacePresentationResource([first, second], true)?.resource_id, "report-2");
});

test("typed intent wins over the Moon compatibility fallback", () => {
  assert.equal(selectWorkspacePresentationResource([
    { ...first, presentation: { intent: "open" } },
    second,
  ], true)?.resource_id, "report-1");
});
