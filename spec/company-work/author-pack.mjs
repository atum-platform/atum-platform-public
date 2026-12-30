#!/usr/bin/env node
// Author or --check the frozen spec/company-work/v1 (atum.company-work/1) contract pack.
// Verifies every committed software test-key P-256 P1363 / Ed25519 signature, JWT,
// Ajv 2020 JSON Schema + x-atum-invariants, and deterministic PINNED-SHA256 digest.
import assert from "node:assert/strict";
import { createHash, createPublicKey, verify } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import * as cw from "../../packages/protocol/dist/esm/company-work.js";

const require = createRequire(new URL("../../packages/protocol/package.json", import.meta.url));
const rootRequire = createRequire(new URL("../../package.json", import.meta.url));
const { z } = require("zod");
const Ajv2020 = rootRequire("ajv/dist/2020");

const target = new URL("v1/", import.meta.url);
const readText = (url) => readFileSync(url, "utf8");
const jsonBuf = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");
const sha256Hex = (input) =>
  createHash("sha256").update(input, typeof input === "string" ? "utf8" : undefined).digest("hex");
const sha256B64u = (input) =>
  createHash("sha256").update(input, typeof input === "string" ? "utf8" : undefined).digest("base64url");

function sortedJson(value) {
  if (value === null || typeof value !== "object") return JSON.stringify(value);
  if (Array.isArray(value)) return `[${value.map(sortedJson).join(",")}]`;
  const keys = Object.keys(value).filter((k) => value[k] !== undefined).sort();
  return `{${keys.map((k) => `${JSON.stringify(k)}:${sortedJson(value[k])}`).join(",")}}`;
}

function signedBytes(domain, payload) {
  return Buffer.from(`atum.company-work.v1\0${domain}\0${sortedJson(payload)}`, "utf8");
}

function verifyP256Spki(spkiB64u, domain, payload, sigB64u) {
  const pub = createPublicKey({ key: Buffer.from(spkiB64u, "base64url"), format: "der", type: "spki" });
  return verify(
    "sha256",
    signedBytes(domain, payload),
    { key: pub, dsaEncoding: "ieee-p1363" },
    Buffer.from(sigB64u, "base64url"),
  );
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

// ---------------------------------------------------------------------------
// Committed software test-only public keys & precomputed real signatures
// (ZERO private keys committed!)
// ---------------------------------------------------------------------------

const TEST_KEYS = {
  desktopIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE5LMYRKAIZ30EXYQ2V2CxhgepsdQkxM3QN4hXLHi8xpmRfLd3lkWnwiSBSittBHgzbgJrg8JTpHep2Edt3Hv6KQ",
    kid: "VPD60sQ60IiTvwlEmzgIGGuBupnAP9AlE8En_UZCwOQ",
    jwk: {
      kty: "EC",
      crv: "P-256",
      x: "5LMYRKAIZ30EXYQ2V2CxhgepsdQkxM3QN4hXLHi8xpk",
      y: "kXy3d5ZFp8IkgUorbQR4M24Ca4PCU6R3qdhHbdx7-ik",
    },
  },
  desktopApproval: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEGb8geojlkBa9lC-9c7rjW5n-3DzqyLik2TgVg6l8Dp7wpPgJzB1wM8-3mbLBOo3nN0yYs6g_oim3IssaTKUIBw",
    kid: "lnBNJmHJgn_fizVLy9Ykh9ieS7f3kuMdNZLYe-Ifm_I",
    jwk: {
      kty: "EC",
      crv: "P-256",
      x: "Gb8geojlkBa9lC-9c7rjW5n-3DzqyLik2TgVg6l8Dp4",
      y: "8KT4CcwdcDPPt5mywTqN5zdMmLOoP6IptyLLGkylCAc",
    },
  },
  phoneIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEha4UYMs9saSAXVVrujmW4dz9SFH-QAtc9e9le4wwKcair3LqeutZOyL6iYaOyA6LBgAZy_QNkdgO5lgPqlM0vg",
    kid: "Z2Yd0rxQvR7WkG2j8YbClIT4-OS0ZDPL91c6YtftTRc",
    jwk: {
      kty: "EC",
      crv: "P-256",
      x: "ha4UYMs9saSAXVVrujmW4dz9SFH-QAtc9e9le4wwKcY",
      y: "oq9y6nrrWTsi-omGjsgOiwYAGcv0DZHYDuZYD6pTNL4",
    },
  },
  hostIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEUzrIQRCA4v3eMqIb1p6miH_6H43jTNNVcA7ZqpQlH8yNVBNOEqYb1AFJnvpe4BcYks9DSVLIpEJz6lCv0_Qk_g",
    kid: "toqmhe50J_eTXNlXPh43qB2QvLbXpva09NONTn3LwSI",
    jwk: {
      kty: "EC",
      crv: "P-256",
      x: "UzrIQRCA4v3eMqIb1p6miH_6H43jTNNVcA7ZqpQlH8w",
      y: "jVQTThKmG9QBSZ76XuAXGJLPQ0lSyKRCc-pQr9P0JP4",
    },
  },
  otherMacIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEk2lyer8Twrcq_Bk8_TjFSGDie7-WZZfgqKbv9qOccvGwvY2y-KTqBSadpWh7XLVEfWaYDRX1tzNG_osn1n8-Ug",
    kid: "TXk-PAAmBf7L-DGGQUkz4QYCgfBl7oikdUcnFCZvHjM",
    jwk: {
      kty: "EC",
      crv: "P-256",
      x: "k2lyer8Twrcq_Bk8_TjFSGDie7-WZZfgqKbv9qOccvE",
      y: "sL2Nsvik6gUmnaVoe1y1RH1mmA0V9bczRv6LJ9Z_PlI",
    },
  },
  claimantIdentity: {
    spkiB64u: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAExy4tFzQCjBFeDqPhZ7mdMhLfAjb_Re3dJ_IWHgwhq2IpCZgrSLduZHDDWwIF-a5FTmplHVWGJEsTfK_pdbrXQw",
    kid: "PTX2y4XFY20c4arp9qGeZ9VXuGcGvZ8n6N_5LXt8ddQ",
    jwk: {
      kty: "EC",
      crv: "P-256",
      x: "xy4tFzQCjBFeDqPhZ7mdMhLfAjb_Re3dJ_IWHgwhq2I",
      y: "KQmYK0i3bmRww1sCBfmuRU5qZR1VhiRLE3yv6XW610M",
    },
  },
  envEd25519: {
    spkiB64u: "MCowBQYDK2VwAyEAUSsJp8-iHBJo9aKewVP_WWzh24WcEvvLq3e9HLVWtIk",
    pem: "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAUSsJp8+iHBJo9aKewVP/WWzh24WcEvvLq3e9HLVWtIk=\n-----END PUBLIC KEY-----",
    kid: "rYCT0b-w0_IcFYdEglhil4-zgxWRDss4uhAN8OMJjvs",
    jwk: {
      kty: "OKP",
      crv: "Ed25519",
      x: "USsJp8-iHBJo9aKewVP_WWzh24WcEvvLq3e9HLVWtIk",
      kid: "rYCT0b-w0_IcFYdEglhil4-zgxWRDss4uhAN8OMJjvs",
      alg: "EdDSA",
      use: "sig",
    },
  },
  assertionEd25519: {
    spkiB64u: "MCowBQYDK2VwAyEADnJtOpFArMQ82FcU2ac250eLhP4VZOFmOcaDQShmK4Y",
    pem: "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEADnJtOpFArMQ82FcU2ac250eLhP4VZOFmOcaDQShmK4Y=\n-----END PUBLIC KEY-----",
    kid: "VjdyI7ZhZrL7AxXeQ4z-Yi2IHUEzqhazeBogRLX7FMw",
    jwk: {
      kty: "OKP",
      crv: "Ed25519",
      x: "DnJtOpFArMQ82FcU2ac250eLhP4VZOFmOcaDQShmK4Y",
      kid: "VjdyI7ZhZrL7AxXeQ4z-Yi2IHUEzqhazeBogRLX7FMw",
      alg: "EdDSA",
      use: "sig",
    },
  },
};

for (const [name, key] of Object.entries(TEST_KEYS)) {
  assert.equal(sha256B64u(Buffer.from(key.spkiB64u, "base64url")), key.kid, `kid mismatch for ${name}`);
}

const SIGS = {
  mint: "yM0TCeV9h5tFaSZAiK3Vv-_z5j52pOXL6uY4LiGihaJXM5thYgjfYlYIUxikZ1WwInFAIGIORonF8wlTWIaLcQ",
  designateFirst: "lUgzRPXJ539QyxDdIjlKYNX3isOKyWhUZqabm05vLPQkffRVYw_RyB4k2U0U43QloLItnLA4z8bmOMnn2AX8AQ",
  designateResume: "RjPJ8RCpsvubvYy7rF7BMMNXKLDOqm9b5zBzfDJbD37ygK7ph18MmOPLBBliR2M9oh-47VRUhB4YGXMs9BpJRA",
  hostStatement: "RA_Gi1W0NHr9ALPI7DbV8v2yA2-x3ntgm1xsqpHyGkOj_TfvA6-Yy0fQKzKDyrudetcrTdM4bcakbb71vb6yvw",
  hostStatementEnvSig: "aLjDLFkzkOjuqJRsXTTK7YL967D3CfjnA0YRARS5vFzcWoo_TJwgT18dU3frOTy0E27RJBS_Gyp2pbj7BzhBAA",
  cleanupClaimSeal: "Bujuz13rbx4KaXCRJ09Jp_Lifag9Qh3BaiUjPz-42OmsFIZB2JovhESUo1Wz4JkmQYfbyUWNSzmIOo3GCWmuWw",
  cleanupClaimErase: "IiWa4m2HT1-XORFktQ9KjOFhW-HlqA3W6mpORTf7o2NFalv0S_0kj0-o-q6hxQufAIkZ1x-djZX7N8eNIPLf8w",
  cleanupReceiptSeal: "3lBF67jT1Y8CCp4i1e_V2nEyYjZ9ufePa47CZKURvefy39ewIvcbb-bMIE1sn9pZaMyHFvPq19dhm6NqocVmow",
  cleanupReceiptErase: "DzWi_5uxCslhjrOlm35tRsCqVIURHuvMdURoJcCOUtHLu7vjX4jX7qpxQopXZ_40QGJdve1iA-5fKex2kwvnTg",
  reply: "l_vPajfb9wGy-1swYL5M8j_YYu-xh-VcwX8DqeVuAj45Q94Lw8eHkGM37_DeDjRzUQwhUNZ2y9Gs30a3zCP-OQ",
  replyIos: "l5GMFg-gNos5yihUH0qMzoZ_tu84gEYwm9GtCty3T-d9k3bvlD94L_J8fgLM49lA5uOoPjjKsK7qEFbX8ZMSTw",
  denyEvidence: "JL6kfsMhxjK-0LMVrDiC7Bp7Rq5AxnwWr4Hha5jYTTiZ1D8oI5V0mHqHDBzUuaaXkdiQSdiOLkSB6lHoU4T-hg",
  denyNull: "C9eXFbDb6SG8xuslQQYpyQoA6FrBaUDKZdYDhqDgJvfggco1wxYd6T84E9FMxXjWS6O00B0SV4M_3bRV7W1q0A",
  stop: "VzktPlUV7i-KeljK_6ZsXl01CvkbxQRJCh7FfcYf7n7kxXxN4Rpn-EigyY7cNC8m8qvU52xs2ml8ccQcOYoMjg",
  allowOnceReserved: "fI_pppbtTz5YkllG6cgSY8SVfPgAwAkovNwWjeNFOzwTBYSvGqPaammwaBqamrPn3YQA5MB7fNVv8FAOGPCDuA",
  answerReserved: "xIjCHBv8iFK-wEB_jXO4Moa53q9wrKXPhlHrpgBr9w8RkBA2osQhA9ZJs1brzSKF8pLCEbBR_9uBkJMUpeOnOg",
};

const HOST_PROOF_SIGS = {
  company_work_host_statement_set: {
    sig: "smAkopVSOfYJxZF_r7zvLLcJvNzn7qrSAggPYsama7NnPyHK3oNFLISqMrO41u7E37nVMxd8Ba5OACog9Vioyg",
    wrongMacSig: "YWvuz2bGIftRLnW50XbyRvSY85BOsne4iwyc-2HrGI-j00OiJAVh5wNWvcdvtGoO3E4mSkY_Y7_gMSGhnZWd7w",
  },
  company_work_host_sync: {
    sig: "3aio7SLC1BFGFC9NTIuwSbHq-dZFSdtadXfWMsDm-ILKVlG83DUO67pgLYJLK-R7NX1M2VlH_8H4t5bRvtNSAg",
    wrongMacSig: "tzFcYnXMcQ7enr7hYNBXJ-JPqLlU5vy77I2K2OrnqeNfpSgy-9N7qCCO9a78mvTXjq1bYOxTx3Qas47elo3vjw",
  },
  company_work_ticket_redeem: {
    sig: "UqPXi4eFXHLU6NVSBWoCb7lRr1nIhwWomKQQtRr8OgfZ30vCYe_x9CF-CxzTU2M0D-GN-z9TicmKbj5yndVRtQ",
    wrongMacSig: "fL-Ln-M9hQbv-uDt1QiaO8a1q5yyggbBHLv5gvIKXjqpa3fBGbBoI10hmZYpgwxfOAiXTW24pEy5540TU7DIQA",
  },
  company_work_ticket_settle: {
    sig: "ckLDEU-ftmx2krk_8MIaecxLisTI5X1NoEMHj-coyouhxoZLhhlMjtphX7r8O_Tcyu9oIC5DyOEUHRiCEj2GEg",
    wrongMacSig: "ac6QNAh1rGeiQbchY3A5dbf0R9tOQAyXFMoCgcYyJkxbcHY1jlDTDksZ04ZnAkyV63lDfZGBTDLFhhwl31viJw",
  },
  company_work_run_open: {
    sig: "zqItUiSj2EH7VscjN4aa-QW4bNmlbbKzGjIZEjCns_8V0qh40iWath6sNFLpoRXeYpaTEqDm4XLMDdM5yhKpng",
    wrongMacSig: "SpyZazo33_oUPqh_JyZceJzaMrtnpEYFTvK0rrJfoOva_CCrmEYC1xQAxkMAjy8FrNXf6PqtyECnczICxqmpqQ",
  },
  company_work_run_close: {
    sig: "onHjSEpKwNHMJJkg1meF9bslbfgkeC425IIu7B2o8DGbW5r4IvLW9t_eR1ud6-mqfvijmYCoOXzAgt5KumdAGg",
    wrongMacSig: "pkIwXXFag4_gWYgK8gkbMDqr4OkkODorQK4m8tYWvk10I2s0FP6crJ9ly5B4NaWFfFLTKnEbjrsVHqMBbYsUow",
  },
};

