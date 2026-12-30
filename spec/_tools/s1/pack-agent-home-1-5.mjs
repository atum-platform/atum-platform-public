// atum.agent-home/1.5 — larger durable homes and an optional liveness heartbeat for
// dispatched local turns. Every v1.4 shape and fixture remains byte-for-byte valid.
import { arr, constant, enumOf, int, obj, oneOf, ref } from "./lib.mjs";
import { buildAgentHome14 } from "./pack-agent-home-1-4.mjs";
import { ID } from "./fixtures.mjs";
import { registerIntro } from "./readme.mjs";

const BASE_DIR = "spec/agent-home/v1.4";
export const HOME_MAX_BYTES = 2_147_483_648;
export const CLAIM_HEARTBEAT_MS = 30_000;

export function buildAgentHome15({ base }) {
  const v14 = buildAgentHome14({ base });
  const contract = structuredClone(v14.contract);
  contract.version = "1.5";
  contract.base = {
    contract: "atum.agent-home/1.4",
    path: BASE_DIR,
    sha256: base(BASE_DIR).digest,
    rule: "additive: every v1.4 type, message, invariant, machine and fixture is carried unchanged; home byte maxima widen and the dispatched-turn heartbeat is optional",
  };
  contract.row = "Limits release slice 6: 2 GiB agent homes and live dispatched claims";
  contract.parameters.home_max_bytes = HOME_MAX_BYTES;
  contract.parameters.claim_heartbeat_ms = CLAIM_HEARTBEAT_MS;
  contract.hydration.caps.bytes = HOME_MAX_BYTES;

  const homeRefSize = contract.types.home_ref?.required?.sizeBytes;
  const manifestFileSize = contract.types.manifest_file?.required?.size;
  const homeResponseSize = contract.messages["agent.home.response"]?.schema?.anyOf?.find(
    variant => variant.required?.generation?.min === 1,
  )?.required?.sizeBytes;
  if (homeRefSize?.max !== 536_870_912 || manifestFileSize?.max !== 536_870_912 || homeResponseSize?.max !== 536_870_912)
    throw new Error("agent-home/1.4 home byte bound paths changed");
  homeRefSize.max = HOME_MAX_BYTES;
  manifestFileSize.max = HOME_MAX_BYTES;
  homeResponseSize.max = HOME_MAX_BYTES;

  const heartbeatBase = {
    operation: constant("heartbeat"), executorId: ref("uuid"), roomId: ref("room_id"), eventId: ref("event_id"),
    requestHash: ref("sha256_hex"), senderDevice: ref("device_id"), invocationId: ref("uuid"), protocol: constant(2),
  };
  contract.types.claim_heartbeat_request = oneOf(
    obj({ ...heartbeatBase, admission: constant("interactive") }),
    obj({ ...heartbeatBase, admission: constant("automatic"), leaseToken: ref("uuid") }),
  );
  contract.types.claim_liveness_vector = obj({
    holder: enumOf(["live", "silent", "legacy"]),
    heartbeat: enumOf(["accepted", "absent"]),
    state: constant("dispatched"),
    result: enumOf(["rearmed_same_fence", "recoverable_after_claim_ms", "unchanged"]),
    boundMs: int(0, 120_000),
  });
  contract.messages["claim.heartbeat.request"] = { direction: "local_to_platform", schema: ref("claim_heartbeat_request") };
  contract.messages["claim.liveness.vectors"] = {
    direction: "conformance",
    schema: obj({ vectors: arr(ref("claim_liveness_vector"), { min: 3, max: 3, unique: true }) }),
  };
  contract.directions.local_to_platform = {
    description: "A local executor to DA with its current domain credential; DA derives owner and agent from the executor.",
    forbidden_fields: ["owner", "ownerPrincipal", "principal", "agentPrincipal", "payer", "accessToken", "credential", "privateKey"],
  };
  contract.route_extensions = {
    local: {
      base: "/api/matrix/v1/local-hermes",
      operations: { "POST /invocations": ["claim.heartbeat.request"] },
    },
  };
  contract.provider_migration = "0256";

  const fixtures = { ...v14.fixtures };
  const add = (file, message, value, expect = "accept", violation) => {
    const path = `fixtures/${file}`;
    if (fixtures[path]) throw new Error(`fixture ${file} already exists in ${BASE_DIR}`);
    fixtures[path] = { message, value, expect, ...(violation ? { violation } : {}) };
  };

  const home = structuredClone(fixtures["fixtures/home.response.json"].value);
  add("home-2-gib.response.json", "agent.home.response", { ...home, sizeBytes: HOME_MAX_BYTES });
  add("home-over-2-gib.response.json", "agent.home.response", { ...home, sizeBytes: HOME_MAX_BYTES + 1 }, "reject", "variant");
  const manifestAtLimit = structuredClone(fixtures["fixtures/home.manifest.json"].value);
  manifestAtLimit.files[0].size = HOME_MAX_BYTES;
  for (const file of manifestAtLimit.files.slice(1)) file.size = 0;
  add("home-file-2-gib.manifest.json", "home.manifest", manifestAtLimit);
  const manifestOverLimit = structuredClone(manifestAtLimit);
  manifestOverLimit.files[0].size = HOME_MAX_BYTES + 1;
  add("home-file-over-2-gib.manifest.json", "home.manifest", manifestOverLimit, "reject", "bound");

  const common = {
    operation: "heartbeat", executorId: ID.executor, roomId: "!claim:atumplatform.com", eventId: "$turn",
    requestHash: "ab".repeat(32), senderDevice: "OWNERPHONE", invocationId: ID.invocation, protocol: 2,
  };
  add("claim-heartbeat-interactive.request.json", "claim.heartbeat.request", { ...common, admission: "interactive" });
  add("claim-heartbeat-automatic.request.json", "claim.heartbeat.request",
    { ...common, admission: "automatic", leaseToken: ID.leaseToken });
  add("claim-heartbeat-missing-fence.request.json", "claim.heartbeat.request",
    (() => { const { invocationId: _fence, ...rest } = common; return { ...rest, admission: "interactive" }; })(), "reject", "variant");
  add("claim-heartbeat-extra-key.request.json", "claim.heartbeat.request",
    { ...common, admission: "interactive", claimMs: 120_000 }, "reject", "variant");
  add("claim-liveness.vectors.json", "claim.liveness.vectors", { vectors: [
    { holder: "live", heartbeat: "accepted", state: "dispatched", result: "rearmed_same_fence", boundMs: 120_000 },
    { holder: "silent", heartbeat: "absent", state: "dispatched", result: "recoverable_after_claim_ms", boundMs: 120_000 },
    { holder: "legacy", heartbeat: "absent", state: "dispatched", result: "unchanged", boundMs: 120_000 },
  ] });

  return { dir: "spec/agent-home/v1.5", carriesBase: BASE_DIR, contract, fixtures };
}

