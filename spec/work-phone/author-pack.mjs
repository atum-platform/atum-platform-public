#!/usr/bin/env node
// Author or --check the frozen spec/work-phone/v1 (atum.work-phone/1) contract pack.
// Pure Node standard library; verifies every committed software test-key signature and digest.
import assert from "node:assert/strict";
import { createHash, createPublicKey, verify } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";

const target = new URL("v1/", import.meta.url);
const readText = (url) => readFileSync(url, "utf8");
const jsonBuf = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");
const sha256Hex = (input) => createHash("sha256").update(input, typeof input === "string" ? "utf8" : undefined).digest("hex");
const sha256B64u = (input) => createHash("sha256").update(input, typeof input === "string" ? "utf8" : undefined).digest("base64url");

function sortedJson(value) {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map(sortedJson).join(",")}]`;
  const keys = Object.keys(value).filter((k) => value[k] !== undefined).sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${sortedJson(value[k])}`).join(",")}}`;
}

function signedBytes(domain, payload) {
  return Buffer.from(`atum.work-phone.v1\0${domain}\0${sortedJson(payload)}`, "utf8");
}

function verifyP256Spki(spkiB64u, domain, payload, sigB64u) {
  const pub = createPublicKey({ key: Buffer.from(spkiB64u, "base64url"), format: "der", type: "spki" });
  return verify("sha256", signedBytes(domain, payload), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(sigB64u, "base64url"));
}

function verifyEd25519Pem(pem, data, sigB64u) {
  const pub = createPublicKey(pem);
  return verify(null, data, pub, Buffer.from(sigB64u, "base64url"));
}

function tamperSig(sigB64u) {
  const bytes = Buffer.from(sigB64u, "base64url");
  bytes[0] ^= 0x01;
  return bytes.toString("base64url");
}

function canonicalEvidence(e) {
  const pairs = [
    ["v", "1"],
    ["request", JSON.stringify(e.request)],
    ["provider", JSON.stringify(e.provider)],
    ["form", JSON.stringify(e.form)],
    ["line", e.line === null ? "null" : JSON.stringify(e.line)],
    ["argv", e.argv === null ? "null" : `[${e.argv.map((a) => JSON.stringify(a)).join(",")}]`],
    ["cwd", e.cwd === null ? "null" : JSON.stringify(e.cwd)],
    ["timeoutMs", e.timeoutMs === null ? "null" : String(e.timeoutMs)],
    ["background", e.background === null ? "null" : String(e.background)],
    ["reason", e.reason === null ? "null" : JSON.stringify(e.reason)],
  ];
  return `{${pairs.map(([k, v]) => `"${k}":${v}`).join(",")}}`;
}

function pairingCode(phoneIdSpkiB64u, phoneApprSpkiB64u, macIdSpkiB64u, deviceServiceId, enrollmentEpoch) {
  const prefix = Buffer.from("atum.work-phone.v1\0PairingCode\0", "utf8");
  const uuidBytes = Buffer.from(deviceServiceId.replace(/-/g, ""), "hex");
  const epochBytes = Buffer.alloc(4);
  epochBytes.writeUInt32BE(enrollmentEpoch, 0);
  const preimage = Buffer.concat([
    prefix,
    Buffer.from(phoneIdSpkiB64u, "base64url"),
    Buffer.from(phoneApprSpkiB64u, "base64url"),
    Buffer.from(macIdSpkiB64u, "base64url"),
    uuidBytes,
    epochBytes,
  ]);
  const digest = createHash("sha256").update(preimage).digest();
  const uint32Be = digest.readUInt32BE(0);
  return {
    code: String(uint32Be % 1_000_000).padStart(6, "0"),
    digestHex: digest.toString("hex"),
    uint32Be,
  };
}

// ---------------------------------------------------------------------------
// Committed software test-only public keys & precomputed real signatures
// ---------------------------------------------------------------------------

const TEST_KEYS = {
  phoneIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEdJATs1NYc29EwRgZEA_qD2Z4c0XdNeoqDIn_WVOk_DCctLan4HKgMjNff6QNvdPM7Yzgs1S5m1itznHwPF4yJA",
    kid: "scLgfb2QRcs5x75BckAor8ZFx5T4nq7gpmuY5zF3Btc",
  },
  phoneApproval: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEPZp5koan_0K5l48vcTHOP-0pi31uBft3BNCiDOOp9hXpXsos-m7rD4A1hMEaGtJMqNtABRb-qOKVdmkGBboFdA",
    kid: "ulJn8g_puOKXQhxeTwbhGKExvEDeTjpaZJOcduo6On8",
  },
  phonePrevApproval: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEjRAtQjXjV8Y99_fShAOigWwciLf87aeIHqXNC1DY-Rs2rD-xj3z6yigAhep2gVT-n3vLQmnpTLt_XNmhRS8oEg",
    kid: "ccJ0Utfu9Pns1HbAIuMRia_BT7ACC2agc3adILcsWdE",
  },
  macIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEmDzlXuK-SLcU7ObTYaZJT5gGwYXwmGPwQsHZYp3sL14j-lhIia_BwYynY0e_5GS_I8joWZK2_51YpM1t4Zhllg",
    kid: "WolJFaiaotBh6t31dP7ZzOdD08H7ZfMHAbztRvOaAIc",
  },
  envEd25519: {
    spkiB64u: "MCowBQYDK2VwAyEAXxX475IFLp4urzUhoqxoPhIdJ5pqAdwxupcABZfPCfE",
    pem: "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAXxX475IFLp4urzUhoqxoPhIdJ5pqAdwxupcABZfPCfE=\n-----END PUBLIC KEY-----",
    kid: "PeBGmD1aP_QTAfDAPOEObvdoGQxOh9DgwltX7epmuR4",
  },
  assertionEd25519: {
    spkiB64u: "MCowBQYDK2VwAyEAmwisxEwg7X00bnBlMXE_DiuZe-IWIzPOphFLQ8jX0Cw",
    pem: "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAmwisxEwg7X00bnBlMXE/DiuZe+IWIzPOphFLQ8jX0Cw=\n-----END PUBLIC KEY-----",
    jwk: {
      kty: "OKP",
      crv: "Ed25519",
      x: "mwisxEwg7X00bnBlMXE_DiuZe-IWIzPOphFLQ8jX0Cw",
      kid: "nC1_C2mLE4kKGK03OxTBx0cNdLUJtkctNLhx-IIa7R0",
      alg: "EdDSA",
      use: "sig",
    },
    kid: "nC1_C2mLE4kKGK03OxTBx0cNdLUJtkctNLhx-IIa7R0",
  },
};

for (const [name, key] of Object.entries(TEST_KEYS)) {
  assert.equal(sha256B64u(Buffer.from(key.spkiB64u, "base64url")), key.kid, `kid mismatch for ${name}`);
}

const SIGS = {
  registerIdentity: "ObkHwh-sqO0lFTZWgngW3fRXKu5BHSfua644QJPjMuCCxQLG0JjTr-QPXE41bXD_avTVpvAL-MiGSAA28d4psQ",
  registerApproval: "YJvJZuMgLtFkOIGg1OoyCTBlEhlb7HOU5n5RTaPzszlifFK5y9ws6AHv8UMfBray_8nkz1BI3DDVxO0N6n7-9w",
  registerRotIdentity: "igzQfu488_8EcpGkxL6tVb5QZla3yIjV8b7Yf1ysAokspG9PjgfJofYdHGbnV_4LYCBSZECEdPhiedLOihNMqg",
  registerRotApproval: "BOfT4b2LDpPydw2OVfkOgsABT5U_HwPkkJLFlw0h2W1F1X0RgEUfvRc4_kofr6B4sgZKfKwcgxNFQJhsjbBMdw",
  registerRotPrevApproval: "xSrxo6GXh_16vKDL5YVl-PkTsgovIFFYUTy27d3a4uLXyvbk5zW_3-d-d46EUmRYKtgx48dJ8TPOjv9eeSKOzQ",
  mint: "NPNbW51jdrb3JiLN3iMpT3ed_J28vCLPx0na1gL_57A2aHOlQdd8lCVY_OX7HsLnwGyK_Stdy6DdJ_1qZ7SRQQ",
  hostStatement: "NPbz5vrNf4DP6Ot0yZ5iqZs3ENKb4pRi1iifVdwsgXpp6P7KSpzCo8d4MoD7ciygf2JnBmgWRHy36EosgM2RRg",
  hostStatementEnvSig: "-ldESOZvVOjYW2xJRjqwjZOrWeGCyIErQzKPpMqkxOozWq_ZCW-ZNUm_BQhnucvyuPWSpCXlSKs43kfNNY0DDw",
  projectAttestation: "yMYBdpgjxEnBzhzPAcPKHmBUg-jSLoQtQJf3Cj2qAu-gEgE3m_Sf3701eko_EJh6zTqxtOj_SNywLjQhe7_NIg",
  reply: "K5WLFWG9_v-S9Sbn9Jy_xPx4Oq9FNGlL69Y4Yfw6UVXKeMMsNoHQFrbZgHxIc2m9kQDH-LMf38AY2_dzlIwJ8A",
  answer: "WdXnUreFmK8YGtccPA1W_0ZyL67c7wMM4fLDHCC-UxUDGdThSm9BkCESPmidrqTqu0I14tQ-jOH6HhbBu3pt7w",
  decisionAllow: "ZtkAUsUW58NRUyETaautwjVww4_XguynsYzL-oBsX9kBfUMP20zFps2AeZwtXNMTGwT1rxxgu3Y_euHHETBEPg",
  decisionDenyEvidence: "mKc2jc6vufCeAbBzVo-ll9X10YzTHu1AxvMdWqp4aWQAmo_Upjw9PVXid8hM9ti4xKEl_vtXOLLNj3FMuuR62Q",
  decisionDenyNull: "vUTjV4NvAqDkrPxVy2h9vrhwro-Q_2JGUvp3baLXdf4POISa8wH1yhgx5QerJmvTiWSmseDBimzEj7NXj94iVg",
  decisionDenyCancelled: "oQL_Xpmk3AshfmKy8xLoRB1ayj3px2wD53f35F0QhxZvcSuiA2CJJN31jXRRoX767vnHaFPAloSubTscEyjrcA",
};

const JWTS = {
  read: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0td29yay1waG9uZStqd3QiLCJraWQiOiJuQzFfQzJtTEU0a0tHSzAzT3hUQngwY05kTFVKdGtjdE5MaHgtSUlhN1IwIn0.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLXdvcmstcGhvbmU6MTExMTExMTEtMTExMS00MTExLTgxMTEtMTExMTExMTExMTExIiwic3ViIjoiMjIyMjIyMjItMjIyMi00MjIyLTgyMjItMjIyMjIyMjIyMjIyIiwiaWF0IjoxNzk3MTQwMDAwLCJleHAiOjE3OTcxNDAwNjAsImp0aSI6IjY2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2MSIsInNwYWNlIjoicGVyc29uYWwiLCJwdXJwb3NlIjoicmVhZCIsIm1hYyI6eyJpZCI6IjExMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImVwb2NoIjozLCJyb3V0ZSI6N30sImVudiI6IjMzMzMzMzMzLTMzMzMtNDMzMy04MzMzLTMzMzMzMzMzMzMzMyIsInBob25lIjp7ImlkIjoiNDQ0NDQ0NDQtNDQ0NC00NDQ0LTg0NDQtNDQ0NDQ0NDQ0NDQ0IiwiZXBvY2giOjF9LCJjbmYiOnsiamt0Ijoic2NMZ2ZiMlFSY3M1eDc1QmNrQW9yOFpGeDVUNG5xN2dwbXVZNXpGM0J0YyJ9LCJncmFudF9nZW4iOjQsImNsc19nZW4iOjEyfQ.5XLWG4NwhMXvXBZDNGsv9lAz-KTypl1pJlwuKcrbNjheQ1xvF6Nss4Jv88g0bpq8iE4LVN8HgLdtQMxXXngbCA",
  reply: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0td29yay1waG9uZStqd3QiLCJraWQiOiJuQzFfQzJtTEU0a0tHSzAzT3hUQngwY05kTFVKdGtjdE5MaHgtSUlhN1IwIn0.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLXdvcmstcGhvbmU6MTExMTExMTEtMTExMS00MTExLTgxMTEtMTExMTExMTExMTExIiwic3ViIjoiMjIyMjIyMjItMjIyMi00MjIyLTgyMjItMjIyMjIyMjIyMjIyIiwiaWF0IjoxNzk3MTQwMDAwLCJleHAiOjE3OTcxNDAwNjAsImp0aSI6IjY2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2MiIsInNwYWNlIjoicGVyc29uYWwiLCJwdXJwb3NlIjoicmVwbHkiLCJtYWMiOnsiaWQiOiIxMTExMTExMS0xMTExLTQxMTEtODExMS0xMTExMTExMTExMTEiLCJlcG9jaCI6Mywicm91dGUiOjd9LCJlbnYiOiIzMzMzMzMzMy0zMzMzLTQzMzMtODMzMy0zMzMzMzMzMzMzMzMiLCJwaG9uZSI6eyJpZCI6IjQ0NDQ0NDQ0LTQ0NDQtNDQ0NC04NDQ0LTQ0NDQ0NDQ0NDQ0NCIsImVwb2NoIjoxfSwiY25mIjp7ImprdCI6InNjTGdmYjJRUmNzNXg3NUJja0FvcjhaRng1VDRucTdncG11WTV6RjNCdGMifSwiZ3JhbnRfZ2VuIjo0LCJjbHNfZ2VuIjoxMn0.rckah-FYx6mrjTBAILhmdhLtrULW_FyFEOgHXei-sflpylih1NlfT5sEayMdGhZA0kGT1yqmwTOd769g1KtxCw",
  decide: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0td29yay1waG9uZStqd3QiLCJraWQiOiJuQzFfQzJtTEU0a0tHSzAzT3hUQngwY05kTFVKdGtjdE5MaHgtSUlhN1IwIn0.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLXdvcmstcGhvbmU6MTExMTExMTEtMTExMS00MTExLTgxMTEtMTExMTExMTExMTExIiwic3ViIjoiMjIyMjIyMjItMjIyMi00MjIyLTgyMjItMjIyMjIyMjIyMjIyIiwiaWF0IjoxNzk3MTQwMDAwLCJleHAiOjE3OTcxNDAwNjAsImp0aSI6IjY2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2MyIsInNwYWNlIjoicGVyc29uYWwiLCJwdXJwb3NlIjoiZGVjaWRlIiwibWFjIjp7ImlkIjoiMTExMTExMTEtMTExMS00MTExLTgxMTEtMTExMTExMTExMTExIiwiZXBvY2giOjMsInJvdXRlIjo3fSwiZW52IjoiMzMzMzMzMzMtMzMzMy00MzMzLTgzMzMtMzMzMzMzMzMzMzMzIiwicGhvbmUiOnsiaWQiOiI0NDQ0NDQ0NC00NDQ0LTQ0NDQtODQ0NC00NDQ0NDQ0NDQ0NDQiLCJlcG9jaCI6MX0sImNuZiI6eyJqa3QiOiJzY0xnZmIyUVJjczV4NzVCY2tBb3I4WkZ4NVQ0bnE3Z3BtdVk1ekYzQnRjIn0sImdyYW50X2dlbiI6NCwiY2xzX2dlbiI6MTJ9._6vlWokLL2GDyOFaluHYoaQDMJ1l0UoAyg6sT27a_rzKjWixMbVPWfrBuY-V7uC0rJ52uaTiysToDZNO4onSAw",
};

// ---------------------------------------------------------------------------
// Canonical fixture IDs & sample data
// ---------------------------------------------------------------------------

const MAC_ID = "11111111-1111-4111-8111-111111111111";
const MAC_ID_B = "11111111-1111-4111-8111-111111111112";
const MAC_ID_C = "11111111-1111-4111-8111-111111111113";
const OWNER = "22222222-2222-4222-8222-222222222222";
const ENV_ID = "33333333-3333-4333-8333-333333333333";
const PHONE_ID = "44444444-4444-4444-8444-444444444444";
const MSG_ID = "55555555-5555-4555-8555-555555555555";
const PROCESS_EPOCH = "77777777-7777-4777-8777-777777777777";
const JTI_READ = "66666666-6666-4666-8666-666666666661";
const JTI_REPLY = "66666666-6666-4666-8666-666666666662";
const JTI_DECIDE = "66666666-6666-4666-8666-666666666663";
const CHALLENGE_B64 = Buffer.from("0123456789abcdef0123456789abcdef", "utf8").toString("base64url");
const WORKSPACE_DIGEST = sha256Hex("workspace:/Users/owner/Projects/personal-app");
const CHAIN_DIGEST = sha256Hex("chain:thr_personal_01:v1");
const LIST_DIGEST = sha256Hex("list:personalScope:v1");

const VIEW_LIST = {
  processEpoch: PROCESS_EPOCH,
  settingsGen: 5,
  scopeGen: 9,
  chainDigest: LIST_DIGEST,
  rev: 14,
};
const VIEW_THREAD = {
  processEpoch: PROCESS_EPOCH,
  settingsGen: 5,
  scopeGen: 9,
  chainDigest: CHAIN_DIGEST,
  rev: 14,
};
const encodeView = (v) => `v1:${v.processEpoch}:${v.settingsGen}:${v.scopeGen}:${v.rev}:${v.chainDigest}`;
const VIEW_LIST_TOKEN = encodeView(VIEW_LIST);
const VIEW_THREAD_TOKEN = encodeView(VIEW_THREAD);

const makeCursorToken = (payloadObj) => {
  const b64 = Buffer.from(sortedJson(payloadObj), "utf8").toString("base64url");
  const mac = sha256B64u(`door-test-hmac:${b64}`);
  return `${b64}.${mac}`;
};

const CURSOR_LIST_PAYLOAD = {
  kind: "list",
  contract: "atum.work-phone/1",
  mac: MAC_ID,
  phone: PHONE_ID,
  grantGen: 4,
  view: VIEW_LIST,
  group: "needs_you",
  offset: 30,
};
const CURSOR_HISTORY_PAYLOAD = {
  kind: "history",
  contract: "atum.work-phone/1",
  mac: MAC_ID,
  phone: PHONE_ID,
  grantGen: 4,
  view: VIEW_THREAD,
  thread: "thr_personal_01",
  beforeSeq: 40,
};
const CURSOR_EVENTS_PAYLOAD = {
  kind: "events",
  contract: "atum.work-phone/1",
  mac: MAC_ID,
  phone: PHONE_ID,
  grantGen: 4,
  view: VIEW_THREAD,
  thread: "thr_personal_01",
  afterSeq: 64,
};
const CURSOR_LIST_TOKEN = makeCursorToken(CURSOR_LIST_PAYLOAD);
const CURSOR_HISTORY_TOKEN = makeCursorToken(CURSOR_HISTORY_PAYLOAD);
const CURSOR_EVENTS_TOKEN = makeCursorToken(CURSOR_EVENTS_PAYLOAD);

// Approval evidence sample
const EVIDENCE_OBJ_1 = {
  v: 1,
  request: "req_cmd_01",
  provider: "codex",
  form: "line",
  line: "git status --short",
  argv: null,
  cwd: "/Users/owner/Projects/personal-app",
  timeoutMs: null,
  background: null,
  reason: "Check working tree before running tests",
};
const EVIDENCE_CANON_1 = canonicalEvidence(EVIDENCE_OBJ_1);
const EVIDENCE_WIRE_1 = {
  canonicalB64: Buffer.from(EVIDENCE_CANON_1, "utf8").toString("base64url"),
  sha256: sha256Hex(EVIDENCE_CANON_1),
};

// Signed payloads
const REGISTER_BODY = {
  phoneId: PHONE_ID,
  displayName: "Minh iPhone 16 Pro",
  identityKey: TEST_KEYS.phoneIdentity.spkiB64u,
  approvalKey: TEST_KEYS.phoneApproval.spkiB64u,
  epoch: 1,
  issuedAt: 1797140000000,
};
const REGISTER_ROTATION_BODY = {
  ...REGISTER_BODY,
  epoch: 2,
  issuedAt: 1797140060000,
  previousApprovalKid: TEST_KEYS.phonePrevApproval.kid,
};
const MINT_REQUEST = {
  deviceServiceId: MAC_ID,
  purpose: "read",
  iat: 1797140000,
  nonce: "bm9uY2VfcmQ3X3Rlc3RfMDAx",
  sig: SIGS.mint,
};
const HOST_STATEMENT = {
  deviceServiceId: MAC_ID,
  enrollmentEpoch: 3,
  routeEpoch: 7,
  owner: OWNER,
  environmentId: ENV_ID,
  environmentKeyPem: TEST_KEYS.envEd25519.pem,
  endpoint: "https://mac-a.work-tunnel.atum.test",
  doorContract: "atum.work-phone/1",
  managed: false,
  grants: [
    { phoneId: PHONE_ID, phoneEpoch: 1, purpose: "read", generation: 4 },
    { phoneId: PHONE_ID, phoneEpoch: 1, purpose: "reply", generation: 4 },
    { phoneId: PHONE_ID, phoneEpoch: 1, purpose: "decide", generation: 4 },
  ],
  classGen: 12,
  issuedAt: 1797140000000,
  expiresAt: 1797140900000,
};
const PROJECT_ATTESTATION = {
  deviceServiceId: MAC_ID,
  enrollmentEpoch: 3,
  owner: OWNER,
  environmentId: ENV_ID,
  projectId: "proj_personal_01",
  workspaceDigest: WORKSPACE_DIGEST,
  managed: false,
  attestation: "owner_personal",
  attestedAt: 1797140000000,
};
const REPLY_TEXT = "Please run the unit tests after applying the patch.";
const REPLY_ENVELOPE = {
  owner: OWNER,
  mac: { id: MAC_ID, epoch: 3, route: 7 },
  env: ENV_ID,
  phone: { id: PHONE_ID, epoch: 1 },
  thread: "thr_personal_01",
  messageId: MSG_ID,
  textSha256: sha256Hex(REPLY_TEXT),
  iat: 1797140010,
};
const ANSWERS_OBJ = {
  q_targets: { selected: [1, 0] },
  q_notes: { custom: "Use staging config" },
  q_optional: { skipped: true },
};
const ANSWER_ENVELOPE = {
  owner: OWNER,
  mac: { id: MAC_ID, epoch: 3, route: 7 },
  env: ENV_ID,
  phone: { id: PHONE_ID, epoch: 1 },
  thread: "thr_personal_01",
  request: "req_q_01",
  answersSha256: sha256Hex(JSON.stringify(ANSWERS_OBJ)),
  iat: 1797140020,
};
const DECISION_ALLOW_ENVELOPE = {
  owner: OWNER,
  mac: { id: MAC_ID, epoch: 3, route: 7 },
  env: ENV_ID,
  phone: { id: PHONE_ID, epoch: 1 },
  thread: "thr_personal_01",
  request: "req_cmd_01",
  challenge: CHALLENGE_B64,
  evidenceSha256: EVIDENCE_WIRE_1.sha256,
  decision: "allow_once",
  cause: "user",
  iat: 1797140030,
  exp: 1797140150,
};
const DECISION_DENY_EVIDENCE_ENVELOPE = { ...DECISION_ALLOW_ENVELOPE, decision: "deny" };
const DECISION_DENY_NULL_ENVELOPE = {
  ...DECISION_ALLOW_ENVELOPE,
  request: "req_file_02",
  evidenceSha256: null,
  decision: "deny",
};
const DECISION_DENY_CANCELLED_ENVELOPE = {
  ...DECISION_ALLOW_ENVELOPE,
  decision: "deny",
  cause: "prompt_cancelled",
};

// Cryptographically verify every single committed signature & JWT before writing!
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "RegisterPhone", REGISTER_BODY, SIGS.registerIdentity), true, "registerIdentity");
assert.equal(verifyP256Spki(TEST_KEYS.phoneApproval.spkiB64u, "RegisterPhone", REGISTER_BODY, SIGS.registerApproval), true, "registerApproval");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "RegisterPhone", REGISTER_ROTATION_BODY, SIGS.registerRotIdentity), true, "registerRotIdentity");
assert.equal(verifyP256Spki(TEST_KEYS.phoneApproval.spkiB64u, "RegisterPhone", REGISTER_ROTATION_BODY, SIGS.registerRotApproval), true, "registerRotApproval");
assert.equal(verifyP256Spki(TEST_KEYS.phonePrevApproval.spkiB64u, "RegisterPhone", REGISTER_ROTATION_BODY, SIGS.registerRotPrevApproval), true, "registerRotPrevApproval");
assert.equal(
  verifyP256Spki(
    TEST_KEYS.phoneIdentity.spkiB64u,
    "MintRequest",
    { deviceServiceId: MAC_ID, iat: 1797140000, nonce: MINT_REQUEST.nonce, phoneId: PHONE_ID, purpose: "read" },
    SIGS.mint,
  ),
  true,
  "mint",
);
assert.equal(verifyP256Spki(TEST_KEYS.macIdentity.spkiB64u, "HostStatement", HOST_STATEMENT, SIGS.hostStatement), true, "hostStatement");
assert.equal(
  verifyEd25519Pem(
    TEST_KEYS.envEd25519.pem,
    createHash("sha256").update(signedBytes("HostStatement", HOST_STATEMENT)).digest(),
    SIGS.hostStatementEnvSig,
  ),
  true,
  "hostStatementEnvSig",
);
assert.equal(verifyP256Spki(TEST_KEYS.macIdentity.spkiB64u, "ProjectAttestation", PROJECT_ATTESTATION, SIGS.projectAttestation), true, "projectAttestation");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Reply", REPLY_ENVELOPE, SIGS.reply), true, "reply");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Answer", ANSWER_ENVELOPE, SIGS.answer), true, "answer");
assert.equal(verifyP256Spki(TEST_KEYS.phoneApproval.spkiB64u, "Decision", DECISION_ALLOW_ENVELOPE, SIGS.decisionAllow), true, "decisionAllow");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Decision", DECISION_DENY_EVIDENCE_ENVELOPE, SIGS.decisionDenyEvidence), true, "decisionDenyEvidence");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Decision", DECISION_DENY_NULL_ENVELOPE, SIGS.decisionDenyNull), true, "decisionDenyNull");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Decision", DECISION_DENY_CANCELLED_ENVELOPE, SIGS.decisionDenyCancelled), true, "decisionDenyCancelled");

for (const [purpose, jwt] of Object.entries(JWTS)) {
  const [h, p, s] = jwt.split(".");
  assert.equal(verifyEd25519Pem(TEST_KEYS.assertionEd25519.pem, Buffer.from(`${h}.${p}`, "utf8"), s), true, `jwt ${purpose}`);
}

// ---------------------------------------------------------------------------
// Schema helpers for contract_pack.mjs / contract_pack.py (no ., \d, \w, \s)
// ---------------------------------------------------------------------------

const ref = (name) => ({ ref: name });
const lit = (value) => ({ const: value });
const obj = (required, optional = {}, extra = {}) => ({ type: "object", required, optional, additional: false, ...extra });
const arr = (items, min = 0, max = 1000, extra = {}) => ({ type: "array", items, min, max, ...extra });
const anyOf = (...variants) => ({ anyOf: variants });
const nullable = (schema) => anyOf(schema, { type: "null" });

const SAFE_MAX = 9007199254740991;
const INT0 = { type: "integer", min: 0, max: SAFE_MAX };
const INT1 = { type: "integer", min: 1, max: SAFE_MAX };

const types = {
  uuid: { type: "string", min: 36, max: 36, pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
  sha256: { type: "string", min: 64, max: 64, pattern: "[0-9a-f]{64}" },
  base64url: { type: "string", min: 1, max: 8192, pattern: "[A-Za-z0-9_-]+" },
  key_id: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  p256_sig: { type: "string", min: 86, max: 86, pattern: "[A-Za-z0-9_-]{86}" },
  rfc3339: { type: "string", min: 20, max: 27, pattern: "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?Z" },
  https_origin: { type: "string", min: 10, max: 270, pattern: "https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?" },
  opaque_id: { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9:._-]{1,256}" },
  view_token: { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9._:-]{1,256}" },
  cursor_token: { type: "string", min: 52, max: 2092, pattern: "[A-Za-z0-9_-]{8,2048}\\.[A-Za-z0-9_-]{43}" },
  jwt_compact: { type: "string", min: 32, max: 13314, pattern: "[A-Za-z0-9_-]{10,4096}\\.[A-Za-z0-9_-]{10,8192}\\.[A-Za-z0-9_-]{10,1024}" },
  display_name: { type: "string", min: 1, max: 64, pattern: "[^\\u0000-\\u001f\\u007f-\\u009f]{1,64}" },
  pairing_code: { type: "string", min: 6, max: 6, pattern: "[0-9]{6}" },
  purpose: { enum: ["read", "reply", "decide"] },
  thread_group: { enum: ["needs_you", "running", "recent"] },
  row_state: { enum: ["needs_you", "running", "failed", "idle"] },
  work_kind: { enum: ["command", "file_change", "file_read", "search", "tool", "plan", "subagent", "other"] },
  work_status: { enum: ["running", "done", "failed"] },
  request_kind: { enum: ["approval", "question"] },
  request_status: { enum: ["pending", "resolved", "expired", "cancelled"] },
  decision: { enum: ["allow_once", "deny"] },
  item_decision: { enum: ["allow_once", "deny", "other"] },
  decision_cause: { enum: ["user", "prompt_cancelled"] },
  resolver: { enum: ["this_phone", "elsewhere"] },
  delivery_state: { enum: ["pending", "delivered", "failed", "unknown"] },
  platform_refusal_code: {
    enum: [
      "capability_off", "contract_unsupported", "phone_unknown", "phone_revoked",
      "bad_signature", "host_unknown", "host_revoked", "host_restricted",
      "host_unavailable", "not_paired", "rate_limited", "unavailable",
    ],
  },
  door_simple_refusal_code: {
    enum: [
      "not_available", "cursor_stale", "view_changed", "visibility_unavailable",
      "grant_revoked", "purpose_denied", "bad_signature", "invalid_answer",
      "answer_unsupported", "challenge_expired", "evidence_changed", "evidence_required",
      "idempotency_conflict", "body_too_large", "contract_unsupported", "unavailable",
    ],
  },
  view_revision: obj({
    processEpoch: ref("uuid"),
    settingsGen: INT0,
    scopeGen: INT0,
    chainDigest: ref("sha256"),
    rev: INT0,
  }),
  mac_ref: obj({ id: ref("uuid"), epoch: INT1, route: INT1 }),
  phone_ref: obj({ id: ref("uuid"), epoch: INT1 }),
  evidence_wire: obj({ canonicalB64: ref("base64url"), sha256: ref("sha256") }),
  question_option: obj({
    index: INT0,
    label: { type: "string", min: 1, max: 512 },
    description: { type: "string", min: 0, max: 1024 },
  }),
  question: obj({
    id: ref("opaque_id"),
    header: { type: "string", min: 0, max: 256 },
    prompt: { type: "string", min: 1, max: 4096 },
    multiSelect: { type: "boolean" },
    required: { type: "boolean" },
    allowCustom: { type: "boolean" },
    options: arr(ref("question_option"), 0, 32),
  }),
  remote_actions: obj({
    allow: { type: "boolean" },
    deny: { type: "boolean" },
    answer: { type: "boolean" },
    reason: nullable({ enum: ["review_on_mac", "not_granted"] }),
  }),
  row_diff: obj({ files: INT0, additions: INT0, deletions: INT0 }),
  row_pending: obj({ id: ref("opaque_id"), kind: ref("request_kind"), createdAt: ref("rfc3339") }),
  row: anyOf(
    obj({
      id: ref("opaque_id"),
      title: { type: "string", min: 0, max: 512 },
      project: { type: "string", min: 1, max: 256 },
      branch: nullable({ type: "string", min: 1, max: 256 }),
      state: lit("needs_you"),
      steps: INT0,
      elapsedMs: INT0,
      updatedAt: ref("rfc3339"),
      diff: nullable(ref("row_diff")),
      pending: ref("row_pending"),
      pendingCount: INT1,
    }),
    obj({
      id: ref("opaque_id"),
      title: { type: "string", min: 0, max: 512 },
      project: { type: "string", min: 1, max: 256 },
      branch: nullable({ type: "string", min: 1, max: 256 }),
      state: { enum: ["running", "failed", "idle"] },
      steps: INT0,
      elapsedMs: INT0,
      updatedAt: ref("rfc3339"),
      diff: nullable(ref("row_diff")),
      pending: { type: "null" },
      pendingCount: lit(0),
    }),
  ),
  item_message: obj({
    id: ref("opaque_id"),
    at: ref("rfc3339"),
    type: lit("message"),
    role: { enum: ["owner", "assistant"] },
    text: { type: "string", min: 0, max: 65536 },
  }),
  item_work: obj({
    id: ref("opaque_id"),
    at: ref("rfc3339"),
    type: lit("work"),
    kind: ref("work_kind"),
    status: ref("work_status"),
  }),
  item_request: anyOf(
    // 1. Pending approval with proven evidence & Allow+Deny granted
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("approval"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      evidence: ref("evidence_wire"),
      questions: { type: "null" },
      remote: obj({ allow: lit(true), deny: lit(true), answer: lit(false), reason: { type: "null" } }),
    }),
    // 2. Pending approval without proven evidence (Deny-only; review_on_mac)
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("approval"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      evidence: { type: "null" },
      questions: { type: "null" },
      remote: obj({ allow: lit(false), deny: lit(true), answer: lit(false), reason: lit("review_on_mac") }),
    }),
    // 3. Pending approval without decide grant (not_granted)
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("approval"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      evidence: nullable(ref("evidence_wire")),
      questions: { type: "null" },
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: lit("not_granted") }),
    }),
    // 4. Settled approval (resolved / expired / cancelled)
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("approval"),
      status: { enum: ["resolved", "expired", "cancelled"] },
      decision: nullable(ref("item_decision")),
      resolver: nullable(ref("resolver")),
      delivery: nullable(ref("delivery_state")),
      evidence: nullable(ref("evidence_wire")),
      questions: { type: "null" },
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: { type: "null" } }),
    }),
    // 5. Pending answerable question (reason must be null)
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("question"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      evidence: { type: "null" },
      questions: arr(ref("question"), 1, 16),
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(true), reason: { type: "null" } }),
    }),
    // 6. Pending non-answerable question (review_on_mac or not_granted)
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("question"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      evidence: { type: "null" },
      questions: arr(ref("question"), 1, 16),
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: { enum: ["review_on_mac", "not_granted"] } }),
    }),
    // 7. Settled question (resolved / expired / cancelled)
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("question"),
      status: { enum: ["resolved", "expired", "cancelled"] },
      decision: nullable(ref("item_decision")),
      resolver: nullable(ref("resolver")),
      delivery: nullable(ref("delivery_state")),
      evidence: { type: "null" },
      questions: arr(ref("question"), 1, 16),
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: { type: "null" } }),
    }),
  ),
  item: anyOf(ref("item_message"), ref("item_work"), ref("item_request")),
  event: anyOf(
    obj({ seq: INT1, item: ref("item") }),
    obj({ seq: INT1, row: ref("row") }),
  ),
  answer_value: anyOf(
    obj({ selected: arr(INT0, 1, 32, { unique: true }) }),
    obj({ custom: { type: "string", min: 1, max: 16384 } }),
    obj({ skipped: lit(true) }),
  ),
  accepted_pruned_unknown: obj({
    outcome: lit("unknown"),
    committed: lit(true),
    reason: lit("events_pruned"),
  }),
  door_already_resolved: obj({
    error: lit("already_resolved"),
    decision: ref("item_decision"),
    resolver: ref("resolver"),
  }),
  door_error: anyOf(
    ref("door_already_resolved"),
    obj({ error: ref("door_simple_refusal_code") }),
  ),
  host_entry: anyOf(
    obj({
      deviceServiceId: ref("uuid"),
      displayName: ref("display_name"),
      enrollmentEpoch: INT1,
      identityKey: ref("base64url"),
      liveness: obj({ state: { enum: ["online", "sleeping", "offline"] }, lastSeenAt: nullable(ref("rfc3339")) }),
      work: { enum: ["ready", "not_set_up", "needs_update"] },
      access: lit("ready"),
      purposes: anyOf(
        arr(lit("read"), 1, 1, { unique: true }),
        arr({ enum: ["read", "reply"] }, 2, 2, { unique: true }),
        arr({ enum: ["read", "decide"] }, 2, 2, { unique: true }),
        arr(ref("purpose"), 3, 3, { unique: true }),
      ),
    }),
    obj({
      deviceServiceId: ref("uuid"),
      displayName: ref("display_name"),
      enrollmentEpoch: INT1,
      identityKey: ref("base64url"),
      liveness: obj({ state: { enum: ["online", "sleeping", "offline"] }, lastSeenAt: nullable(ref("rfc3339")) }),
      work: { enum: ["ready", "not_set_up", "needs_update"] },
      access: { enum: ["needs_setup_on_mac", "restricted", "unavailable"] },
      purposes: arr(ref("purpose"), 0, 0),
    }),
  ),
  decision_envelope: anyOf(
    obj({
      owner: ref("uuid"),
      mac: ref("mac_ref"),
      env: ref("uuid"),
      phone: ref("phone_ref"),
      thread: ref("opaque_id"),
      request: ref("opaque_id"),
      challenge: ref("key_id"),
      evidenceSha256: ref("sha256"),
      decision: lit("allow_once"),
      cause: nullable(lit("user")),
      iat: INT0,
      exp: INT0,
    }),
    obj({
      owner: ref("uuid"),
      mac: ref("mac_ref"),
      env: ref("uuid"),
      phone: ref("phone_ref"),
      thread: ref("opaque_id"),
      request: ref("opaque_id"),
      challenge: ref("key_id"),
      evidenceSha256: nullable(ref("sha256")),
      decision: lit("deny"),
      cause: nullable(ref("decision_cause")),
      iat: INT0,
      exp: INT0,
    }),
  ),
};

const directions = {
  phone_to_platform: {
    from: "iphone",
    to: "platform",
    forbidden_fields: ["owner", "owner_principal", "principal", "company_work", "state", "revoke_seq"],
  },
  platform_to_phone: {
    from: "platform",
    to: "iphone",
    forbidden_fields: ["company_work", "private_key", "secret"],
  },
  phone_to_door_query: {
    from: "iphone",
    to: "mac_door",
    forbidden_fields: ["ifView", "unchanged", "mode", "model", "runtimeMode", "attachments", "outputSchema"],
  },
  phone_to_door_mutation: {
    from: "iphone",
    to: "mac_door",
    forbidden_fields: ["ifView", "unchanged", "mode", "model", "runtimeMode", "attachments", "outputSchema", "acceptForSession", "acceptAlways"],
  },
  door_to_phone: {
    from: "mac_door",
    to: "iphone",
    forbidden_fields: ["unchanged", "payload_json", "ownerIntake", "phoneAnswerable", "company_work", "rawCommand", "diffText", "toolPayload"],
  },
  internal_door: {
    from: "mac_door",
    to: "mac_door",
    forbidden_fields: ["ifView", "unchanged"],
  },
  conformance_vector: {
    from: "contract_pack",
    to: "all_homes",
    forbidden_fields: ["privateKey", "pkcs8", "seed"],
  },
};

const messages = {
  // Platform P-1 routes
  "platform.register.request": {
    direction: "phone_to_platform",
    schema: anyOf(
      obj({
        body: obj({
          phoneId: ref("uuid"),
          displayName: ref("display_name"),
          identityKey: ref("base64url"),
          approvalKey: ref("base64url"),
          epoch: INT1,
          issuedAt: INT0,
        }),
        sigs: obj({ identity: ref("p256_sig"), approval: ref("p256_sig") }),
      }),
      obj({
        body: obj({
          phoneId: ref("uuid"),
          displayName: ref("display_name"),
          identityKey: ref("base64url"),
          approvalKey: ref("base64url"),
          epoch: INT1,
          issuedAt: INT0,
          previousApprovalKid: ref("key_id"),
        }),
        sigs: obj({ identity: ref("p256_sig"), approval: ref("p256_sig"), previousApproval: ref("p256_sig") }),
      }),
    ),
  },
  "platform.register.response": {
    direction: "platform_to_phone",
    schema: obj({
      phoneId: ref("uuid"),
      epoch: INT1,
      state: lit("active"),
      identityKeyId: ref("key_id"),
      approvalKeyId: ref("key_id"),
    }),
  },
  "platform.revoke.response": {
    direction: "platform_to_phone",
    schema: obj({ phoneId: ref("uuid"), state: lit("revoked") }),
  },
  "platform.hosts.response": {
    direction: "platform_to_phone",
    schema: obj({ revision: INT0, hosts: arr(ref("host_entry"), 0, 64) }),
  },
  "platform.mint.request": {
    direction: "phone_to_platform",
    schema: obj({
      deviceServiceId: ref("uuid"),
      purpose: ref("purpose"),
      iat: INT0,
      nonce: { type: "string", min: 16, max: 128, pattern: "[A-Za-z0-9_-]{16,128}" },
      sig: ref("p256_sig"),
    }),
  },
  "platform.mint.response": {
    direction: "platform_to_phone",
    schema: obj({ assertion: ref("jwt_compact"), expiresAt: INT0, endpoint: ref("https_origin") }),
  },
  "platform.jwks.response": {
    direction: "platform_to_phone",
    schema: obj({
      keys: arr(
        obj({
          kty: lit("OKP"),
          crv: lit("Ed25519"),
          x: ref("key_id"),
          kid: ref("key_id"),
          alg: lit("EdDSA"),
          use: lit("sig"),
        }),
        1,
        8,
      ),
    }),
  },
  "platform.error.response": {
    direction: "platform_to_phone",
    schema: obj({ error: ref("platform_refusal_code") }),
  },
  // Assertion header & claims
  "assertion.header": {
    direction: "platform_to_phone",
    schema: obj({ alg: lit("EdDSA"), typ: lit("atum-work-phone+jwt"), kid: ref("key_id") }),
  },
  "assertion.claims": {
    direction: "platform_to_phone",
    schema: obj({
      iss: ref("https_origin"),
      aud: { type: "string", min: 52, max: 52, pattern: "atum-work-phone:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
      sub: ref("uuid"),
      iat: INT0,
      exp: INT0,
      jti: ref("uuid"),
      space: lit("personal"),
      purpose: ref("purpose"),
      mac: ref("mac_ref"),
      env: ref("uuid"),
      phone: ref("phone_ref"),
      cnf: obj({ jkt: ref("key_id") }),
      grant_gen: INT1,
      cls_gen: INT0,
    }),
  },
  // Door reads
  "door.status.response": {
    direction: "door_to_phone",
    schema: obj({
      door: lit("atum.work-phone/1"),
      visibility: { enum: ["verified", "unavailable"] },
      projects: INT0,
      granted: obj({ reply: { type: "boolean" }, decide: { type: "boolean" } }),
    }),
  },
  "door.threads.query": {
    direction: "phone_to_door_query",
    schema: obj({ group: ref("thread_group") }, { cursor: ref("cursor_token") }),
  },
  "door.threads.first_page.response": {
    direction: "door_to_phone",
    schema: obj({
      view: ref("view_token"),
      counts: obj({ needs_you: INT0, running: INT0, recent: INT0 }),
      threads: arr(ref("row"), 0, 30),
      next: nullable(ref("cursor_token")),
    }),
  },
  "door.threads.next_page.response": {
    direction: "door_to_phone",
    schema: obj({
      view: ref("view_token"),
      threads: arr(ref("row"), 0, 30),
      next: nullable(ref("cursor_token")),
    }),
  },
  "door.thread_detail.response": {
    direction: "door_to_phone",
    schema: obj({
      view: ref("view_token"),
      thread: ref("row"),
      items: arr(ref("item"), 0, 500),
      history: nullable(ref("cursor_token")),
      events: ref("cursor_token"),
      partial: { type: "boolean" },
    }),
  },
  "door.thread_history.response": {
    direction: "door_to_phone",
    schema: obj({
      view: ref("view_token"),
      items: arr(ref("item"), 0, 500),
      history: nullable(ref("cursor_token")),
    }),
  },
  "door.events.response": {
    direction: "door_to_phone",
    schema: anyOf(
      obj({ view: ref("view_token"), events: arr(ref("event"), 0, 128), cursor: ref("cursor_token") }),
      obj({ withdrawn: lit(true) }),
      obj({ replaced: lit(true) }),
    ),
  },
  "door.request_item": {
    direction: "door_to_phone",
    schema: ref("item_request"),
  },
  "door.cursor.payload": {
    direction: "internal_door",
    schema: anyOf(
      obj({ kind: lit("list"), contract: lit("atum.work-phone/1"), mac: ref("uuid"), phone: ref("uuid"), grantGen: INT1, view: ref("view_revision"), group: ref("thread_group"), offset: INT0 }),
      obj({ kind: lit("history"), contract: lit("atum.work-phone/1"), mac: ref("uuid"), phone: ref("uuid"), grantGen: INT1, view: ref("view_revision"), thread: ref("opaque_id"), beforeSeq: INT0 }),
      obj({ kind: lit("events"), contract: lit("atum.work-phone/1"), mac: ref("uuid"), phone: ref("uuid"), grantGen: INT1, view: ref("view_revision"), thread: ref("opaque_id"), afterSeq: INT0 }),
    ),
  },
  // Door signed mutations
  "door.reply.request": {
    direction: "phone_to_door_mutation",
    schema: obj({
      envelope: obj({
        owner: ref("uuid"),
        mac: ref("mac_ref"),
        env: ref("uuid"),
        phone: ref("phone_ref"),
        thread: ref("opaque_id"),
        messageId: ref("uuid"),
        textSha256: ref("sha256"),
        iat: INT0,
      }),
      sig: ref("p256_sig"),
      text: { type: "string", min: 1, max: 16384 },
    }),
  },
  "door.reply.response": {
    direction: "door_to_phone",
    schema: anyOf(
      obj({ recorded: obj({ state: { enum: ["started", "queued"] }, messageId: ref("uuid"), at: ref("rfc3339") }) }),
      ref("accepted_pruned_unknown"),
    ),
  },
  "door.answer.request": {
    direction: "phone_to_door_mutation",
    schema: obj({
      envelope: obj({
        owner: ref("uuid"),
        mac: ref("mac_ref"),
        env: ref("uuid"),
        phone: ref("phone_ref"),
        thread: ref("opaque_id"),
        request: ref("opaque_id"),
        answersSha256: ref("sha256"),
        iat: INT0,
      }),
      sig: ref("p256_sig"),
      answers: {
        type: "object",
        required: {},
        optional: {},
        additional: ref("answer_value"),
        additionalKeys: ref("opaque_id"),
        minProperties: 1,
        maxProperties: 16,
      },
    }),
  },
  "door.answer.response": {
    direction: "door_to_phone",
    schema: anyOf(
      obj({ recorded: obj({ at: ref("rfc3339") }), delivery: lit("pending") }),
      ref("accepted_pruned_unknown"),
    ),
  },
  "door.challenge.request": {
    direction: "phone_to_door_mutation",
    schema: obj({}),
  },
  "door.challenge.response": {
    direction: "door_to_phone",
    schema: obj({ challenge: ref("key_id"), evidenceSha256: nullable(ref("sha256")), expiresAt: INT0 }),
  },
  "door.decision.request": {
    direction: "phone_to_door_mutation",
    schema: obj({ envelope: ref("decision_envelope"), sig: ref("p256_sig") }),
  },
  "door.decision.response": {
    direction: "door_to_phone",
    schema: anyOf(
      obj({ recorded: obj({ decision: ref("decision"), at: ref("rfc3339") }), delivery: lit("pending") }),
      ref("accepted_pruned_unknown"),
    ),
  },
  "door.error.response": {
    direction: "door_to_phone",
    schema: ref("door_error"),
  },
  // Cross-language vector packs
  "vector.signatures": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.work-phone.signatures/1"),
      testOnly: lit(true),
      userPresencePolicy: obj({
        allowOnceKey: lit("approval"),
        denyKey: lit("identity"),
        requiresUserPresence: lit(true),
        acceptsBiometricsOrPasscode: lit(true),
        faceIdOnly: lit(false),
      }),
      publicKeys: { type: "object", required: {}, optional: {}, additional: true, minProperties: 6, maxProperties: 6 },
      cases: arr(
        obj({
          id: ref("opaque_id"),
          domain: { enum: ["RegisterPhone", "MintRequest", "HostStatement", "ProjectAttestation", "Reply", "Answer", "Decision"] },
          keyName: ref("opaque_id"),
          payload: { type: "object", required: {}, optional: {}, additional: true },
          signedBytesUtf8: { type: "string", min: 1, max: 16384 },
          signedBytesSha256: ref("sha256"),
          sig: ref("p256_sig"),
          tamperedSig: ref("p256_sig"),
          expectValid: lit(true),
        }, {
          environmentSig: ref("base64url"),
          tamperedEnvironmentSig: ref("base64url"),
          environmentKeyName: lit("envEd25519"),
        }),
        1,
        32,
      ),
    }),
  },
  "vector.pairing_code": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.work-phone.pairing-code/1"),
      formula: lit("uint32_be(SHA-256('atum.work-phone.v1\\0PairingCode\\0'||phoneIdentitySpki||phoneApprovalSpki||macIdentitySpki||uuid16(deviceServiceId)||uint32_be(enrollmentEpoch))[0..4]) mod 1000000"),
      moduloBoundaryCases: arr(obj({ uint32Be: { type: "integer", min: 0, max: 4294967295 }, code: ref("pairing_code") }), 6, 16),
      preimageCases: arr(
        obj({
          id: ref("opaque_id"),
          phoneIdentitySpkiB64u: ref("base64url"),
          phoneApprovalSpkiB64u: ref("base64url"),
          macIdentitySpkiB64u: ref("base64url"),
          deviceServiceId: ref("uuid"),
          enrollmentEpoch: INT1,
          digestHex: ref("sha256"),
          uint32Be: { type: "integer", min: 0, max: 4294967295 },
          code: ref("pairing_code"),
        }),
        4,
        16,
      ),
    }),
  },
  "vector.approval_evidence": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.work-phone.approval-evidence/1"),
      provenCases: arr(
        obj({
          id: ref("opaque_id"),
          callback: { enum: ["codex_modern", "codex_legacy", "claude_tool"] },
          input: { type: "object", required: {}, optional: {}, additional: true },
          canonical: { type: "string", min: 2, max: 16384 },
          canonicalB64: ref("base64url"),
          sha256: ref("sha256"),
          tamperedSha256: ref("sha256"),
        }),
        6,
        32,
      ),
      unprovenDenyOnlyCases: arr(
        obj({
          id: ref("opaque_id"),
          callback: { enum: ["codex_modern", "codex_legacy", "claude_tool"] },
          input: { type: "object", required: {}, optional: {}, additional: true },
          expectEvidence: { type: "null" },
          reason: { type: "string", min: 1, max: 256 },
        }),
        6,
        32,
      ),
    }),
  },
  "vector.assertion_conformance": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.work-phone.assertion-conformance/1"),
      jwks: obj({
        keys: arr(obj({ kty: lit("OKP"), crv: lit("Ed25519"), x: ref("key_id"), kid: ref("key_id"), alg: lit("EdDSA"), use: lit("sig") }), 1, 4),
      }),
      connectAssertionIsolation: obj({
        connectTyp: lit("atum-relay-assertion+jwt"),
        workPhoneTyp: lit("atum-work-phone+jwt"),
        connectVectorsUnchanged: lit(true),
        refusedCrossCredentials: arr({ type: "string", min: 1, max: 64 }, 5, 16, { unique: true }),
      }),
      signedValidCases: arr(
        obj({
          id: ref("opaque_id"),
          purpose: ref("purpose"),
          jwt: ref("jwt_compact"),
          expected: { type: "object", required: {}, optional: {}, additional: true },
        }),
        3,
        8,
      ),
      conformanceMatrix: arr(
        obj({
          id: ref("opaque_id"),
          dimension: {
            enum: [
              "purpose", "owner", "phoneKey", "phoneEpoch", "mac", "macEpoch", "macRoute",
              "environment", "grantGen", "clsGen", "lifetime", "clockTolerance", "requestId",
              "issuer", "audience", "typ", "space",
            ],
          },
          expect: { enum: ["accept", "reject"] },
          expectedReason: nullable(ref("opaque_id")),
          nowSeconds: INT0,
          header: { type: "object", required: {}, optional: {}, additional: true },
          claims: { type: "object", required: {}, optional: {}, additional: true },
        }),
        18,
        64,
      ),
    }),
  },
  "vector.question_answers": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.work-phone.question-answers/1"),
      wireAnswerRequest: obj({
        fixtureFile: lit("fixtures/door/answer.request.accept.json"),
        rawAnswersBytesUtf8: { type: "string", min: 2, max: 16384 },
        answersSha256: ref("sha256"),
      }),
      acceptedCases: arr(
        obj({
          id: ref("opaque_id"),
          questions: arr({ type: "object", required: {}, optional: {}, additional: true }, 1, 8),
          answers: { type: "object", required: {}, optional: {}, additional: true },
          expectedDrafts: { type: "object", required: {}, optional: {}, additional: true },
        }),
        5,
        16,
      ),
      rejectedCases: arr(
        obj({
          id: ref("opaque_id"),
          reason: { enum: ["invalid_answer", "answer_unsupported"] },
          phoneAnswerable: { type: "boolean" },
          responseCapability: { enum: ["live", "message"] },
          questions: arr({ type: "object", required: {}, optional: {}, additional: true }, 1, 8),
          answers: { type: "object", required: {}, optional: {}, additional: true },
        }),
        7,
        32,
      ),
    }),
  },
  "vector.receipt_recovery": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.work-phone.receipt-recovery/1"),
      cases: arr(
        anyOf(
          obj({
            caseId: ref("opaque_id"),
            actionKind: { enum: ["reply", "answer", "decision"] },
            receiptStatus: lit("accepted"),
            eventsAvailable: lit(true),
            reDispatched: lit(false),
            creditedToPhone: lit(true),
            response: anyOf(
              obj({ recorded: obj({ state: { enum: ["started", "queued"] }, messageId: ref("uuid"), at: ref("rfc3339") }) }),
              obj({ recorded: obj({ at: ref("rfc3339") }), delivery: lit("pending") }),
              obj({ recorded: obj({ decision: ref("decision"), at: ref("rfc3339") }), delivery: lit("pending") }),
            ),
          }),
          obj({
            caseId: ref("opaque_id"),
            actionKind: { enum: ["reply", "answer", "decision"] },
            receiptStatus: lit("accepted"),
            eventsAvailable: lit(false),
            reDispatched: lit(false),
            creditedToPhone: lit(true),
            response: ref("accepted_pruned_unknown"),
          }),
          obj({
            caseId: ref("opaque_id"),
            actionKind: { enum: ["reply", "answer", "decision"] },
            receiptStatus: lit("rejected"),
            eventsAvailable: { type: "boolean" },
            reDispatched: lit(false),
            creditedToPhone: lit(false),
            refusalStatus: { type: "integer", min: 400, max: 599 },
            response: anyOf(
              obj({ error: lit("already_resolved"), decision: ref("item_decision"), resolver: lit("elsewhere") }),
              obj({ error: ref("door_simple_refusal_code") }),
            ),
          }),
        ),
        5,
        16,
      ),
    }),
  },
};

const invariants = [
  { id: "assertion_aud_matches_mac_id", message: "assertion.claims", op: "prefixed_same", left: "aud", prefix: "atum-work-phone:", right: "mac.id", required: true },
  { id: "assertion_lifetime_bounded", message: "assertion.claims", op: "le", left: "exp", right: ["iat"], offset: 60, required: true },
  { id: "assertion_exp_after_iat", message: "assertion.claims", op: "le", left: "iat", right: ["exp"], offset: -1, required: true },
  { id: "decision_lifetime_bounded", message: "door.decision.request", op: "le", left: "envelope.exp", right: ["envelope.iat"], offset: 120, required: true },
  { id: "decision_exp_after_iat", message: "door.decision.request", op: "le", left: "envelope.iat", right: ["envelope.exp"], offset: -1, required: true },
  { id: "register_distinct_keys", message: "platform.register.request", op: "not_same", left: "body.identityKey", right: "body.approvalKey", required: true },
];

const state_machines = {
  challenge_lifecycle: {
    states: ["live", "consumed", "expired", "voided"],
    initial: ["live"],
    terminal: ["consumed", "expired", "voided"],
    transitions: [
      ["live", "consumed", "decision_recorded"],
      ["live", "expired", "ttl_elapsed"],
      ["live", "voided", "reissued"],
      ["live", "voided", "request_settled"],
      ["live", "voided", "view_changed"],
      ["live", "voided", "scope_or_grant_changed"],
      ["live", "voided", "door_restarted"],
    ],
  },
};

// ---------------------------------------------------------------------------
// Construct all fixtures & cross-language vector files
// ---------------------------------------------------------------------------

const SAMPLE_ROW_NEEDS_YOU = {
  id: "thr_personal_01",
  title: "Fix flaky unit test in personal app",
  project: "personal-app",
  branch: "fix/unit-test",
  state: "needs_you",
  steps: 12,
  elapsedMs: 84000,
  updatedAt: "2026-12-13T08:00:00Z",
  diff: { files: 3, additions: 40, deletions: 9 },
  pending: { id: "req_cmd_01", kind: "approval", createdAt: "2026-12-13T07:59:30Z" },
  pendingCount: 2,
};
const SAMPLE_ROW_RUNNING = {
  id: "thr_personal_02",
  title: "Refactor parser helpers",
  project: "personal-app",
  branch: "main",
  state: "running",
  steps: 5,
  elapsedMs: 21000,
  updatedAt: "2026-12-13T07:55:00Z",
  diff: null,
  pending: null,
  pendingCount: 0,
};
const SAMPLE_ROW_FAILED = {
  id: "thr_personal_03",
  title: "Run lint check",
  project: "personal-app",
  branch: null,
  state: "failed",
  steps: 2,
  elapsedMs: 4200,
  updatedAt: "2026-12-13T07:40:00Z",
  diff: null,
  pending: null,
  pendingCount: 0,
};
const SAMPLE_ROW_IDLE = {
  id: "thr_personal_04",
  title: "Update README notes",
  project: "personal-app",
  branch: "docs/readme",
  state: "idle",
  steps: 4,
  elapsedMs: 11500,
  updatedAt: "2026-12-13T07:30:00Z",
  diff: { files: 1, additions: 8, deletions: 2 },
  pending: null,
  pendingCount: 0,
};

const SAMPLE_QUESTION_CLAUDE = {
  id: "q_targets",
  header: "Targets",
  prompt: "Which environments should be validated?",
  multiSelect: true,
  required: true,
  allowCustom: true,
  options: [
    { index: 0, label: "Local", description: "Run local unit suite" },
    { index: 1, label: "Staging", description: "Run staging smoke checks" },
  ],
};

const SAMPLE_QUESTION_ACP = {
  id: "q_acp_form",
  header: "Deploy Matrix",
  prompt: "Select at least two regions",
  multiSelect: true,
  required: true,
  allowCustom: false,
  options: [
    { index: 0, label: "us-east", description: "US East" },
    { index: 1, label: "eu-west", description: "EU West" },
    { index: 2, label: "ap-southeast", description: "AP Southeast" },
  ],
};

// Cross-language vectors
const signaturesVector = {
  profile: "atum.work-phone.signatures/1",
  testOnly: true,
  userPresencePolicy: {
    allowOnceKey: "approval",
    denyKey: "identity",
    requiresUserPresence: true,
    acceptsBiometricsOrPasscode: true,
    faceIdOnly: false,
  },
  publicKeys: {
    phoneIdentity: TEST_KEYS.phoneIdentity,
    phoneApproval: TEST_KEYS.phoneApproval,
    phonePrevApproval: TEST_KEYS.phonePrevApproval,
    macIdentity: TEST_KEYS.macIdentity,
    envEd25519: TEST_KEYS.envEd25519,
    assertionEd25519: TEST_KEYS.assertionEd25519,
  },
  cases: [
    ["register-identity", "RegisterPhone", "phoneIdentity", REGISTER_BODY, SIGS.registerIdentity],
    ["register-approval", "RegisterPhone", "phoneApproval", REGISTER_BODY, SIGS.registerApproval],
    ["register-rotation-prev", "RegisterPhone", "phonePrevApproval", REGISTER_ROTATION_BODY, SIGS.registerRotPrevApproval],
    ["mint-request", "MintRequest", "phoneIdentity", { deviceServiceId: MAC_ID, iat: 1797140000, nonce: MINT_REQUEST.nonce, phoneId: PHONE_ID, purpose: "read" }, SIGS.mint],
    ["host-statement", "HostStatement", "macIdentity", HOST_STATEMENT, SIGS.hostStatement, SIGS.hostStatementEnvSig],
    ["project-attestation", "ProjectAttestation", "macIdentity", PROJECT_ATTESTATION, SIGS.projectAttestation],
    ["reply", "Reply", "phoneIdentity", REPLY_ENVELOPE, SIGS.reply],
    ["answer", "Answer", "phoneIdentity", ANSWER_ENVELOPE, SIGS.answer],
    ["decision-allow-approval-key", "Decision", "phoneApproval", DECISION_ALLOW_ENVELOPE, SIGS.decisionAllow],
    ["decision-deny-evidence-identity-key", "Decision", "phoneIdentity", DECISION_DENY_EVIDENCE_ENVELOPE, SIGS.decisionDenyEvidence],
    ["decision-deny-null-identity-key", "Decision", "phoneIdentity", DECISION_DENY_NULL_ENVELOPE, SIGS.decisionDenyNull],
    ["decision-deny-cancelled-identity-key", "Decision", "phoneIdentity", DECISION_DENY_CANCELLED_ENVELOPE, SIGS.decisionDenyCancelled],
  ].map(([id, domain, keyName, payload, sig, envSig]) => {
    const sb = signedBytes(domain, payload);
    return {
      id,
      domain,
      keyName,
      payload,
      signedBytesUtf8: sb.toString("utf8"),
      signedBytesSha256: sha256Hex(sb),
      sig,
      tamperedSig: tamperSig(sig),
      expectValid: true,
      ...(envSig
        ? {
            environmentSig: envSig,
            tamperedEnvironmentSig: tamperSig(envSig),
            environmentKeyName: "envEd25519",
          }
        : {}),
    };
  }),
};

const pairingCodeVector = {
  profile: "atum.work-phone.pairing-code/1",
  formula: "uint32_be(SHA-256('atum.work-phone.v1\\0PairingCode\\0'||phoneIdentitySpki||phoneApprovalSpki||macIdentitySpki||uuid16(deviceServiceId)||uint32_be(enrollmentEpoch))[0..4]) mod 1000000",
  moduloBoundaryCases: [
    { uint32Be: 0, code: "000000" },
    { uint32Be: 7, code: "000007" },
    { uint32Be: 99999, code: "099999" },
    { uint32Be: 100000, code: "100000" },
    { uint32Be: 999999, code: "999999" },
    { uint32Be: 1000000, code: "000000" },
    { uint32Be: 1000007, code: "000007" },
    { uint32Be: 4294967295, code: "967295" },
  ],
  preimageCases: [
    { id: "normal-epoch-3", pId: TEST_KEYS.phoneIdentity.spkiB64u, pApp: TEST_KEYS.phoneApproval.spkiB64u, epoch: 3 },
    { id: "key-swap-mismatch-epoch-3", pId: TEST_KEYS.phoneApproval.spkiB64u, pApp: TEST_KEYS.phoneIdentity.spkiB64u, epoch: 3 },
    { id: "leading-zero-under-100k-epoch-7", pId: TEST_KEYS.phoneIdentity.spkiB64u, pApp: TEST_KEYS.phoneApproval.spkiB64u, epoch: 7 },
    { id: "leading-zeros-under-1k-epoch-516", pId: TEST_KEYS.phoneIdentity.spkiB64u, pApp: TEST_KEYS.phoneApproval.spkiB64u, epoch: 516 },
    { id: "high-end-over-999k-epoch-2543", pId: TEST_KEYS.phoneIdentity.spkiB64u, pApp: TEST_KEYS.phoneApproval.spkiB64u, epoch: 2543 },
  ].map(({ id, pId, pApp, epoch }) => ({
    id,
    phoneIdentitySpkiB64u: pId,
    phoneApprovalSpkiB64u: pApp,
    macIdentitySpkiB64u: TEST_KEYS.macIdentity.spkiB64u,
    deviceServiceId: MAC_ID,
    enrollmentEpoch: epoch,
    ...pairingCode(pId, pApp, TEST_KEYS.macIdentity.spkiB64u, MAC_ID, epoch),
  })),
};

const makeProvenEvCase = (id, callback, input, evObj) => {
  const canonical = canonicalEvidence(evObj);
  const hash = sha256Hex(canonical);
  const tamperedHash = (hash[0] === "0" ? "1" : "0") + hash.slice(1);
  return {
    id,
    callback,
    input,
    canonical,
    canonicalB64: Buffer.from(canonical, "utf8").toString("base64url"),
    sha256: hash,
    tamperedSha256: tamperedHash,
  };
};

// Note: NFD combining e + acute (\u0065\u0301) is deliberately preserved byte-for-byte (NOT normalized to NFC)!
const NFD_CMD = "echo '  cafe\u0301  ' && printf \"a\\tb\" ";

const approvalEvidenceVector = {
  profile: "atum.work-phone.approval-evidence/1",
  provenCases: [
    makeProvenEvCase(
      "codex-modern-reason-plus-command",
      "codex_modern",
      { callback: "codex_modern", request: "req_cmd_01", kind: "command", command: "git status --short", cwd: "/Users/owner/Projects/personal-app", reason: "Check working tree before running tests" },
      EVIDENCE_OBJ_1,
    ),
    makeProvenEvCase(
      "codex-modern-whitespace-quoting-nfd",
      "codex_modern",
      { callback: "codex_modern", request: "req_cmd_02", command: NFD_CMD, cwd: "/tmp/dir with spaces ", reason: " Preserve exact bytes " },
      { v: 1, request: "req_cmd_02", provider: "codex", form: "line", line: NFD_CMD, argv: null, cwd: "/tmp/dir with spaces ", timeoutMs: null, background: null, reason: " Preserve exact bytes " },
    ),
    makeProvenEvCase(
      "codex-modern-second-callback-same-item-distinct-request",
      "codex_modern",
      { callback: "codex_modern", request: "req_cmd_01_b", kind: "command", command: "git status --short", cwd: "/Users/owner/Projects/personal-app", reason: "Check working tree before running tests" },
      { ...EVIDENCE_OBJ_1, request: "req_cmd_01_b" },
    ),
    makeProvenEvCase(
      "codex-legacy-argv-with-empty-element",
      "codex_legacy",
      { callback: "codex_legacy", request: "req_cmd_03", command: ["sh", "-c", "", "echo hi"], cwd: "/Users/owner/Projects/personal-app", reason: "Legacy argv boundary test" },
      { v: 1, request: "req_cmd_03", provider: "codex", form: "argv", line: null, argv: ["sh", "-c", "", "echo hi"], cwd: "/Users/owner/Projects/personal-app", timeoutMs: null, background: null, reason: "Legacy argv boundary test" },
    ),
    makeProvenEvCase(
      "claude-bash-full-allowed-keys",
      "claude_tool",
      { callback: "claude_tool", request: "req_cmd_04", toolName: "bash", cwd: "/Users/owner/Projects/personal-app", toolInput: { command: "pnpm test", description: "Run unit tests", timeout: 120000, run_in_background: false } },
      { v: 1, request: "req_cmd_04", provider: "claude", form: "line", line: "pnpm test", argv: null, cwd: "/Users/owner/Projects/personal-app", timeoutMs: 120000, background: false, reason: "Run unit tests" },
    ),
    makeProvenEvCase(
      "claude-bash-minimal-background-true",
      "claude_tool",
      { callback: "claude_tool", request: "req_cmd_05", toolName: "bash", toolInput: { command: "tail -f app.log", run_in_background: true } },
      { v: 1, request: "req_cmd_05", provider: "claude", form: "line", line: "tail -f app.log", argv: null, cwd: null, timeoutMs: null, background: true, reason: null },
    ),
  ],
  unprovenDenyOnlyCases: [
    { id: "codex-write-stdin", callback: "codex_modern", input: { callback: "codex_modern", request: "req_no_01", kind: "writeStdin", command: "y\n" }, expectEvidence: null, reason: "writeStdin is never a proven command callback" },
    { id: "codex-network-context", callback: "codex_modern", input: { callback: "codex_modern", request: "req_no_02", kind: "command", command: "curl https://example.com", networkApprovalContext: { host: "example.com" } }, expectEvidence: null, reason: "networkApprovalContext forces Deny-only" },
    { id: "codex-null-command", callback: "codex_modern", input: { callback: "codex_modern", request: "req_no_03", kind: "command", command: null, reason: "Run command" }, expectEvidence: null, reason: "null or missing command has no evidence" },
    { id: "codex-legacy-empty-argv", callback: "codex_legacy", input: { callback: "codex_legacy", request: "req_no_04", command: [], cwd: "/tmp" }, expectEvidence: null, reason: "empty argv has no evidence" },
    { id: "claude-bash-extra-key", callback: "claude_tool", input: { callback: "claude_tool", request: "req_no_05", toolName: "bash", toolInput: { command: "ls", env: { FOO: "bar" } } }, expectEvidence: null, reason: "extra input key outside {command,description,timeout,run_in_background}" },
    { id: "claude-non-bash-tool", callback: "claude_tool", input: { callback: "claude_tool", request: "req_no_06", toolName: "Edit", toolInput: { command: "ignored" } }, expectEvidence: null, reason: "Claude tools other than bash carry no evidence" },
  ],
};

const BASE_HEADER = { alg: "EdDSA", typ: "atum-work-phone+jwt", kid: TEST_KEYS.assertionEd25519.kid };
const BASE_CLAIMS = {
  iss: "https://api.atum.test",
  aud: `atum-work-phone:${MAC_ID}`,
  sub: OWNER,
  iat: 1797140000,
  exp: 1797140060,
  jti: JTI_READ,
  space: "personal",
  purpose: "read",
  mac: { id: MAC_ID, epoch: 3, route: 7 },
  env: ENV_ID,
  phone: { id: PHONE_ID, epoch: 1 },
  cnf: { jkt: TEST_KEYS.phoneIdentity.kid },
  grant_gen: 4,
  cls_gen: 12,
};

const assertionConformanceVector = {
  profile: "atum.work-phone.assertion-conformance/1",
  jwks: { keys: [TEST_KEYS.assertionEd25519.jwk] },
  connectAssertionIsolation: {
    connectTyp: "atum-relay-assertion+jwt",
    workPhoneTyp: "atum-work-phone+jwt",
    connectVectorsUnchanged: true,
    refusedCrossCredentials: [
      "atum-relay-assertion+jwt",
      "native_environment_session",
      "connect_client_credential",
      "orchestration_read_pairing_token",
      "cloud_agent_grant",
    ],
  },
  signedValidCases: [
    { id: "signed-read", purpose: "read", jwt: JWTS.read, expected: { ...BASE_CLAIMS, purpose: "read", jti: JTI_READ } },
    { id: "signed-reply", purpose: "reply", jwt: JWTS.reply, expected: { ...BASE_CLAIMS, purpose: "reply", jti: JTI_REPLY } },
    { id: "signed-decide", purpose: "decide", jwt: JWTS.decide, expected: { ...BASE_CLAIMS, purpose: "decide", jti: JTI_DECIDE } },
  ],
  conformanceMatrix: [
    { id: "accept-valid-read", dimension: "purpose", expect: "accept", expectedReason: null, nowSeconds: 1797140030, header: BASE_HEADER, claims: BASE_CLAIMS },
    { id: "reject-wrong-purpose", dimension: "purpose", expect: "reject", expectedReason: "wrong_purpose", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, purpose: "decide" } },
    { id: "reject-wrong-owner", dimension: "owner", expect: "reject", expectedReason: "wrong_owner", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, sub: "22222222-2222-4222-8222-222222222299" } },
    { id: "reject-wrong-phone-key", dimension: "phoneKey", expect: "reject", expectedReason: "wrong_phone_key", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, cnf: { jkt: TEST_KEYS.phoneApproval.kid } } },
    { id: "reject-wrong-phone-epoch", dimension: "phoneEpoch", expect: "reject", expectedReason: "wrong_phone_epoch", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, phone: { id: PHONE_ID, epoch: 2 } } },
    { id: "reject-wrong-mac", dimension: "mac", expect: "reject", expectedReason: "wrong_mac", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, aud: `atum-work-phone:${MAC_ID_B}`, mac: { id: MAC_ID_B, epoch: 3, route: 7 } } },
    { id: "reject-wrong-mac-epoch", dimension: "macEpoch", expect: "reject", expectedReason: "wrong_mac_epoch", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, mac: { id: MAC_ID, epoch: 2, route: 7 } } },
    { id: "reject-wrong-mac-route", dimension: "macRoute", expect: "reject", expectedReason: "wrong_mac_route", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, mac: { id: MAC_ID, epoch: 3, route: 6 } } },
    { id: "reject-wrong-environment", dimension: "environment", expect: "reject", expectedReason: "wrong_environment", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, env: "33333333-3333-4333-8333-333333333399" } },
    { id: "reject-wrong-grant-gen", dimension: "grantGen", expect: "reject", expectedReason: "wrong_grant_gen", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, grant_gen: 3 } },
    { id: "reject-wrong-cls-gen", dimension: "clsGen", expect: "reject", expectedReason: "wrong_cls_gen", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, cls_gen: 11 } },
    { id: "reject-lifetime-over-60s", dimension: "lifetime", expect: "reject", expectedReason: "invalid_claims", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, exp: 1797140061 } },
    { id: "accept-within-30s-clock-skew", dimension: "clockTolerance", expect: "accept", expectedReason: null, nowSeconds: 1797140090, header: BASE_HEADER, claims: BASE_CLAIMS },
    { id: "reject-expired-beyond-30s-skew", dimension: "clockTolerance", expect: "reject", expectedReason: "expired", nowSeconds: 1797140091, header: BASE_HEADER, claims: BASE_CLAIMS },
    { id: "reject-future-iat-beyond-30s-skew", dimension: "clockTolerance", expect: "reject", expectedReason: "not_yet_valid", nowSeconds: 1797139969, header: BASE_HEADER, claims: BASE_CLAIMS },
    { id: "reject-missing-request-id-jti", dimension: "requestId", expect: "reject", expectedReason: "invalid_claims", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, jti: "not-a-uuid" } },
    { id: "reject-wrong-issuer", dimension: "issuer", expect: "reject", expectedReason: "wrong_issuer", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, iss: "https://other.atum.test" } },
    { id: "reject-aud-mac-mismatch", dimension: "audience", expect: "reject", expectedReason: "invalid_claims", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, aud: `atum-work-phone:${MAC_ID_B}` } },
    { id: "reject-connect-relay-typ", dimension: "typ", expect: "reject", expectedReason: "invalid_header", nowSeconds: 1797140030, header: { ...BASE_HEADER, typ: "atum-relay-assertion+jwt" }, claims: BASE_CLAIMS },
    { id: "reject-company-space", dimension: "space", expect: "reject", expectedReason: "invalid_claims", nowSeconds: 1797140030, header: BASE_HEADER, claims: { ...BASE_CLAIMS, space: "company" } },
  ],
};

const questionAnswersVector = {
  profile: "atum.work-phone.question-answers/1",
  wireAnswerRequest: {
    fixtureFile: "fixtures/door/answer.request.accept.json",
    rawAnswersBytesUtf8: JSON.stringify(ANSWERS_OBJ),
    answersSha256: ANSWER_ENVELOPE.answersSha256,
  },
  acceptedCases: [
    {
      id: "claude-multi-select-tap-order-b-then-a",
      questions: [{ id: "q1", multiSelect: true, required: true, allowCustomAnswer: true, options: [{ label: "Alpha" }, { label: "Beta" }] }],
      answers: { q1: { selected: [1, 0] } },
      expectedDrafts: { q1: { selectedOptionValues: ["Beta", "Alpha"], customAnswer: "" } },
    },
    {
      id: "option-with-distinct-value-vs-label",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: false, options: [{ label: "Fast mode", value: "fast_v1" }, { label: "Thorough mode" }] }],
      answers: { q1: { selected: [0] } },
      expectedDrafts: { q1: { selectedOptionValues: ["fast_v1"], customAnswer: "" } },
    },
    {
      id: "custom-text-answer",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: true, options: [{ label: "Default" }] }],
      answers: { q1: { custom: "Run against staging" } },
      expectedDrafts: { q1: { selectedOptionValues: [], customAnswer: "Run against staging" } },
    },
    {
      id: "optional-optionless-skipped",
      questions: [{ id: "q_opt", multiSelect: false, required: false, allowCustomAnswer: true, options: [] }],
      answers: { q_opt: { skipped: true } },
      expectedDrafts: { q_opt: { selectedOptionValues: [], customAnswer: "" } },
    },
    {
      id: "codex-optionless-allow-custom-omitted-defaults-true",
      questions: [{ id: "q_codex", multiSelect: false, required: true, options: [] }],
      answers: { q_codex: { custom: "Yes, proceed with migration" } },
      expectedDrafts: { q_codex: { selectedOptionValues: [], customAnswer: "Yes, proceed with migration" } },
    },
  ],
  rejectedCases: [
    {
      id: "mixed-selected-and-custom",
      reason: "invalid_answer",
      phoneAnswerable: true,
      responseCapability: "live",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: true, options: [{ label: "A" }] }],
      answers: { q1: { selected: [0], custom: "extra" } },
    },
    {
      id: "duplicate-selected-index",
      reason: "invalid_answer",
      phoneAnswerable: true,
      responseCapability: "live",
      questions: [{ id: "q1", multiSelect: true, required: true, allowCustomAnswer: false, options: [{ label: "A" }, { label: "B" }] }],
      answers: { q1: { selected: [0, 0] } },
    },
    {
      id: "single-select-two-indices",
      reason: "invalid_answer",
      phoneAnswerable: true,
      responseCapability: "live",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: false, options: [{ label: "A" }, { label: "B" }] }],
      answers: { q1: { selected: [0, 1] } },
    },
    {
      id: "index-out-of-range",
      reason: "invalid_answer",
      phoneAnswerable: true,
      responseCapability: "live",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: false, options: [{ label: "A" }] }],
      answers: { q1: { selected: [2] } },
    },
    {
      id: "custom-disallowed",
      reason: "invalid_answer",
      phoneAnswerable: true,
      responseCapability: "live",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: false, options: [{ label: "A" }] }],
      answers: { q1: { custom: "not allowed" } },
    },
    {
      id: "skip-required-or-has-options",
      reason: "invalid_answer",
      phoneAnswerable: true,
      responseCapability: "live",
      questions: [{ id: "q1", multiSelect: false, required: false, allowCustomAnswer: true, options: [{ label: "A" }] }],
      answers: { q1: { skipped: true } },
    },
    {
      id: "acp-constrained-form-mac-only-d8",
      reason: "answer_unsupported",
      phoneAnswerable: false,
      responseCapability: "live",
      questions: [{ id: "q_acp", multiSelect: true, required: true, allowCustomAnswer: false, minItems: 2, options: [{ label: "A" }, { label: "B" }, { label: "C" }] }],
      answers: { q_acp: { selected: [0] } },
    },
    {
      id: "acp-unconstrained-form-mac-only-d8",
      reason: "answer_unsupported",
      phoneAnswerable: false,
      responseCapability: "live",
      questions: [{ id: "q_acp_u", multiSelect: true, required: true, allowCustomAnswer: false, options: [{ label: "A" }, { label: "B" }] }],
      answers: { q_acp_u: { selected: [0] } },
    },
    {
      id: "recovery-downgrade-message-capability",
      reason: "answer_unsupported",
      phoneAnswerable: true,
      responseCapability: "message",
      questions: [{ id: "q1", multiSelect: false, required: true, allowCustomAnswer: true, options: [{ label: "A" }] }],
      answers: { q1: { selected: [0] } },
    },
  ],
};

// Astra R3 nonblocking note #1: preserve native receipt status; rejected receipt returns refusal & NEVER credits this_phone;
// accepted-but-pruned returns distinct `outcome: "unknown", committed: true, reason: "events_pruned"`, separate from delivery uncertainty.
const receiptRecoveryVector = {
  profile: "atum.work-phone.receipt-recovery/1",
  cases: [
    {
      caseId: "reply-accepted-live-events",
      actionKind: "reply",
      receiptStatus: "accepted",
      eventsAvailable: true,
      reDispatched: false,
      creditedToPhone: true,
      response: { recorded: { state: "queued", messageId: MSG_ID, at: "2026-12-13T08:00:10Z" } },
    },
    {
      caseId: "reply-accepted-pruned-events-unknown",
      actionKind: "reply",
      receiptStatus: "accepted",
      eventsAvailable: false,
      reDispatched: false,
      creditedToPhone: true,
      response: { outcome: "unknown", committed: true, reason: "events_pruned" },
    },
    {
      caseId: "decision-accepted-live-events",
      actionKind: "decision",
      receiptStatus: "accepted",
      eventsAvailable: true,
      reDispatched: false,
      creditedToPhone: true,
      response: { recorded: { decision: "allow_once", at: "2026-12-13T08:00:31Z" }, delivery: "pending" },
    },
    {
      caseId: "decision-accepted-pruned-events-unknown",
      actionKind: "decision",
      receiptStatus: "accepted",
      eventsAvailable: false,
      reDispatched: false,
      creditedToPhone: true,
      response: { outcome: "unknown", committed: true, reason: "events_pruned" },
    },
    {
      caseId: "decision-rejected-receipt-never-credited",
      actionKind: "decision",
      receiptStatus: "rejected",
      eventsAvailable: true,
      reDispatched: false,
      creditedToPhone: false,
      refusalStatus: 409,
      response: { error: "already_resolved", decision: "deny", resolver: "elsewhere" },
    },
    {
      caseId: "answer-rejected-receipt-never-credited",
      actionKind: "answer",
      receiptStatus: "rejected",
      eventsAvailable: false,
      reDispatched: false,
      creditedToPhone: false,
      refusalStatus: 409,
      response: { error: "answer_unsupported" },
    },
  ],
};

// Map of fixture relative paths -> [kind("message"|"machine"), targetName, body, violation?]
const fixtureTable = {
  // Platform P-1
  "fixtures/platform/register.request.accept.json": ["message", "platform.register.request", { body: REGISTER_BODY, sigs: { identity: SIGS.registerIdentity, approval: SIGS.registerApproval } }],
  "fixtures/platform/register-rotation.request.accept.json": ["message", "platform.register.request", { body: REGISTER_ROTATION_BODY, sigs: { identity: SIGS.registerRotIdentity, approval: SIGS.registerRotApproval, previousApproval: SIGS.registerRotPrevApproval } }],
  "fixtures/platform/register-same-key.request.reject.json": ["message", "platform.register.request", { body: { ...REGISTER_BODY, approvalKey: REGISTER_BODY.identityKey }, sigs: { identity: SIGS.registerIdentity, approval: SIGS.registerIdentity } }, "invariant"],
  "fixtures/platform/register-missing-prev-sig.request.reject.json": ["message", "platform.register.request", { body: REGISTER_ROTATION_BODY, sigs: { identity: SIGS.registerRotIdentity, approval: SIGS.registerRotApproval } }, "variant"],
  "fixtures/platform/register-control-char-name.request.reject.json": ["message", "platform.register.request", { body: { ...REGISTER_BODY, displayName: "Minh\nPhone" }, sigs: { identity: SIGS.registerIdentity, approval: SIGS.registerApproval } }, "variant"],
  "fixtures/platform/register-forbidden-owner.request.reject.json": ["message", "platform.register.request", { body: { ...REGISTER_BODY, owner: OWNER }, sigs: { identity: SIGS.registerIdentity, approval: SIGS.registerApproval } }, "forbidden_field"],
  "fixtures/platform/register.response.accept.json": ["message", "platform.register.response", { phoneId: PHONE_ID, epoch: 1, state: "active", identityKeyId: TEST_KEYS.phoneIdentity.kid, approvalKeyId: TEST_KEYS.phoneApproval.kid }],
  "fixtures/platform/revoke.response.accept.json": ["message", "platform.revoke.response", { phoneId: PHONE_ID, state: "revoked" }],
  "fixtures/platform/hosts.response.accept.json": [
    "message",
    "platform.hosts.response",
    {
      revision: 12,
      hosts: [
        { deviceServiceId: MAC_ID, displayName: "Minh MacBook Pro", enrollmentEpoch: 3, identityKey: TEST_KEYS.macIdentity.spkiB64u, liveness: { state: "online", lastSeenAt: "2026-12-13T08:00:00Z" }, work: "ready", access: "ready", purposes: ["read", "reply", "decide"] },
        { deviceServiceId: MAC_ID_B, displayName: "Studio Mac", enrollmentEpoch: 1, identityKey: TEST_KEYS.macIdentity.spkiB64u, liveness: { state: "sleeping", lastSeenAt: "2026-12-13T07:20:00Z" }, work: "ready", access: "needs_setup_on_mac", purposes: [] },
        { deviceServiceId: MAC_ID_C, displayName: "Corp MacBook", enrollmentEpoch: 2, identityKey: TEST_KEYS.macIdentity.spkiB64u, liveness: { state: "offline", lastSeenAt: null }, work: "needs_update", access: "restricted", purposes: [] },
      ],
    },
  ],
  "fixtures/platform/hosts-reply-without-read.response.reject.json": [
    "message",
    "platform.hosts.response",
    {
      revision: 12,
      hosts: [
        { deviceServiceId: MAC_ID, displayName: "Minh MacBook Pro", enrollmentEpoch: 3, identityKey: TEST_KEYS.macIdentity.spkiB64u, liveness: { state: "online", lastSeenAt: "2026-12-13T08:00:00Z" }, work: "ready", access: "ready", purposes: ["reply"] },
      ],
    },
    "variant",
  ],
  "fixtures/platform/mint.request.accept.json": ["message", "platform.mint.request", MINT_REQUEST],
  "fixtures/platform/mint.response.accept.json": ["message", "platform.mint.response", { assertion: JWTS.read, expiresAt: 1797140060, endpoint: "https://mac-a.work-tunnel.atum.test" }],
  "fixtures/platform/jwks.response.accept.json": ["message", "platform.jwks.response", { keys: [TEST_KEYS.assertionEd25519.jwk] }],
  "fixtures/platform/error-capability-off.response.accept.json": ["message", "platform.error.response", { error: "capability_off" }],
  "fixtures/platform/error-contract-unsupported.response.accept.json": ["message", "platform.error.response", { error: "contract_unsupported" }],
  "fixtures/platform/error-phone-unknown.response.accept.json": ["message", "platform.error.response", { error: "phone_unknown" }],
  "fixtures/platform/error-phone-revoked.response.accept.json": ["message", "platform.error.response", { error: "phone_revoked" }],
  "fixtures/platform/error-bad-signature.response.accept.json": ["message", "platform.error.response", { error: "bad_signature" }],
  "fixtures/platform/error-host-unknown.response.accept.json": ["message", "platform.error.response", { error: "host_unknown" }],
  "fixtures/platform/error-host-revoked.response.accept.json": ["message", "platform.error.response", { error: "host_revoked" }],
  "fixtures/platform/error-host-restricted.response.accept.json": ["message", "platform.error.response", { error: "host_restricted" }],
  "fixtures/platform/error-host-unavailable.response.accept.json": ["message", "platform.error.response", { error: "host_unavailable" }],
  "fixtures/platform/error-not-paired.response.accept.json": ["message", "platform.error.response", { error: "not_paired" }],
  "fixtures/platform/error-rate-limited.response.accept.json": ["message", "platform.error.response", { error: "rate_limited" }],
  "fixtures/platform/error-unavailable.response.accept.json": ["message", "platform.error.response", { error: "unavailable" }],
  "fixtures/platform/error-unknown-code.response.reject.json": ["message", "platform.error.response", { error: "unlisted_code" }, "enum"],

  // Assertion
  "fixtures/assertion/header.accept.json": ["message", "assertion.header", BASE_HEADER],
  "fixtures/assertion/header-connect-typ.reject.json": ["message", "assertion.header", { ...BASE_HEADER, typ: "atum-relay-assertion+jwt" }, "const"],
  "fixtures/assertion/claims-read.accept.json": ["message", "assertion.claims", BASE_CLAIMS],
  "fixtures/assertion/claims-reply.accept.json": ["message", "assertion.claims", { ...BASE_CLAIMS, purpose: "reply", jti: JTI_REPLY }],
  "fixtures/assertion/claims-decide.accept.json": ["message", "assertion.claims", { ...BASE_CLAIMS, purpose: "decide", jti: JTI_DECIDE }],
  "fixtures/assertion/claims-read-aud-mismatch.reject.json": ["message", "assertion.claims", { ...BASE_CLAIMS, aud: `atum-work-phone:${MAC_ID_B}` }, "invariant"],
  "fixtures/assertion/claims-company-space.reject.json": ["message", "assertion.claims", { ...BASE_CLAIMS, space: "company" }, "const"],
  "fixtures/assertion/claims-overlong-lifetime.reject.json": ["message", "assertion.claims", { ...BASE_CLAIMS, exp: 1797140061 }, "invariant"],
  "fixtures/assertion/claims-exp-not-after-iat.reject.json": ["message", "assertion.claims", { ...BASE_CLAIMS, exp: 1797140000 }, "invariant"],

  // Door reads & cursors
  "fixtures/door/status-verified.response.accept.json": ["message", "door.status.response", { door: "atum.work-phone/1", visibility: "verified", projects: 2, granted: { reply: true, decide: true } }],
  "fixtures/door/status-unavailable.response.accept.json": ["message", "door.status.response", { door: "atum.work-phone/1", visibility: "unavailable", projects: 0, granted: { reply: false, decide: false } }],
  "fixtures/door/threads-list.query.accept.json": ["message", "door.threads.query", { group: "needs_you" }],
  "fixtures/door/threads-list-cursor.query.accept.json": ["message", "door.threads.query", { group: "needs_you", cursor: CURSOR_LIST_TOKEN }],
  "fixtures/door/threads-list-ifview.query.reject.json": ["message", "door.threads.query", { group: "needs_you", ifView: VIEW_LIST_TOKEN }, "forbidden_field"],
  "fixtures/door/threads-first-page.response.accept.json": ["message", "door.threads.first_page.response", { view: VIEW_LIST_TOKEN, counts: { needs_you: 1, running: 1, recent: 4 }, threads: [SAMPLE_ROW_NEEDS_YOU, SAMPLE_ROW_RUNNING, SAMPLE_ROW_FAILED, SAMPLE_ROW_IDLE], next: CURSOR_LIST_TOKEN }],
  "fixtures/door/threads-first-page-unchanged.response.reject.json": ["message", "door.threads.first_page.response", { view: VIEW_LIST_TOKEN, unchanged: true, counts: { needs_you: 1, running: 1, recent: 4 }, threads: [], next: null }, "forbidden_field"],
  "fixtures/door/threads-first-page-pending-mismatch.response.reject.json": ["message", "door.threads.first_page.response", { view: VIEW_LIST_TOKEN, counts: { needs_you: 1, running: 0, recent: 1 }, threads: [{ ...SAMPLE_ROW_NEEDS_YOU, pending: null, pendingCount: 0 }], next: null }, "variant"],
  "fixtures/door/threads-next-page.response.accept.json": ["message", "door.threads.next_page.response", { view: VIEW_LIST_TOKEN, threads: [SAMPLE_ROW_IDLE], next: null }],
  "fixtures/door/thread-detail.response.accept.json": [
    "message",
    "door.thread_detail.response",
    {
      view: VIEW_THREAD_TOKEN,
      thread: SAMPLE_ROW_NEEDS_YOU,
      items: [
        { id: "msg_01", at: "2026-12-13T07:58:00Z", type: "message", role: "owner", text: "Fix the failing parser test." },
        { id: "msg_02", at: "2026-12-13T07:58:20Z", type: "message", role: "assistant", text: "Inspecting the working tree before editing." },
        { id: "wrk_01", at: "2026-12-13T07:58:40Z", type: "work", kind: "file_read", status: "done" },
        { id: "req_cmd_01", at: "2026-12-13T07:59:30Z", type: "request", kind: "approval", status: "pending", decision: null, resolver: null, delivery: null, evidence: EVIDENCE_WIRE_1, questions: null, remote: { allow: true, deny: true, answer: false, reason: null } },
        { id: "req_file_02", at: "2026-12-13T07:59:45Z", type: "request", kind: "approval", status: "pending", decision: null, resolver: null, delivery: null, evidence: null, questions: null, remote: { allow: false, deny: true, answer: false, reason: "review_on_mac" } },
        { id: "req_q_01", at: "2026-12-13T07:59:50Z", type: "request", kind: "question", status: "pending", decision: null, resolver: null, delivery: null, evidence: null, questions: [SAMPLE_QUESTION_CLAUDE], remote: { allow: false, deny: false, answer: true, reason: null } },
        { id: "req_q_acp_02", at: "2026-12-13T07:59:55Z", type: "request", kind: "question", status: "pending", decision: null, resolver: null, delivery: null, evidence: null, questions: [SAMPLE_QUESTION_ACP], remote: { allow: false, deny: false, answer: false, reason: "review_on_mac" } },
      ],
      history: CURSOR_HISTORY_TOKEN,
      events: CURSOR_EVENTS_TOKEN,
      partial: true,
    },
  ],
  "fixtures/door/thread-detail-leaked-work-payload.response.reject.json": [
    "message",
    "door.thread_detail.response",
    {
      view: VIEW_THREAD_TOKEN,
      thread: SAMPLE_ROW_RUNNING,
      items: [{ id: "wrk_01", at: "2026-12-13T07:58:40Z", type: "work", kind: "command", status: "done", toolPayload: "secret" }],
      history: null,
      events: CURSOR_EVENTS_TOKEN,
      partial: false,
    },
    "forbidden_field",
  ],
  "fixtures/door/thread-history.response.accept.json": ["message", "door.thread_history.response", { view: VIEW_THREAD_TOKEN, items: [{ id: "msg_00", at: "2026-12-13T07:50:00Z", type: "message", role: "owner", text: "Earlier prompt." }], history: null }],
  "fixtures/door/events.response.accept.json": [
    "message",
    "door.events.response",
    {
      view: VIEW_THREAD_TOKEN,
      events: [
        { seq: 65, item: { id: "wrk_02", at: "2026-12-13T08:00:05Z", type: "work", kind: "command", status: "running" } },
        { seq: 66, row: SAMPLE_ROW_RUNNING },
      ],
      cursor: CURSOR_EVENTS_TOKEN,
    },
  ],
  "fixtures/door/events-empty.response.accept.json": ["message", "door.events.response", { view: VIEW_THREAD_TOKEN, events: [], cursor: CURSOR_EVENTS_TOKEN }],
  "fixtures/door/events-withdrawn.response.accept.json": ["message", "door.events.response", { withdrawn: true }],
  "fixtures/door/events-replaced.response.accept.json": ["message", "door.events.response", { replaced: true }],
  "fixtures/door/request-item-delivery-unknown.accept.json": [
    "message",
    "door.request_item",
    {
      id: "req_cmd_01",
      at: "2026-12-13T07:59:30Z",
      type: "request",
      kind: "approval",
      status: "resolved",
      decision: "allow_once",
      resolver: "this_phone",
      delivery: "unknown",
      evidence: EVIDENCE_WIRE_1,
      questions: null,
      remote: { allow: false, deny: false, answer: false, reason: null },
    },
  ],
  "fixtures/door/request-item-delivery-failed.accept.json": [
    "message",
    "door.request_item",
    {
      id: "req_cmd_01",
      at: "2026-12-13T07:59:30Z",
      type: "request",
      kind: "approval",
      status: "resolved",
      decision: "allow_once",
      resolver: "this_phone",
      delivery: "failed",
      evidence: EVIDENCE_WIRE_1,
      questions: null,
      remote: { allow: false, deny: false, answer: false, reason: null },
    },
  ],
  "fixtures/door/request-item-allow-without-evidence.reject.json": [
    "message",
    "door.request_item",
    {
      id: "req_cmd_01",
      at: "2026-12-13T07:59:30Z",
      type: "request",
      kind: "approval",
      status: "pending",
      decision: null,
      resolver: null,
      delivery: null,
      evidence: null,
      questions: null,
      remote: { allow: true, deny: true, answer: false, reason: null },
    },
    "variant",
  ],
  "fixtures/door/request-item-allow-with-review-reason.reject.json": [
    "message",
    "door.request_item",
    {
      id: "req_cmd_01",
      at: "2026-12-13T07:59:30Z",
      type: "request",
      kind: "approval",
      status: "pending",
      decision: null,
      resolver: null,
      delivery: null,
      evidence: EVIDENCE_WIRE_1,
      questions: null,
      remote: { allow: true, deny: true, answer: false, reason: "review_on_mac" },
    },
    "variant",
  ],
  "fixtures/door/request-item-answerable-with-review-reason.reject.json": [
    "message",
    "door.request_item",
    {
      id: "req_q_acp_02",
      at: "2026-12-13T07:59:55Z",
      type: "request",
      kind: "question",
      status: "pending",
      decision: null,
      resolver: null,
      delivery: null,
      evidence: null,
      questions: [SAMPLE_QUESTION_ACP],
      remote: { allow: false, deny: false, answer: true, reason: "review_on_mac" },
    },
    "variant",
  ],
  "fixtures/door/cursor-list.payload.accept.json": ["message", "door.cursor.payload", CURSOR_LIST_PAYLOAD],
  "fixtures/door/cursor-history.payload.accept.json": ["message", "door.cursor.payload", CURSOR_HISTORY_PAYLOAD],
  "fixtures/door/cursor-events.payload.accept.json": ["message", "door.cursor.payload", CURSOR_EVENTS_PAYLOAD],
  "fixtures/door/cursor-missing-rev.payload.reject.json": [
    "message",
    "door.cursor.payload",
    { ...CURSOR_EVENTS_PAYLOAD, view: { processEpoch: PROCESS_EPOCH, settingsGen: 5, scopeGen: 9, chainDigest: CHAIN_DIGEST } },
    "variant",
  ],

  // Door signed mutations + Astra R3 note #1 fixtures
  "fixtures/door/reply.request.accept.json": ["message", "door.reply.request", { envelope: REPLY_ENVELOPE, sig: SIGS.reply, text: REPLY_TEXT }],
  "fixtures/door/reply-forbidden-mode.request.reject.json": ["message", "door.reply.request", { envelope: REPLY_ENVELOPE, sig: SIGS.reply, text: REPLY_TEXT, mode: "auto" }, "forbidden_field"],
  "fixtures/door/reply-started.response.accept.json": ["message", "door.reply.response", { recorded: { state: "started", messageId: MSG_ID, at: "2026-12-13T08:00:11Z" } }],
  "fixtures/door/reply-queued.response.accept.json": ["message", "door.reply.response", { recorded: { state: "queued", messageId: MSG_ID, at: "2026-12-13T08:00:11Z" } }],
  "fixtures/door/reply-accepted-pruned-unknown.response.accept.json": ["message", "door.reply.response", { outcome: "unknown", committed: true, reason: "events_pruned" }],
  "fixtures/door/answer.request.accept.json": ["message", "door.answer.request", { envelope: ANSWER_ENVELOPE, sig: SIGS.answer, answers: ANSWERS_OBJ }],
  "fixtures/door/answer-mixed-selected-custom.request.reject.json": ["message", "door.answer.request", { envelope: ANSWER_ENVELOPE, sig: SIGS.answer, answers: { q_targets: { selected: [0], custom: "mixed" } } }, "variant"],
  "fixtures/door/answer.response.accept.json": ["message", "door.answer.response", { recorded: { at: "2026-12-13T08:00:21Z" }, delivery: "pending" }],
  "fixtures/door/answer-accepted-pruned-unknown.response.accept.json": ["message", "door.answer.response", { outcome: "unknown", committed: true, reason: "events_pruned" }],
  "fixtures/door/challenge.request.accept.json": ["message", "door.challenge.request", {}],
  "fixtures/door/challenge-with-evidence.response.accept.json": ["message", "door.challenge.response", { challenge: CHALLENGE_B64, evidenceSha256: EVIDENCE_WIRE_1.sha256, expiresAt: 1797140150 }],
  "fixtures/door/challenge-null-evidence.response.accept.json": ["message", "door.challenge.response", { challenge: CHALLENGE_B64, evidenceSha256: null, expiresAt: 1797140150 }],
  "fixtures/door/decision-allow.request.accept.json": ["message", "door.decision.request", { envelope: DECISION_ALLOW_ENVELOPE, sig: SIGS.decisionAllow }],
  "fixtures/door/decision-deny-evidence.request.accept.json": ["message", "door.decision.request", { envelope: DECISION_DENY_EVIDENCE_ENVELOPE, sig: SIGS.decisionDenyEvidence }],
  "fixtures/door/decision-deny-null-evidence.request.accept.json": ["message", "door.decision.request", { envelope: DECISION_DENY_NULL_ENVELOPE, sig: SIGS.decisionDenyNull }],
  "fixtures/door/decision-deny-prompt-cancelled.request.accept.json": ["message", "door.decision.request", { envelope: DECISION_DENY_CANCELLED_ENVELOPE, sig: SIGS.decisionDenyCancelled }],
  "fixtures/door/decision-allow-null-evidence.request.reject.json": ["message", "door.decision.request", { envelope: { ...DECISION_ALLOW_ENVELOPE, evidenceSha256: null }, sig: SIGS.decisionAllow }, "variant"],
  "fixtures/door/decision-allow-prompt-cancelled.request.reject.json": ["message", "door.decision.request", { envelope: { ...DECISION_ALLOW_ENVELOPE, cause: "prompt_cancelled" }, sig: SIGS.decisionAllow }, "variant"],
  "fixtures/door/decision-overlong-ttl.request.reject.json": ["message", "door.decision.request", { envelope: { ...DECISION_ALLOW_ENVELOPE, exp: 1797140151 }, sig: SIGS.decisionAllow }, "invariant"],
  "fixtures/door/decision-exp-not-after-iat.request.reject.json": ["message", "door.decision.request", { envelope: { ...DECISION_ALLOW_ENVELOPE, exp: 1797140030 }, sig: SIGS.decisionAllow }, "invariant"],
  "fixtures/door/decision-recorded-pending.response.accept.json": ["message", "door.decision.response", { recorded: { decision: "allow_once", at: "2026-12-13T08:00:31Z" }, delivery: "pending" }],
  "fixtures/door/decision-accepted-pruned-unknown.response.accept.json": ["message", "door.decision.response", { outcome: "unknown", committed: true, reason: "events_pruned" }],
  "fixtures/door/error-already-resolved-this-phone.response.accept.json": ["message", "door.error.response", { error: "already_resolved", decision: "allow_once", resolver: "this_phone" }],
  "fixtures/door/error-already-resolved-elsewhere.response.accept.json": ["message", "door.error.response", { error: "already_resolved", decision: "other", resolver: "elsewhere" }],
  "fixtures/door/error-rejected-receipt-refusal.response.accept.json": ["message", "door.error.response", { error: "already_resolved", decision: "deny", resolver: "elsewhere" }],
  "fixtures/door/error-answer-unsupported.response.accept.json": ["message", "door.error.response", { error: "answer_unsupported" }],
  "fixtures/door/error-bad-signature.response.accept.json": ["message", "door.error.response", { error: "bad_signature" }],
  "fixtures/door/error-body-too-large.response.accept.json": ["message", "door.error.response", { error: "body_too_large" }],
  "fixtures/door/error-challenge-expired.response.accept.json": ["message", "door.error.response", { error: "challenge_expired" }],
  "fixtures/door/error-contract-unsupported.response.accept.json": ["message", "door.error.response", { error: "contract_unsupported" }],
  "fixtures/door/error-cursor-stale.response.accept.json": ["message", "door.error.response", { error: "cursor_stale" }],
  "fixtures/door/error-evidence-changed.response.accept.json": ["message", "door.error.response", { error: "evidence_changed" }],
  "fixtures/door/error-evidence-required.response.accept.json": ["message", "door.error.response", { error: "evidence_required" }],
  "fixtures/door/error-grant-revoked.response.accept.json": ["message", "door.error.response", { error: "grant_revoked" }],
  "fixtures/door/error-idempotency-conflict.response.accept.json": ["message", "door.error.response", { error: "idempotency_conflict" }],
  "fixtures/door/error-invalid-answer.response.accept.json": ["message", "door.error.response", { error: "invalid_answer" }],
  "fixtures/door/error-not-available.response.accept.json": ["message", "door.error.response", { error: "not_available" }],
  "fixtures/door/error-purpose-denied.response.accept.json": ["message", "door.error.response", { error: "purpose_denied" }],
  "fixtures/door/error-unavailable.response.accept.json": ["message", "door.error.response", { error: "unavailable" }],
  "fixtures/door/error-view-changed.response.accept.json": ["message", "door.error.response", { error: "view_changed" }],
  "fixtures/door/error-visibility-unavailable.response.accept.json": ["message", "door.error.response", { error: "visibility_unavailable" }],
  "fixtures/door/error-already-resolved-missing-resolver.response.reject.json": ["message", "door.error.response", { error: "already_resolved" }, "variant"],

  // State machine sequences
  "fixtures/machines/challenge-consume.sequence.accept.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "consumed", event: "decision_recorded" }] }],
  "fixtures/machines/challenge-expire.sequence.accept.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "expired", event: "ttl_elapsed" }] }],
  "fixtures/machines/challenge-void-view.sequence.accept.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "voided", event: "view_changed" }] }],
  "fixtures/machines/challenge-void-settled.sequence.accept.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "voided", event: "request_settled" }] }],
  "fixtures/machines/challenge-replay-consumed.sequence.reject.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "consumed", event: "decision_recorded" }, { from: "consumed", to: "consumed", event: "decision_recorded" }] }, "transition"],
  "fixtures/machines/challenge-use-after-expired.sequence.reject.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "expired", event: "ttl_elapsed" }, { from: "expired", to: "consumed", event: "decision_recorded" }] }, "transition"],
  "fixtures/machines/challenge-use-after-void.sequence.reject.json": ["machine", "challenge_lifecycle", { steps: [{ from: "live", to: "voided", event: "view_changed" }, { from: "voided", to: "consumed", event: "decision_recorded" }] }, "transition"],

  // Cross-language vectors
  "fixtures/vectors/signatures.vectors.json": ["message", "vector.signatures", signaturesVector],
  "fixtures/vectors/pairing-code.vectors.json": ["message", "vector.pairing_code", pairingCodeVector],
  "fixtures/vectors/approval-evidence.vectors.json": ["message", "vector.approval_evidence", approvalEvidenceVector],
  "fixtures/vectors/assertion-conformance.vectors.json": ["message", "vector.assertion_conformance", assertionConformanceVector],
  "fixtures/vectors/question-answers.vectors.json": ["message", "vector.question_answers", questionAnswersVector],
  "fixtures/vectors/receipt-recovery.vectors.json": ["message", "vector.receipt_recovery", receiptRecoveryVector],
};

const outputs = new Map();
const fixtures = [];

// Fixtures that carry exact wire-signed JSON substrings are written compactly so the raw embedded
// byte slice matches envelope.*Sha256 byte-for-byte without re-serialization (§9.5).
const COMPACT_WIRE_FIXTURES = new Set(["fixtures/door/answer.request.accept.json"]);

for (const file of Object.keys(fixtureTable).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) {
  const [kind, name, body, violation] = fixtureTable[file];
  outputs.set(file, COMPACT_WIRE_FIXTURES.has(file) ? Buffer.from(JSON.stringify(body) + "\n", "utf8") : jsonBuf(body));
  fixtures.push({
    file,
    [kind]: name,
    expect: violation ? "reject" : "accept",
    ...(violation ? { violation } : {}),
  });
}

// Verify raw byte slice of `"answers":{...}` inside answer.request.accept.json hashes to envelope.answersSha256
{
  const rawWire = outputs.get("fixtures/door/answer.request.accept.json").toString("utf8");
  const marker = '"answers":';
  const start = rawWire.indexOf(marker) + marker.length;
  assert.ok(start > marker.length && rawWire[start] === "{", "answers marker missing in answer.request.accept.json");
  let depth = 0;
  let inStr = false;
  let esc = false;
  let end = -1;
  for (let i = start; i < rawWire.length; i += 1) {
    const ch = rawWire[i];
    if (inStr) {
      if (esc) esc = false;
      else if (ch === "\\") esc = true;
      else if (ch === '"') inStr = false;
    } else if (ch === '"') {
      inStr = true;
    } else if (ch === "{") {
      depth += 1;
    } else if (ch === "}") {
      depth -= 1;
      if (depth === 0) { end = i + 1; break; }
    }
  }
  assert.ok(end > start, "unterminated answers JSON object");
  const literalAnswersSlice = rawWire.slice(start, end);
  assert.equal(sha256Hex(literalAnswersSlice), ANSWER_ENVELOPE.answersSha256, "raw answers slice digest mismatch");
}

outputs.set("README.md", Buffer.from(readText(new URL("readme-1.md", import.meta.url)), "utf8"));

const packFiles = ["contract.json", ...outputs.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

const contract = {
  contract_id: "atum.work-phone",
  version: 1,
  status: "frozen",
  row: "RD-7 Work on iPhone (read, approve, reply) — Rev 3 Final + Astra R3 implementation notes",
  pack_files: packFiles,
  require_reject_per_invariant: true,
  require_illegal_transition_per_machine: true,
  parameters: {
    contract_header: "x-atum-work-phone-contract",
    contract_header_value: "1",
    auth_scheme: "AtumWorkPhone",
    assertion_typ: "atum-work-phone+jwt",
    door_prefix: "/atum/phone/v1",
    max_active_phones_per_owner: 8,
    door_request_max_bytes: 65536,
    door_response_max_bytes: 262144,
    reply_text_max_utf8_bytes: 16384,
    list_page_size: 30,
    events_wait_max_seconds: 25,
    events_replay_max_events: 128,
    events_replay_max_bytes: 1048576,
    assertion_lifetime_max_seconds: 60,
    clock_skew_tolerance_seconds: 30,
    challenge_ttl_seconds: 120,
    host_statement_ttl_ms: 900000,
    phone_view_max_age_seconds: 90,
    pairing_code_digits: 6,
    pairing_code_modulus: 1000000,
    action_record_min_retention_days: 7,
    visibility_chain_max_depth: 32,
  },
  directions,
  types,
  messages,
  invariants,
  state_machines,
  fixtures,
};

outputs.set("contract.json", jsonBuf(contract));

const digest = createHash("sha256");
for (const name of packFiles) {
  const pathBytes = Buffer.from(name, "utf8");
  const body = outputs.get(name);
  const pathLen = Buffer.alloc(4);
  const bodyLen = Buffer.alloc(8);
  pathLen.writeUInt32BE(pathBytes.length, 0);
  bodyLen.writeBigUInt64BE(BigInt(body.length), 0);
  digest.update(pathLen).update(pathBytes).update(bodyLen).update(body);
}
const pin = digest.digest("hex");
outputs.set("PINNED-SHA256", Buffer.from(`${pin}\n`, "utf8"));

const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  const fileUrl = new URL(name, target);
  if (checking) {
    assert.deepEqual(readFileSync(fileUrl), body, `drift in spec/work-phone/v1/${name}`);
  } else {
    mkdirSync(new URL("./", fileUrl), { recursive: true });
    writeFileSync(fileUrl, body);
  }
}

console.log(`OK work-phone v1 pack ${checking ? "matches" : "written"} sha256=${pin} fixtures=${fixtures.length}`);