const JWTS = {
  read: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0tY29tcGFueS13b3JrK2p3dCIsImtpZCI6IlZqZHlJN1poWnJMN0F4WGVRNHotWWkySUhVRXpxaGF6ZUJvZ1JMWDdGTXcifQ.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLWNvbXBhbnktd29yazpjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJzdWIiOiJtcmVmX2FsaWNlX2NvbXBhbnlfd29ya190ZXN0XzAwMDAwMDAwMDAwMDAxIiwiaWF0IjoxNzk3MjAwMDAwLCJleHAiOjE3OTcyMDAwNjAsImp0aSI6ImNkMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsInNwYWNlIjoiY29tcGFueSIsInB1cnBvc2UiOiJyZWFkIiwiY29tcGFueSI6ImMxMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImNnZW4iOjQxLCJpbmMiOjMsImhvc3QiOnsiaWQiOiJjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJlcG9jaCI6MywibGluayI6MTJ9LCJkZXNpZ25hdGlvbiI6eyJpZCI6ImMzMzMzMzMzLTMzMzMtNDMzMy04MzMzLTMzMzMzMzMzMzMzMyIsImVwb2NoIjoyLCJhZ2VuIjo1fSwiZW52IjoiYzc3Nzc3NzctNzc3Ny00Nzc3LTg3NzctNzc3Nzc3Nzc3Nzc3IiwiYXV0aG9yaXR5IjoicmVwbHkiLCJjbGllbnQiOnsia2luZCI6ImRlc2t0b3AiLCJpZCI6ImM2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2MSIsImVwb2NoIjo0LCJqa3QiOiJWUEQ2MHNRNjBJaVR2d2xFbXpnSUdHdUJ1cG5BUDlBbEU4RW5fVVpDd09RIn19.fw0QLbT1cuRuKhwsgcUgxzvu1-zX42AB8Z3ghHVm-q14KK47ZPPnU50yZ7t7RoX5mPWZ5c7ZI8hmT573p_OkDw",
  reply: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0tY29tcGFueS13b3JrK2p3dCIsImtpZCI6IlZqZHlJN1poWnJMN0F4WGVRNHotWWkySUhVRXpxaGF6ZUJvZ1JMWDdGTXcifQ.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLWNvbXBhbnktd29yazpjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJzdWIiOiJtcmVmX2FsaWNlX2NvbXBhbnlfd29ya190ZXN0XzAwMDAwMDAwMDAwMDAxIiwiaWF0IjoxNzk3MjAwMDAwLCJleHAiOjE3OTcyMDAxMjAsImp0aSI6ImNkMjIyMjIyLTIyMjItNDIyMi04MjIyLTIyMjIyMjIyMjIyMSIsInNwYWNlIjoiY29tcGFueSIsInB1cnBvc2UiOiJSZXBseSIsImNvbXBhbnkiOiJjMTExMTExMS0xMTExLTQxMTEtODExMS0xMTExMTExMTExMTEiLCJjZ2VuIjo0MSwiaW5jIjozLCJob3N0Ijp7ImlkIjoiYzU1NTU1NTUtNTU1NS00NTU1LTg1NTUtNTU1NTU1NTU1NTUxIiwiZXBvY2giOjMsImxpbmsiOjEyfSwiZGVzaWduYXRpb24iOnsiaWQiOiJjMzMzMzMzMy0zMzMzLTQzMzMtODMzMy0zMzMzMzMzMzMzMzMiLCJlcG9jaCI6MiwiYWdlbiI6NX0sImVudiI6ImM3Nzc3Nzc3LTc3NzctNDc3Ny04Nzc3LTc3Nzc3Nzc3Nzc3NyIsImF1dGhvcml0eSI6InJlcGx5IiwiY2xpZW50Ijp7ImtpbmQiOiJkZXNrdG9wIiwiaWQiOiJjNjY2NjY2Ni02NjY2LTQ2NjYtODY2Ni02NjY2NjY2NjY2NjEiLCJlcG9jaCI6NCwiamt0IjoiVlBENjBzUTYwSWlUdndsRW16Z0lHR3VCdXBuQVA5QWxFOEVuX1VaQ3dPUSJ9LCJhY3QiOnsidGlja2V0IjoiY2IxMTExMTEtMTExMS00MTExLTgxMTEtMTExMTExMTExMTExIiwiYWN0aW9uSWQiOiJjYTExMTExMS0xMTExLTQxMTEtODExMS0xMTExMTExMTExMTEiLCJkaWdlc3QiOiJlNGYyN2ExNmViMzI3ZTM0ZWVhYzAyNjdiZWMzYTEzODliYjcyYjBhZDM5YzdjY2ZkNjQ1NjllNjQ0YmJkZmRiIn0sImFjdG9yIjp7InJlZiI6Im1yZWZfYWxpY2VfY29tcGFueV93b3JrX3Rlc3RfMDAwMDAwMDAwMDAwMDEiLCJyb2xlIjoibWVtYmVyIiwiYXV0aG9yaXR5IjoicmVwbHkifSwiY25mIjp7InB1cnBvc2UiOiJpZGVudGl0eSIsImprdCI6IlZQRDYwc1E2MElpVHZ3bEVtemdJR0d1QnVwbkFQOUFsRThFbl9VWkN3T1EiLCJqd2siOnsia3R5IjoiRUMiLCJjcnYiOiJQLTI1NiIsIngiOiI1TE1ZUktBSVozMEVYWVEyVjJDeGhnZXBzZFFreE0zUU40aFhMSGk4eHBrIiwieSI6ImtYeTNkNVpGcDhJa2dVb3JiUVI0TTI0Q2E0UENVNlIzcWRoSGJkeDctaWsifX0sInN0YW1wZWRBdCI6IjIwMjYtMTItMTRUMDE6MDA6MDBaIn0.UqDQA4iLN2o5gQMr6-_B9ocZRlgeX_0FT-PkiZ_pGfyVGKK2BEcY5eWToTbSPV_is0ZsYJHTYRhRgrmgH6IkAw",
  deny: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0tY29tcGFueS13b3JrK2p3dCIsImtpZCI6IlZqZHlJN1poWnJMN0F4WGVRNHotWWkySUhVRXpxaGF6ZUJvZ1JMWDdGTXcifQ.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLWNvbXBhbnktd29yazpjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJzdWIiOiJtcmVmX2FsaWNlX2NvbXBhbnlfd29ya190ZXN0XzAwMDAwMDAwMDAwMDAxIiwiaWF0IjoxNzk3MjAwMDAwLCJleHAiOjE3OTcyMDAxMjAsImp0aSI6ImNkMjIyMjIyLTIyMjItNDIyMi04MjIyLTIyMjIyMjIyMjIyMiIsInNwYWNlIjoiY29tcGFueSIsInB1cnBvc2UiOiJEZW55IiwiY29tcGFueSI6ImMxMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImNnZW4iOjQxLCJpbmMiOjMsImhvc3QiOnsiaWQiOiJjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJlcG9jaCI6MywibGluayI6MTJ9LCJkZXNpZ25hdGlvbiI6eyJpZCI6ImMzMzMzMzMzLTMzMzMtNDMzMy04MzMzLTMzMzMzMzMzMzMzMyIsImVwb2NoIjoyLCJhZ2VuIjo1fSwiZW52IjoiYzc3Nzc3NzctNzc3Ny00Nzc3LTg3NzctNzc3Nzc3Nzc3Nzc3IiwiYXV0aG9yaXR5IjoicmVwbHkiLCJjbGllbnQiOnsia2luZCI6ImRlc2t0b3AiLCJpZCI6ImM2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2MSIsImVwb2NoIjo0LCJqa3QiOiJWUEQ2MHNRNjBJaVR2d2xFbXpnSUdHdUJ1cG5BUDlBbEU4RW5fVVpDd09RIn0sImFjdCI6eyJ0aWNrZXQiOiJjYjIyMjIyMi0yMjIyLTQyMjItODIyMi0yMjIyMjIyMjIyMjEiLCJhY3Rpb25JZCI6ImNhMjIyMjIyLTIyMjItNDIyMi04MjIyLTIyMjIyMjIyMjIyMSIsImRpZ2VzdCI6IjI0NjlhYzcxNTRjNWI3Mjk1ODhhNWE0YTZlNmExNDc3ZmZlYzNiOGY2ODA4OGIzOWNiYjQ1YTg5ZGRjODQ2YmEifSwiYWN0b3IiOnsicmVmIjoibXJlZl9hbGljZV9jb21wYW55X3dvcmtfdGVzdF8wMDAwMDAwMDAwMDAwMSIsInJvbGUiOiJtZW1iZXIiLCJhdXRob3JpdHkiOiJyZXBseSJ9LCJjbmYiOnsicHVycG9zZSI6ImlkZW50aXR5Iiwiamt0IjoiVlBENjBzUTYwSWlUdndsRW16Z0lHR3VCdXBuQVA5QWxFOEVuX1VaQ3dPUSIsImp3ayI6eyJrdHkiOiJFQyIsImNydiI6IlAtMjU2IiwieCI6IjVMTVlSS0FJWjMwRVhZUTJWMkN4aGdlcHNkUWt4TTNRTjRoWExIaTh4cGsiLCJ5Ijoia1h5M2Q1WkZwOElrZ1VvcmJRUjRNMjRDYTRQQ1U2UjNxZGhIYmR4Ny1payJ9fSwic3RhbXBlZEF0IjoiMjAyNi0xMi0xNFQwMTowMDowMFoifQ.GEZly5zHHksVB7r6uwZzJmkomS9q25PmCZEg53WEQNCXBXy1cQLr6fBXNq9wgT8A4-gFYQOVs6US_6tPssJmCg",
  stop: "eyJhbGciOiJFZERTQSIsInR5cCI6ImF0dW0tY29tcGFueS13b3JrK2p3dCIsImtpZCI6IlZqZHlJN1poWnJMN0F4WGVRNHotWWkySUhVRXpxaGF6ZUJvZ1JMWDdGTXcifQ.eyJpc3MiOiJodHRwczovL2FwaS5hdHVtLnRlc3QiLCJhdWQiOiJhdHVtLWNvbXBhbnktd29yazpjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJzdWIiOiJtcmVmX2FsaWNlX2NvbXBhbnlfd29ya190ZXN0XzAwMDAwMDAwMDAwMDAxIiwiaWF0IjoxNzk3MjAwMDAwLCJleHAiOjE3OTcyMDAxMjAsImp0aSI6ImNkMjIyMjIyLTIyMjItNDIyMi04MjIyLTIyMjIyMjIyMjIyMyIsInNwYWNlIjoiY29tcGFueSIsInB1cnBvc2UiOiJTdG9wIiwiY29tcGFueSI6ImMxMTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImNnZW4iOjQxLCJpbmMiOjMsImhvc3QiOnsiaWQiOiJjNTU1NTU1NS01NTU1LTQ1NTUtODU1NS01NTU1NTU1NTU1NTEiLCJlcG9jaCI6MywibGluayI6MTJ9LCJkZXNpZ25hdGlvbiI6eyJpZCI6ImMzMzMzMzMzLTMzMzMtNDMzMy04MzMzLTMzMzMzMzMzMzMzMyIsImVwb2NoIjoyLCJhZ2VuIjo1fSwiZW52IjoiYzc3Nzc3NzctNzc3Ny00Nzc3LTg3NzctNzc3Nzc3Nzc3Nzc3IiwiYXV0aG9yaXR5IjoicmVwbHkiLCJjbGllbnQiOnsia2luZCI6ImRlc2t0b3AiLCJpZCI6ImM2NjY2NjY2LTY2NjYtNDY2Ni04NjY2LTY2NjY2NjY2NjY2MSIsImVwb2NoIjo0LCJqa3QiOiJWUEQ2MHNRNjBJaVR2d2xFbXpnSUdHdUJ1cG5BUDlBbEU4RW5fVVpDd09RIn0sImFjdCI6eyJ0aWNrZXQiOiJjYjMzMzMzMy0zMzMzLTQzMzMtODMzMy0zMzMzMzMzMzMzMzEiLCJhY3Rpb25JZCI6ImNhMzMzMzMzLTMzMzMtNDMzMy04MzMzLTMzMzMzMzMzMzMzMSIsImRpZ2VzdCI6IjJiMzY3NmRhY2YyZjFlOTFiMjI0YmYyMTg5YTVlZWY2MzBlNjAyZDkxMjM5ZWEzZDI3NTdiNTM5ODExZGU0NDkifSwiYWN0b3IiOnsicmVmIjoibXJlZl9hbGljZV9jb21wYW55X3dvcmtfdGVzdF8wMDAwMDAwMDAwMDAwMSIsInJvbGUiOiJtZW1iZXIiLCJhdXRob3JpdHkiOiJyZXBseSJ9LCJjbmYiOnsicHVycG9zZSI6ImlkZW50aXR5Iiwiamt0IjoiVlBENjBzUTYwSWlUdndsRW16Z0lHR3VCdXBuQVA5QWxFOEVuX1VaQ3dPUSIsImp3ayI6eyJrdHkiOiJFQyIsImNydiI6IlAtMjU2IiwieCI6IjVMTVlSS0FJWjMwRVhZUTJWMkN4aGdlcHNkUWt4TTNRTjRoWExIaTh4cGsiLCJ5Ijoia1h5M2Q1WkZwOElrZ1VvcmJRUjRNMjRDYTRQQ1U2UjNxZGhIYmR4Ny1payJ9fSwic3RhbXBlZEF0IjoiMjAyNi0xMi0xNFQwMTowMDowMFoifQ.n5zKDrtvJy31k7-g2PAaeIxnAjerv0gqrPeYQPT4Knbjxj1u6QtQbDIvLGcjh7sO74MTy2CGY3bQiXKqhAnAAg",
};

// ---------------------------------------------------------------------------
// Canonical fixture IDs & deterministic payloads
// ---------------------------------------------------------------------------

const COMPANY_ID = "c1111111-1111-4111-8111-111111111111";
const PROJECT_ID = "c2222222-2222-4222-8222-222222222222";
const DESIGNATION_ID = "c3333333-3333-4333-8333-333333333333";
const HOME_ID = "c4444444-4444-4444-8444-444444444444";
const HOST_DEVICE_ID = "c5555555-5555-4555-8555-555555555551";
const CLAIMANT_DEVICE_ID = "c5555555-5555-4555-8555-555555555553";
const DESKTOP_CLIENT_ID = "c6666666-6666-4666-8666-666666666661";
const PHONE_CLIENT_ID = "c6666666-6666-4666-8666-666666666662";
const ENV_ID = "c7777777-7777-4777-8777-777777777777";
const MEMBER_REF_ALICE = "mref_alice_company_work_test_00000000000001";
const MEMBER_REF_BOB = "mref_bob_company_work_test_0000000000000002";
const ACTION_ID_REPLY = "ca111111-1111-4111-8111-111111111111";
const ACTION_ID_REPLY_IOS = "ca111111-1111-4111-8111-111111111112";
const ACTION_ID_DENY_EV = "ca222222-2222-4222-8222-222222222221";
const ACTION_ID_DENY_NULL = "ca222222-2222-4222-8222-222222222222";
const ACTION_ID_STOP = "ca333333-3333-4333-8333-333333333331";
const ACTION_ID_ALLOW_RESERVED = "ca444444-4444-4444-8444-444444444441";
const ACTION_ID_ANSWER_RESERVED = "ca555555-5555-4555-8555-555555555551";
const TICKET_ID_REPLY = "cb111111-1111-4111-8111-111111111111";
const TICKET_ID_DENY = "cb222222-2222-4222-8222-222222222221";
const TICKET_ID_STOP = "cb333333-3333-4333-8333-333333333331";
const MSG_ID = "cc111111-1111-4111-8111-111111111111";
const MSG_ID_IOS = "cc111111-1111-4111-8111-111111111112";
const JTI_READ = "cd111111-1111-4111-8111-111111111111";
const JTI_REPLY = "cd222222-2222-4222-8222-222222222221";
const JTI_DENY = "cd222222-2222-4222-8222-222222222222";
const JTI_STOP = "cd222222-2222-4222-8222-222222222223";
const REQUEST_ID_DESIG = "ce111111-1111-4111-8111-111111111111";
const REQUEST_ID_RESUME = "ce111111-1111-4111-8111-111111111112";
const RESERVATION_ID = "cf111111-1111-4111-8111-111111111111";
const CLAIM_ID_SEAL = "cf222222-2222-4222-8222-222222222221";
const CLAIM_ID_ERASE = "cf222222-2222-4222-8222-222222222222";
const PROCESS_EPOCH = "cf999999-9999-4999-8999-999999999999";
const GRANT_TOKEN_SAMPLE = "cw_grant_0123456789abcdef_0123456789abcdef0";

const WORKSPACE_DIGEST = sha256Hex("cw-workspace:/Users/cw-bot/company-repo");
const ROOT_DIGEST = sha256Hex("cw-root:/Users/cw-bot/company-repo");
const PROFILE_DIGEST = sha256Hex("cw-profile:approval-required:acpRegistry:atum-managed");
const CHAIN_DIGEST = sha256Hex("cw-chain:thr_company_01:v1");
const LIST_DIGEST = sha256Hex("cw-list:companyScope:v1");
const REPLY_TEXT = "Please run pnpm test and share the summary.";
const REPLY_TEXT_IOS = "Ship it once lint passes.";
const EVIDENCE_DIGEST = sha256Hex("acp-permission-evidence-v1-sample");
const ANSWERS_DIGEST = sha256Hex('{"q_env":{"selected":[0]}}');
const CLEANUP_SEAL_DIGEST = sha256Hex("cw-cleanup-seal:c4444444-4444-4444-8444-444444444444:t2");
const CLEANUP_ERASE_DIGEST = sha256Hex("cw-cleanup-erase:c4444444-4444-4444-8444-444444444444:t3");

const VIEW_LIST = {
  processEpoch: PROCESS_EPOCH,
  settingsGen: 3,
  scopeGen: 14,
  chainDigest: LIST_DIGEST,
  rev: 8,
};
const VIEW_THREAD = {
  processEpoch: PROCESS_EPOCH,
  settingsGen: 3,
  scopeGen: 14,
  chainDigest: CHAIN_DIGEST,
  rev: 8,
};
const encodeView = (v) => `v1:${v.processEpoch}:${v.settingsGen}:${v.scopeGen}:${v.rev}:${v.chainDigest}`;
const VIEW_LIST_TOKEN = encodeView(VIEW_LIST);
const VIEW_THREAD_TOKEN = encodeView(VIEW_THREAD);

const makeCursorToken = (payloadObj) => {
  const b64 = Buffer.from(sortedJson(payloadObj), "utf8").toString("base64url");
  const mac = sha256B64u(`cw-door-test-hmac:${b64}`);
  return `${b64}.${mac}`;
};

const CURSOR_LIST_PAYLOAD = {
  kind: "list",
  contract: "atum.company-work/1",
  company: COMPANY_ID,
  actorRef: MEMBER_REF_ALICE,
  inc: 3,
  host: HOST_DEVICE_ID,
  designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
  view: VIEW_LIST,
  group: "needs_you",
  offset: 30,
};
const CURSOR_HISTORY_PAYLOAD = {
  kind: "history",
  contract: "atum.company-work/1",
  company: COMPANY_ID,
  actorRef: MEMBER_REF_ALICE,
  inc: 3,
  host: HOST_DEVICE_ID,
  designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
  view: VIEW_THREAD,
  thread: "thr_company_01",
  beforeSeq: 25,
};
const CURSOR_EVENTS_PAYLOAD = {
  kind: "events",
  contract: "atum.company-work/1",
  company: COMPANY_ID,
  actorRef: MEMBER_REF_ALICE,
  inc: 3,
  host: HOST_DEVICE_ID,
  designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
  view: VIEW_THREAD,
  thread: "thr_company_01",
  afterSeq: 40,
};
const CURSOR_LIST_TOKEN = makeCursorToken(CURSOR_LIST_PAYLOAD);
const CURSOR_HISTORY_TOKEN = makeCursorToken(CURSOR_HISTORY_PAYLOAD);
const CURSOR_EVENTS_TOKEN = makeCursorToken(CURSOR_EVENTS_PAYLOAD);

const baseAction = {
  company: COMPANY_ID,
  designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
  host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
  env: ENV_ID,
  cgen: 41,
  inc: 3,
  thread: "thr_company_01",
  iat: 1797200000,
  exp: 1797200120,
};

const ACTION_REPLY = {
  ...baseAction,
  actionId: ACTION_ID_REPLY,
  client: { id: DESKTOP_CLIENT_ID, epoch: 4, keyPurpose: "identity", jkt: TEST_KEYS.desktopIdentity.kid },
  messageId: MSG_ID,
  textSha256: sha256Hex(REPLY_TEXT),
};
const ACTION_REPLY_IOS = {
  ...baseAction,
  actionId: ACTION_ID_REPLY_IOS,
  client: { id: PHONE_CLIENT_ID, epoch: 1, keyPurpose: "identity", jkt: TEST_KEYS.phoneIdentity.kid },
  messageId: MSG_ID_IOS,
  textSha256: sha256Hex(REPLY_TEXT_IOS),
};
const ACTION_DENY_EVIDENCE = {
  ...baseAction,
  actionId: ACTION_ID_DENY_EV,
  client: { id: DESKTOP_CLIENT_ID, epoch: 4, keyPurpose: "identity", jkt: TEST_KEYS.desktopIdentity.kid },
  request: "req_cw_01",
  evidenceSha256: EVIDENCE_DIGEST,
  cause: "user",
};
const ACTION_DENY_NULL = {
  ...baseAction,
  actionId: ACTION_ID_DENY_NULL,
  client: { id: PHONE_CLIENT_ID, epoch: 1, keyPurpose: "identity", jkt: TEST_KEYS.phoneIdentity.kid },
  request: "req_cw_02",
  evidenceSha256: null,
  cause: "prompt_cancelled",
};
const ACTION_STOP = {
  ...baseAction,
  actionId: ACTION_ID_STOP,
  client: { id: DESKTOP_CLIENT_ID, epoch: 4, keyPurpose: "identity", jkt: TEST_KEYS.desktopIdentity.kid },
  run: "run_cw_01",
};
const ACTION_ALLOW_RESERVED = {
  ...baseAction,
  actionId: ACTION_ID_ALLOW_RESERVED,
  client: { id: DESKTOP_CLIENT_ID, epoch: 4, keyPurpose: "approval", jkt: TEST_KEYS.desktopApproval.kid },
  request: "req_cw_01",
  evidenceSha256: EVIDENCE_DIGEST,
  cause: "user",
};
const ACTION_ANSWER_RESERVED = {
  ...baseAction,
  actionId: ACTION_ID_ANSWER_RESERVED,
  client: { id: DESKTOP_CLIENT_ID, epoch: 4, keyPurpose: "identity", jkt: TEST_KEYS.desktopIdentity.kid },
  request: "req_cw_q_01",
  answersSha256: ANSWERS_DIGEST,
};

