import { execFileSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, writeFileSync, unlinkSync, rmdirSync } from "node:fs";
import { join } from "node:path";

// Linux cannot reopen a Node child-process socket as /dev/stdin. Use a
// private, short-lived file for the disposable key on both platforms.
export function localTls() {
  const key = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey.export({
    format: "pem",
    type: "pkcs8",
  });
  const dir = mkdtempSync(join(import.meta.dirname, "tls-"));
  const file = join(dir, "private.pem");
  try {
    writeFileSync(file, key, { flag: "wx", mode: 0o600 });
    const cert = execFileSync("openssl", [
      "req",
      "-new",
      "-x509",
      "-days",
      "1",
      "-key",
      file,
      "-subj",
      "/CN=127.0.0.1",
      "-addext",
      "subjectAltName=IP:127.0.0.1",
    ]);
    return { key, cert };
  } finally {
    unlinkSync(file);
    rmdirSync(dir);
  }
}
