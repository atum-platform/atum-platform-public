import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:net";

const host = "127.0.0.1";
const port = await new Promise((resolve, reject) => {
  const probe = createServer();
  probe.once("error", reject);
  probe.listen(0, host, () => {
    const address = probe.address();
    if (!address || typeof address === "string") {
      probe.close();
      reject(new Error("production_header_probe_port_unavailable"));
      return;
    }
    probe.close((error) => error ? reject(error) : resolve(address.port));
  });
});

const server = spawn("pnpm", ["exec", "next", "start", "-H", host, "-p", String(port)], {
  cwd: new URL("..", import.meta.url),
  env: { ...process.env, NEXT_DIST_DIR: ".next", NODE_ENV: "production" },
  stdio: ["ignore", "pipe", "pipe"],
});
let diagnostics = "";
server.stdout.on("data", (chunk) => { diagnostics += chunk.toString(); });
server.stderr.on("data", (chunk) => { diagnostics += chunk.toString(); });

try {
  const deadline = Date.now() + 30_000;
  let response;
  while (Date.now() < deadline) {
    if (server.exitCode !== null) throw new Error(`production server exited early\n${diagnostics}`);
    try {
      response = await fetch(`http://${host}:${port}/link/claim`, { redirect: "manual" });
      break;
    } catch {
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
  }
  assert.ok(response, `production server did not become ready\n${diagnostics}`);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "private, no-store");
  assert.equal(response.headers.get("referrer-policy"), "no-referrer");
  assert.equal(response.headers.get("content-security-policy"), "frame-ancestors 'none'");
  assert.equal(response.headers.get("x-frame-options"), "DENY");
  console.log("production claim headers: ok");
} finally {
  server.kill("SIGTERM");
  await Promise.race([
    new Promise((resolve) => server.once("exit", resolve)),
    new Promise((resolve) => setTimeout(resolve, 5_000)),
  ]);
  if (server.exitCode === null) server.kill("SIGKILL");
}