const MINT_BODY = {
  company: COMPANY_ID,
  designation: DESIGNATION_ID,
  client: { id: DESKTOP_CLIENT_ID, epoch: 4 },
  iat: 1797200000,
  nonce: "Y3dfbm9uY2VfbWludF8wMDAx",
};
const DESIGNATE_FIRST = {
  requestId: REQUEST_ID_DESIG,
  company: COMPANY_ID,
  companyProject: PROJECT_ID,
  deviceServiceId: HOST_DEVICE_ID,
  enrollmentEpoch: 3,
  environmentId: ENV_ID,
  environmentKeySha256: sha256Hex(Buffer.from(TEST_KEYS.envEd25519.spkiB64u, "base64url")),
  workProjectId: "proj_company_01",
  workspaceDigest: WORKSPACE_DIGEST,
  rootDigest: ROOT_DIGEST,
  homeId: HOME_ID,
  resume: null,
  custodyAttestation: "dedicated_account_single_project",
  nonce: "Y3dfbm9uY2VfZGVzaWdfMDAx",
  iat: 1797200000,
};
const DESIGNATE_RESUME = {
  ...DESIGNATE_FIRST,
  requestId: REQUEST_ID_RESUME,
  deviceServiceId: CLAIMANT_DEVICE_ID,
  enrollmentEpoch: 2,
  resume: { designation: DESIGNATION_ID },
  nonce: "Y3dfbm9uY2VfcmVzdW1lXzAx",
  iat: 1797200600,
};
const HOST_STATEMENT = {
  deviceServiceId: HOST_DEVICE_ID,
  enrollmentEpoch: 3,
  company: COMPANY_ID,
  designation: { id: DESIGNATION_ID, epoch: 2 },
  linkEpoch: 12,
  environmentId: ENV_ID,
  environmentKeyPem: TEST_KEYS.envEd25519.pem,
  endpoint: "https://cw-host-a.work-tunnel.atum.test",
  doorContract: "atum.company-work/1",
  homeId: HOME_ID,
  rootDigest: ROOT_DIGEST,
  profileDigest: PROFILE_DIGEST,
  custodyAttestation: "dedicated_account_single_project",
  issuedAt: 1797200000000,
  expiresAt: 1797200900000,
};
const CLEANUP_CLAIM_SEAL = {
  homeId: HOME_ID,
  designation: DESIGNATION_ID,
  transition: 2,
  kind: "seal",
  claimant: { deviceServiceId: CLAIMANT_DEVICE_ID, enrollmentEpoch: 2 },
  nonce: "Y3dfbm9uY2Vfc2VhbF8wMDAx",
  iat: 1797201000,
};
const CLEANUP_CLAIM_ERASE = {
  homeId: HOME_ID,
  designation: DESIGNATION_ID,
  transition: 3,
  kind: "erase",
  claimant: { deviceServiceId: CLAIMANT_DEVICE_ID, enrollmentEpoch: 2 },
  nonce: "Y3dfbm9uY2VfZXJhc2VfMDAx",
  iat: 1797202000,
};
const CLEANUP_RECEIPT_SEAL = {
  claimId: CLAIM_ID_SEAL,
  homeId: HOME_ID,
  designation: DESIGNATION_ID,
  transition: 2,
  kind: "seal",
  result: "sealed",
  digest: CLEANUP_SEAL_DIGEST,
  iat: 1797201010,
};
const CLEANUP_RECEIPT_ERASE = {
  claimId: CLAIM_ID_ERASE,
  homeId: HOME_ID,
  designation: DESIGNATION_ID,
  transition: 3,
  kind: "erase",
  result: "erased",
  digest: CLEANUP_ERASE_DIGEST,
  iat: 1797202010,
};

const HOST_OP_BODIES = {
  company_work_host_statement_set: {
    statement: HOST_STATEMENT,
    ttlMs: 900000,
    signature: SIGS.hostStatement,
    environmentSig: SIGS.hostStatementEnvSig,
  },
  company_work_host_sync: { linkEpoch: 12, lastAppliedSeq: 7 },
  company_work_ticket_redeem: {
    ticketId: TICKET_ID_REPLY,
    actionDigest: sha256Hex(signedBytes("Reply", ACTION_REPLY)),
    recover: false,
  },
  company_work_ticket_settle: {
    ticketId: TICKET_ID_REPLY,
    hostReportedOutcome: "started",
    hostReportedAt: "2026-12-14T01:00:05Z",
  },
  company_work_run_open: {
    thread: "thr_company_01",
    run: "run_cw_01",
    origin: { kind: "ticket", ticketId: TICKET_ID_REPLY },
    ceilingMicroProtons: 500000,
  },
  company_work_run_close: { reservationId: RESERVATION_ID, reason: "completed" },
};

const HOST_PROOFS = {};
{
  let idx = 1;
  for (const [op, body] of Object.entries(HOST_OP_BODIES)) {
    const proof = {
      op,
      deviceServiceId: HOST_DEVICE_ID,
      enrollmentEpoch: 3,
      designation: { id: DESIGNATION_ID, epoch: 2 },
      linkEpoch: 12,
      bodySha256: sha256Hex(sortedJson(body)),
      nonce: `Y3dfaG9zdG9wX25vbmNlXzAw${idx}`,
      iat: 1797200000 + idx,
    };
    const { sig, wrongMacSig } = HOST_PROOF_SIGS[op];
    HOST_PROOFS[op] = { proof, signature: sig, wrongMacSig };
    idx += 1;
  }
}

// Cryptographically verify EVERY committed signature & JWT before writing!
assert.equal(verifyP256Spki(TEST_KEYS.desktopIdentity.spkiB64u, "MintRequest", MINT_BODY, SIGS.mint), true, "mint");
assert.equal(verifyP256Spki(TEST_KEYS.hostIdentity.spkiB64u, "DesignateRequest", DESIGNATE_FIRST, SIGS.designateFirst), true, "designateFirst");
assert.equal(verifyP256Spki(TEST_KEYS.claimantIdentity.spkiB64u, "DesignateRequest", DESIGNATE_RESUME, SIGS.designateResume), true, "designateResume");
assert.equal(verifyP256Spki(TEST_KEYS.hostIdentity.spkiB64u, "HostStatement", HOST_STATEMENT, SIGS.hostStatement), true, "hostStatement");
assert.equal(
  verifyEd25519Pem(
    TEST_KEYS.envEd25519.pem,
    createHash("sha256").update(signedBytes("HostStatement", HOST_STATEMENT)).digest(),
    SIGS.hostStatementEnvSig,
  ),
  true,
  "hostStatementEnvSig",
);
assert.equal(verifyP256Spki(TEST_KEYS.claimantIdentity.spkiB64u, "CleanupClaim", CLEANUP_CLAIM_SEAL, SIGS.cleanupClaimSeal), true, "cleanupClaimSeal");
assert.equal(verifyP256Spki(TEST_KEYS.claimantIdentity.spkiB64u, "CleanupClaim", CLEANUP_CLAIM_ERASE, SIGS.cleanupClaimErase), true, "cleanupClaimErase");
assert.equal(verifyP256Spki(TEST_KEYS.claimantIdentity.spkiB64u, "CleanupReceipt", CLEANUP_RECEIPT_SEAL, SIGS.cleanupReceiptSeal), true, "cleanupReceiptSeal");
assert.equal(verifyP256Spki(TEST_KEYS.claimantIdentity.spkiB64u, "CleanupReceipt", CLEANUP_RECEIPT_ERASE, SIGS.cleanupReceiptErase), true, "cleanupReceiptErase");
assert.equal(verifyP256Spki(TEST_KEYS.desktopIdentity.spkiB64u, "Reply", ACTION_REPLY, SIGS.reply), true, "reply");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Reply", ACTION_REPLY_IOS, SIGS.replyIos), true, "replyIos");
assert.equal(verifyP256Spki(TEST_KEYS.desktopIdentity.spkiB64u, "Deny", ACTION_DENY_EVIDENCE, SIGS.denyEvidence), true, "denyEvidence");
assert.equal(verifyP256Spki(TEST_KEYS.phoneIdentity.spkiB64u, "Deny", ACTION_DENY_NULL, SIGS.denyNull), true, "denyNull");
assert.equal(verifyP256Spki(TEST_KEYS.desktopIdentity.spkiB64u, "Stop", ACTION_STOP, SIGS.stop), true, "stop");
assert.equal(verifyP256Spki(TEST_KEYS.desktopApproval.spkiB64u, "AllowOnce", ACTION_ALLOW_RESERVED, SIGS.allowOnceReserved), true, "allowOnceReserved");
assert.equal(verifyP256Spki(TEST_KEYS.desktopIdentity.spkiB64u, "Answer", ACTION_ANSWER_RESERVED, SIGS.answerReserved), true, "answerReserved");

for (const [op, entry] of Object.entries(HOST_PROOFS)) {
  assert.equal(verifyP256Spki(TEST_KEYS.hostIdentity.spkiB64u, "HostOp", entry.proof, entry.signature), true, `hostOp ${op}`);
  assert.equal(verifyP256Spki(TEST_KEYS.hostIdentity.spkiB64u, "HostOp", entry.proof, entry.wrongMacSig), false, `hostOp wrongMac rejected under hostKey ${op}`);
  assert.equal(verifyP256Spki(TEST_KEYS.otherMacIdentity.spkiB64u, "HostOp", entry.proof, entry.wrongMacSig), true, `hostOp wrongMac valid under otherMacKey ${op}`);
}

for (const [name, jwt] of Object.entries(JWTS)) {
  const [h, p, s] = jwt.split(".");
  assert.equal(verifyEd25519Pem(TEST_KEYS.assertionEd25519.pem, Buffer.from(`${h}.${p}`, "utf8"), s), true, `jwt ${name}`);
}

// ---------------------------------------------------------------------------
// Schema helpers for contract_pack.mjs / contract_pack.py (portable regex)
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
  member_ref: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  key_id: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  signature64: { type: "string", min: 86, max: 86, pattern: "[A-Za-z0-9_-]{85}[AQgw]" },
  p256_sig: { type: "string", min: 86, max: 86, pattern: "[A-Za-z0-9_-]{85}[AQgw]" },
  grant_token: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  nonce: { type: "string", min: 16, max: 128, pattern: "[A-Za-z0-9_-]{16,128}" },
  rfc3339: { type: "string", min: 20, max: 27, pattern: "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?Z" },
  https_origin: { type: "string", min: 10, max: 270, pattern: "https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?" },
  opaque_id: { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9:._-]{1,256}" },
  view_token: { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9._:-]{1,256}" },
  cursor_token: { type: "string", min: 52, max: 2092, pattern: "[A-Za-z0-9_-]{8,2048}\\.[A-Za-z0-9_-]{43}" },
  jwt_compact: { type: "string", min: 108, max: 12376, pattern: "[A-Za-z0-9_-]{10,4096}\\.[A-Za-z0-9_-]{10,8192}\\.[A-Za-z0-9_-]{85}[AQgw]" },
  pem: { type: "string", min: 64, max: 4096, pattern: "-----BEGIN PUBLIC KEY-----\\n[A-Za-z0-9+/=\\n]+\\n-----END PUBLIC KEY-----" },
  role: { enum: ["owner", "admin", "member"] },
  authority: { enum: ["read", "reply", "approve"] },
  client_kind: { enum: ["desktop", "ios"] },
  enabled_action_kind: { enum: ["Reply", "Deny", "Stop"] },
  all_action_kind: { enum: ["Reply", "Deny", "Stop", "AllowOnce", "Answer"] },
  designation_state: { enum: ["active", "suspended", "released", "abandoned", "erased"] },
  suspend_reason: { enum: ["work_off", "custodian_lost", "company_closed"] },
  ticket_state: { enum: ["issued", "redeemed", "abandoned", "refused", "void", "expired"] },
  funding_state: { enum: ["available", "unavailable", "at_limit"] },
  spend_state: { enum: ["on", "off", "low_balance", "daily_limit_reached", "payer_stopped"] },
  host_proof_op: {
    enum: [
      "company_work_host_statement_set",
      "company_work_host_sync",
      "company_work_ticket_redeem",
      "company_work_ticket_settle",
      "company_work_run_open",
      "company_work_run_close",
    ],
  },
  host_reported_outcome: {
    enum: ["started", "queued", "denied", "stopped", "already_resolved", "not_executed", "failed", "unknown"],
  },
  platform_simple_refusal_code: {
    enum: [
      "capability_off", "contract_unsupported", "not_member", "no_project",
      "authority_denied", "kind_not_enabled", "host_unknown", "host_suspended",
      "host_released", "host_unavailable", "device_not_registered", "bad_signature",
      "bad_host_proof", "stale_binding", "resume_conflict", "erase_authorized",
      "cleanup_required", "cleanup_superseded", "grant_superseded", "funding_unavailable",
      "payer_stopped", "daily_limit", "ticket_void", "ticket_expired",
      "idempotency_conflict", "rate_limited", "unavailable",
    ],
  },
  door_simple_refusal_code: {
    enum: [
      "authority_changed", "authority_unavailable", "not_available", "cursor_stale",
      "view_changed", "visibility_unavailable", "run_changed", "queue_full",
      "bad_signature", "idempotency_conflict", "body_too_large", "contract_unsupported",
      "diff_forbidden", "unavailable",
    ],
  },
  designation_ref: obj({ id: ref("uuid"), epoch: INT1, agen: INT0 }),
  designation_epoch_ref: obj({ id: ref("uuid"), epoch: INT1 }),
  host_ref: obj({ id: ref("uuid"), epoch: INT1, link: INT1 }),
  ec_p256_jwk: obj({ kty: lit("EC"), crv: lit("P-256"), x: ref("key_id"), y: ref("key_id") }),
  jwt_client: obj({ kind: ref("client_kind"), id: ref("uuid"), epoch: INT1, jkt: ref("key_id") }),
  action_identity_client: obj({ id: ref("uuid"), epoch: INT1, keyPurpose: lit("identity"), jkt: ref("key_id") }),
  action_approval_client: obj({ id: ref("uuid"), epoch: INT1, keyPurpose: lit("approval"), jkt: ref("key_id") }),
  reply_action: obj({
    actionId: ref("uuid"),
    company: ref("uuid"),
    designation: ref("designation_ref"),
    host: ref("host_ref"),
    env: ref("uuid"),
    cgen: INT0,
    inc: INT1,
    client: ref("action_identity_client"),
    thread: ref("opaque_id"),
    messageId: ref("uuid"),
    textSha256: ref("sha256"),
    iat: INT0,
    exp: INT0,
  }),
  deny_action: obj({
    actionId: ref("uuid"),
    company: ref("uuid"),
    designation: ref("designation_ref"),
    host: ref("host_ref"),
    env: ref("uuid"),
    cgen: INT0,
    inc: INT1,
    client: ref("action_identity_client"),
    thread: ref("opaque_id"),
    request: ref("opaque_id"),
    evidenceSha256: nullable(ref("sha256")),
    cause: nullable({ enum: ["user", "prompt_cancelled"] }),
    iat: INT0,
    exp: INT0,
  }),
  stop_action: obj({
    actionId: ref("uuid"),
    company: ref("uuid"),
    designation: ref("designation_ref"),
    host: ref("host_ref"),
    env: ref("uuid"),
    cgen: INT0,
    inc: INT1,
    client: ref("action_identity_client"),
    thread: ref("opaque_id"),
    run: ref("opaque_id"),
    iat: INT0,
    exp: INT0,
  }),
  host_proof_payload: obj({
    op: ref("host_proof_op"),
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    designation: ref("designation_epoch_ref"),
    linkEpoch: INT1,
    bodySha256: ref("sha256"),
    nonce: ref("nonce"),
    iat: INT0,
  }),
  host_proof_envelope: obj({ proof: ref("host_proof_payload"), signature: ref("p256_sig") }),
  actor_stamp: obj({
    ref: nullable(ref("member_ref")),
    role: ref("role"),
    authority: ref("authority"),
    via: ref("client_kind"),
    ticket: ref("uuid"),
    stampedAt: ref("rfc3339"),
  }),
  resolver: anyOf(
    obj({ ref: nullable(ref("member_ref")), role: ref("role") }),
    obj({ via: lit("host_local") }),
    lit("unknown"),
  ),
  view_revision: obj({
    processEpoch: ref("uuid"),
    settingsGen: INT0,
    scopeGen: INT0,
    chainDigest: ref("sha256"),
    rev: INT0,
  }),
  row_diff: obj({ files: INT0, additions: INT0, deletions: INT0 }),
  row_pending: obj({ id: ref("opaque_id"), kind: { enum: ["approval", "question"] }, createdAt: ref("rfc3339") }),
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
  item_message: anyOf(
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("message"),
      role: { enum: ["owner", "assistant"] },
      text: { type: "string", min: 0, max: 65536 },
    }),
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("message"),
      role: lit("member"),
      actor: ref("actor_stamp"),
      text: { type: "string", min: 0, max: 65536 },
    }),
  ),
  item_queued_reply: obj({
    id: ref("opaque_id"),
    at: ref("rfc3339"),
    type: lit("queued_reply"),
    state: { enum: ["queued", "withdrawn"] },
    actor: ref("actor_stamp"),
    text: { type: "string", min: 0, max: 16384 },
  }),
  item_work: obj({
    id: ref("opaque_id"),
    at: ref("rfc3339"),
    type: lit("work"),
    kind: { enum: ["command", "file_change", "file_read", "search", "tool", "plan", "subagent", "other"] },
    status: { enum: ["running", "done", "failed"] },
  }),
  item_request: anyOf(
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("approval"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      remote: obj({ allow: lit(false), deny: lit(true), answer: lit(false), reason: lit("review_on_host") }),
    }),
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("approval"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: lit("not_granted") }),
    }),
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: lit("question"),
      status: lit("pending"),
      decision: { type: "null" },
      resolver: { type: "null" },
      delivery: { type: "null" },
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: lit("review_on_host") }),
    }),
    obj({
      id: ref("opaque_id"),
      at: ref("rfc3339"),
      type: lit("request"),
      kind: { enum: ["approval", "question"] },
      status: { enum: ["resolved", "expired", "cancelled"] },
      decision: nullable({ enum: ["allow_once", "deny", "other"] }),
      resolver: nullable(ref("resolver")),
      delivery: nullable({ enum: ["pending", "delivered", "failed", "unknown"] }),
      remote: obj({ allow: lit(false), deny: lit(false), answer: lit(false), reason: { type: "null" } }),
    }),
  ),
  item: anyOf(ref("item_message"), ref("item_queued_reply"), ref("item_work"), ref("item_request")),
  accepted_pruned_unknown: obj({ outcome: lit("unknown"), committed: lit(true), reason: lit("events_pruned") }),
  capability_entry: obj({
    contract: lit("atum.company-work/1"),
    entitled: { type: "boolean" },
    enabled: { type: "boolean" },
    allowOnce: lit(false),
  }),
  designate_payload: obj({
    requestId: ref("uuid"),
    company: ref("uuid"),
    companyProject: ref("uuid"),
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    environmentId: ref("uuid"),
    environmentKeySha256: ref("sha256"),
    workProjectId: ref("opaque_id"),
    workspaceDigest: ref("sha256"),
    rootDigest: ref("sha256"),
    homeId: ref("uuid"),
    resume: nullable(obj({ designation: ref("uuid") })),
    custodyAttestation: lit("dedicated_account_single_project"),
    nonce: ref("nonce"),
    iat: INT0,
  }),
  host_statement: obj({
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    company: ref("uuid"),
    designation: ref("designation_epoch_ref"),
    linkEpoch: INT1,
    environmentId: ref("uuid"),
    environmentKeyPem: ref("pem"),
    endpoint: ref("https_origin"),
    doorContract: lit("atum.company-work/1"),
    homeId: ref("uuid"),
    rootDigest: ref("sha256"),
    profileDigest: ref("sha256"),
    custodyAttestation: lit("dedicated_account_single_project"),
    issuedAt: INT0,
    expiresAt: INT0,
  }),
  cleanup_claim_payload: obj({
    homeId: ref("uuid"),
    designation: ref("uuid"),
    transition: INT1,
    kind: { enum: ["seal", "erase"] },
    claimant: obj({ deviceServiceId: ref("uuid"), enrollmentEpoch: INT1 }),
    nonce: ref("nonce"),
    iat: INT0,
  }),
  cleanup_receipt_payload: anyOf(
    obj({
      claimId: ref("uuid"),
      homeId: ref("uuid"),
      designation: ref("uuid"),
      transition: INT1,
      kind: lit("seal"),
      result: lit("sealed"),
      digest: ref("sha256"),
      iat: INT0,
    }),
    obj({
      claimId: ref("uuid"),
      homeId: ref("uuid"),
      designation: ref("uuid"),
      transition: INT1,
      kind: lit("erase"),
      result: lit("erased"),
      digest: ref("sha256"),
      iat: INT0,
    }),
  ),
};

