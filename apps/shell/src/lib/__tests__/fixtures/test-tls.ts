// Test-only identity. Never package a reusable TLS key in the source snapshot.
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

function ephemeralIdentity() {
  const dir = mkdtempSync(join(tmpdir(), "atum-test-tls-"));
  try {
    const keyPath = join(dir, "key.pem");
    const cert = execFileSync("openssl", [
      "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
      "-subj", "/CN=moon.example", "-addext", "subjectAltName=DNS:moon.example",
      "-keyout", keyPath,
    ], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    return { key: readFileSync(keyPath, "utf8"), cert };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

export const { key, cert } = ephemeralIdentity();
