import { readFileSync } from "node:fs";
import { get } from "node:https";
import { ISSUER } from "./config.js";

const { issuer = ISSUER } = JSON.parse(readFileSync(process.env.ATUM_ID_CONFIG_FILE!, "utf8"));
const url = new URL(issuer);
get(
  {
    hostname: "127.0.0.1",
    port: process.env.ATUM_ID_PORT ?? (url.port || 8443),
    path: "/healthz",
    headers: { host: url.host },
    servername: url.hostname === "127.0.0.1" ? "" : url.hostname,
    ca: readFileSync(process.env.ATUM_ID_TLS_CERT_FILE!),
    allowPartialTrustChain: true,
  },
  (res) => {
    res.resume();
    process.exitCode = res.statusCode === 200 ? 0 : 1;
  },
).on("error", () => {
  process.exitCode = 1;
});