const directions = {
  client_to_platform: {
    from: "teammate_client",
    to: "platform",
    forbidden_fields: ["principal", "actorPrincipal", "role", "clientKind", "work_relay", "privateKey", "providerKey"],
  },
  platform_to_client: {
    from: "platform",
    to: "teammate_client",
    forbidden_fields: ["principal", "actorPrincipal", "privateKey", "providerKey", "work_relay"],
  },
  host_to_platform: {
    from: "designated_host",
    to: "platform",
    forbidden_fields: ["workspacePath", "threadContent", "transcript", "accountBearer", "providerKey", "privateKey"],
  },
  platform_to_host: {
    from: "platform",
    to: "designated_host",
    forbidden_fields: ["privateKey", "providerKey", "accountBearer"],
  },
  client_to_door_query: {
    from: "teammate_client",
    to: "company_door",
    forbidden_fields: ["ifView", "unchanged", "mode", "model", "runtimeMode", "attachments"],
  },
  client_to_door_mutation: {
    from: "teammate_client",
    to: "company_door",
    forbidden_fields: ["ifView", "unchanged", "mode", "model", "runtimeMode", "attachments", "acceptForSession", "acceptAlways"],
  },
  door_to_client: {
    from: "company_door",
    to: "teammate_client",
    forbidden_fields: ["unchanged", "principal", "actorPrincipal", "privateKey", "accountBearer", "toolPayload"],
  },
  internal_door: {
    from: "company_door",
    to: "company_door",
    forbidden_fields: ["ifView", "unchanged", "principal"],
  },
  boundary_fixture: {
    from: "contract_pack",
    to: "all_homes",
    forbidden_fields: ["privateKey", "pkcs8", "seed"],
  },
  conformance_vector: {
    from: "contract_pack",
    to: "all_homes",
    forbidden_fields: ["privateKey", "pkcs8", "seed"],
  },
};

const messages = {
  "platform.capabilities.response": {
    direction: "platform_to_client",
    schema: obj({
      schemaVersion: lit(1),
      companies: {
        type: "object",
        required: {},
        optional: {},
        additional: ref("capability_entry"),
        additionalKeys: ref("uuid"),
      },
    }),
  },
  "platform.work_summary.response": {
    direction: "platform_to_client",
    schema: obj({
      companyId: ref("uuid"),
      contract: lit("atum.company-work/1"),
      workEnabled: { type: "boolean" },
      allowOnce: lit(false),
      callerRole: ref("role"),
      callerAuthority: nullable(ref("authority")),
      projectAccess: { enum: ["on_project", "none_for_you"] },
      spend: nullable(obj({ state: ref("spend_state"), fundingEnabled: { type: "boolean" }, payerStopped: { type: "boolean" } })),
      host: nullable(obj({
        designationId: ref("uuid"),
        designationEpoch: INT1,
        agen: INT0,
        homeId: ref("uuid"),
        companyProjectId: ref("uuid"),
        projectName: { type: "string", min: 1, max: 256 },
        state: ref("designation_state"),
        suspendReason: nullable(ref("suspend_reason")),
        eraseAuthorized: { type: "boolean" },
        memberAuthority: ref("authority"),
        lastSyncAt: nullable(ref("rfc3339")),
        online: { type: "boolean" },
        endpoint: nullable(ref("https_origin")),
      })),
    }),
  },
  "platform.settings.request": { direction: "client_to_platform", schema: obj({ enabled: { type: "boolean" } }) },
  "platform.settings.response": {
    direction: "platform_to_client",
    schema: obj({ companyId: ref("uuid"), enabled: { type: "boolean" }, revision: INT1, setAt: ref("rfc3339") }),
  },
  "platform.host_authority.request": { direction: "client_to_platform", schema: obj({ memberAuthority: ref("authority") }) },
  "platform.host_authority.response": {
    direction: "platform_to_client",
    schema: obj({ designationId: ref("uuid"), designationEpoch: INT1, agen: INT1, memberAuthority: ref("authority"), updatedAt: ref("rfc3339") }),
  },
  "platform.host_release.response": {
    direction: "platform_to_client",
    schema: obj({ designationId: ref("uuid"), designationEpoch: INT1, state: lit("released"), transition: INT1, cleanupKind: lit("seal"), releasedAt: ref("rfc3339") }),
  },
  "platform.host_abandon.request": { direction: "client_to_platform", schema: obj({ designationId: ref("uuid") }) },
  "platform.host_abandon.response": {
    direction: "platform_to_client",
    schema: obj({ designationId: ref("uuid"), designationEpoch: INT1, state: lit("abandoned"), eraseAuthorized: lit(true), transition: INT1, cleanupKind: lit("erase"), abandonedAt: ref("rfc3339") }),
  },
  "platform.host_erase.request": { direction: "client_to_platform", schema: obj({ designationId: ref("uuid") }) },
  "platform.host_erase.response": {
    direction: "platform_to_client",
    schema: obj({ designationId: ref("uuid"), designationEpoch: INT1, state: { enum: ["released", "suspended"] }, eraseAuthorized: lit(true), eraseAuthorizedAt: ref("rfc3339"), transition: INT1, cleanupKind: lit("erase") }),
  },
  "platform.assertion.request": {
    direction: "client_to_platform",
    schema: obj({
      body: obj({ company: ref("uuid"), designation: ref("uuid"), client: obj({ id: ref("uuid"), epoch: INT1 }), iat: INT0, nonce: ref("nonce") }),
      sig: ref("p256_sig"),
    }),
  },
  "platform.assertion.response": {
    direction: "platform_to_client",
    schema: obj({ assertion: ref("jwt_compact"), expiresAt: INT0, endpoint: ref("https_origin") }),
  },
  "platform.ticket.request": {
    direction: "client_to_platform",
    schema: anyOf(
      obj({ kind: lit("Reply"), action: ref("reply_action"), sig: ref("p256_sig") }),
      obj({ kind: lit("Deny"), action: ref("deny_action"), sig: ref("p256_sig") }),
      obj({ kind: lit("Stop"), action: ref("stop_action"), sig: ref("p256_sig") }),
    ),
  },
  "platform.ticket.response": {
    direction: "platform_to_client",
    schema: obj({
      ticket: ref("jwt_compact"),
      ticketId: ref("uuid"),
      actionId: ref("uuid"),
      kind: ref("enabled_action_kind"),
      digest: ref("sha256"),
      expiresAt: INT0,
      stampedAt: ref("rfc3339"),
      endpoint: ref("https_origin"),
    }),
  },
  "platform.actions.response": {
    direction: "platform_to_client",
    schema: obj({
      companyId: ref("uuid"),
      thread: ref("opaque_id"),
      actions: arr(
        obj({
          ticketId: ref("uuid"),
          actionId: ref("uuid"),
          kind: ref("enabled_action_kind"),
          actorRef: nullable(ref("member_ref")),
          actorErased: { type: "boolean" },
          role: ref("role"),
          authority: ref("authority"),
          clientKind: ref("client_kind"),
          state: ref("ticket_state"),
          issuedAt: ref("rfc3339"),
          redeemedAt: nullable(ref("rfc3339")),
          settledAt: nullable(ref("rfc3339")),
          hostReportedOutcome: nullable(ref("host_reported_outcome")),
          hostReportedAt: nullable(ref("rfc3339")),
        }),
        0,
        200,
      ),
    }),
  },
  "platform.jwks.response": {
    direction: "platform_to_client",
    schema: obj({
      keys: arr(
        obj({ kty: lit("OKP"), crv: lit("Ed25519"), x: ref("key_id"), kid: ref("key_id"), alg: lit("EdDSA"), use: lit("sig") }),
        1,
        8,
      ),
    }),
  },
  "platform.error.response": {
    direction: "platform_to_client",
    schema: anyOf(
      obj({
        error: lit("fresh_acceptance_required"),
        details: obj({ reason: lit("fresh_acceptance_required"), minimumAcceptanceEpoch: INT1 }),
      }),
      obj({ error: ref("platform_simple_refusal_code") }),
    ),
  },
  "assertion.header": {
    direction: "platform_to_client",
    schema: obj({ alg: lit("EdDSA"), typ: lit("atum-company-work+jwt"), kid: ref("key_id") }),
  },
  "assertion.read_claims": {
    direction: "platform_to_client",
    schema: obj({
      iss: ref("https_origin"),
      aud: { type: "string", min: 54, max: 54, pattern: "atum-company-work:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
      sub: ref("member_ref"),
      iat: INT0,
      exp: INT0,
      jti: ref("uuid"),
      space: lit("company"),
      purpose: lit("read"),
      company: ref("uuid"),
      cgen: INT0,
      inc: INT1,
      host: ref("host_ref"),
      designation: ref("designation_ref"),
      env: ref("uuid"),
      authority: ref("authority"),
      client: ref("jwt_client"),
    }),
  },
  "assertion.ticket_claims": {
    direction: "platform_to_client",
    schema: obj({
      iss: ref("https_origin"),
      aud: { type: "string", min: 54, max: 54, pattern: "atum-company-work:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
      sub: ref("member_ref"),
      iat: INT0,
      exp: INT0,
      jti: ref("uuid"),
      space: lit("company"),
      purpose: ref("enabled_action_kind"),
      company: ref("uuid"),
      cgen: INT0,
      inc: INT1,
      host: ref("host_ref"),
      designation: ref("designation_ref"),
      env: ref("uuid"),
      authority: { enum: ["reply", "approve"] },
      client: ref("jwt_client"),
      act: obj({ ticket: ref("uuid"), actionId: ref("uuid"), digest: ref("sha256") }),
      actor: obj({ ref: ref("member_ref"), role: ref("role"), authority: { enum: ["reply", "approve"] } }),
      cnf: obj({ purpose: lit("identity"), jkt: ref("key_id"), jwk: ref("ec_p256_jwk") }),
      stampedAt: ref("rfc3339"),
    }),
  },
  "device.floor_read.request": { direction: "host_to_platform", schema: obj({ deviceServiceId: ref("uuid") }) },
  "device.floor_read.response": {
    direction: "platform_to_host",
    schema: obj({
      deviceServiceId: ref("uuid"),
      routeEpoch: INT1,
      minimumAcceptanceEpoch: nullable(INT1),
      acceptance: { enum: ["none", "current"] },
      cutoffPending: { type: "boolean" },
      companyHost: { type: "boolean" },
    }),
  },
  "device.host_designate.request": {
    direction: "host_to_platform",
    schema: obj({ request: ref("designate_payload"), signature: ref("p256_sig") }),
  },
  "device.host_designate.response": {
    direction: "platform_to_host",
    schema: obj({
      designation: obj({
        id: ref("uuid"),
        epoch: INT1,
        agen: INT0,
        homeId: ref("uuid"),
        company: ref("uuid"),
        companyProject: ref("uuid"),
        state: lit("active"),
        memberAuthority: ref("authority"),
      }),
      resumed: { type: "boolean" },
      recordedAt: ref("rfc3339"),
    }),
  },
  "device.host_statement_set.request": {
    direction: "host_to_platform",
    schema: obj({
      statement: ref("host_statement"),
      ttlMs: { type: "integer", min: 1, max: 900000 },
      signature: ref("p256_sig"),
      environmentSig: ref("signature64"),
      hostProof: ref("host_proof_envelope"),
    }),
  },
  "device.host_statement_set.response": {
    direction: "platform_to_host",
    schema: obj({
      designationId: ref("uuid"),
      designationEpoch: INT1,
      deviceServiceId: ref("uuid"),
      enrollmentEpoch: INT1,
      environmentId: ref("uuid"),
      expiresAt: INT0,
      recordedAt: INT0,
    }),
  },
  "device.host_sync.request": {
    direction: "host_to_platform",
    schema: obj({ linkEpoch: INT1, lastAppliedSeq: INT0, hostProof: ref("host_proof_envelope") }),
  },
  "device.host_sync.response": {
    direction: "platform_to_host",
    schema: obj({
      designation: obj({ id: ref("uuid"), epoch: INT1, state: ref("designation_state"), suspendReason: nullable(ref("suspend_reason")) }),
      agen: INT0,
      switchRevision: INT0,
      fundingState: ref("funding_state"),
      changes: arr(
        anyOf(
          obj({ seq: INT1, kind: lit("authority_changed"), memberRef: { type: "null" }, at: ref("rfc3339") }),
          obj({ seq: INT1, kind: lit("member_erased"), memberRef: ref("member_ref"), at: ref("rfc3339") }),
        ),
        0,
        128,
      ),
      serverTime: INT0,
    }),
  },
  "device.ticket_redeem.request": {
    direction: "host_to_platform",
    schema: obj({ ticketId: ref("uuid"), actionDigest: ref("sha256"), recover: { type: "boolean" }, hostProof: ref("host_proof_envelope") }),
  },
  "device.ticket_redeem.response": {
    direction: "platform_to_host",
    schema: obj({
      outcome: { enum: ["redeemed", "go", "abandoned"] },
      ticketId: ref("uuid"),
      actionId: ref("uuid"),
      kind: ref("enabled_action_kind"),
      actor: obj({ ref: ref("member_ref"), role: ref("role"), authority: { enum: ["reply", "approve"] } }),
      redeemedAt: ref("rfc3339"),
    }),
  },
  "device.ticket_settle.request": {
    direction: "host_to_platform",
    schema: obj({ ticketId: ref("uuid"), hostReportedOutcome: ref("host_reported_outcome"), hostReportedAt: ref("rfc3339"), hostProof: ref("host_proof_envelope") }),
  },
  "device.ticket_settle.response": {
    direction: "platform_to_host",
    schema: obj({ ticketId: ref("uuid"), settled: lit(true), settledAt: ref("rfc3339"), hostReportedOutcome: ref("host_reported_outcome"), hostReportedAt: ref("rfc3339") }),
  },
  "device.run_open.request": {
    direction: "host_to_platform",
    schema: obj({
      thread: ref("opaque_id"),
      run: ref("opaque_id"),
      origin: anyOf(obj({ kind: lit("ticket"), ticketId: ref("uuid") }), obj({ kind: lit("host_local") })),
      ceilingMicroProtons: INT1,
      hostProof: ref("host_proof_envelope"),
    }),
  },
  "device.run_open.response": {
    direction: "platform_to_host",
    schema: anyOf(
      obj({ reservationId: ref("uuid"), ceilingMicroProtons: INT1, state: lit("open"), grant: ref("grant_token"), grantGeneration: INT1, expiresAt: ref("rfc3339") }),
      obj({ reservationId: ref("uuid"), ceilingMicroProtons: INT1, state: { enum: ["closing", "settled", "superseded"] }, grant: { type: "null" }, grantGeneration: INT1, expiresAt: ref("rfc3339") }),
    ),
  },
  "device.run_close.request": {
    direction: "host_to_platform",
    schema: obj({
      reservationId: ref("uuid"),
      reason: { enum: ["completed", "stopped", "failed", "withdrawn", "host_shutdown"] },
      hostProof: ref("host_proof_envelope"),
    }),
  },
  "device.run_close.response": {
    direction: "platform_to_host",
    schema: anyOf(
      obj({ reservationId: ref("uuid"), state: lit("closing"), callDeadline: ref("rfc3339"), chargedMicroProtons: { type: "null" }, releasedMicroProtons: { type: "null" }, settledAt: { type: "null" } }),
      obj({ reservationId: ref("uuid"), state: lit("settled"), callDeadline: ref("rfc3339"), chargedMicroProtons: INT0, releasedMicroProtons: INT0, settledAt: ref("rfc3339") }),
    ),
  },
  "device.cleanup_claim.request": {
    direction: "host_to_platform",
    schema: obj({ claim: ref("cleanup_claim_payload"), signature: ref("p256_sig") }),
  },
  "device.cleanup_claim.response": {
    direction: "platform_to_host",
    schema: anyOf(
      obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("seal"), eraseAuthorized: lit(false), state: lit("claimed"), claimedAt: ref("rfc3339") }),
      obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("erase"), eraseAuthorized: lit(true), state: lit("claimed"), claimedAt: ref("rfc3339") }),
    ),
  },
  "device.cleanup_receipt.request": {
    direction: "host_to_platform",
    schema: obj({ receipt: ref("cleanup_receipt_payload"), signature: ref("p256_sig") }),
  },
  "device.cleanup_receipt.response": {
    direction: "platform_to_host",
    schema: anyOf(
      obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("seal"), result: lit("sealed"), custodyReleased: lit(false), dischargedTransitions: arr(INT1, 0, 0), confirmedAt: ref("rfc3339") }),
      obj({ claimId: ref("uuid"), homeId: ref("uuid"), designation: ref("uuid"), transition: INT1, kind: lit("erase"), result: lit("erased"), custodyReleased: lit(true), dischargedTransitions: arr(INT1, 1, SAFE_MAX, { unique: true }), confirmedAt: ref("rfc3339") }),
    ),
  },
  "device.cleanup_status.request": { direction: "host_to_platform", schema: obj({ homeId: ref("uuid") }) },
  "device.cleanup_status.response": {
    direction: "platform_to_host",
    schema: anyOf(
      obj({ homeId: ref("uuid"), status: lit("resumable"), pendingTransition: nullable(INT1), pendingKind: nullable(lit("seal")) }),
      obj({ homeId: ref("uuid"), status: lit("erase_required"), pendingTransition: INT1, pendingKind: lit("erase") }),
      obj({ homeId: ref("uuid"), status: lit("none"), pendingTransition: { type: "null" }, pendingKind: { type: "null" } }),
    ),
  },
  "door.status.response": {
    direction: "door_to_client",
    schema: obj({
      contract: lit("atum.company-work/1"),
      company: ref("uuid"),
      designation: ref("designation_ref"),
      env: ref("uuid"),
      view: ref("view_token"),
      authority: ref("authority"),
      allowOnce: lit(false),
      serverTime: INT0,
    }),
  },
  "door.threads.query": {
    direction: "client_to_door_query",
    schema: obj({ group: { enum: ["needs_you", "running", "recent"] } }, { cursor: ref("cursor_token") }),
  },
  "door.threads.first_page.response": {
    direction: "door_to_client",
    schema: obj({
      view: ref("view_token"),
      counts: obj({ needs_you: INT0, running: INT0, recent: INT0 }),
      threads: arr(ref("row"), 0, 30),
      next: nullable(ref("cursor_token")),
    }),
  },
  "door.threads.next_page.response": {
    direction: "door_to_client",
    schema: obj({ view: ref("view_token"), threads: arr(ref("row"), 0, 30), next: nullable(ref("cursor_token")) }),
  },
  "door.thread_detail.response": {
    direction: "door_to_client",
    schema: obj({
      view: ref("view_token"),
      companyBinding: obj({ designation: ref("uuid"), homeId: ref("uuid") }),
      row: ref("row"),
      activeRunId: nullable(ref("opaque_id")),
      items: arr(ref("item"), 0, 200),
      older: nullable(ref("cursor_token")),
      events: ref("cursor_token"),
    }),
  },
  "door.diff.response": {
    direction: "door_to_client",
    schema: obj({
      thread: ref("opaque_id"),
      ordinal: INT1,
      view: ref("view_token"),
      byteLength: { type: "integer", min: 0, max: 1048576 },
      files: arr(obj({ path: { type: "string", min: 1, max: 1024 }, additions: INT0, deletions: INT0 }), 0, 512),
      diffText: { type: "string", min: 0, max: 1048576 },
    }),
  },
  "door.cursor.payload": {
    direction: "internal_door",
    schema: anyOf(
      obj({ kind: lit("list"), contract: lit("atum.company-work/1"), company: ref("uuid"), actorRef: ref("member_ref"), inc: INT1, host: ref("uuid"), designation: ref("designation_ref"), view: ref("view_revision"), group: { enum: ["needs_you", "running", "recent"] }, offset: INT0 }),
      obj({ kind: lit("history"), contract: lit("atum.company-work/1"), company: ref("uuid"), actorRef: ref("member_ref"), inc: INT1, host: ref("uuid"), designation: ref("designation_ref"), view: ref("view_revision"), thread: ref("opaque_id"), beforeSeq: INT1 }),
      obj({ kind: lit("events"), contract: lit("atum.company-work/1"), company: ref("uuid"), actorRef: ref("member_ref"), inc: INT1, host: ref("uuid"), designation: ref("designation_ref"), view: ref("view_revision"), thread: ref("opaque_id"), afterSeq: INT0 }),
    ),
  },
  "door.reply.request": {
    direction: "client_to_door_mutation",
    schema: obj({ ticket: ref("jwt_compact"), action: ref("reply_action"), sig: ref("p256_sig"), text: { type: "string", min: 1, max: 16384 } }),
  },
  "door.reply.response": {
    direction: "door_to_client",
    schema: anyOf(
      obj({ recorded: obj({ state: { enum: ["started", "queued"] }, messageId: ref("uuid"), runId: ref("opaque_id"), at: ref("rfc3339") }) }),
      ref("accepted_pruned_unknown"),
    ),
  },
  "door.deny.request": {
    direction: "client_to_door_mutation",
    schema: obj({ ticket: ref("jwt_compact"), action: ref("deny_action"), sig: ref("p256_sig") }),
  },
  "door.deny.response": {
    direction: "door_to_client",
    schema: anyOf(
      obj({ recorded: obj({ decision: lit("deny"), request: ref("opaque_id"), at: ref("rfc3339") }), delivery: lit("pending") }),
      ref("accepted_pruned_unknown"),
    ),
  },
  "door.stop.request": {
    direction: "client_to_door_mutation",
    schema: obj({ ticket: ref("jwt_compact"), action: ref("stop_action"), sig: ref("p256_sig") }),
  },
  "door.stop.response": {
    direction: "door_to_client",
    schema: anyOf(
      obj({ recorded: obj({ run: ref("opaque_id"), stopped: lit(true), at: ref("rfc3339") }) }),
      ref("accepted_pruned_unknown"),
    ),
  },
  "door.error.response": {
    direction: "door_to_client",
    schema: anyOf(
      obj({ error: lit("already_resolved"), decision: { enum: ["allow_once", "deny", "other"] }, resolver: ref("resolver") }),
      obj({ error: ref("door_simple_refusal_code") }),
    ),
  },
  "boundary.rd7_refusal": {
    direction: "boundary_fixture",
    schema: anyOf(
      obj({
        boundaryId: lit("B4-company-host"),
        rd7Rule: lit("C1"),
        deviceServiceId: ref("uuid"),
        environmentId: ref("uuid"),
        projectId: ref("opaque_id"),
        workspaceDigest: ref("sha256"),
        designationState: { enum: ["active", "suspended", "released", "abandoned"] },
        confirmedSealOnly: { type: "boolean" },
        classificationRecord: obj({ classification: lit("restricted"), basis: lit("company_host") }),
        rd7PlatformMintRefusal: obj({ status: lit(403), body: obj({ error: lit("host_restricted") }) }),
        rd7DoorRefusal: obj({ status: lit(404), body: obj({ error: lit("not_available") }) }),
        personalScopeAdmitted: lit(false),
      }),
      obj({
        boundaryId: lit("B4-claimed-project"),
        rd7Rule: lit("C3"),
        deviceServiceId: ref("uuid"),
        environmentId: ref("uuid"),
        projectId: ref("opaque_id"),
        workspaceDigest: ref("sha256"),
        companyId: ref("uuid"),
        companyProjectId: ref("uuid"),
        classificationRecord: obj({ classification: lit("company"), basis: lit("company_claim") }),
        rd7DoorRefusal: obj({ status: lit(404), body: obj({ error: lit("not_available") }) }),
        personalScopeAdmitted: lit(false),
      }),
    ),
  },
  "vector.generic": {
    direction: "conformance_vector",
    schema: { type: "object", required: { profile: { type: "string", min: 1, max: 128 } }, optional: {}, additional: true },
  },
};

