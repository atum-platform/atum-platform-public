import { nativeSsh, sshAuthorizedKeys, sshHost, sshPublicKey, sshUser } from "./agent-home-authority.ts";
import { MacSourceFacts } from "./source-authority-transport.ts";
import { createPublicKey, verify } from "node:crypto";
import { COMPANY_WORK_FLOOR_HEADER, COMPANY_WORK_FLOOR_HEADER_VALUE, WORK_RELAY_OPENCODE_GO_HEADER, WORK_SELECTION_EFFORT_V2, WorkEnrollmentFactsSchema, deviceSignedBytes } from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { DesktopPeerError } from "./work-desktop-peer.ts";
import { mobilePeerSessionState } from "./work-mobile-sync.ts";
import { CompanyWorkOperationError, companyWorkErrorResponse } from "./company-work-errors.ts";
import { capabilities, constant, deviceId, fingerprint, int, keyId, object, oneOf, pattern, pinnedKeys, shape, sig64, spkiP256,
  timestamp, userId, uuid } from "./contract-shape.ts";
import { cloudBodyMeasured, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { DeviceSshKeysShapeError } from "./domain-rpc-error.ts";
import { MatrixAuthorityError, type DomainIdentity, type MasAuthority, type Rpc } from "./matrix-authority.ts";
import type { ProviderCustody } from "./provider-connection-custody.ts";
import { WORK_SELECTION_DEVICE_HEADER, WORK_SELECTION_EFFORT_HEADER, WORK_SETTLEMENTS_BODY_MAX_BYTES, isWorkOperation, withWorkFacts, workBodyLimit, workOperation } from "./work-route.ts";

// The device-service registry's owner routes and the public controller keys (S1 build plan §3.3;
// contract spec/device-service/v1). A Mac's device service enrolls with two Secure Enclave P-256
// keys. This route verifies, in route code, the ES256 signatures over
//   utf8("atum.device-service.v1\0EnrollDevice\0") || utf8(canonicalJson(body))
// by the identity and approval keys, and for a rotation by the STORED approval key. The registry
// (supabase/migrations/0180) then enforces the epoch chain, revocation, conflicts and the pinned
// controller keys under the owner's lock. Native owner bearer only; the cloud must be open for
// this owner (ATUM_MATRIX_CLOUD_ENABLED: every owner while it is on).

export type MatrixDeviceServicesResource = "device-services" | { kind: "device-service"; id: string };
export interface EnrollDevice {
  body: Record<string, unknown> & { deviceServiceId: string; identityKey: string; approvalKey: string; matrix: { userId: string } };
  sigs: { identity: string; approval: string; previousApproval?: string };
}

const enrollBody = shape({
  deviceServiceId: uuid, displayName: pattern(/^[^\u0000-\u001f\u007f]+$/u, 1, 64), platform: constant("macos"),
  osVersion: pattern(/^[0-9]+(?:[.][0-9]+)*$/u, 1, 32), identityKey: spkiP256, approvalKey: spkiP256,
  matrix: shape({ userId, deviceId, fingerprint }), enrollmentEpoch: int(1), scopes: capabilities, controllerKeys: pinnedKeys, issuedAt: timestamp,
}, { previousApprovalKid: keyId });
const enrollDevice = shape({ body: enrollBody, sigs: shape({ identity: sig64, approval: sig64 }, { previousApproval: sig64 }) });

/** The EnrollDevice request, exactly (owner_to_platform: no owner, state or credential fields). */
export function enrollDeviceInput(value: unknown): EnrollDevice {
  if (!enrollDevice(value)) throw new CloudAuthorityError(400, "invalid");
  return value as unknown as EnrollDevice;
}

/** ES256 (P-256, SHA-256, IEEE P1363 r||s) over the EnrollDevice signed bytes. */
export function verifyEnrollmentSignature(spki: string, body: unknown, signature: string): boolean {
  try {
    const key = createPublicKey({ key: Buffer.from(spki, "base64url"), format: "der", type: "spki" });
    if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") return false;
    const raw = Buffer.from(signature, "base64url");
    return raw.length === 64 && verify("sha256", deviceSignedBytes("EnrollDevice", body), { key, dsaEncoding: "ieee-p1363" }, raw);
  } catch { return false; }
}

/** What route code proves about a request: the three signature verdicts the contract names. */
export function enrollmentVerdicts(request: EnrollDevice, storedApprovalKey: string | null) {
  return {
    identityValid: verifyEnrollmentSignature(request.body.identityKey, request.body, request.sigs.identity),
    approvalValid: verifyEnrollmentSignature(request.body.approvalKey, request.body, request.sigs.approval),
    previousApprovalValid: storedApprovalKey !== null && request.sigs.previousApproval !== undefined
      && verifyEnrollmentSignature(storedApprovalKey, request.body, request.sigs.previousApproval),
  };
}

const record = shape({
  deviceServiceId: uuid, displayName: pattern(/^[\s\S]+$/u, 1, 64), platform: constant("macos"), identityKeyId: keyId, approvalKeyId: keyId,
  matrix: shape({ deviceId, fingerprint }), enrollmentEpoch: int(1), scopes: capabilities, pinnedControllerKeys: pinnedKeys,
  state: oneOf("active", "revoked"), revokeSeq: int(0), createdAt: timestamp,
  rotatedAt: value => value === null || timestamp(value), revokedAt: value => value === null || timestamp(value),
}, { presence: shape({ connected: value => typeof value === "boolean", lastSeenAt: timestamp }),
  sourceProtocol: constant(1), sources: value => MacSourceFacts.safeParse(value).success,
  // The optional Work enrollment facts (device-service 1.7, atum.work-route/1 work.enrollment.facts): absent = Work not ready on this Mac.
  work: value => WorkEnrollmentFactsSchema.safeParse(value).success });
const registration = shape({ deviceServiceId: uuid, enrollmentEpoch: int(1), identityKeyId: keyId, approvalKeyId: keyId, approvalKey: spkiP256,
  matrixDeviceId: deviceId, state: oneOf("active", "revoked") });
export const deviceServiceRecord = record;
export const deviceServicesList = shape({ deviceServices: value => Array.isArray(value) && value.length <= 64 && value.every(record) });
const controllerKey = shape({ kid: keyId, alg: constant("Ed25519"), publicKey: pattern(/^[A-Za-z0-9_-]{59}$/u), state: oneOf("active", "retired"), createdAt: timestamp });
export const controllerKeysList = shape({ keys: value => Array.isArray(value) && value.length >= 1 && value.length <= 8 && value.every(controllerKey) });

const sshKeysOperation = { operation: constant("ssh_authorized_keys") };
const sshKeysOptions = { purposes: constant(true) };
const scopedSshKeysInput = shape({ ...sshKeysOperation, deviceServiceId: uuid, enrollmentEpoch: int(1, 2147483647) }, sshKeysOptions);
const legacySshKeysInput = shape(sshKeysOperation, sshKeysOptions);
const sshHeartbeatInput = shape({
  operation: constant("ssh_heartbeat"),
  deviceServiceId: uuid,
  enrollmentEpoch: int(1, 2147483647),
  tunnelState: oneOf("online", "sleeping", "offline"),
});

export function deviceSshOperationInput(value: unknown): Record<string, unknown> {
  if (!shape({ operation: constant("ssh_enroll"), deviceServiceId: uuid, enrollmentEpoch: int(1, 2147483647),
    host: sshHost, user: sshUser, hostKey: sshPublicKey })(value)
    && !shape({ operation: constant("ssh_prepare"), deviceServiceId: uuid })(value)
    && !shape({ operation: constant("ssh_revoke"), deviceServiceId: uuid })(value)
    && !sshHeartbeatInput(value)
    && !scopedSshKeysInput(value) && !legacySshKeysInput(value)) throw new CloudAuthorityError(400, "invalid");
  return value as Record<string, unknown>;
}

async function readDeviceSshKeys(rpc: Rpc, owner: string, input: Record<string, unknown>): Promise<unknown> {
  // TODO(A4): Remove this compatibility bridge in the A4 window.
  // Runbook: ~/.config/t3-code/coord-scripts/a4-rollout/README.md
  const scoped = Object.hasOwn(input, "deviceServiceId");
  const legacy = { operation: "ssh_authorized_keys", ...(input.purposes === true ? { purposes: true } : {}) };
  const read = (payload: Record<string, unknown>) => rpc("device_ssh_authorized_keys", { p_owner: owner, p_input: payload });
  // A bare request probes with a valid scoped shape. Pre-A4 SQL rejects the extra fields.
  // A4 accepts the shape and either denies the target or returns scoped rows, which we discard.
  const probe = { ...legacy, deviceServiceId: "00000000-0000-0000-0000-000000000000", enrollmentEpoch: 1 };
  try {
    const result = await read(scoped ? input : probe);
    if (scoped) return result;
  } catch (error) {
    // Capability is checked on each request. If 0563 lands between calls, SQL rejects the legacy shape.
    if (error instanceof DeviceSshKeysShapeError) return read(legacy);
    if (scoped || !(error instanceof MatrixAuthorityError && error.status === 403)) throw error;
  }
  throw new CloudAuthorityError(400, "invalid");
}

export function deviceSshOperationResult(operation: string, value: unknown, purposes = false): unknown {
  // Match the response to the explicit owner request.
  const valid = operation === "ssh_authorized_keys" ? sshAuthorizedKeys(value, purposes)
    : operation === "ssh_revoke" ? shape({ deviceServiceId: uuid, state: constant("revoked") })(value)
    : operation === "ssh_heartbeat" ? shape({ ok: constant(true), recordedAt: timestamp })(value)
    : shape({ deviceServiceId: uuid, nativeSsh })(value);
  if (!valid) throw new CloudAuthorityError(503, "response_invalid");
  return value;
}

const DEVICE_SERVICES_BODY_MAX_BYTES = 8192;

async function emptyBody(request: Request) {
  const text = await request.text().catch(() => { throw new CloudAuthorityError(400, "invalid"); });
  if (text.length) throw new CloudAuthorityError(400, "invalid");
}

export function matrixDeviceServices(rpc: Rpc, configuration: { open(owner: DomainIdentity): boolean; mas(): MasAuthority; prepare?(owner:string,device:string):Promise<unknown>; teardown?(device:string):Promise<unknown>;
  /** The Shell envelope key used to seal Work credentials before they reach SQL. */ workCustody?(): ProviderCustody | null }) {
  return async (owner: DomainIdentity, request: Request, resource: MatrixDeviceServicesResource): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503);
      if (new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
      if (typeof resource === "object") {
        if (request.method !== "DELETE" || !uuid(resource.id)) throw new CloudAuthorityError(400, "invalid");
        await emptyBody(request);
        const revoked = await rpc("device_service_revoke", { p_owner: owner.principal, p_device_service: resource.id });
        if (!record(revoked) || (revoked as Record<string, unknown>).deviceServiceId !== resource.id) throw new CloudAuthorityError(503);
        try { await configuration.teardown?.(resource.id); } catch { /* Withdrawal committed. The journal retains cleanup for cron. */ }
        return cloudReply(revoked);
      }
      if (request.method === "GET") {
        await emptyBody(request);
        const list = await rpc("device_services_list", { p_owner: owner.principal });
        if (!deviceServicesList(list)) throw new CloudAuthorityError(503);
        // The optional `work` block of each Mac; never fatal (absent means Work is not ready there).
        const merged = await withWorkFacts(rpc, owner.principal, list as { deviceServices: Record<string, unknown>[] });
        if (!deviceServicesList(merged)) throw new CloudAuthorityError(503);
        return cloudReply(merged);
      }
      if (request.method !== "POST") throw new CloudAuthorityError(400, "invalid");
      // Read up to the largest Work request budget, then enforce the limit for that operation.
      const { value: input, size } = await cloudBodyMeasured(request, WORK_SETTLEMENTS_BODY_MAX_BYTES);
      if (size > DEVICE_SERVICES_BODY_MAX_BYTES && !(object(input) && size <= workBodyLimit(input.operation))) throw new CloudAuthorityError(400, "invalid");
      if (object(input) && isWorkOperation(input.operation)) {
        // Work operations use the authenticated owner principal, including the phone's readiness read.
        const effortVersion = request.headers.get(WORK_SELECTION_EFFORT_HEADER);
        const supportsSelectionEffort = effortVersion === "1";
        const supportsModelEffort = effortVersion === WORK_SELECTION_EFFORT_V2;
        const supportsSelectionDevice = request.headers.get(WORK_SELECTION_DEVICE_HEADER) === "1";
        const supportsOpenCodeGo = request.headers.get(WORK_RELAY_OPENCODE_GO_HEADER) === "1";
        const supportsWorkFloor =
          request.headers.get(COMPANY_WORK_FLOOR_HEADER) === COMPANY_WORK_FLOOR_HEADER_VALUE;
        try {
          return cloudReply(await workOperation(rpc, owner.principal, input, configuration.workCustody?.() ?? null, supportsSelectionEffort, supportsSelectionDevice, supportsOpenCodeGo, supportsModelEffort, {
            mobilePeerSession: (principal, session) => mobilePeerSessionState(configuration.mas(), rpc, principal, session),
          }));
        } catch (error) {
          if (error instanceof DesktopPeerError) return cloudReply({ error: error.message }, error.status);
          if (error instanceof CompanyWorkOperationError) {
            return companyWorkErrorResponse(error.code, {
              retryAfterSeconds: error.retryAfterSeconds,
              minimumAcceptanceEpoch: error.minimumAcceptanceEpoch,
            });
          }
          if (input.operation.startsWith("company_work_")) {
            const { mapErrorToCompanyWorkRefusal } = await import("./company-work.ts");
            return mapErrorToCompanyWorkRefusal(error);
          }
          const floorEpoch = error instanceof CloudAuthorityError ? error.details?.minimumAcceptanceEpoch : undefined;
          if (supportsWorkFloor && typeof floorEpoch === "number" && Number.isSafeInteger(floorEpoch) && floorEpoch >= 1) {
            return companyWorkErrorResponse("fresh_acceptance_required", {
              minimumAcceptanceEpoch: floorEpoch,
            });
          }
          throw error;
        }
      }
      if (object(input) && Object.hasOwn(input, "operation")) {
        const ssh = deviceSshOperationInput(input);
        const operation = String(ssh.operation);
        if(operation === "ssh_prepare") {
          if(!configuration.prepare)throw new CloudAuthorityError(503,"mac_route_unavailable");
          return cloudReply(await configuration.prepare(owner.principal,String(ssh.deviceServiceId)));
        }
        const result = operation === "ssh_authorized_keys"
          ? await readDeviceSshKeys(rpc, owner.principal, ssh)
          : operation === "ssh_heartbeat"
            ? await rpc("device_service_ssh_heartbeat", { p_owner: owner.principal, p_input: ssh })
            : await rpc(`device_${operation}`, { p_owner: owner.principal, p_input: ssh });
        if(operation === "ssh_revoke") { try { await configuration.teardown?.(String(ssh.deviceServiceId)); } catch { /* Withdrawal committed. Cron retries cleanup. */ } }
        return cloudReply(deviceSshOperationResult(operation, result, ssh.purposes === true));
      }
      const enroll = enrollDeviceInput(input);
      const verdicts = enrollmentVerdicts(enroll, null);
      if (!verdicts.identityValid || !verdicts.approvalValid) throw new CloudAuthorityError(400, "bad_signature");
      // The enrolled Matrix user must be this owner, read fresh from MAS, never from the client.
      let ownerUserId: string;
      try { ownerUserId = await configuration.mas().userMatrixId!({ issuer: owner.issuer, masUser: owner.subject }); }
      catch { throw new CloudAuthorityError(503); }
      if (typeof ownerUserId !== "string") throw new CloudAuthorityError(503);
      if (enroll.body.matrix.userId !== ownerUserId) throw new CloudAuthorityError(403, "wrong_owner");
      const stored = await rpc("device_service_registration", { p_owner: owner.principal, p_device_service: enroll.body.deviceServiceId });
      if (stored !== null && !registration(stored)) throw new CloudAuthorityError(503);
      const previous = stored !== null && stored.state === "active" ? enrollmentVerdicts(enroll, stored.approvalKey as string).previousApprovalValid : false;
      const result = await rpc("device_service_enroll", { p_owner: owner.principal, p_body: enroll.body, p_previous_verified: previous });
      if (!object(result) || !["enrolled", "rotated"].includes(String(result.outcome)) || !record(result.record)
        || (result.record as Record<string, unknown>).deviceServiceId !== enroll.body.deviceServiceId) throw new CloudAuthorityError(503);
      return cloudReply(result.record, result.outcome === "enrolled" ? 201 : 200);
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError || error instanceof MatrixAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}

/** GET /api/matrix/v1/cloud/controller-keys: public, so a device can pin before it trusts a frame. */
export function matrixControllerKeys(rpc: Rpc, enabled: () => boolean) {
  return async (request: Request): Promise<Response> => {
    try {
      if (!enabled()) throw new CloudAuthorityError(503);
      if (request.method !== "GET" || new URL(request.url).search || request.headers.has("cookie")) throw new CloudAuthorityError(400, "invalid");
      const keys = await rpc("cloud_controller_keys", {});
      if (!controllerKeysList(keys)) throw new CloudAuthorityError(503);
      return cloudReply(keys);
    } catch (error) {
      return cloudFailure(error instanceof CloudAuthorityError ? error : new CloudAuthorityError(503));
    }
  };
}
