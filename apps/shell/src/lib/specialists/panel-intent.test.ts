import assert from "node:assert/strict";
import test from "node:test";
import { requestsMoonArtifactPanel } from "./panel-intent.ts";

test("detects explicit English and Vietnamese panel requests", () => {
  assert.equal(requestsMoonArtifactPanel("Open my chart in the panel"), true);
  assert.equal(requestsMoonArtifactPanel("Mở lá số của mình đi Moon"), true);
  assert.equal(requestsMoonArtifactPanel("Cho xem bản đọc nhé"), true);
});

test("does not focus the panel for passive mentions or negated requests", () => {
  assert.equal(requestsMoonArtifactPanel("Tell me what my chart means"), false);
  assert.equal(requestsMoonArtifactPanel("Don't open the chart"), false);
  assert.equal(requestsMoonArtifactPanel("Chưa cần mở lá số"), false);
  assert.equal(requestsMoonArtifactPanel("Không cần mở lá số đâu"), false);
  assert.equal(requestsMoonArtifactPanel("Không cần Moon mở lá số đâu"), false);
});
