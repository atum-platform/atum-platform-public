import assert from "node:assert/strict";
import { createServer } from "node:http";
import test from "node:test";

import { companyFileForwarder } from "../src/company-file-forwarder.ts";

// Captured on 35980b408's forwarder, at the fetch boundary (before transport-added headers).
test("B0-11: legacy and v2 upstream requests match the four frozen captures", async t => {
  const origin = "http://127.0.0.1:21891";
  const file = "71000000-0000-4000-8000-00000000f002";
  const legacy = "Bearer " + "A".repeat(43);
  const session = "Bearer 71000000-0000-4000-8000-0000000005e5";
  const grant = "Bearer 71000000-0000-4000-8000-0000000006a1";
  const path = "/atum/company-files/";
  const captures: unknown[] = [];
  const server = createServer(companyFileForwarder(origin, async (input, init) => {
    captures.push([init!.method, String(input), [...new Headers(init!.headers)],
      init!.body ? Buffer.from(await new Response(init!.body).arrayBuffer()).toString("hex") : null]);
    return new Response(null);
  }));
  t.after(() => server.close());
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  const url = "http://127.0.0.1:" + (server.address() as { port: number }).port + path;
  for (const prefix of ["", "v2/"]) {
    const upload = await fetch(url + prefix + file, { method: "PUT", body: Buffer.from([255, 0, 1]),
      headers: { authorization: prefix ? session : legacy, "content-type": "application/octet-stream", "x-extra": "drop" } });
    assert.equal(upload.status, 200);
    const download = await fetch(url + prefix + file + "/revisions/1", {
      headers: { authorization: prefix ? grant : legacy, range: "bytes=1-2" } });
    assert.equal(download.status, 200);
  }
  const bytes = [["content-length", "3"], ["content-type", "application/octet-stream"]];
  const base = origin + path;
  assert.deepEqual(captures, [
    ["PUT", base + file, [["authorization", legacy], ...bytes], "ff0001"],
    ["GET", base + file + "/revisions/1", [["authorization", legacy]], null],
    ["PUT", base + "v2/" + file, [["authorization", session], ...bytes], "ff0001"],
    ["GET", base + "v2/" + file + "/revisions/1", [["authorization", grant]], null],
  ]);
});
