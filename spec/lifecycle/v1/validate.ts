import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";

const contractBytes = readFileSync(new URL("./lifecycle-contract.json", import.meta.url));
const expectedDigest = readFileSync(new URL("./PINNED-SHA256", import.meta.url), "utf8").trim();
if (createHash("sha256").update(contractBytes).digest("hex") !== expectedDigest) throw new Error("lifecycle contract pin mismatch");
const contract = JSON.parse(contractBytes.toString("utf8"));
const fixture = contract.fixture;
const payload = Buffer.from(fixture.payload_base64url, "base64url");
if (payload.toString("base64url") !== fixture.payload_base64url) throw new Error("noncanonical fixture base64url");
const publicKey = createPublicKey({
  key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(fixture.public_key_base64url, "base64url")]),
  format: "der",
  type: "spki",
});
const signingInput = Buffer.concat([Buffer.from(contract.signing.domain, "utf8"), payload]);
if (!verify(null, signingInput, publicKey, Buffer.from(fixture.signature_base64url, "base64url"))) {
  throw new Error("fixture signature failed");
}
const parsed = JSON.parse(payload.toString("utf8"));
if (parsed.profile !== contract.profile || parsed.event.event_id !== fixture.event_id) throw new Error("fixture binding failed");
if (!/^ps_[A-Za-z0-9_-]{43}$/u.test(parsed.event.data.pairwise_subject)) throw new Error("pairwise subject failed");
if (verify(null, Buffer.concat([Buffer.from("atum.agent-grant.v1\0"), payload]), publicKey, Buffer.from(fixture.signature_base64url, "base64url"))) {
  throw new Error("domain crossover accepted");
}
console.log("LIFECYCLE_V1_OK implementation=typescript vectors=4");
