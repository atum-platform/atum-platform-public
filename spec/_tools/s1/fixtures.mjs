// Shared fixture identities for the S1 packs. Every value here is synthetic.
import { b64u, sha256, utf8 } from "./lib.mjs";

export const T0 = Date.UTC(2026, 9, 4, 8, 0, 0); // 2026-10-04T08:00:00Z

const fingerprint = (label) => Buffer.from(sha256(utf8(label))).toString("base64").replace(/=+$/u, "");

export const ID = {
  owner: "@owner-3f9a1c7e5b2d:atumplatform.com",
  ownerPrincipal: "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b",
  otherOwner: "@owner-9b2d4e6f8a1c:atumplatform.com",
  agent: "@agent-5e6f7a8b9c0d1e2f3a4b:atumplatform.com",
  agentPrincipal: "7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e42",
  otherAgent: "@agent-0a1b2c3d4e5f6a7b8c9d:atumplatform.com",
  otherAgentPrincipal: "1f2e3d4c-5b6a-4978-8a9b-0c1d2e3f4a5b",
  executor: "2f4e6d8c-0b1a-4c3e-9d5f-7a6b8c9d0e14",
  controller: "8a7b6c5d-4e3f-4a2b-9c1d-0e9f8a7b6c5d",
  macbook: "b5a0c3d2-7e61-4f0a-9c3b-2d4e6f8a0b1c",
  mini: "c6b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d",
  macbookMatrixDevice: "MACBOOKQ7ZK",
  miniMatrixDevice: "MINIR8XLWP",
  phoneMatrixDevice: "PHONE4TQ2N",
  macbookFingerprint: fingerprint("s1 macbook matrix device"),
  miniFingerprint: fingerprint("s1 mini matrix device"),
  phoneFingerprint: fingerprint("s1 phone matrix device"),
  room: "!t4Hq9xZ2pL7mK1vN:atumplatform.com",
  otherRoom: "!w8Rj3cV6bN1sD5fG:atumplatform.com",
  event: "$h7Kd2nQ9vL3pX8wR1tY6uZ0aB5cE4fG2iJ9kM3oP7sU",
  otherEvent: "$q2Wn5mB8vC1xZ4lK7jH0gF3dS6aP9oI2uY5tR8eW1qA",
  connection: "d7c2e5f4-9a83-4b2c-9e5d-4f6a8b0c2d3e",
  oldConnection: "a1f0e9d8-c7b6-4a5f-8e4d-3c2b1a0f9e8d",
  rebootConnection: "b2a1f0e9-d8c7-4b6a-9f5e-4d3c2b1a0f9e",
  grant: "e8d3f6a5-0b94-4c3d-8f6e-5a7b9c1d3e4f",
  invocation: "f9e4a7b6-1ca5-4d4e-9a7f-6b8c0d2e4f5a",
  leaseToken: "6d5c4b3a-2f1e-4d0c-9b8a-7f6e5d4c3b2a",
  bootId: "4E1B6C2D-8A9F-4E3B-B7C5-1D2E3F4A5B6C",
  rebootId: "9C8B7A6D-5E4F-4A3B-8C2D-1E0F9A8B7C6D",
  commands: [
    "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
    "1b2c3d4e-5f6a-4b7c-9d8e-0f1a2b3c4d5e",
    "2c3d4e5f-6a7b-4c8d-8e9f-1a2b3c4d5e6f",
    "3d4e5f6a-7b8c-4d9e-9f0a-2b3c4d5e6f7a",
    "4e5f6a7b-8c9d-4e0f-8a1b-3c4d5e6f7a8b",
  ],
  queueOutbox: "5f6a7b8c-9d0e-4f1a-9b2c-4d5e6f7a8b9c",
  transaction: "6a7b8c9d-0e1f-4a2b-8c3d-5e6f7a8b9c0d",
  occurrence: "7b8c9d0e-1f2a-4b3c-9d4e-6f7a8b9c0d1e",
  workspaceGrant: "8c9d0e1f-2a3b-4c4d-8e5f-7a8b9c0d1e2f",
  task: "9d0e1f2a-3b4c-4d5e-9f6a-8b9c0d1e2f3a",
  migration: "0e1f2a3b-4c5d-4e6f-8a7b-9c0d1e2f3a4b",
};

export const nonce16 = (label) => b64u(sha256(utf8(label)).subarray(0, 16));
export const rand32 = (label) => b64u(sha256(utf8(label)));
