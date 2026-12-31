import { readFileSync } from "node:fs";
import { get } from "node:https";
import { ISSUER } from "./config.js";

const { issuer = ISSUER } = JSON.parse(readFileSync(process.env.ATUM_ID_CONFIG_FILE!, "utf8"));
const url = new URL(issuer);
const caPath = process.env.ATUM_ID_TLS_CA_FILE || process.env.ATUM_ID_TLS_CERT_FILE;
const port = Number(process.env.ATUM_ID_PORT || url.port || 8443);

const req = get(
  {
    hostname: "127.0.0.1",
    port,
    path: "/healthz",
    headers: { host: url.host },
    servername: url.hostname === "127.0.0.1" ? "" : url.hostname,
    ca: readFileSync(caPath!),
    allowPartialTrustChain: true,
    timeout: 4000,
  },
  (res) => {
    let body = "";
    res.setEncoding("utf8");
    res.on("data", (chunk) => {
      if (body.length < 4096) body += chunk;
    });
    res.on("end", () => {
      try {
        const parsed = JSON.parse(body) as { ok?: unknown; enabled?: unknown };
        process.exitCode =
          res.statusCode === 200 && parsed.ok === true && typeof parsed.enabled === "boolean" ? 0 : 1;
      } catch {
        process.exitCode = 1;
      }
    });
  },
);

req.on("timeout", () => {
  req.destroy();
  process.exitCode = 1;
});

req.on("error", () => {
  process.exitCode = 1;
});
