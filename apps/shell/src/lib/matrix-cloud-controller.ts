import { controllerSourceAuthority, controllerFleet } from "./source-authority-transport.ts";
import { cloudExecutionAuthority, CloudAuthorityError, credentialDigest, taskFileOperationInput } from "./cloud-execution-authority.ts";
import { cloudBody, cloudFailure, cloudReply } from "./matrix-cloud-domain.ts";
import { consoleDiagnostics, type MasAuthority, type MatrixAuthorityConfig, type MatrixAppWorkspace, type MatrixDiagnostics, type Rpc } from "./matrix-authority.ts";
import { controllerRoute, lineFor503Response, unavailableReasonOf, type UnavailableReason } from "./matrix-503-log.ts";
import { masRequestScope, requestMasFailure } from "./mas-transport.ts";
import { readerVerificationInput, readerVerificationResult } from "./cloud-reader-verification.ts";
import { agentOperationInput, agentOperationResult, devicesOperationInput, devicesOperationResult, invocationOperationResult, occurrenceOperationInput,
  occurrenceOperationResult } from "./agent-home-authority.ts";
import { wsOperationInput } from "./cloud-workspace-input.ts";
import { dailyCapNoticeInput, dailyCapNoticeResult } from "./daily-cap-notice.ts";
import { admitCloudStoreAgent } from "./cloud-store-admission.ts";
import { matrixStore, type StoreCloudOptions } from "./matrix-store.ts";
import { controllerDiscovery } from "./cloud-controller-discovery.ts";
import { controllerChats } from "./cloud-controller-chats.ts";
import type { MatrixChatsDomain } from "./matrix-chats.ts";
import { controllerRecall } from "./cloud-controller-recall.ts";
import type { MatrixRecallDomain } from "./managed-recall.ts";
import { controllerPetBinding } from "./cloud-controller-pet.ts";
import { controllerDefinition } from "./cloud-controller-definition.ts";
import { controllerAgentProfiles } from "./cloud-controller-agent-profiles.ts";
import { controllerRoutineInventory, controllerRoutines } from "./cloud-controller-routines.ts";
import { controllerRoutineCommand, routineCommandStatus } from "./cloud-controller-routine-commands.ts";
import { controllerJobFire, controllerJobReconcile, controllerJobResolve, controllerJobs } from "./cloud-controller-jobs.ts";
import { controllerSweep } from "./cloud-controller-sweeps.ts";
import { controllerSources, type AgentSourceProjector } from "./cloud-controller-sources.ts";
import { controllerConversationRoom } from "./cloud-controller-conversation.ts";
import { controllerConversationBind } from "./cloud-controller-conversation-bind.ts";
import type { MatrixPetsDomain } from "./matrix-pets.ts";
import type { MatrixAgentAvatar } from "./matrix-agent-avatar.ts";
import { roomCursorsInput, roomCursorsResult } from "./cloud-room-cursors.ts";
import { cloudAccessTickInput, cloudAccessTickResult } from "./cloud-access-status.ts";
import { googleControllerTokenInput } from "./google-connection-authority.ts";
import { controllerBrowserImport } from "./browser-import-authority.ts";
import type { CloudGroupPlatformCall } from "./cloud-group-platform.ts";
import { cloudAgentHomeRoute, controllerAgentHome } from "./cloud-controller-agent-home.ts";
import type { AgentHomeCloudArchive } from "./agent-home-archive.ts";
import type { AgentHomePlatformSigner } from "./agent-home-platform-signing.ts";
import { REFUSED_BOUNDARY_HEADERS, UUID_LOWER_RE as UUID, findForbiddenHeader } from "./http-guards.ts";

const TOKEN = /^[A-Za-z0-9_-]{43}$/;
/** A 503 that names its closed reason (matrix-503-log.ts), so a custody refusal says why. */
const unavailable = (reason: UnavailableReason) => new CloudAuthorityError(503, reason);
/** What a controller POSTs about one executor. The shell middleware must admit the
 * path the contract gives each one; middleware.matrix-routes.test.ts checks it. */