// Project and spend visibility must survive validation in non-JavaScript clients.
const summary = messages["platform.work_summary.response"].schema.required;
types.summary_host = summary.host;
types.summary_spend = summary.spend;
messages["platform.work_summary.response"].schema = anyOf(
  ...[true, false].flatMap((onProject) => [true, false].map((admin) => obj({
    ...summary,
    callerRole: admin ? { enum: ["owner", "admin"] } : lit("member"),
    projectAccess: lit(onProject ? "on_project" : "none_for_you"),
    callerAuthority: onProject ? summary.callerAuthority : { type: "null" },
    host: onProject ? ref("summary_host") : { type: "null" },
    spend: admin ? ref("summary_spend") : { type: "null" },
  }))),
);
const ledger = messages["platform.actions.response"].schema.required.actions;
ledger.items = anyOf(
  obj({ ...ledger.items.required, actorErased: lit(true), actorRef: { type: "null" } }),
  obj({ ...ledger.items.required, actorErased: lit(false), actorRef: ref("member_ref") }),
);

// Narrow proof.op in the portable contract as well as in the published JSON Schema.
for (const op of cw.COMPANY_WORK_HOST_PROOF_OPS) {
  const name = "device." + op.slice("company_work_".length) + ".request";
  messages[name].schema.required.hostProof = obj({
    proof: obj({ ...types.host_proof_payload.required, op: lit(op) }),
    signature: ref("p256_sig"),
  });
}

const invariants = [
  { id: "ticket_actor_authority", message: "assertion.ticket_claims", op: "same", left: "actor.authority", right: "authority", required: true },
  ...["reply", "deny", "stop"].map((kind) => ({
    id: "door_" + kind + "_action_lifetime", message: "door." + kind + ".request",
    op: "eq", left: "action.exp", right: ["action.iat"], offset: 120, required: true,
  })),
  { id: "read_assertion_aud_matches_host", message: "assertion.read_claims", op: "prefixed_same", left: "aud", right: "host.id", prefix: "atum-company-work:", required: true },
  { id: "read_assertion_lifetime_bounds", message: "assertion.read_claims", op: "difference_bounds", left: "exp", right: "iat", min: 1, max: 60, required: true },
  { id: "ticket_aud_matches_host", message: "assertion.ticket_claims", op: "prefixed_same", left: "aud", right: "host.id", prefix: "atum-company-work:", required: true },
  { id: "ticket_lifetime_exact_120s", message: "assertion.ticket_claims", op: "eq", left: "exp", right: ["iat"], offset: 120, required: true },
  { id: "ticket_cnf_jkt_matches_client", message: "assertion.ticket_claims", op: "same", left: "cnf.jkt", right: "client.jkt", required: true },
  { id: "ticket_actor_ref_matches_sub", message: "assertion.ticket_claims", op: "same", left: "actor.ref", right: "sub", required: true },
  { id: "ticket_request_action_lifetime_120s", message: "platform.ticket.request", op: "eq", left: "action.exp", right: ["action.iat"], offset: 120, required: true },
  { id: "host_statement_lifetime_bounds", message: "device.host_statement_set.request", op: "difference_bounds", left: "statement.expiresAt", right: "statement.issuedAt", min: 1, max: 900000, required: true },
  { id: "host_statement_ttl_matches", message: "device.host_statement_set.request", op: "eq", left: "statement.expiresAt", right: ["statement.issuedAt", "ttlMs"], offset: 0, required: true },
];

const state_machines = {
  designation_lifecycle: {
    states: ["active", "suspended", "released", "abandoned", "erased"],
    initial: ["active"],
    terminal: ["abandoned", "erased"],
    transitions: [
      ["active", "suspended", "work_off_or_custodian_lost_or_company_closed"],
      ["active", "released", "owner_or_admin_release"],
      ["active", "abandoned", "owner_declare_lost"],
      ["suspended", "active", "work_on_or_resume_without_erase_auth"],
      ["suspended", "abandoned", "owner_declare_lost"],
      ["suspended", "erased", "confirmed_erase_receipt"],
      ["released", "active", "resume_without_erase_auth"],
      ["released", "abandoned", "owner_declare_lost"],
      ["released", "erased", "confirmed_erase_receipt"],
    ],
  },
  cleanup_obligation_lifecycle: {
    states: ["pending", "claimed", "confirmed", "superseded"],
    initial: ["pending"],
    terminal: ["confirmed", "superseded"],
    transitions: [
      ["pending", "claimed", "claim_recorded"],
      ["pending", "superseded", "resume_or_erase_supersedes_seal"],
      ["claimed", "confirmed", "receipt_verified"],
      ["claimed", "pending", "claimant_deleted_s10"],
      ["claimed", "superseded", "resume_or_erase_supersedes_seal"],
    ],
  },
  ticket_lifecycle: {
    states: ["issued", "redeemed", "abandoned", "refused", "void", "expired"],
    initial: ["issued"],
    terminal: ["abandoned", "refused", "void", "expired"],
    transitions: [
      ["issued", "redeemed", "online_redeem_committed"],
      ["issued", "void", "revocation_or_designation_exit"],
      ["issued", "expired", "ttl_120s_elapsed"],
      ["issued", "refused", "redeem_check_failed"],
      ["redeemed", "abandoned", "recovery_withdrawn_or_expired"],
    ],
  },
  run_lifecycle: {
    states: ["open", "closing", "settled"],
    initial: ["open"],
    terminal: ["settled"],
    transitions: [
      ["open", "closing", "close_or_expiry_or_fence"],
      ["closing", "settled", "all_calls_charged_or_call_deadline"],
    ],
  },
};

// ---------------------------------------------------------------------------
// Cross-language vectors
// ---------------------------------------------------------------------------

const canonicalActionsVector = {
  profile: "atum.company-work.canonical-actions/1",
  gAcpDecision: cw.COMPANY_WORK_G_ACP_DECISION,
  publicKeys: TEST_KEYS,
  cases: [
    {
      id: "reply-desktop",
      kind: "Reply",
      enabled: true,
      refusalCode: null,
      refusalStatus: null,
      keyPurpose: "identity",
      keyName: "desktopIdentity",
      text: REPLY_TEXT,
      payload: ACTION_REPLY,
      canonicalBytesUtf8: signedBytes("Reply", ACTION_REPLY).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("Reply", ACTION_REPLY)),
      sig: SIGS.reply,
      tamperedSig: tamperSig(SIGS.reply),
      tamperedPayload: { ...ACTION_REPLY, textSha256: sha256Hex("tampered reply text") },
    },
    {
      id: "reply-ios",
      kind: "Reply",
      enabled: true,
      refusalCode: null,
      refusalStatus: null,
      keyPurpose: "identity",
      keyName: "phoneIdentity",
      text: REPLY_TEXT_IOS,
      payload: ACTION_REPLY_IOS,
      canonicalBytesUtf8: signedBytes("Reply", ACTION_REPLY_IOS).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("Reply", ACTION_REPLY_IOS)),
      sig: SIGS.replyIos,
      tamperedSig: tamperSig(SIGS.replyIos),
      tamperedPayload: { ...ACTION_REPLY_IOS, cgen: 42 },
    },
    {
      id: "deny-with-evidence",
      kind: "Deny",
      enabled: true,
      refusalCode: null,
      refusalStatus: null,
      keyPurpose: "identity",
      keyName: "desktopIdentity",
      payload: ACTION_DENY_EVIDENCE,
      canonicalBytesUtf8: signedBytes("Deny", ACTION_DENY_EVIDENCE).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("Deny", ACTION_DENY_EVIDENCE)),
      sig: SIGS.denyEvidence,
      tamperedSig: tamperSig(SIGS.denyEvidence),
      tamperedPayload: { ...ACTION_DENY_EVIDENCE, cause: "prompt_cancelled" },
    },
    {
      id: "deny-null-evidence-prompt-cancelled",
      kind: "Deny",
      enabled: true,
      refusalCode: null,
      refusalStatus: null,
      keyPurpose: "identity",
      keyName: "phoneIdentity",
      payload: ACTION_DENY_NULL,
      canonicalBytesUtf8: signedBytes("Deny", ACTION_DENY_NULL).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("Deny", ACTION_DENY_NULL)),
      sig: SIGS.denyNull,
      tamperedSig: tamperSig(SIGS.denyNull),
      tamperedPayload: { ...ACTION_DENY_NULL, request: "req_cw_other" },
    },
    {
      id: "stop-run",
      kind: "Stop",
      enabled: true,
      refusalCode: null,
      refusalStatus: null,
      keyPurpose: "identity",
      keyName: "desktopIdentity",
      payload: ACTION_STOP,
      canonicalBytesUtf8: signedBytes("Stop", ACTION_STOP).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("Stop", ACTION_STOP)),
      sig: SIGS.stop,
      tamperedSig: tamperSig(SIGS.stop),
      tamperedPayload: { ...ACTION_STOP, run: "run_cw_02" },
    },
    {
      id: "allow-once-reserved-not-enabled",
      kind: "AllowOnce",
      enabled: false,
      refusalCode: "kind_not_enabled",
      refusalStatus: 403,
      keyPurpose: "approval",
      keyName: "desktopApproval",
      payload: ACTION_ALLOW_RESERVED,
      canonicalBytesUtf8: signedBytes("AllowOnce", ACTION_ALLOW_RESERVED).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("AllowOnce", ACTION_ALLOW_RESERVED)),
      sig: SIGS.allowOnceReserved,
      tamperedSig: tamperSig(SIGS.allowOnceReserved),
      tamperedPayload: { ...ACTION_ALLOW_RESERVED, evidenceSha256: sha256Hex("tampered-evidence") },
    },
    {
      id: "answer-reserved-not-enabled",
      kind: "Answer",
      enabled: false,
      refusalCode: "kind_not_enabled",
      refusalStatus: 403,
      keyPurpose: "identity",
      keyName: "desktopIdentity",
      payload: ACTION_ANSWER_RESERVED,
      canonicalBytesUtf8: signedBytes("Answer", ACTION_ANSWER_RESERVED).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("Answer", ACTION_ANSWER_RESERVED)),
      sig: SIGS.answerReserved,
      tamperedSig: tamperSig(SIGS.answerReserved),
      tamperedPayload: { ...ACTION_ANSWER_RESERVED, answersSha256: sha256Hex('{"q_env":{"selected":[1]}}') },
    },
  ],
};

const hostProofVector = {
  profile: "atum.company-work.host-proof/1",
  publicKeys: TEST_KEYS,
  hostOpCases: Object.entries(HOST_PROOFS).map(([op, entry]) => ({
    id: `host-op-${op}`,
    op,
    keyName: "hostIdentity",
    wrongDeviceKeyName: "otherMacIdentity",
    body: HOST_OP_BODIES[op],
    payload: entry.proof,
    canonicalBytesUtf8: signedBytes("HostOp", entry.proof).toString("utf8"),
    canonicalBytesSha256: sha256Hex(signedBytes("HostOp", entry.proof)),
    sig: entry.signature,
    tamperedSig: tamperSig(entry.signature),
    wrongDeviceSig: entry.wrongMacSig,
    tamperedPayload: { ...entry.proof, bodySha256: sha256Hex("tampered-host-op-body") },
  })),
  auxiliarySignedDomains: [
    {
      id: "mint-request",
      domain: "MintRequest",
      keyName: "desktopIdentity",
      payload: MINT_BODY,
      canonicalBytesUtf8: signedBytes("MintRequest", MINT_BODY).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("MintRequest", MINT_BODY)),
      sig: SIGS.mint,
      tamperedSig: tamperSig(SIGS.mint),
    },
    {
      id: "designate-first",
      domain: "DesignateRequest",
      keyName: "hostIdentity",
      payload: DESIGNATE_FIRST,
      canonicalBytesUtf8: signedBytes("DesignateRequest", DESIGNATE_FIRST).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("DesignateRequest", DESIGNATE_FIRST)),
      sig: SIGS.designateFirst,
      tamperedSig: tamperSig(SIGS.designateFirst),
    },
    {
      id: "designate-resume",
      domain: "DesignateRequest",
      keyName: "claimantIdentity",
      payload: DESIGNATE_RESUME,
      canonicalBytesUtf8: signedBytes("DesignateRequest", DESIGNATE_RESUME).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("DesignateRequest", DESIGNATE_RESUME)),
      sig: SIGS.designateResume,
      tamperedSig: tamperSig(SIGS.designateResume),
    },
    {
      id: "host-statement",
      domain: "HostStatement",
      keyName: "hostIdentity",
      environmentKeyName: "envEd25519",
      payload: HOST_STATEMENT,
      canonicalBytesUtf8: signedBytes("HostStatement", HOST_STATEMENT).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("HostStatement", HOST_STATEMENT)),
      sig: SIGS.hostStatement,
      tamperedSig: tamperSig(SIGS.hostStatement),
      environmentSig: SIGS.hostStatementEnvSig,
      tamperedEnvironmentSig: tamperSig(SIGS.hostStatementEnvSig),
    },
    {
      id: "cleanup-claim-seal",
      domain: "CleanupClaim",
      keyName: "claimantIdentity",
      payload: CLEANUP_CLAIM_SEAL,
      canonicalBytesUtf8: signedBytes("CleanupClaim", CLEANUP_CLAIM_SEAL).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("CleanupClaim", CLEANUP_CLAIM_SEAL)),
      sig: SIGS.cleanupClaimSeal,
      tamperedSig: tamperSig(SIGS.cleanupClaimSeal),
    },
    {
      id: "cleanup-claim-erase",
      domain: "CleanupClaim",
      keyName: "claimantIdentity",
      payload: CLEANUP_CLAIM_ERASE,
      canonicalBytesUtf8: signedBytes("CleanupClaim", CLEANUP_CLAIM_ERASE).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("CleanupClaim", CLEANUP_CLAIM_ERASE)),
      sig: SIGS.cleanupClaimErase,
      tamperedSig: tamperSig(SIGS.cleanupClaimErase),
    },
    {
      id: "cleanup-receipt-seal",
      domain: "CleanupReceipt",
      keyName: "claimantIdentity",
      payload: CLEANUP_RECEIPT_SEAL,
      canonicalBytesUtf8: signedBytes("CleanupReceipt", CLEANUP_RECEIPT_SEAL).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("CleanupReceipt", CLEANUP_RECEIPT_SEAL)),
      sig: SIGS.cleanupReceiptSeal,
      tamperedSig: tamperSig(SIGS.cleanupReceiptSeal),
    },
    {
      id: "cleanup-receipt-erase",
      domain: "CleanupReceipt",
      keyName: "claimantIdentity",
      payload: CLEANUP_RECEIPT_ERASE,
      canonicalBytesUtf8: signedBytes("CleanupReceipt", CLEANUP_RECEIPT_ERASE).toString("utf8"),
      canonicalBytesSha256: sha256Hex(signedBytes("CleanupReceipt", CLEANUP_RECEIPT_ERASE)),
      sig: SIGS.cleanupReceiptErase,
      tamperedSig: tamperSig(SIGS.cleanupReceiptErase),
    },
  ],
};

