import type { MasAuthority, Rpc } from "./matrix-authority.ts";

/** Operator-only adapter over the same MAS device-session path used by signup/app bots.
 * writeSecret must atomically persist to the root-owned token_file, never stdout.
 * Serialize invocations for this dedicated device in the operator entrypoint.
 */
export async function refreshCompanyPilotMatrix(options: {
  rpc: Rpc; mas: MasAuthority; company: string; agent: string;
  writeSecret: (token: string) => Promise<void>;
}) {
  const { rpc, mas, company, agent, writeSecret } = options;
  const args = { p_company: company, p_agent: agent };
  const binding: any = await rpc("company_pilot_matrix_binding", args);
  if (!binding || typeof binding.masUser !== "string" || typeof binding.deviceId !== "string"
      || !mas.personalSessions || binding.deviceId !== `ATUM_HERMES_${agent.replaceAll("-", "")}`) throw new Error("pilot_binding_invalid");
  // Complete device enumeration and exact scope checks are inherited from signup.
  const sessions = (await mas.personalSessions({ masUser: binding.masUser, deviceId: binding.deviceId }))
    .filter(old => old.scope.split(" ").includes(`urn:matrix:org.matrix.msc2967.client:device:${binding.deviceId}`));
  const created: any = await mas.session("create", { masUser: binding.masUser,
    deviceId: binding.deviceId, kind: "hermes", executorId: agent });
  const session = created?.data?.id, attrs = created?.data?.attributes;
  try {
    if (typeof session !== "string" || typeof attrs?.access_token !== "string"
        || !attrs.access_token || /\s/.test(attrs.access_token)
        || !Number.isFinite(Date.parse(attrs.expires_at)) || Date.parse(attrs.expires_at) <= Date.now() + 300_000)
      throw new Error("pilot_session_invalid");
    const current = await rpc("company_pilot_matrix_binding", args);
    if (JSON.stringify(current) !== JSON.stringify(binding)) throw new Error("pilot_binding_changed");
    await writeSecret(attrs.access_token);
  } catch (error) {
    if (typeof session === "string") await mas.session("revoke", { sessionId: session });
    throw error;
  }
  // Publish the replacement before retiring the previous sessions. If cleanup fails,
  // preserve the published session and fail the service so OnFailure alerts.
  for (const old of sessions) {
    await mas.session("revoke", { sessionId: old.id });
    if (!mas.personalSessionStatus || await mas.personalSessionStatus(old.id) !== "revoked")
      throw new Error("pilot_revoke_unconfirmed");
  }
  return { sessionId: session, deviceId: binding.deviceId, expiresAt: attrs.expires_at };
}