export const CLOUD_CONTROLLER_OPERATIONS: readonly string[] = ["lease","invocations","session","identity","trust","files","agent","devices","occurrences","sweeps","cursors","access","google-token","daily-cap-notice","model-fallback"];
/** Current credential authentication remains inside every authority transaction. */
export function cloudControllerCredentials(request: Request) {
  const controller = request.headers.get("x-atum-controller") ?? "";
  const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(request.headers.get("authorization") ?? "")?.[1];
  if (!UUID.test(controller) || !token || !TOKEN.test(token)
      || findForbiddenHeader(request.headers, REFUSED_BOUNDARY_HEADERS)) throw new CloudAuthorityError(401);
  return {controller,digest:credentialDigest(token)};
}

/** `ownerAllowed` is the owner gate (cloud-access.ts): the composition always passes it. For a cloud agent
 * it admits every owner while the cloud is enabled; for `owner_reader` executors it is the owner allowlist. */
export function matrixCloudController(config: Pick<MatrixAuthorityConfig,"issuer">, mas: MasAuthority, rpc: Rpc,
  enabled: () => boolean, ownerAllowed: (principal: string, kind?: "cloud" | "owner_reader") => boolean = () => true, store: StoreCloudOptions = {}, pets?: MatrixPetsDomain,
  apps?: MatrixAppWorkspace, profileAvatar?: MatrixAgentAvatar,
  reportOrGoogle: MatrixDiagnostics | { controllerToken(controller: string,digest: string,input: unknown): Promise<unknown> } = consoleDiagnostics,
  googleOverride?: { controllerToken(controller: string,digest: string,input: unknown): Promise<unknown> },
  chats?: MatrixChatsDomain,
  recall?: MatrixRecallDomain,
  group?: (call: CloudGroupPlatformCall) => Promise<unknown>,
  agentHome?: { archive: AgentHomeCloudArchive; signer: AgentHomePlatformSigner | null },
  sources?: AgentSourceProjector) {
  const report = typeof reportOrGoogle === "function" ? reportOrGoogle : consoleDiagnostics;
  const google = typeof reportOrGoogle === "function" ? googleOverride : reportOrGoogle;
  const authority = cloudExecutionAuthority(rpc);
  // One structural line per 503 (route, closed reason, milliseconds), whether the route threw or
  // answered 503 itself (a sub-controller that catches its own errors, like the definition route).
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    const started = performance.now();
    return masRequestScope(async () => lineFor503Response(await handle(request, path), controllerRoute(path), started, report, requestMasFailure));
  };
  async function handle(request: Request, path: readonly string[]): Promise<Response> {
    try {
      if (!enabled()) throw unavailable("not_configured");
      const {controller,digest} = cloudControllerCredentials(request);
      const url = new URL(request.url);
      if (path.length === 3 && path[0] === "executors" && ["source-authority", "device-fleet"].includes(path[2] ?? "")) {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        const input = { controller, digest, executor: path[1]!, issuer: config.issuer, rpc, mas, ownerAllowed, request };
        return path[2] === "source-authority" ? await controllerSourceAuthority(input) : await controllerFleet(input);
      }
      const homeRoute = cloudAgentHomeRoute(path, request.method);
      if (homeRoute) {
        if (!agentHome) throw unavailable("not_configured");
        return controllerAgentHome({ controller, digest, executor: homeRoute.executor, issuer: config.issuer,
          rpc, mas, ownerAllowed, request, action: homeRoute.action, ...(homeRoute.moveId ? { moveId: homeRoute.moveId } : {}),
          archive: agentHome.archive, signer: agentHome.signer });
      }
      if (path.length === 4 && path[0] === "executors" && path[2] === "browser-import"
        && (path[3] === "recipient-key" || path[3] === "commands")) {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        return controllerBrowserImport({ rpc, controller, digest, executor: path[1]!, request,
          action: path[3] as "recipient-key" | "commands" });
      }
      if (path.length === 4 && path[0] === "executors" && path[2] === "discovery" &&
        ["store", "apps"].includes(path[3] ?? "") && request.method === "GET") {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(await controllerDiscovery({ controller, digest, executor: path[1]!, issuer: config.issuer,
          rpc, mas, ownerAllowed, request, catalog: path[3] as "store" | "apps",
          store: matrixStore(rpc, store.config, store.transport), ...(apps ? { apps } : {}) }));
      }
      if (path.length === 3 && path[0] === "executors" && path[2] === "sources" && request.method === "GET") {
        if (!UUID.test(path[1] ?? "") || !sources) throw new CloudAuthorityError(!sources ? 503 : 400,
          !sources ? "not_configured" : "invalid");
        return controllerSources({ controller, digest, executor: path[1]!, issuer: config.issuer,
          rpc, mas, ownerAllowed, request, sources, report });
      }
      // atum.agent-chats/1: the cloud agent's read-only view of its owner's chats.
      if (path.length === 3 && path[0] === "executors" && path[2] === "chats" && request.method === "POST") {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        return await controllerChats({ controller, digest, executor: path[1]!, issuer: config.issuer, rpc, mas, ownerAllowed,
          request, chats });
      }
      // The same executor-derived owner/agent binding, for bounded owner-private
      // managed recall. No account, database or credential selector is in the body.
      if (path.length === 3 && path[0] === "executors" && path[2] === "recall" && request.method === "POST") {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        return await controllerRecall({ controller, digest, executor: path[1]!, issuer: config.issuer, rpc, mas, ownerAllowed,
          request, recall });
      }
      // atum.cloud-group/1. The body is exactly one frozen request shape; the
      // executor path and controller credential are transport authority only.
      if (path.length === 4 && path[0] === "executors" && path[2] === "group"
          && ["claim", "fence", "publish"].includes(path[3] ?? "") && request.method === "POST") {
        if (!UUID.test(path[1] ?? "") || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
        if (!group) throw unavailable("not_configured");
        const executor = path[1]!;
        const binding = await rpc("cloud_controller_mas_binding", {
          p_controller: controller, p_executor: executor, p_credential_digest: digest,
        }) as any;
        if (binding?.kind !== "cloud" || binding.issuer !== config.issuer
          || !UUID.test(binding.ownerPrincipal ?? "") || !UUID.test(binding.agentPrincipal ?? "")
          || typeof binding.masUser !== "string" || typeof binding.ownerMasUser !== "string"
          || ![binding.masUser,binding.ownerMasUser].every((value: unknown) => typeof value === "string" && /^[A-Za-z0-9]{1,64}$/.test(value))
          || typeof binding.userId !== "string" || !/^@[^:]+:.+$/.test(binding.userId)) throw unavailable("binding_invalid");
        const groupParticipants = [binding.ownerMasUser, binding.masUser] as const;
        const groupStatuses = await Promise.allSettled(
          groupParticipants.map((masUser) => mas.userStatus({ issuer: binding.issuer, masUser })),
        );
        for (let i = 0; i < groupParticipants.length; i++) {
          const masUser = groupParticipants[i]!;
          const outcome = groupStatuses[i]!;
          if (outcome.status === "rejected") throw outcome.reason;
          const status = outcome.value;
          if (status === "locked" || status === "deactivated") {
            await rpc("matrix_suspend_mas_participant",{p_owner:binding.ownerPrincipal,
              p_agent:masUser===binding.masUser?binding.agentPrincipal:null,p_issuer:binding.issuer,p_mas_user:masUser});
            throw new CloudAuthorityError(403);
          }
          if (status !== "active") throw unavailable("binding_invalid");
        }
        if (!ownerAllowed(binding.ownerPrincipal,"cloud")) throw new CloudAuthorityError(403);
        return cloudReply(await group({ operation:path[3] as "claim"|"fence"|"publish",controller,digest,executor,
          binding,request:await cloudBody(request,8192) }));
      }
      if (path.length === 3 && path[0] === "executors" && path[2] === "pet" && request.method === "GET") {
        if (url.search || !UUID.test(path[1] ?? "") || request.body !== null) throw new CloudAuthorityError(400,"invalid");
        if (!pets) throw unavailable("not_configured");
        return cloudReply(await controllerPetBinding({ controller, digest, executor: path[1]!, issuer: config.issuer,
          request, rpc, mas, ownerAllowed, pets }));
      }
      if (path.length === 3 && path[0] === "executors" && path[2] === "profiles" && request.method === "POST") {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(await controllerAgentProfiles({ controller, digest, executor: path[1]!, issuer: config.issuer,
          request, rpc, mas, ownerAllowed, ...(profileAvatar ? { avatar: profileAvatar } : {}) }));
      }
      if(path.length===3&&path[0]==="executors"&&path[2]==="routines"&&request.method==="GET") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerRoutines({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed}));
      }
      if(path.length===4&&path[0]==="executors"&&path[2]==="routines"&&path[3]==="inventory"&&request.method==="POST") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerRoutineInventory({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed}));
      }
      if(path.length===4&&path[0]==="executors"&&path[2]==="routines"&&path[3]==="commands"&&request.method==="POST") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        const result=await controllerRoutineCommand({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed});
        return cloudReply(result,routineCommandStatus(result));
      }
      if(path.length===3&&path[0]==="executors"&&path[2]==="jobs"&&request.method==="GET") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerJobs({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed}));
      }
      if(path.length===4&&path[0]==="executors"&&path[2]==="jobs"&&path[3]==="resolve"&&request.method==="POST") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerJobResolve({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed}));
      }
      if(path.length===4&&path[0]==="executors"&&path[2]==="jobs"&&path[3]==="reconcile"&&request.method==="POST") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerJobReconcile({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed}));
      }
      if(path.length===4&&path[0]==="executors"&&path[2]==="jobs"&&path[3]==="fire"&&request.method==="POST") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerJobFire({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed}));
      }
      if(path.length===3&&path[0]==="executors"&&path[2]==="sweeps"&&request.method==="POST") {
        if(!UUID.test(path[1]??""))throw new CloudAuthorityError(400,"invalid");
        return cloudReply(await controllerSweep({controller,digest,executor:path[1]!,issuer:config.issuer,
          request,rpc,mas,ownerAllowed,report,...(sources ? { sources } : {})}));
      }
      if (path.length === 3 && path[0] === "executors" && path[2] === "conversation"
        && request.method === "GET") {
        if (!UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(await controllerConversationRoom({ controller, digest, executor: path[1]!,
          issuer: config.issuer, request, rpc, ownerAllowed }));
      }
      if (path.length === 3 && path[0] === "executors" && path[2] === "conversation"
        && request.method === "POST") {
        if (!UUID.test(path[1] ?? "") || new URL(request.url).search) throw new CloudAuthorityError(400, "invalid");
        return cloudReply(await controllerConversationBind({ controller, digest, executor: path[1]!, issuer: config.issuer,
          request, rpc, mas, ownerAllowed }));
      }
      // atum.cloud-execution/1.2 A5/A6: the agent's definition, and its own instructions edit.
      if (path[0] === "executors" && path[2] === "definition" && (path.length === 3 && request.method === "GET"
        || path.length === 4 && path[3] === "instructions" && request.method === "PUT"))
        return await controllerDefinition({ controller, digest, executor: path[1] ?? "", issuer: config.issuer, rpc, mas, ownerAllowed,
          request, write: path.length === 4 });
      if (path.length === 1 && path[0] === "assignments" && request.method === "GET") {
        if ([...url.searchParams.keys()].some(key => key !== "cursor") || url.searchParams.getAll("cursor").length > 1)
          throw new CloudAuthorityError(400,"invalid");
        const cursor = url.searchParams.get("cursor");
        if (cursor !== null && !/^c(?:0|[1-9][0-9]{0,14})$/.test(cursor)) throw new CloudAuthorityError(400,"invalid");
        const page = await authority.assignments(controller,digest,cursor ? Number(cursor.slice(1)) : undefined) as any;
        if (!Array.isArray(page?.assignments) || page.assignments.length > 100) throw unavailable("binding_invalid");
        if (!mas.userMatrixId) throw unavailable("not_configured");
        const owners = new Map<string,Promise<string>>();
        const assignments = await Promise.all(page.assignments.filter((assignment:any) => ownerAllowed(String(assignment?.ownerPrincipal),
          assignment?.kind === "owner_reader" ? "owner_reader" : "cloud"))
          .map(async (assignment:any) => {
          const {_ownerIssuer:issuer,_ownerMasUser:masUser,...value} = assignment;
          if (issuer !== config.issuer || typeof masUser !== "string") throw unavailable("binding_invalid");
          const key = issuer+"|"+masUser;
          if (!owners.has(key)) owners.set(key,mas.userMatrixId!({issuer,masUser}));
          return {...value,ownerUserId:await owners.get(key)};
        }));
        return cloudReply({...page,assignments});
      }
      if (path.length === 3 && path[0] === "executors" &&
        (path[2] === "reader" && request.method === "GET" || path[2] === "reader-verification" && ["GET","POST"].includes(request.method))) {
        if (url.search || !UUID.test(path[1] ?? "")) throw new CloudAuthorityError(400,"invalid");
        const executor=path[1]!;
        const binding=await authority.controllerMasBinding(controller,digest,executor) as any;
        if (binding?.kind !== "owner_reader" || binding.issuer !== config.issuer || !UUID.test(binding.ownerPrincipal ?? "") ||
          binding.agentPrincipal !== null || typeof binding.masUser !== "string" || !/^[A-Za-z0-9]{1,64}$/.test(binding.masUser)) throw unavailable("binding_invalid");
        if (!ownerAllowed(binding.ownerPrincipal,"owner_reader")) throw new CloudAuthorityError(403);
        const status=await mas.userStatus({issuer:binding.issuer,masUser:binding.masUser});
        if (status === "locked" || status === "deactivated") {
          await rpc("matrix_suspend_mas_participant",{p_owner:binding.ownerPrincipal,p_agent:null,p_issuer:binding.issuer,p_mas_user:binding.masUser});
          throw new CloudAuthorityError(403);
        }
        if (status !== "active") throw unavailable("binding_invalid");
        if (path[2] === "reader-verification") {
          const input=request.method === "POST" ? readerVerificationInput(await cloudBody(request),false) : null;
          const result=await rpc("cloud_controller_reader_verification",{
            p_controller:controller,p_executor:executor,p_credential_digest:digest,p_input:input,
          });
          return cloudReply(readerVerificationResult(result,false));
        }
        const result=await rpc("cloud_owner_reader_authorization",{p_controller:controller,p_executor:executor,p_credential_digest:digest});
        if (!result || typeof result !== "object" || Array.isArray(result) || Object.keys(result).sort().join(",") !== "deviceId,executorId,readAllowed,validUntil"
          || result.executorId !== executor || result.deviceId !== binding.deviceId || typeof result.readAllowed !== "boolean"
          || !Number.isSafeInteger(result.validUntil) || result.validUntil <= Date.now() || result.validUntil > Date.now()+5001) throw unavailable("binding_invalid");
        return cloudReply(result);
      }
      if (url.search || request.method !== "POST") throw new CloudAuthorityError(400,"invalid");
      const input = await cloudBody(request, path.length === 1 && path[0] === "cursors" ? 262_144
        : path[0] === "executors" && path.length === 3 && path[2] === "files" ? 65_536 : 8192);
      const executor = path[0] === "executors" && path.length === 3 ? path[1] ?? "" : String(input.executorId ?? "");
      if (!UUID.test(executor)) throw new CloudAuthorityError(400,"invalid");
      const resource = path.length === 1 ? path[0] ?? "" : path[0] === "executors" && path.length === 3 ? path[2] ?? "" : "";
      if (!CLOUD_CONTROLLER_OPERATIONS.includes(resource)) throw new CloudAuthorityError(400,"invalid");
      if (resource === "files" && (path.length !== 3 || path[0] !== "executors")) throw new CloudAuthorityError(400,"invalid");
      if (["agent","devices","occurrences","cursors","access","google-token","daily-cap-notice"].includes(resource) && path.length !== 1) throw new CloudAuthorityError(400,"invalid");
      // S1: workspace transactions (ws_*) are WS-5's validator; task files keep theirs.
      if (resource === "files") (typeof input.operation === "string" && input.operation.startsWith("ws_") ? wsOperationInput : taskFileOperationInput)(input);
      if (resource === "agent") agentOperationInput(input);
      if (resource === "devices") devicesOperationInput(input);
      if (resource === "occurrences") occurrenceOperationInput(input);
      if (resource === "model-fallback" && (path.length !== 1 ||
          Object.keys(input).sort().join(',') !== 'executorId,invocationId,leaseToken,reason,token' ||
          !UUID.test(String(input.invocationId)) || !UUID.test(String(input.leaseToken)) ||
          typeof input.token !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(input.token) ||
          !['subscription_unavailable','subscription_grant_invalid','subscription_refused','subscription_timeout','subscription_rate_limited'].includes(String(input.reason))))
        throw new CloudAuthorityError(400,'invalid');
      if (resource === "cursors") roomCursorsInput(input);
      if (resource === "access") cloudAccessTickInput(input);
      if (resource === "google-token") googleControllerTokenInput(input);
      if (resource === "daily-cap-notice") dailyCapNoticeInput(input, true);

      // Read participant state before consuming a session create fence. Unknown provider
      // status never becomes "active", and suspension withdraws the canonical participant.
      const binding = await rpc("cloud_controller_mas_binding",{
        p_controller:controller,p_executor:executor,p_credential_digest:digest,
      });
      const kind = binding?.kind ?? "cloud";
      if (binding?.issuer !== config.issuer || !UUID.test(binding?.ownerPrincipal ?? "") ||
          !["cloud","owner_reader"].includes(kind) ||
          (kind === "cloud" && !UUID.test(binding?.agentPrincipal ?? "")) ||
          (kind === "owner_reader" && binding.agentPrincipal !== null) || ![binding.masUser,binding.ownerMasUser].every(
            value => typeof value === "string" && /^[A-Za-z0-9]{1,64}$/.test(value))) throw unavailable("binding_invalid");
      const participants = kind === "owner_reader" ? [[binding.ownerMasUser,null] as const] :
        [[binding.ownerMasUser,null] as const,[binding.masUser,binding.agentPrincipal] as const];
      const participantStatuses = await Promise.allSettled(
        participants.map(([masUser]) => mas.userStatus({ issuer: binding.issuer, masUser })),
      );
      for (let i = 0; i < participants.length; i++) {
        const [masUser, agent] = participants[i]!;
        const outcome = participantStatuses[i]!;
        if (outcome.status === "rejected") throw outcome.reason;
        const status = outcome.value;
        if (status === "locked" || status === "deactivated") {
          await rpc("matrix_suspend_mas_participant",{p_owner:binding.ownerPrincipal,p_agent:agent,
            p_issuer:binding.issuer,p_mas_user:masUser});
          throw new CloudAuthorityError(403);
        }
        if (status !== "active") throw unavailable("binding_invalid");
      }
      if (!ownerAllowed(binding.ownerPrincipal,kind)) throw new CloudAuthorityError(403);
      // Re-check at claim/dispatch too: a paid skill may be bought after enrollment.
      // Completion, Stop and recovery must remain available when admission closes.
      if (kind === "cloud" && ["invocations", "occurrences"].includes(resource) &&
          ["claim", "dispatch"].includes(String(input.operation))) {
        await admitCloudStoreAgent({ principal: binding.ownerPrincipal, issuer: binding.issuer,
          subject: binding.ownerMasUser }, binding.agentPrincipal, rpc, store);
      }
      const s1 = {p_controller:controller,p_credential_digest:digest,p_executor:executor,p_input:input};
      if (resource === "agent") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        agentOperationInput(input,binding);
        return cloudReply(agentOperationResult(String(input.operation),await rpc("cloud_controller_agent",s1)));
      }
      if (resource === "devices") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        const operation = String(input.operation);
        if (operation === "ssh_publish_key" && input.agentId !== binding.agentPrincipal)
          throw new CloudAuthorityError(403, "not_eligible");
        const name = operation === "list" ? "cloud_controller_devices"
          : operation === "list_native" ? "cloud_controller_devices_list_native" : "cloud_controller_ssh_publish_key";
        return cloudReply(devicesOperationResult(await rpc(name,s1), operation));
      }
      if (resource === "model-fallback") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        return cloudReply(invocationOperationResult(await rpc("cloud_controller_model_fallback",s1)));
      }
      if (resource === "occurrences") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        return cloudReply(occurrenceOperationResult(await rpc("cloud_controller_occurrence",s1)));
      }
      if (resource === "cursors") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        const operation=roomCursorsInput(input).operation;
        return cloudReply(roomCursorsResult(operation,await rpc("cloud_controller_room_cursors",s1)));
      }
      if (resource === "access") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        return cloudReply(cloudAccessTickResult(await rpc("cloud_controller_access",s1)));
      }
      if (resource === "google-token") {
        if (kind !== "cloud" || !google) throw new CloudAuthorityError(kind === "cloud" ? 503 : 403);
        return cloudReply(await google.controllerToken(controller,digest,input));
      }
      if (resource === "daily-cap-notice") {
        if (kind !== "cloud") throw new CloudAuthorityError(403);
        return cloudReply(dailyCapNoticeResult(await rpc("cloud_controller_daily_cap_notice", s1)));
      }
      if (resource === "files") return cloudReply(await rpc(input.operation === "list" ? "cloud_controller_file_list" : "cloud_controller_file_operation",{
        p_controller:controller,p_credential_digest:digest,p_executor:executor,p_input:input,
      }));
      if (resource !== "session") {
        const result = await authority.operation(controller,digest,resource as "lease"|"invocations"|"identity"|"trust",executor,input);
        // `resume` (atum.agent-home/1.3) rides on the invocations answers (claim, dispatch, recover, complete, published): exact or 503.
        return cloudReply(resource === "invocations" ? invocationOperationResult(result) : result);
      }
      if (Object.keys(input).length !== 1 || !["create","rotate"].includes(String(input.operation)))
        throw new CloudAuthorityError(400,"invalid");
      const begun = await authority.sessionBegin(controller,digest,executor,input.operation as "create"|"rotate") as any;
      if (begun?.issuer !== binding.issuer || (begun.kind ?? "cloud") !== kind || begun.masUser !== binding.masUser ||
          begun.deviceId !== binding.deviceId || (kind === "cloud" && begun.agentPrincipal !== binding.agentPrincipal) || (kind === "owner_reader" && begun.agentPrincipal !== undefined) ||
          !UUID.test(begun.operationId ?? "") || !["create","rotate"].includes(begun.action)) throw unavailable("binding_invalid");
      const userId = kind === "owner_reader"
        ? await mas.userMatrixId?.({issuer:binding.issuer,masUser:binding.masUser}) : begun.userId;
      if (typeof userId !== "string" || !/^@[^:]+:.+$/.test(userId)) throw unavailable("binding_invalid");
      let result: any;
      const abandon = async (session:string,expires?:number) => {
        await rpc("cloud_controller_session_abandon",{p_controller:controller,p_executor:executor,
          p_credential_digest:digest,p_operation:begun.operationId,p_session:session,
          p_expires:expires !== undefined && Number.isFinite(expires) ? new Date(expires).toISOString() : null}).catch(()=>{});
        await mas.session("revoke",{sessionId:session}).catch(()=>{});
      };
      try { result = await mas.session(begun.action,{...begun,executorId:executor}); }
      catch {
        // Rotation has a known session even when its replacement credential is lost.
        if(begun.action === "rotate" && typeof begun.sessionId === "string" && /^[A-Za-z0-9]{1,255}$/.test(begun.sessionId))
          await abandon(begun.sessionId);
        throw unavailable("mas_unavailable");
      } // Unknown creation is durably pending; no retry.
      const session = result?.data?.id, attrs = result?.data?.attributes;
      const expiresAt = Date.parse(attrs?.expires_at);
      if (typeof session !== "string" || !/^[A-Za-z0-9]{1,255}$/.test(session) ||
          begun.action === "rotate" && session !== begun.sessionId) {
        if(begun.action === "rotate" && typeof begun.sessionId === "string") await abandon(begun.sessionId);
        throw unavailable("mas_unavailable");
      }
      try {
        if (typeof attrs?.access_token !== "string" || !attrs.access_token || attrs.access_token.length > 8192 ||
            !Number.isFinite(expiresAt) || expiresAt <= Date.now() || expiresAt > Date.now()+(kind === "owner_reader" ? 3600000 : 3605000))
          throw unavailable("mas_unavailable");
        const accepted = await rpc("cloud_controller_session_finish",{p_controller:controller,p_executor:executor,
          p_credential_digest:digest,p_operation:begun.operationId,p_session:session,p_expires:new Date(expiresAt).toISOString()});
        if (accepted !== true) throw unavailable("store_unavailable");
        return cloudReply({executorId:executor,userId,deviceId:begun.deviceId,
          accessToken:attrs.access_token,expiresAt});
      } catch (error) {
        await abandon(session,expiresAt);
        // Whatever failed after MAS answered is refused as 503; keep a closed reason the failure already had.
        const closed = unavailableReasonOf(error);
        throw unavailable(closed === "internal" ? "store_unavailable" : closed);
      }
    } catch (error) {
      // A body that names the closed reason; the caller writes the one line.
      return cloudFailure(error, true);
    }
  }
}