const JWT_HEADER = { alg: "EdDSA", typ: "atum-company-work+jwt", kid: TEST_KEYS.assertionEd25519.kid };
const READ_CLAIMS = {
  iss: "https://api.atum.test",
  aud: `atum-company-work:${HOST_DEVICE_ID}`,
  sub: MEMBER_REF_ALICE,
  iat: 1797200000,
  exp: 1797200060,
  jti: JTI_READ,
  space: "company",
  purpose: "read",
  company: COMPANY_ID,
  cgen: 41,
  inc: 3,
  host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
  designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
  env: ENV_ID,
  authority: "reply",
  client: { kind: "desktop", id: DESKTOP_CLIENT_ID, epoch: 4, jkt: TEST_KEYS.desktopIdentity.kid },
};
const mkTicketClaims = (purpose, jti, ticketId, actionId, digest) => ({
  iss: "https://api.atum.test",
  aud: `atum-company-work:${HOST_DEVICE_ID}`,
  sub: MEMBER_REF_ALICE,
  iat: 1797200000,
  exp: 1797200120,
  jti,
  space: "company",
  purpose,
  company: COMPANY_ID,
  cgen: 41,
  inc: 3,
  host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
  designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
  env: ENV_ID,
  authority: "reply",
  client: { kind: "desktop", id: DESKTOP_CLIENT_ID, epoch: 4, jkt: TEST_KEYS.desktopIdentity.kid },
  act: { ticket: ticketId, actionId, digest },
  actor: { ref: MEMBER_REF_ALICE, role: "member", authority: "reply" },
  cnf: { purpose: "identity", jkt: TEST_KEYS.desktopIdentity.kid, jwk: TEST_KEYS.desktopIdentity.jwk },
  stampedAt: "2026-12-14T01:00:00Z",
});
const TICKET_REPLY_CLAIMS = mkTicketClaims("Reply", JTI_REPLY, TICKET_ID_REPLY, ACTION_ID_REPLY, sha256Hex(signedBytes("Reply", ACTION_REPLY)));
const TICKET_DENY_CLAIMS = mkTicketClaims("Deny", JTI_DENY, TICKET_ID_DENY, ACTION_ID_DENY_EV, sha256Hex(signedBytes("Deny", ACTION_DENY_EVIDENCE)));
const TICKET_STOP_CLAIMS = mkTicketClaims("Stop", JTI_STOP, TICKET_ID_STOP, ACTION_ID_STOP, sha256Hex(signedBytes("Stop", ACTION_STOP)));

const assertionTicketVector = {
  profile: "atum.company-work.assertion-ticket-conformance/1",
  jwks: { keys: [TEST_KEYS.assertionEd25519.jwk] },
  crossSurfaceIsolation: {
    companyWorkTyp: "atum-company-work+jwt",
    companyWorkSpace: "company",
    rd7WorkPhoneTyp: "atum-work-phone+jwt",
    rd7WorkPhoneSpace: "personal",
    connectTyp: "atum-relay-assertion+jwt",
    refusedCrossCredentials: [
      "atum-work-phone+jwt",
      "atum-relay-assertion+jwt",
      "native_session",
      "account_bearer",
      "agent_grant",
    ],
  },
  signedValidJwts: [
    { id: "read-assertion", purpose: "read", jwt: JWTS.read, expected: READ_CLAIMS },
    { id: "ticket-reply", purpose: "Reply", jwt: JWTS.reply, expected: TICKET_REPLY_CLAIMS },
    { id: "ticket-deny", purpose: "Deny", jwt: JWTS.deny, expected: TICKET_DENY_CLAIMS },
    { id: "ticket-stop", purpose: "Stop", jwt: JWTS.stop, expected: TICKET_STOP_CLAIMS },
  ],
  readConformanceMatrix: [
    { id: "valid-at-iat", expect: "accept", expectedReason: null, platformNowSeconds: 1797200000, lastSyncAgeSeconds: 15, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "valid-last-second", expect: "accept", expectedReason: null, platformNowSeconds: 1797200059, lastSyncAgeSeconds: 90, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "reject-at-exact-exp", expect: "reject", expectedReason: "expired", platformNowSeconds: 1797200060, lastSyncAgeSeconds: 90, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "reject-1s-past-exp-zero-skew", expect: "reject", expectedReason: "expired", platformNowSeconds: 1797200061, lastSyncAgeSeconds: 15, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "valid-iat-30s-ahead", expect: "accept", expectedReason: null, platformNowSeconds: 1797199970, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "reject-iat-31s-ahead", expect: "reject", expectedReason: "not_yet_valid", platformNowSeconds: 1797199969, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "reject-sync-stale-91s", expect: "reject", expectedReason: "sync_stale", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 91, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "reject-never-synced", expect: "reject", expectedReason: "sync_stale", platformNowSeconds: 1797200010, lastSyncAgeSeconds: null, header: JWT_HEADER, claims: READ_CLAIMS },
    { id: "reject-lower-agen-authority-changed", expect: "reject", expectedReason: "authority_changed", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: { ...READ_CLAIMS, designation: { id: DESIGNATION_ID, epoch: 2, agen: 4 } } },
    { id: "reject-higher-agen-sync-required", expect: "reject", expectedReason: "sync_required", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: { ...READ_CLAIMS, designation: { id: DESIGNATION_ID, epoch: 2, agen: 6 } } },
    { id: "reject-lower-epoch-authority-changed", expect: "reject", expectedReason: "authority_changed", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: { ...READ_CLAIMS, designation: { id: DESIGNATION_ID, epoch: 1, agen: 5 } } },
    { id: "reject-higher-epoch-sync-required", expect: "reject", expectedReason: "sync_required", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: { ...READ_CLAIMS, designation: { id: DESIGNATION_ID, epoch: 3, agen: 5 } } },
    { id: "reject-b6-rd7-work-phone-typ", expect: "reject", expectedReason: "invalid_header", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: { ...JWT_HEADER, typ: "atum-work-phone+jwt" }, claims: READ_CLAIMS },
    { id: "reject-b6-connect-typ", expect: "reject", expectedReason: "invalid_header", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: { ...JWT_HEADER, typ: "atum-relay-assertion+jwt" }, claims: READ_CLAIMS },
    { id: "reject-b6-personal-space", expect: "reject", expectedReason: "invalid_claims", platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: { ...READ_CLAIMS, space: "personal" } },
    { id: "accept-cgen-not-compared-by-host", expect: "accept", expectedReason: null, platformNowSeconds: 1797200010, lastSyncAgeSeconds: 10, header: JWT_HEADER, claims: { ...READ_CLAIMS, cgen: 999 } },
  ],
};