registerIntro("atum.agent-home/1.5", {
  title: "`atum.agent-home/1.5`: 2 GiB homes and live dispatched claims",
  meta: c => [
    `- **Row:** ${c.row}. Authored on 2026-10-20.`,
    `- **Base:** \`${c.base.contract}\` at \`${c.base.path}\`, pinned \`${c.base.sha256}\`. Every v1.4 fixture is carried byte-for-byte.`,
    "- **Provider:** DA home and invocation authority. **Consumers:** cloud controller and desktop local executor.",
    "- **Checked by:** the S1 author drift check, both contract-pack checkers, protocol mirror tests and migration 0256's service-role pgTAP.",
  ],
  summary: [
    "Agent homes may now contain up to 2 GiB while keeping the existing 20,000-file and 512-byte-path bounds. A dispatched local turn may also send the optional heartbeat operation; each accepted heartbeat re-arms the same fence for the existing 120-second claim lifetime.",
  ],
  sections: [
    ["1. Widened home bound", [
      "`home_max_bytes`, the hydration byte cap, `home_ref.sizeBytes`, each manifest file's size and the home response ceiling widen from 536,870,912 to 2,147,483,648 bytes. Smaller homes and every previous manifest remain valid.",
      "The file-count, path, allowlist, sealing, generation and ownership rules do not change.",
    ]],
    ["2. Optional claim heartbeat", [
      "`POST /api/matrix/v1/local-hermes/invocations` accepts `operation: heartbeat` only with the existing room, event, request hash, sender device, executor and invocation fence. It is accepted only while that same fence is dispatched. DA returns the usual grant with the same fence and sets `expiresAt` to the lesser of the executor session end and 120 seconds from now.",
      "A current client sends a heartbeat every 30 seconds while a long automatic turn is running. A failed heartbeat is retried only until the last acknowledged claim expires; then the run is stopped and follows normal settlement. A silent holder becomes recoverable no later than 120 seconds after its last accepted heartbeat. Older clients send no heartbeat and keep the previous behavior unchanged.",
    ]],
    ["3. Rollout and rollback floor", [
      "Apply migration 0256 before deploying a controller or desktop that can persist a home above 512 MiB. The heartbeat itself is capability-compatible: a new client that meets an older platform keeps the prior static claim deadline when its first heartbeat is refused.",
      "Rollback first stops new clients from writing larger homes, proves no stored home exceeds 512 MiB, then restores the prior bounds and invocation body.",
    ]],
  ],
  migrationsNote: "Migration 0256 widens the two home table constraints and home-reference validator, and adds heartbeat re-arming to the existing invocation authority. It performs no data rewrite.",
});
