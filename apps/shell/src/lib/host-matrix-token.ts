import { createHash, timingSafeEqual } from "node:crypto";
import { BoundaryError, checkRequest, failure, reply, type SupervisorAuthority } from "./connection-device-flow.ts";
import type { RuntimeMintBinding, SupervisorEnrollment } from "./connection-mint.ts";
import { admitHostBackend, boundaryOf, reauthenticateHost } from "./host-backend.ts";

const HOST_MATRIX_KEYS = ["agent", "generation", "operationId", "owner", "processCredentialId"] as const;

export interface HostMatrixTokenDeps {
  enrollments(): Promise<readonly SupervisorEnrollment[]>;
  checkRuntime(credential: string): Promise<RuntimeMintBinding>;
  hostToken(credential: string, onCompanySession: (revoke: () => Promise<void>) => void): Promise<Record<string, unknown>>;
  companyS2RuntimeEnabled?(): boolean;
}

/**
 * Dedicated admission for the Matrix token route (Plan Rev 4 §4.4).
 * Accepts `owner`, plus `company` and `member` ONLY when ATUM_COMPANY_S2_RUNTIME_ENABLED=true
 * (requiring desired === "running" and state === "active" for company audiences).
 * Google and all other brokers keep `admitHostBackend`'s default `["owner"]` untouched.
 */
export function hostMatrixToken(deps: HostMatrixTokenDeps) {
  const s2Enabled = () => deps.companyS2RuntimeEnabled?.() === true;

  const authenticateMatrixSupervisor = async (request: Request): Promise<SupervisorAuthority> => {
    checkRequest(request);
    const authorization = request.headers.get("authorization") ?? "";
    const runtimeCredential = request.headers.get("x-atum-runtime-credential");
    if (
      !/^Bearer [A-Za-z0-9_-]{1,8192}$/u.test(authorization)
      || !runtimeCredential
      || !/^[A-Za-z0-9_-]{1,8192}$/u.test(runtimeCredential)
    ) {
      throw new BoundaryError(401);
    }
    const digest = createHash("sha256").update(authorization.slice(7)).digest();
    const computer = request.headers.get("x-atum-computer");
    const incarnation = request.headers.get("x-atum-incarnation");
    const enrollment = (await deps.enrollments()).find(
      entry =>
        entry.computer === computer
        && entry.incarnation === incarnation
        && /^[a-f0-9]{64}$/u.test(entry.digest)
        && timingSafeEqual(digest, Buffer.from(entry.digest, "hex")),
    );
    if (!enrollment) throw new BoundaryError(403);
    const binding = await deps.checkRuntime(runtimeCredential);
    const allowedAudiences = s2Enabled() ? ["owner", "company", "member"] : ["owner"];
    if (
      !enrollment.owners.includes(binding.owner)
      || binding.computer !== computer
      || binding.incarnation !== incarnation
      || !allowedAudiences.includes(binding.audience)
      || !Number.isSafeInteger(binding.generation)
      || binding.generation < 1
      || binding.runtime !== "hermes"
    ) {
      throw new BoundaryError(403);
    }
    if (binding.audience === "owner") {
      if (!["running", "draining"].includes(binding.desired) || !["active", "moving"].includes(binding.state)) {
        throw new BoundaryError(403);
      }
    } else if (binding.desired !== "running" || binding.state !== "active") {
      // Stopped, paused, draining, or moving company/member bindings are strictly refused (§4.4).
      throw new BoundaryError(403);
    }
    return {
      owner: binding.owner,
      agent: binding.agent,
      computer: binding.computer,
      incarnation: binding.incarnation,
      generation: binding.generation,
      audience: binding.audience,
    };
  };

  return async (request: Request): Promise<Response> => {
    let revokeUnreleased: (() => Promise<void>) | undefined;
    try {
      const allowedAudiences = s2Enabled() ? ["owner", "company", "member"] : ["owner"];
      const authDeps = { authenticateSupervisor: authenticateMatrixSupervisor };
      const { authority, credential } = await admitHostBackend(
        request,
        authDeps,
        HOST_MATRIX_KEYS,
        8192,
        allowedAudiences,
      );
      const token = await deps.hostToken(credential, revoke => { revokeUnreleased = revoke; });
      await reauthenticateHost(request, authDeps, authority);
      if (typeof token.accessToken !== "string" || !token.accessToken) {
        throw new BoundaryError(503);
      }
      return reply(token);
    } catch (error) {
      // The final host check can fail after MAS creation and ledger insertion.
      try { await revokeUnreleased?.(); } catch { return failure(new BoundaryError(503)); }
      return failure(boundaryOf(error));
    }
  };
}