// Full §5.3 role & permission matrix vector (computed directly via reference evaluator & frozen!)
const MATRIX_CALLERS = [
  { id: "owner_on_project", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "owner", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "admin_on_project", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "admin", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "owner_off_project", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "owner", onProject: false, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "admin_off_project", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "admin", onProject: false, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "member_on_project_read", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "member", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "read" },
  { id: "member_on_project_reply", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "member", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "member_on_project_approve_inert", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "member", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "approve" },
  { id: "member_off_project", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "active", role: "member", onProject: false, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "invited_member", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "invited", role: "member", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "revoking_member", principalKind: "human", humanActive: true, companyOpen: true, membershipState: "revoking", role: "member", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
  { id: "agent_principal", principalKind: "agent", humanActive: true, companyOpen: true, membershipState: "active", role: "member", onProject: true, designationActive: true, workSwitchOn: true, memberAuthority: "reply" },
];

const rolePermissionMatrixVector = {
  profile: "atum.company-work.role-permission-matrix/1",
  approveInertInV1: true,
  gAcpAllowOnceEnabled: false,
  cases: MATRIX_CALLERS.flatMap((caller) =>
    cw.COMPANY_WORK_MATRIX_ACTIONS.map((action) => {
      const verdict = cw.evaluateCompanyWorkMatrixAction(caller, action);
      return {
        callerId: caller.id,
        caller,
        action,
        allowed: verdict.allowed,
        ...(verdict.allowed ? { effectiveAuthority: verdict.effectiveAuthority } : { reason: verdict.reason }),
      };
    }),
  ),
};

const refusalCodesVector = {
  profile: "atum.company-work.refusal-codes/1",
  platformAndGateway: Object.entries(cw.COMPANY_WORK_REFUSAL_STATUS).map(([code, status]) => ({
    code,
    status,
    surface:
      code === "grant_superseded"
        ? "gateway"
        : code === "fresh_acceptance_required"
          ? "personal_work_floor"
          : "platform",
  })),
  door: Object.entries(cw.COMPANY_WORK_DOOR_REFUSAL_STATUS).map(([code, status]) => ({
    code,
    status,
    surface: "company_door",
  })),
};

const B4_COMPANY_HOST = {
  boundaryId: "B4-company-host",
  rd7Rule: "C1",
  deviceServiceId: HOST_DEVICE_ID,
  environmentId: ENV_ID,
  projectId: "proj_company_01",
  workspaceDigest: WORKSPACE_DIGEST,
  designationState: "released",
  confirmedSealOnly: true,
  classificationRecord: { classification: "restricted", basis: "company_host" },
  rd7PlatformMintRefusal: { status: 403, body: { error: "host_restricted" } },
  rd7DoorRefusal: { status: 404, body: { error: "not_available" } },
  personalScopeAdmitted: false,
};

const B4_CLAIMED_PROJECT = {
  boundaryId: "B4-claimed-project",
  rd7Rule: "C3",
  deviceServiceId: CLAIMANT_DEVICE_ID,
  environmentId: ENV_ID,
  projectId: "proj_company_01",
  workspaceDigest: WORKSPACE_DIGEST,
  companyId: COMPANY_ID,
  companyProjectId: PROJECT_ID,
  classificationRecord: { classification: "company", basis: "company_claim" },
  rd7DoorRefusal: { status: 404, body: { error: "not_available" } },
  personalScopeAdmitted: false,
};

const rd7BoundaryVector = {
  profile: "atum.company-work.rd7-boundary-b4/1",
  amendmentR4_1: "Confirmed seal NEVER releases custody or clears B1; confirmed erase discharges earlier superseded/historical obligations for that home and clears B1.",
  amendmentR4_2: "work_floor_read is exempt from company rollout and entitlement gating while Unit 2 is installed.",
  rolloutExemptOperations: [...cw.COMPANY_WORK_ROLLOUT_EXEMPT_OPS],
  b4Fixtures: [B4_COMPANY_HOST, B4_CLAIMED_PROJECT],
};

// ---------------------------------------------------------------------------
// Fixtures table (every request, answer, refusal, B4 boundary, state machine, vector)
// ---------------------------------------------------------------------------

const SAMPLE_ROW_NEEDS = {
  id: "thr_company_01",
  title: "Fix gateway hold settlement race",
  project: "atum-platform",
  branch: "feat/settlement-fix",
  state: "needs_you",
  steps: 4,
  elapsedMs: 18500,
  updatedAt: "2026-12-14T01:00:00Z",
  diff: { files: 3, additions: 94, deletions: 12 },
  pending: { id: "req_cw_01", kind: "approval", createdAt: "2026-12-14T00:59:55Z" },
  pendingCount: 1,
};

const SAMPLE_ACTOR = {
  ref: MEMBER_REF_ALICE,
  role: "member",
  authority: "reply",
  via: "desktop",
  ticket: TICKET_ID_REPLY,
  stampedAt: "2026-12-14T01:00:00Z",
};

const fixtureTable = {
  // Platform routes & capability
  "fixtures/platform/capabilities-enabled.response.accept.json": [
    "message",
    "platform.capabilities.response",
    { schemaVersion: 1, companies: { [COMPANY_ID]: { contract: "atum.company-work/1", entitled: true, enabled: true, allowOnce: false } } },
  ],
  "fixtures/platform/capabilities-flag-off.response.accept.json": [
    "message",
    "platform.capabilities.response",
    { schemaVersion: 1, companies: {} },
  ],
  "fixtures/platform/capabilities-allow-once-true.response.reject.json": [
    "message",
    "platform.capabilities.response",
    { schemaVersion: 1, companies: { [COMPANY_ID]: { contract: "atum.company-work/1", entitled: true, enabled: true, allowOnce: true } } },
    "const",
  ],
  "fixtures/platform/work-summary-owner.response.accept.json": [
    "message",
    "platform.work_summary.response",
    {
      companyId: COMPANY_ID,
      contract: "atum.company-work/1",
      workEnabled: true,
      allowOnce: false,
      callerRole: "owner",
      callerAuthority: "approve",
      projectAccess: "on_project",
      spend: { state: "on", fundingEnabled: true, payerStopped: false },
      host: {
        designationId: DESIGNATION_ID,
        designationEpoch: 2,
        agen: 5,
        homeId: HOME_ID,
        companyProjectId: PROJECT_ID,
        projectName: "Settlement",
        state: "active",
        suspendReason: null,
        eraseAuthorized: false,
        memberAuthority: "reply",
        lastSyncAt: "2026-12-14T00:59:50Z",
        online: true,
        endpoint: "https://cw-host-a.work-tunnel.atum.test",
      },
    },
  ],
  "fixtures/platform/work-summary-member-none-for-you.response.accept.json": [
    "message",
    "platform.work_summary.response",
    {
      companyId: COMPANY_ID,
      contract: "atum.company-work/1",
      workEnabled: true,
      allowOnce: false,
      callerRole: "member",
      callerAuthority: null,
      projectAccess: "none_for_you",
      spend: null,
      host: null,
    },
  ],
  "fixtures/platform/settings.request.accept.json": ["message", "platform.settings.request", { enabled: true }],
  "fixtures/platform/settings.response.accept.json": ["message", "platform.settings.response", { companyId: COMPANY_ID, enabled: true, revision: 3, setAt: "2026-12-14T00:50:00Z" }],
  "fixtures/platform/host-authority.request.accept.json": ["message", "platform.host_authority.request", { memberAuthority: "reply" }],
  "fixtures/platform/host-authority.response.accept.json": ["message", "platform.host_authority.response", { designationId: DESIGNATION_ID, designationEpoch: 2, agen: 6, memberAuthority: "reply", updatedAt: "2026-12-14T00:55:00Z" }],
  "fixtures/platform/host-release.response.accept.json": ["message", "platform.host_release.response", { designationId: DESIGNATION_ID, designationEpoch: 2, state: "released", transition: 2, cleanupKind: "seal", releasedAt: "2026-12-14T01:05:00Z" }],
  "fixtures/platform/host-abandon.request.accept.json": ["message", "platform.host_abandon.request", { designationId: DESIGNATION_ID }],
  "fixtures/platform/host-abandon.response.accept.json": ["message", "platform.host_abandon.response", { designationId: DESIGNATION_ID, designationEpoch: 2, state: "abandoned", eraseAuthorized: true, transition: 2, cleanupKind: "erase", abandonedAt: "2026-12-14T01:06:00Z" }],
  "fixtures/platform/host-erase.request.accept.json": ["message", "platform.host_erase.request", { designationId: DESIGNATION_ID }],
  "fixtures/platform/host-erase.response.accept.json": ["message", "platform.host_erase.response", { designationId: DESIGNATION_ID, designationEpoch: 2, state: "released", eraseAuthorized: true, eraseAuthorizedAt: "2026-12-14T01:07:00Z", transition: 2, cleanupKind: "erase" }],
  "fixtures/platform/assertion.request.accept.json": ["message", "platform.assertion.request", { body: MINT_BODY, sig: SIGS.mint }],
  "fixtures/platform/assertion.response.accept.json": ["message", "platform.assertion.response", { assertion: JWTS.read, expiresAt: 1797200060, endpoint: "https://cw-host-a.work-tunnel.atum.test" }],
  "fixtures/platform/ticket-reply.request.accept.json": ["message", "platform.ticket.request", { kind: "Reply", action: ACTION_REPLY, sig: SIGS.reply }],
  "fixtures/platform/ticket-deny.request.accept.json": ["message", "platform.ticket.request", { kind: "Deny", action: ACTION_DENY_EVIDENCE, sig: SIGS.denyEvidence }],
  "fixtures/platform/ticket-stop.request.accept.json": ["message", "platform.ticket.request", { kind: "Stop", action: ACTION_STOP, sig: SIGS.stop }],
  "fixtures/platform/ticket-allow-once-reserved.request.reject.json": ["message", "platform.ticket.request", { kind: "AllowOnce", action: ACTION_ALLOW_RESERVED, sig: SIGS.allowOnceReserved }, "variant"],
  "fixtures/platform/ticket-answer-reserved.request.reject.json": ["message", "platform.ticket.request", { kind: "Answer", action: ACTION_ANSWER_RESERVED, sig: SIGS.answerReserved }, "variant"],
  "fixtures/platform/ticket-bad-lifetime.request.reject.json": ["message", "platform.ticket.request", { kind: "Reply", action: { ...ACTION_REPLY, exp: ACTION_REPLY.iat + 121 }, sig: SIGS.reply }, "invariant"],
  "fixtures/platform/ticket-reply.response.accept.json": ["message", "platform.ticket.response", { ticket: JWTS.reply, ticketId: TICKET_ID_REPLY, actionId: ACTION_ID_REPLY, kind: "Reply", digest: sha256Hex(signedBytes("Reply", ACTION_REPLY)), expiresAt: 1797200120, stampedAt: "2026-12-14T01:00:00Z", endpoint: "https://cw-host-a.work-tunnel.atum.test" }],
  "fixtures/platform/actions.response.accept.json": [
    "message",
    "platform.actions.response",
    {
      companyId: COMPANY_ID,
      thread: "thr_company_01",
      actions: [
        {
          ticketId: TICKET_ID_REPLY,
          actionId: ACTION_ID_REPLY,
          kind: "Reply",
          actorRef: MEMBER_REF_ALICE,
          actorErased: false,
          role: "member",
          authority: "reply",
          clientKind: "desktop",
          state: "redeemed",
          issuedAt: "2026-12-14T01:00:00Z",
          redeemedAt: "2026-12-14T01:00:01Z",
          settledAt: "2026-12-14T01:00:06Z",
          hostReportedOutcome: "started",
          hostReportedAt: "2026-12-14T01:00:05Z",
        },
        {
          ticketId: TICKET_ID_DENY,
          actionId: ACTION_ID_DENY_EV,
          kind: "Deny",
          actorRef: null,
          actorErased: true,
          role: "member",
          authority: "reply",
          clientKind: "ios",
          state: "redeemed",
          issuedAt: "2026-12-14T01:01:00Z",
          redeemedAt: "2026-12-14T01:01:01Z",
          settledAt: "2026-12-14T01:01:03Z",
          hostReportedOutcome: "denied",
          hostReportedAt: "2026-12-14T01:01:02Z",
        },
      ],
    },
  ],
  "fixtures/platform/jwks.response.accept.json": ["message", "platform.jwks.response", { keys: [TEST_KEYS.assertionEd25519.jwk] }],

  // ALL 28 §10.2 Platform / Gateway / Personal-floor refusal fixtures!
  ...Object.fromEntries(
    cw.COMPANY_WORK_REFUSAL_CODES.map((code) => [
      `fixtures/platform/error-${code.replace(/_/g, "-")}.response.accept.json`,
      [
        "message",
        "platform.error.response",
        code === "fresh_acceptance_required"
          ? { error: "fresh_acceptance_required", details: { reason: "fresh_acceptance_required", minimumAcceptanceEpoch: 8 } }
          : { error: code },
      ],
    ]),
  ),
  "fixtures/platform/error-fresh-acceptance-missing-details.response.reject.json": [
    "message",
    "platform.error.response",
    { error: "fresh_acceptance_required" },
    "variant",
  ],

  // Assertions & Tickets
  "fixtures/assertion/header.accept.json": ["message", "assertion.header", JWT_HEADER],
  "fixtures/assertion/header-wrong-typ.reject.json": ["message", "assertion.header", { ...JWT_HEADER, typ: "atum-work-phone+jwt" }, "const"],
  "fixtures/assertion/read-claims.accept.json": ["message", "assertion.read_claims", READ_CLAIMS],
  "fixtures/assertion/read-claims-aud-mismatch.reject.json": ["message", "assertion.read_claims", { ...READ_CLAIMS, aud: `atum-company-work:${CLAIMANT_DEVICE_ID}` }, "invariant"],
  "fixtures/assertion/read-claims-overlong-61s.reject.json": ["message", "assertion.read_claims", { ...READ_CLAIMS, exp: READ_CLAIMS.iat + 61 }, "invariant"],
  "fixtures/assertion/read-claims-personal-space.reject.json": ["message", "assertion.read_claims", { ...READ_CLAIMS, space: "personal" }, "const"],
  "fixtures/assertion/read-claims-leaked-principal.reject.json": ["message", "assertion.read_claims", { ...READ_CLAIMS, principal: "22222222-2222-4222-8222-222222222222" }, "forbidden_field"],
  "fixtures/assertion/ticket-reply-claims.accept.json": ["message", "assertion.ticket_claims", TICKET_REPLY_CLAIMS],
  "fixtures/assertion/ticket-deny-claims.accept.json": ["message", "assertion.ticket_claims", TICKET_DENY_CLAIMS],
  "fixtures/assertion/ticket-stop-claims.accept.json": ["message", "assertion.ticket_claims", TICKET_STOP_CLAIMS],
  "fixtures/assertion/ticket-aud-mismatch.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, aud: `atum-company-work:${CLAIMANT_DEVICE_ID}` }, "invariant"],
  "fixtures/assertion/ticket-lifetime-not-120s.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, exp: TICKET_REPLY_CLAIMS.iat + 60 }, "invariant"],
  "fixtures/assertion/ticket-cnf-jkt-mismatch.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, cnf: { ...TICKET_REPLY_CLAIMS.cnf, jkt: TEST_KEYS.phoneIdentity.kid } }, "invariant"],
  "fixtures/assertion/ticket-actor-ref-mismatch.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, actor: { ...TICKET_REPLY_CLAIMS.actor, ref: MEMBER_REF_BOB } }, "invariant"],
  "fixtures/assertion/ticket-actor-authority-mismatch.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, actor: { ...TICKET_REPLY_CLAIMS.actor, authority: "approve" } }, "invariant"],
  "fixtures/assertion/ticket-read-only.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, authority: "read" }, "enum"],
  "fixtures/assertion/ticket-answer-reserved.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, purpose: "Answer" }, "enum"],
  "fixtures/assertion/ticket-allow-once-reserved.reject.json": ["message", "assertion.ticket_claims", { ...TICKET_REPLY_CLAIMS, purpose: "AllowOnce" }, "enum"],

  // Device operations mirrored in company-work/v1
  "fixtures/device/floor-read.request.accept.json": ["message", "device.floor_read.request", { deviceServiceId: HOST_DEVICE_ID }],
  "fixtures/device/floor-read.response.accept.json": ["message", "device.floor_read.response", { deviceServiceId: HOST_DEVICE_ID, routeEpoch: 7, minimumAcceptanceEpoch: 8, acceptance: "none", cutoffPending: true, companyHost: false }],
  "fixtures/device/host-designate-first.request.accept.json": ["message", "device.host_designate.request", { request: DESIGNATE_FIRST, signature: SIGS.designateFirst }],
  "fixtures/device/host-designate-resume.request.accept.json": ["message", "device.host_designate.request", { request: DESIGNATE_RESUME, signature: SIGS.designateResume }],
  "fixtures/device/host-designate.response.accept.json": ["message", "device.host_designate.response", { designation: { id: DESIGNATION_ID, epoch: 2, agen: 5, homeId: HOME_ID, company: COMPANY_ID, companyProject: PROJECT_ID, state: "active", memberAuthority: "reply" }, resumed: false, recordedAt: "2026-12-14T00:50:00Z" }],
  "fixtures/device/host-statement-set.request.accept.json": ["message", "device.host_statement_set.request", { ...HOST_OP_BODIES.company_work_host_statement_set, hostProof: { proof: HOST_PROOFS.company_work_host_statement_set.proof, signature: HOST_PROOFS.company_work_host_statement_set.signature } }],
  "fixtures/device/host-statement-set-overlong.request.reject.json": ["message", "device.host_statement_set.request", { ...HOST_OP_BODIES.company_work_host_statement_set, ttlMs: 300000, statement: { ...HOST_STATEMENT, expiresAt: HOST_STATEMENT.issuedAt + 900001 }, hostProof: { proof: HOST_PROOFS.company_work_host_statement_set.proof, signature: HOST_PROOFS.company_work_host_statement_set.signature } }, "invariant"],
  "fixtures/device/host-statement-set-ttl-mismatch.request.reject.json": ["message", "device.host_statement_set.request", { ...HOST_OP_BODIES.company_work_host_statement_set, ttlMs: 300000, hostProof: { proof: HOST_PROOFS.company_work_host_statement_set.proof, signature: HOST_PROOFS.company_work_host_statement_set.signature } }, "invariant"],
  "fixtures/device/host-statement-set.response.accept.json": ["message", "device.host_statement_set.response", { designationId: DESIGNATION_ID, designationEpoch: 2, deviceServiceId: HOST_DEVICE_ID, enrollmentEpoch: 3, environmentId: ENV_ID, expiresAt: HOST_STATEMENT.expiresAt, recordedAt: 1797200001000 }],
  "fixtures/device/host-sync.request.accept.json": ["message", "device.host_sync.request", { ...HOST_OP_BODIES.company_work_host_sync, hostProof: { proof: HOST_PROOFS.company_work_host_sync.proof, signature: HOST_PROOFS.company_work_host_sync.signature } }],
  "fixtures/device/host-sync.response.accept.json": ["message", "device.host_sync.response", { designation: { id: DESIGNATION_ID, epoch: 2, state: "active", suspendReason: null }, agen: 5, switchRevision: 3, fundingState: "available", changes: [{ seq: 8, kind: "member_erased", memberRef: MEMBER_REF_BOB, at: "2026-12-14T00:59:55Z" }], serverTime: 1797200002 }],
  "fixtures/device/ticket-redeem.request.accept.json": ["message", "device.ticket_redeem.request", { ...HOST_OP_BODIES.company_work_ticket_redeem, hostProof: { proof: HOST_PROOFS.company_work_ticket_redeem.proof, signature: HOST_PROOFS.company_work_ticket_redeem.signature } }],
  "fixtures/device/ticket-redeem.response.accept.json": ["message", "device.ticket_redeem.response", { outcome: "redeemed", ticketId: TICKET_ID_REPLY, actionId: ACTION_ID_REPLY, kind: "Reply", actor: { ref: MEMBER_REF_ALICE, role: "member", authority: "reply" }, redeemedAt: "2026-12-14T01:00:01Z" }],
  "fixtures/device/ticket-settle.request.accept.json": ["message", "device.ticket_settle.request", { ...HOST_OP_BODIES.company_work_ticket_settle, hostProof: { proof: HOST_PROOFS.company_work_ticket_settle.proof, signature: HOST_PROOFS.company_work_ticket_settle.signature } }],
  "fixtures/device/ticket-settle.response.accept.json": ["message", "device.ticket_settle.response", { ticketId: TICKET_ID_REPLY, settled: true, settledAt: "2026-12-14T01:00:06Z", hostReportedOutcome: "started", hostReportedAt: "2026-12-14T01:00:05Z" }],
  "fixtures/device/run-open.request.accept.json": ["message", "device.run_open.request", { ...HOST_OP_BODIES.company_work_run_open, hostProof: { proof: HOST_PROOFS.company_work_run_open.proof, signature: HOST_PROOFS.company_work_run_open.signature } }],
  "fixtures/device/run-open-active.response.accept.json": ["message", "device.run_open.response", { reservationId: RESERVATION_ID, ceilingMicroProtons: 500000, state: "open", grant: GRANT_TOKEN_SAMPLE, grantGeneration: 1, expiresAt: "2026-12-15T01:00:01Z" }],
  "fixtures/device/run-open-terminal.response.accept.json": ["message", "device.run_open.response", { reservationId: RESERVATION_ID, ceilingMicroProtons: 500000, state: "closing", grant: null, grantGeneration: 2, expiresAt: "2026-12-15T01:00:01Z" }],
  "fixtures/device/run-close.request.accept.json": ["message", "device.run_close.request", { ...HOST_OP_BODIES.company_work_run_close, hostProof: { proof: HOST_PROOFS.company_work_run_close.proof, signature: HOST_PROOFS.company_work_run_close.signature } }],
  "fixtures/device/run-close-settled.response.accept.json": ["message", "device.run_close.response", { reservationId: RESERVATION_ID, state: "settled", callDeadline: "2026-12-14T01:15:00Z", chargedMicroProtons: 120000, releasedMicroProtons: 380000, settledAt: "2026-12-14T01:05:10Z" }],
  "fixtures/device/cleanup-claim-seal.request.accept.json": ["message", "device.cleanup_claim.request", { claim: CLEANUP_CLAIM_SEAL, signature: SIGS.cleanupClaimSeal }],
  "fixtures/device/cleanup-claim-erase.request.accept.json": ["message", "device.cleanup_claim.request", { claim: CLEANUP_CLAIM_ERASE, signature: SIGS.cleanupClaimErase }],
  "fixtures/device/cleanup-claim-seal.response.accept.json": ["message", "device.cleanup_claim.response", { claimId: CLAIM_ID_SEAL, homeId: HOME_ID, designation: DESIGNATION_ID, transition: 2, kind: "seal", eraseAuthorized: false, state: "claimed", claimedAt: "2026-12-14T01:16:41Z" }],
  "fixtures/device/cleanup-claim-erase.response.accept.json": ["message", "device.cleanup_claim.response", { claimId: CLAIM_ID_ERASE, homeId: HOME_ID, designation: DESIGNATION_ID, transition: 3, kind: "erase", eraseAuthorized: true, state: "claimed", claimedAt: "2026-12-14T01:33:21Z" }],
  "fixtures/device/cleanup-receipt-seal.request.accept.json": ["message", "device.cleanup_receipt.request", { receipt: CLEANUP_RECEIPT_SEAL, signature: SIGS.cleanupReceiptSeal }],
  "fixtures/device/cleanup-receipt-erase.request.accept.json": ["message", "device.cleanup_receipt.request", { receipt: CLEANUP_RECEIPT_ERASE, signature: SIGS.cleanupReceiptErase }],
  "fixtures/device/cleanup-receipt-kind-result-mismatch.request.reject.json": ["message", "device.cleanup_receipt.request", { receipt: { ...CLEANUP_RECEIPT_SEAL, result: "erased" }, signature: SIGS.cleanupReceiptSeal }, "variant"],
  "fixtures/device/cleanup-receipt-seal.response.accept.json": ["message", "device.cleanup_receipt.response", { claimId: CLAIM_ID_SEAL, homeId: HOME_ID, designation: DESIGNATION_ID, transition: 2, kind: "seal", result: "sealed", custodyReleased: false, dischargedTransitions: [], confirmedAt: "2026-12-14T01:16:51Z" }],
  "fixtures/device/cleanup-receipt-erase.response.accept.json": ["message", "device.cleanup_receipt.response", { claimId: CLAIM_ID_ERASE, homeId: HOME_ID, designation: DESIGNATION_ID, transition: 3, kind: "erase", result: "erased", custodyReleased: true, dischargedTransitions: [2, 3], confirmedAt: "2026-12-14T01:33:31Z" }],
  "fixtures/device/cleanup-receipt-seal-releases-custody.response.reject.json": ["message", "device.cleanup_receipt.response", { claimId: CLAIM_ID_SEAL, homeId: HOME_ID, designation: DESIGNATION_ID, transition: 2, kind: "seal", result: "sealed", custodyReleased: true, dischargedTransitions: [2], confirmedAt: "2026-12-14T01:16:51Z" }, "variant"],
  "fixtures/device/cleanup-status.request.accept.json": ["message", "device.cleanup_status.request", { homeId: HOME_ID }],
  "fixtures/device/cleanup-status-resumable.response.accept.json": ["message", "device.cleanup_status.response", { homeId: HOME_ID, status: "resumable", pendingTransition: 2, pendingKind: "seal" }],
  "fixtures/device/cleanup-status-erase-required.response.accept.json": ["message", "device.cleanup_status.response", { homeId: HOME_ID, status: "erase_required", pendingTransition: 3, pendingKind: "erase" }],
  "fixtures/device/cleanup-status-none.response.accept.json": ["message", "device.cleanup_status.response", { homeId: HOME_ID, status: "none", pendingTransition: null, pendingKind: null }],

  // Door wire fixtures
  "fixtures/door/status.response.accept.json": ["message", "door.status.response", { contract: "atum.company-work/1", company: COMPANY_ID, designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 }, env: ENV_ID, view: VIEW_LIST_TOKEN, authority: "reply", allowOnce: false, serverTime: 1797200002 }],
  "fixtures/door/threads.query.accept.json": ["message", "door.threads.query", { group: "needs_you" }],
  "fixtures/door/threads-forbidden-if-view.query.reject.json": ["message", "door.threads.query", { group: "needs_you", ifView: VIEW_LIST_TOKEN }, "forbidden_field"],
  "fixtures/door/threads-first-page.response.accept.json": ["message", "door.threads.first_page.response", { view: VIEW_LIST_TOKEN, counts: { needs_you: 1, running: 1, recent: 2 }, threads: [SAMPLE_ROW_NEEDS], next: CURSOR_LIST_TOKEN }],
  "fixtures/door/threads-forbidden-unchanged.response.reject.json": ["message", "door.threads.first_page.response", { view: VIEW_LIST_TOKEN, unchanged: true, counts: { needs_you: 0, running: 0, recent: 0 }, threads: [], next: null }, "forbidden_field"],
  "fixtures/door/threads-next-page.response.accept.json": ["message", "door.threads.next_page.response", { view: VIEW_LIST_TOKEN, threads: [], next: null }],
  "fixtures/door/thread-detail.response.accept.json": [
    "message",
    "door.thread_detail.response",
    {
      view: VIEW_THREAD_TOKEN,
      companyBinding: { designation: DESIGNATION_ID, homeId: HOME_ID },
      row: SAMPLE_ROW_NEEDS,
      activeRunId: "run_cw_01",
      items: [
        { id: "msg_01", at: "2026-12-14T00:59:40Z", type: "message", role: "member", actor: SAMPLE_ACTOR, text: REPLY_TEXT },
        { id: "q_01", at: "2026-12-14T00:59:45Z", type: "queued_reply", state: "queued", actor: SAMPLE_ACTOR, text: "Also verify pgTAP." },
        { id: "q_02", at: "2026-12-14T00:59:46Z", type: "queued_reply", state: "withdrawn", actor: { ...SAMPLE_ACTOR, ref: null }, text: "Withdrawn reply from removed member." },
        { id: "wrk_01", at: "2026-12-14T00:59:50Z", type: "work", kind: "command", status: "running" },
        { id: "req_cw_01", at: "2026-12-14T00:59:55Z", type: "request", kind: "approval", status: "pending", decision: null, resolver: null, delivery: null, remote: { allow: false, deny: true, answer: false, reason: "review_on_host" } },
        { id: "req_cw_q_01", at: "2026-12-14T00:59:56Z", type: "request", kind: "question", status: "pending", decision: null, resolver: null, delivery: null, remote: { allow: false, deny: false, answer: false, reason: "review_on_host" } },
        { id: "req_cw_prev", at: "2026-12-14T00:58:00Z", type: "request", kind: "approval", status: "resolved", decision: "deny", resolver: { ref: MEMBER_REF_ALICE, role: "member" }, delivery: "delivered", remote: { allow: false, deny: false, answer: false, reason: null } },
      ],
      older: CURSOR_HISTORY_TOKEN,
      events: CURSOR_EVENTS_TOKEN,
    },
  ],
  "fixtures/door/thread-detail-allow-enabled.response.reject.json": [
    "message",
    "door.thread_detail.response",
    {
      view: VIEW_THREAD_TOKEN,
      companyBinding: { designation: DESIGNATION_ID, homeId: HOME_ID },
      row: SAMPLE_ROW_NEEDS,
      activeRunId: "run_cw_01",
      items: [
        { id: "req_cw_01", at: "2026-12-14T00:59:55Z", type: "request", kind: "approval", status: "pending", decision: null, resolver: null, delivery: null, remote: { allow: true, deny: true, answer: false, reason: null } },
      ],
      older: null,
      events: CURSOR_EVENTS_TOKEN,
    },
    "variant",
  ],
  "fixtures/door/diff.response.accept.json": [
    "message",
    "door.diff.response",
    {
      thread: "thr_company_01",
      ordinal: 1,
      view: VIEW_THREAD_TOKEN,
      byteLength: 52,
      files: [{ path: "src/settlement.ts", additions: 2, deletions: 1 }],
      diffText: "--- a/src/settlement.ts\n+++ b/src/settlement.ts\n+ok\n",
    },
  ],
  "fixtures/door/cursor-list.payload.accept.json": ["message", "door.cursor.payload", CURSOR_LIST_PAYLOAD],
  "fixtures/door/cursor-history.payload.accept.json": ["message", "door.cursor.payload", CURSOR_HISTORY_PAYLOAD],
  "fixtures/door/cursor-events.payload.accept.json": ["message", "door.cursor.payload", CURSOR_EVENTS_PAYLOAD],
  "fixtures/door/reply.request.accept.json": ["message", "door.reply.request", { ticket: JWTS.reply, action: ACTION_REPLY, sig: SIGS.reply, text: REPLY_TEXT }],
  "fixtures/door/reply-forbidden-mode.request.reject.json": ["message", "door.reply.request", { ticket: JWTS.reply, action: ACTION_REPLY, sig: SIGS.reply, text: REPLY_TEXT, mode: "steer" }, "forbidden_field"],
  "fixtures/door/reply-started.response.accept.json": ["message", "door.reply.response", { recorded: { state: "started", messageId: MSG_ID, runId: "run_cw_01", at: "2026-12-14T01:00:02Z" } }],
  "fixtures/door/reply-queued.response.accept.json": ["message", "door.reply.response", { recorded: { state: "queued", messageId: MSG_ID, runId: "run_cw_02", at: "2026-12-14T01:00:03Z" } }],
  "fixtures/door/reply-pruned-unknown.response.accept.json": ["message", "door.reply.response", { outcome: "unknown", committed: true, reason: "events_pruned" }],
  "fixtures/door/deny.request.accept.json": ["message", "door.deny.request", { ticket: JWTS.deny, action: ACTION_DENY_EVIDENCE, sig: SIGS.denyEvidence }],
  "fixtures/door/deny.response.accept.json": ["message", "door.deny.response", { recorded: { decision: "deny", request: "req_cw_01", at: "2026-12-14T01:00:04Z" }, delivery: "pending" }],
  "fixtures/door/stop.request.accept.json": ["message", "door.stop.request", { ticket: JWTS.stop, action: ACTION_STOP, sig: SIGS.stop }],
  "fixtures/door/stop.response.accept.json": ["message", "door.stop.response", { recorded: { run: "run_cw_01", stopped: true, at: "2026-12-14T01:00:05Z" } }],

  // ALL 15 Door refusal fixtures!
  ...Object.fromEntries(
    cw.COMPANY_WORK_DOOR_REFUSAL_CODES.map((code) => [
      `fixtures/door/error-${code.replace(/_/g, "-")}.response.accept.json`,
      [
        "message",
        "door.error.response",
        code === "already_resolved"
          ? { error: "already_resolved", decision: "deny", resolver: { ref: MEMBER_REF_ALICE, role: "member" } }
          : { error: code },
      ],
    ]),
  ),
  "fixtures/door/error-already-resolved-host-local.response.accept.json": [
    "message",
    "door.error.response",
    { error: "already_resolved", decision: "allow_once", resolver: { via: "host_local" } },
  ],
  "fixtures/door/error-already-resolved-unknown.response.accept.json": [
    "message",
    "door.error.response",
    { error: "already_resolved", decision: "other", resolver: "unknown" },
  ],

  // TWO RD-7 Boundary Refusal Fixtures (B4, §3) + reject guards
  "fixtures/boundary/b4-rd7-refuses-company-host.accept.json": ["message", "boundary.rd7_refusal", B4_COMPANY_HOST],
  "fixtures/boundary/b4-rd7-refuses-claimed-project.accept.json": ["message", "boundary.rd7_refusal", B4_CLAIMED_PROJECT],
  "fixtures/boundary/b4-company-host-admitted.reject.json": ["message", "boundary.rd7_refusal", { ...B4_COMPANY_HOST, personalScopeAdmitted: true }, "variant"],

  // State machine sequences (legal + illegal per machine)
  "fixtures/machines/designation-release-erase.sequence.accept.json": ["machine", "designation_lifecycle", { steps: [{ from: "active", to: "released", event: "owner_or_admin_release" }, { from: "released", to: "erased", event: "confirmed_erase_receipt" }] }],
  "fixtures/machines/designation-resume-after-erased.sequence.reject.json": ["machine", "designation_lifecycle", { steps: [{ from: "active", to: "released", event: "owner_or_admin_release" }, { from: "released", to: "erased", event: "confirmed_erase_receipt" }, { from: "erased", to: "active", event: "resume_without_erase_auth" }] }, "transition"],
  "fixtures/machines/designation-active-to-erased-direct.sequence.reject.json": ["machine", "designation_lifecycle", { steps: [{ from: "active", to: "erased", event: "confirmed_erase_receipt" }] }, "transition"],
  "fixtures/machines/cleanup-claim-confirm.sequence.accept.json": ["machine", "cleanup_obligation_lifecycle", { steps: [{ from: "pending", to: "claimed", event: "claim_recorded" }, { from: "claimed", to: "confirmed", event: "receipt_verified" }] }],
  "fixtures/machines/cleanup-claim-after-superseded.sequence.reject.json": ["machine", "cleanup_obligation_lifecycle", { steps: [{ from: "pending", to: "superseded", event: "resume_or_erase_supersedes_seal" }, { from: "superseded", to: "claimed", event: "claim_recorded" }] }, "transition"],
  "fixtures/machines/ticket-single-use-redeem.sequence.accept.json": ["machine", "ticket_lifecycle", { steps: [{ from: "issued", to: "redeemed", event: "online_redeem_committed" }] }],
  "fixtures/machines/ticket-double-redeem.sequence.reject.json": ["machine", "ticket_lifecycle", { steps: [{ from: "issued", to: "redeemed", event: "online_redeem_committed" }, { from: "redeemed", to: "redeemed", event: "online_redeem_committed" }] }, "transition"],
  "fixtures/machines/run-open-close-settle.sequence.accept.json": ["machine", "run_lifecycle", { steps: [{ from: "open", to: "closing", event: "close_or_expiry_or_fence" }, { from: "closing", to: "settled", event: "all_calls_charged_or_call_deadline" }] }],
  "fixtures/machines/run-reopen-settled.sequence.reject.json": ["machine", "run_lifecycle", { steps: [{ from: "open", to: "closing", event: "close_or_expiry_or_fence" }, { from: "closing", to: "settled", event: "all_calls_charged_or_call_deadline" }, { from: "settled", to: "open", event: "reopen" }] }, "transition"],

  // Cross-language vectors
  "fixtures/vectors/canonical-actions.vectors.json": ["message", "vector.generic", canonicalActionsVector],
  "fixtures/vectors/host-proof.vectors.json": ["message", "vector.generic", hostProofVector],
  "fixtures/vectors/assertion-ticket-conformance.vectors.json": ["message", "vector.generic", assertionTicketVector],
  "fixtures/vectors/role-permission-matrix.vectors.json": ["message", "vector.generic", rolePermissionMatrixVector],
  "fixtures/vectors/refusal-codes.vectors.json": ["message", "vector.generic", refusalCodesVector],
  "fixtures/vectors/rd7-boundary-b4.vectors.json": ["message", "vector.generic", rd7BoundaryVector],
};

const ownerSummary = fixtureTable["fixtures/platform/work-summary-owner.response.accept.json"][2];
fixtureTable["fixtures/platform/work-summary-member-spend.response.reject.json"] =
  ["message", "platform.work_summary.response", { ...ownerSummary, callerRole: "member", callerAuthority: "reply" }, "variant"];
fixtureTable["fixtures/platform/work-summary-off-project-host.response.reject.json"] =
  ["message", "platform.work_summary.response", { ...ownerSummary, projectAccess: "none_for_you", callerAuthority: null }, "variant"];
const erasedLeak = structuredClone(fixtureTable["fixtures/platform/actions.response.accept.json"][2]);
erasedLeak.actions[1].actorRef = MEMBER_REF_BOB;
fixtureTable["fixtures/platform/actions-erased-ref.response.reject.json"] =
  ["message", "platform.actions.response", erasedLeak, "variant"];

for (const kind of ["reply", "deny", "stop"]) {
  const [, msg, request] = fixtureTable[`fixtures/door/${kind}.request.accept.json`];
  fixtureTable[`fixtures/door/${kind}-bad-lifetime.request.reject.json`] =
    ["message", msg, { ...request, action: { ...request.action, exp: request.action.iat + 121 } }, "invariant"];
}

// Export published JSON Schema 2020-12 from @atum/protocol/company-work + validate via Ajv 2020
const publishedSchemaNames = [
  "CompanyWorkCapabilitiesResponseSchema",
  "CompanyWorkSummaryResponseSchema",
  "CompanyWorkSettingsRequestSchema",
  "CompanyWorkSettingsResponseSchema",
  "CompanyWorkHostAuthorityRequestSchema",
  "CompanyWorkHostAuthorityResponseSchema",
  "CompanyWorkHostReleaseResponseSchema",
  "CompanyWorkHostAbandonRequestSchema",
  "CompanyWorkHostAbandonResponseSchema",
  "CompanyWorkHostEraseRequestSchema",
  "CompanyWorkHostEraseResponseSchema",
  "CompanyWorkMintRequestSchema",
  "CompanyWorkMintResponseSchema",
  "CompanyWorkTicketIssueRequestSchema",
  "CompanyWorkTicketIssueResponseSchema",
  "CompanyWorkActionsListResponseSchema",
  "CompanyWorkJwksResponseSchema",
  "CompanyWorkPlatformErrorResponseSchema",
  "CompanyWorkJwtHeaderSchema",
  "CompanyWorkReadAssertionClaimsSchema",
  "CompanyWorkTicketClaimsSchema",
  "CompanyWorkFloorReadRequestSchema",
  "CompanyWorkFloorReadResponseSchema",
  "CompanyWorkPersonalFloorRefusalResponseSchema",
  "CompanyWorkHostDesignateRequestSchema",
  "CompanyWorkHostDesignateResponseSchema",
  "CompanyWorkHostStatementSchema",
  "CompanyWorkHostStatementSetRequestSchema",
  "CompanyWorkHostStatementSetResponseSchema",
  "CompanyWorkHostSyncRequestSchema",
  "CompanyWorkHostSyncResponseSchema",
  "CompanyWorkTicketRedeemRequestSchema",
  "CompanyWorkTicketRedeemResponseSchema",
  "CompanyWorkTicketSettleRequestSchema",
  "CompanyWorkTicketSettleResponseSchema",
  "CompanyWorkRunOpenRequestSchema",
  "CompanyWorkRunOpenResponseSchema",
  "CompanyWorkRunCloseRequestSchema",
  "CompanyWorkRunCloseResponseSchema",
  "CompanyWorkCleanupClaimRequestSchema",
  "CompanyWorkCleanupClaimResponseSchema",
  "CompanyWorkCleanupReceiptRequestSchema",
  "CompanyWorkCleanupReceiptResponseSchema",
  "CompanyWorkCleanupStatusRequestSchema",
  "CompanyWorkCleanupStatusResponseSchema",
  "CompanyWorkStatusResponseSchema",
  "CompanyWorkThreadsListQuerySchema",
  "CompanyWorkThreadsFirstPageResponseSchema",
  "CompanyWorkThreadsNextPageResponseSchema",
  "CompanyWorkThreadDetailResponseSchema",
  "CompanyWorkDiffResponseSchema",
  "CompanyWorkCursorPayloadSchema",
  "CompanyWorkDoorReplyRequestSchema",
  "CompanyWorkDoorReplyResponseSchema",
  "CompanyWorkDoorDenyRequestSchema",
  "CompanyWorkDoorDenyResponseSchema",
  "CompanyWorkDoorStopRequestSchema",
  "CompanyWorkDoorStopResponseSchema",
  "CompanyWorkDoorErrorResponseSchema",
  "CompanyWorkRd7BoundaryRefusalSchema",
];

const schemasJson = {};
for (const name of publishedSchemaNames) {
  assert.ok(cw[name], `missing @atum/protocol/company-work schema ${name}`);
  schemasJson[name] = z.toJSONSchema(cw[name]);
}
schemasJson.CompanyWorkHostStatementSchema["x-atum-invariants"] = [
  { id: "cw_host_statement_lifetime_bounds", op: "difference_bounds", left: "expiresAt", right: "issuedAt", min: 1, max: 900000 },
];
schemasJson.CompanyWorkHostStatementSetRequestSchema["x-atum-invariants"] = [
  { id: "cw_host_statement_lifetime_bounds", op: "difference_bounds", left: "statement.expiresAt", right: "statement.issuedAt", min: 1, max: 900000 },
  { id: "cw_host_statement_ttl_matches", op: "eq_sum", left: "statement.expiresAt", right: ["statement.issuedAt", "ttlMs"], offset: 0 },
  { id: "cw_host_proof_op_statement_set", op: "const_eq", left: "hostProof.proof.op", value: "company_work_host_statement_set" },
];
schemasJson.CompanyWorkHostSyncRequestSchema["x-atum-invariants"] = [
  { id: "cw_host_proof_op_host_sync", op: "const_eq", left: "hostProof.proof.op", value: "company_work_host_sync" },
];
schemasJson.CompanyWorkTicketRedeemRequestSchema["x-atum-invariants"] = [
  { id: "cw_host_proof_op_ticket_redeem", op: "const_eq", left: "hostProof.proof.op", value: "company_work_ticket_redeem" },
];
schemasJson.CompanyWorkTicketSettleRequestSchema["x-atum-invariants"] = [
  { id: "cw_host_proof_op_ticket_settle", op: "const_eq", left: "hostProof.proof.op", value: "company_work_ticket_settle" },
];
schemasJson.CompanyWorkRunOpenRequestSchema["x-atum-invariants"] = [
  { id: "cw_host_proof_op_run_open", op: "const_eq", left: "hostProof.proof.op", value: "company_work_run_open" },
];
schemasJson.CompanyWorkRunCloseRequestSchema["x-atum-invariants"] = [
  { id: "cw_host_proof_op_run_close", op: "const_eq", left: "hostProof.proof.op", value: "company_work_run_close" },
];
for (const schema of Object.values(schemasJson)) {
  const rules = schema["x-atum-invariants"];
  if (rules?.some((r) => r.left === "hostProof.proof.op")) {
    rules.push({ id: "cw_host_body", op: "host_body" });
  }
}
for (const kind of ["TicketIssue", "DoorReply", "DoorDeny", "DoorStop"]) {
  const schema = schemasJson["CompanyWork" + kind + "RequestSchema"];
  (schema["x-atum-invariants"] ??= []).push({
    id: "cw_action_lifetime", op: "eq_sum", left: "action.exp", right: ["action.iat"], offset: 120,
  });
}
schemasJson.CompanyWorkReadAssertionClaimsSchema["x-atum-invariants"] = [
  { id: "cw_read_audience", op: "prefixed_same", left: "aud", right: "host.id", prefix: "atum-company-work:" },
  { id: "cw_read_assertion_lifetime_bounds", op: "difference_bounds", left: "exp", right: "iat", min: 1, max: 60 },
];
schemasJson.CompanyWorkTicketClaimsSchema["x-atum-invariants"] = [
  { id: "cw_ticket_audience", op: "prefixed_same", left: "aud", right: "host.id", prefix: "atum-company-work:" },
  { id: "cw_ticket_key_id", op: "same", left: "cnf.jkt", right: "client.jkt" },
  { id: "cw_ticket_key", op: "ticket_key" },
  { id: "cw_ticket_actor", op: "same", left: "actor.ref", right: "sub" },
  { id: "cw_ticket_authority", op: "same", left: "actor.authority", right: "authority" },
  { id: "cw_ticket_lifetime_exact_120s", op: "eq_sum", left: "exp", right: ["iat"], offset: 120 },
];

// Validate Ajv 2020 schemas compile cleanly
const ajv = new Ajv2020({ strict: true, allErrors: true });
ajv.addKeyword({ keyword: "x-atum-invariants", validate: cw.evaluateCompanyWorkSchemaInvariants });
for (const [name, schema] of Object.entries(schemasJson)) {
  assert.ok(ajv.compile(schema), `Ajv 2020 failed compiling ${name}`);
}

const outputs = new Map();
const fixtures = [];
for (const file of Object.keys(fixtureTable).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) {
  const [kind, name, body, violation] = fixtureTable[file];
  outputs.set(file, jsonBuf(body));
  fixtures.push({ file, [kind]: name, expect: violation ? "reject" : "accept", ...(violation ? { violation } : {}) });
}
outputs.set("README.md", Buffer.from(readText(new URL("readme-1.md", import.meta.url)), "utf8"));
outputs.set("schemas.json", jsonBuf(schemasJson));

const packFiles = ["contract.json", ...outputs.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

const contract = {
  contract_id: "atum.company-work",
  version: 1,
  status: "frozen",
  row: "REQ-SPACE-WORK-SPLIT-01 Phase 2 — Shared Company T3 Work (Rev 4 + §20 R4-1/R4-2 + Binding Gate G-ACP HOLD AllowOnce)",
  pack_files: packFiles,
  require_reject_per_invariant: true,
  require_illegal_transition_per_machine: true,
  parameters: {
    contract_header: "x-atum-company-work-contract",
    contract_header_value: "1",
    capability_header: "Atum-Company-Work",
    capability_header_value: "1",
    floor_header: "Atum-Work-Floor",
    floor_header_value: "1",
    auth_scheme: "AtumCompanyWork",
    assertion_typ: "atum-company-work+jwt",
    door_prefix: "/atum/company/v1",
    g_acp_verdict: "HOLD_ALLOW_ONCE",
    allow_once_enabled: false,
    answer_enabled: false,
    assertion_lifetime_max_seconds: 60,
    read_clock_skew_past_exp_seconds: 0,
    read_iat_future_skew_max_seconds: 30,
    ticket_lifetime_seconds: 120,
    host_statement_ttl_ms: 900000,
    host_sync_cadence_seconds: 30,
    host_sync_freshness_max_seconds: 90,
    reply_text_max_utf8_bytes: 16384,
    diff_max_bytes: 1048576,
    queue_max_per_thread: 8,
    queue_max_per_actor: 3,
    run_deadline_seconds: 86400,
    run_call_grace_seconds: 600,
    action_ledger_retention_days: 180,
    max_hosts_per_company_v1: 1,
    max_projects_per_host_v1: 1,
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
    assert.deepEqual(readFileSync(fileUrl), body, `drift in spec/company-work/v1/${name}`);
  } else {
    mkdirSync(new URL("./", fileUrl), { recursive: true });
    writeFileSync(fileUrl, body);
  }
}

console.log(`OK company-work v1 pack ${checking ? "matches" : "written"} sha256=${pin} fixtures=${fixtures.length}`);
