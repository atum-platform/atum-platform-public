import { isMissingPgWrapperRpcError } from "./http-guards";
import { companyBoardWaveA } from "./company-board-wave-a";
import { companyBotFleet, fleetFailure } from "./company-bot-fleet";
import { companyBotDefinitionController, companyBotReconcileController } from "./company-bot-profile";
import { companyS2RuntimeEnabled } from "./company-work-config.ts";
import { companyS2AdoptionController } from "./company-s2-adoption";
import { contactsErrorResponse, matrixContacts } from "./matrix-contacts";
import { companyPeopleRoles, companyPeopleRolesErrorResponse } from "./company-people-roles";
import { matrixWorkPhone, workPhoneErrorResponse, type WorkPhoneRouteAction } from "./work-phone";
import {
  matrixWorkMobileSync,
  workMobileSyncErrorResponse,
  type WorkMobileSyncRouteAction,
} from "./work-mobile-sync";
import type { CompanyWorkRouteAction } from "./company-work";
import { companyWorkErrorResponse } from "./company-work-errors";
import { audienceMcp } from "./audience-mcp";
import { matrixAudience } from "./matrix-audience";
import { driveShareEarlyRefusal, driveShareStorageConfig, forwardDisabled, matrixDriveShares } from "./matrix-drive-shares";
import { createHash } from "node:crypto";
import { nativeMacRuntime } from "./mac-cloudflare-runtime";
import { agentLearningMcp } from "./agent-learning-mcp";
import { ownerChatsMcp, ownerChatsMcpFailure } from "./owner-chats-mcp";
import { appleEnvironment, applePurchases, appleNotifications, appleRpcError } from "./apple-purchases";
import { runAppleReconciliation, type AppleReconciliationOptions } from "./apple-reconciliation";
import { matrixMacJobs, macJobRpcError } from "./mac-jobs";
import "server-only";
import { managedBrainRuntime } from "./managed-brain-runtime";
import { after } from "next/server";
import { matrixStore } from "./matrix-store";
import type { MatrixPetsDomain } from "./matrix-pets";
import { matrixAliasDirectory, matrixAliasRpcError } from "./matrix-alias-directory";
import { matrixPeopleSearch } from "./matrix-people-search";
import { matrixAliasContacts } from "./matrix-alias-contacts";
import { matrixOfficialAccounts } from "./matrix-official-accounts";
import { matrixChats, type MatrixChatsDomain } from "./matrix-chats";
import { chatMemoryErrorResponse, matrixChatMemory } from "./chat-memory-route";
import { hostChatMemory } from "./host-chat-memory";
import { hostChats } from "./host-chats";
import { hostMatrixToken } from "./host-matrix-token";
import { hostFiles } from "./host-files";
import { hostProfiles } from "./host-profiles";
import { hostContacts } from "./host-contacts";
import { hostDiscovery } from "./host-discovery";
import { connectionServices, failure as hostBoundaryFailure, type ConnectionServices } from "./connection-device-flow";
import type { RuntimeMintBinding } from "./connection-mint";
import { AsyncLocalStorage } from "node:async_hooks";
import { readFile, stat } from "node:fs/promises";
import { companyHostRoute } from './company-host.ts';
import { loadConnectionEnrollments, runtimeConnectionEnrollments } from './connection-enrollment.ts';
import { chatViewSessions } from './chat-view-session.ts';
import { readProjectSourceCheckpoint } from './company-project-source-checkpoint.ts';
import {
  matrixCompanyProtonCheckout,
  matrixProtonCheckout,
  matrixProtonCheckoutConfig,
} from "./matrix-proton-checkout";
import { teamSpaceWave2Bridge } from "./team-space-wave2";
import type { MatrixCompanyWorkspace } from "./matrix-company-workspace";
import { contactEmailInvitations } from "./contact-email-invitations";
import { createServiceRoleClient } from "./supabase/service";
import { consoleDiagnostics, matrixAuthorityConfig, masAuthority, matrixDomainHandler, unavailable,
  invalidateMatrixDomainNamedIdentity,
  MatrixAuthorityError, type MasAuthority, type MatrixAuthorityConfig, type MatrixResource, type Rpc, nativeDomainAdmission } from "./matrix-authority";
import { masFailureOf, masRequestScope, requestMasFailure } from "./mas-transport";
import { controllerRoute, elapsedMs, failureFields, lineFor503Response, publishesUnavailableReason, resourceRoute, unavailableReasonOf } from "./matrix-503-log";
import { matrixAppLinks } from "./matrix-app-links";
import { appOnboardingDeliveryAfterResponse, isProfileMismatchError } from "./app-onboarding-first-value";
import { resolveAppRegistration } from "./app-registration";
import { agentSourceRegistrations, appIdentityBySlug } from "./app-registry";
import { matrixAppLinkingEnabled } from "./matrix-link-initiation";
import { matrixAppWorkspace } from "./matrix-app-workspace";
import { matrixAppTurn } from "./matrix-app-turn";
import { matrixAgentDefinitions } from "./matrix-agent-definitions";
import { matrixAgentAvatar } from "./matrix-agent-avatar";
import { matrixWallet } from "./matrix-wallet";
import { matrixBrowserPreflight, matrixBrowserUnavailable } from "./matrix-browser-policy";
import { matrixCloudDomain } from "./matrix-cloud-domain";
import { domainRpcError } from "./domain-rpc-error";
import { accountDeletionBearer, accountDeletionHandler, accountDeletionProgressHandler, deletionUnavailable } from "./account-deletion";
import { masJwks, verifyMasIdToken } from "./mas-id-token";
import { inviteLandingSource } from "./invite-landing-limit";
import { matrixCloudController } from "./matrix-cloud-controller";
import { matrixCompanyRoomController } from "./matrix-company-room-controller";
import { matrixCompanyChannelRoomController } from "./matrix-company-channel-room-controller";
import { matrixCompanyProjectReaderController } from "./matrix-company-project-reader-controller";
import { companyAIIdentityController, companyAIReply } from "./company-ai-identity";
import { companyAIExecutionController, companyAIFundingExecutionController } from "./company-ai-execution";
import { companyAIContextController } from "./company-ai-context";
import { companyAIPublicationController } from "./company-ai-publication";
import { companyAIProactiveController } from "./company-ai-proactive";
import { companyAIMembershipController } from "./company-ai-membership";
import { companyPrivateCosController } from "./company-private-cos-controller";
import { companyPrivateCosEventReader } from "./company-private-cos-event";
import { companyBoardControllerRoute } from "./company-board-controller";
import { companyAIEventReader, companyAgentChannelSource, companyBoardEvidenceVerifier, companyHostEvidenceSource, verifiedChannelBinding, type CompanyVerifiedSynapse } from "./company-verified-event";
import type { AppBotsUserDomain } from "./app-bots/user";
import { appBotRoomVerifier } from "./app-bot-room";
import { botRpcError, botFailure } from "./app-bots/errors";
import { AppBotError } from "./app-bots/input";
import { mapRpcError } from "./bot-api/errors";
import { launchIssuerOrigin } from "./app-launch";
import { publicSiteOrigin } from "./hostnames";
import { cloudWorkspaces } from "./cloud-workspace-input";
import { cloudEnabled, cloudOpenFor, cloudReaderOpenFor } from "./cloud-access";
import { hermesSignup, hermesMatrixToken } from "./hermes-signup";
import { hostT3McpServers, hostWork, hostWorkBundle, hostWorkSettlements, hostWorkSubscriptions, hostWorkSelection } from "./host-work";
import { workT3McpServers, workAgentEnrollments, workAgentSettlements, workAgentSubscriptions, workAgentSelection } from "./work-route";
import { WORK_RELAY_OPENCODE_GO_HEADER } from "@atum/protocol";
import { providerCustody } from "./provider-connection-custody";
import { cloudSignup } from "./cloud-signup";
import { cloudAgentCreate } from "./cloud-agent-create";
import { matrixControllerKeys, matrixDeviceServices } from "./device-services";
import { matrixAgentAttribution, matrixGuests } from "./matrix-guests";
import { matrixPeerBots } from "./matrix-peer-bots";
import { matrixPublicAgentStart, matrixStrangersOwner, parseStrangerParticipants } from "./matrix-strangers";
import { matrixAnswering } from "./cloud-answering";
import { matrixAgentServiceStatus } from "./agent-service-status";
import { matrixDailyCapNotice } from "./daily-cap-notice";
import { matrixExecutionPolicy } from "./execution-policy";
import { matrixManagedModel } from "./managed-model-authority";
import { matrixAgentModelBootstrap } from "./agent-model-bootstrap";
import { providerConnections } from "./provider-connections";
import { chatGptRelay } from "./chatgpt-relay";
import { matrixAgentLifecycle } from "./matrix-agent-lifecycle";
import { matrixAgentHome } from "./matrix-agent-home";
import { createAgentHomePlatformSigner } from "./agent-home-platform-signing";
import { consumeAccountDeletionStatus, consumeAgentHomeAuthority, consumeUserSearch } from "./rate-limit";
import { matrixBrowserImport } from "./browser-import-authority";
import { agentHomeArchive } from "./agent-home-archive";
import { runAgentHomePublicationInline, runAgentHomeSweepPublicationInline } from "./agent-home-publication-runtime";
import { cloudGroupPlatform } from "./cloud-group-platform";
import { matrixAgentSweep } from "./agent-sweep";
import { listAgentSources, matrixAgentSources } from "./agent-sources";
import type { AgentSourceProjector } from "./cloud-controller-sources";
import {
  cachedMatrixAuthorityConfig,
  resetSharedMasAuthority,
  sharedMasAuthority as processSharedMasAuthority,
} from "./shared-mas-authority";

const DRIVE_SHARE_ENV_KEYS = [
  "ATUM_IDENTITY_FORWARD_ENABLED",
  "ATUM_DRIVE_SHARE_METADATA_KEY",
  "ATUM_DRIVE_SHARE_ORIGIN",
] as const;

// s1Domain builds the signer eagerly. Keep its lifetime independent of the MAS client.
const DOMAIN_SIGNER_ENV_KEYS = [
  "ATUM_AGENT_HOME_PLATFORM_SIGNING_KEY_ID",
  "ATUM_AGENT_HOME_PLATFORM_SIGNING_PRIVATE_KEY",
] as const;

function envTupleMatches(
  keys: readonly string[],
  snapshot: readonly (string | undefined)[],
): boolean {
  for (let i = 0; i < keys.length; i++) {
    if (process.env[keys[i]!] !== snapshot[i]) return false;
  }
  return true;
}

function snapshotEnvTuple(keys: readonly string[]): readonly (string | undefined)[] {
  return keys.map(key => process.env[key]);
}

function cachedAuthorityConfig(): MatrixAuthorityConfig | null {
  const config = cachedMatrixAuthorityConfig(process.env);
  if (!config) {
    // Configuration turned off or invalid: drop the prior client and any closed-over handlers immediately.
    lastSharedMasConfig = undefined;
    resetSharedMasAuthority();
    clearMasHandlers();
  }
  return config;
}

/**
 * The Matrix domain's configuration, or a 503 that says why there is none. Switched off, absent and
 * invalid all answer `not_configured`: the structural 503 line is where an operator reads the cause.
 */
function authorityConfig(): MatrixAuthorityConfig {
  const config = cachedAuthorityConfig();
  if (!config) throw unavailable("not_configured");
  return config;
}

type CompanyHostMode = "execute" | "binding" | "source" | "turn" | "relay" | "health" | "rooms" | "board-execution" | "people";

const companyHostRequestStore = new AsyncLocalStorage<Request>();

interface MasScopedHandlers {
  domain?: {
    signerEnv: readonly (string | undefined)[];
    handle: ReturnType<typeof matrixDomainHandler>;
  };
  cloudController?: {
    signerEnv: readonly (string | undefined)[];
    handle: ReturnType<typeof matrixCloudController>;
  };
  companyHost?: {
    routes: Partial<Record<CompanyHostMode, ReturnType<typeof companyHostRoute>>>;
    bridgeConfig?: {
      path: string;
      version: string;
      enrollments: ReturnType<typeof loadConnectionEnrollments>;
    };
    checkpointSessions?: {
      origin: string;
      mas: MasAuthority;
      value: ReturnType<typeof chatViewSessions>;
    };
  };
  browser?: ReturnType<typeof matrixDomainHandler>;
  deletion?: ReturnType<typeof accountDeletionHandler>;
  driveShares?: {
    storage: NonNullable<ReturnType<typeof driveShareStorageConfig>>;
    handle: ReturnType<typeof matrixDriveShares>;
  };
  appBotsHost?: ReturnType<(typeof import("./app-bots/host"))["appBotsHost"]>;
  chats?: MatrixChatsDomain;
  hermesTokenMint?: ReturnType<typeof hermesMatrixToken>;
  hostMatrixTokenPersonal?: { services: ConnectionServices; handle: ReturnType<(typeof import("./host-google"))["hostGoogle"]> };
  hostMatrixTokenS2?: ReturnType<typeof hostMatrixToken>;
  hostChats?: { services: ConnectionServices; handle: ReturnType<typeof hostChats> };
  hostProfiles?: { services: ConnectionServices; handle: ReturnType<typeof hostProfiles> };
  hostContacts?: { services: ConnectionServices; handle: ReturnType<typeof hostContacts> };
  hostDiscovery?: {
    services: ConnectionServices;
    store?: ReturnType<typeof hostDiscovery>;
    apps?: ReturnType<typeof hostDiscovery>;
  };
  hostChatMemory?: { services: ConnectionServices; handle: ReturnType<typeof hostChatMemory> };
  companyAI?: ReturnType<typeof companyAIController>;
  companyS2Adoption?: ReturnType<typeof companyS2AdoptionController>;
  companyPrivateCos?: ReturnType<typeof companyPrivateCosController>;
  companyPrivateCosBotDef?: ReturnType<typeof companyBotDefinitionController>;
  companyBoard?: ReturnType<typeof companyBoardControllerRoute>;
  companyChannelRooms?: ReturnType<typeof matrixCompanyChannelRoomController>;
  companyProjectReaders?: ReturnType<typeof matrixCompanyProjectReaderController>;
  companyRooms?: ReturnType<typeof matrixCompanyRoomController>;
  ownerChatsMcp?: ReturnType<typeof ownerChatsMcp>;
  googleMcp?: ReturnType<(typeof import("./google-mcp"))["googleMcp"]>;
  agentLearningMcp?: {
    services: ConnectionServices;
    resolve: NonNullable<ConnectionServices["resolvePrimaryAgentLearning"]>;
    call: NonNullable<ConnectionServices["agentLearning"]>;
    handle: ReturnType<typeof agentLearningMcp>;
  };
  googleProposals?: {
    services: ConnectionServices;
    handle: ReturnType<(typeof import("./google-proposals"))["googleProposalRoute"]>;
  };
  audienceMcp?: ReturnType<typeof audienceMcp>;
  companyBotFleet?: ReturnType<typeof companyBotFleet>;
  companyBoardWaveA?: ReturnType<typeof companyBoardWaveA>;
  matrixContacts?: ReturnType<typeof matrixContacts>;
  companyPeopleRoles?: ReturnType<typeof companyPeopleRoles>;
  matrixWorkPhone?: ReturnType<typeof matrixWorkPhone>;
  matrixWorkMobileSync?: ReturnType<typeof matrixWorkMobileSync>;
  matrixCompanyWork?: ReturnType<(typeof import("./company-work"))["matrixCompanyWork"]>;
  matrixChatMemory?: ReturnType<typeof matrixChatMemory>;
}

let masHandlers: MasScopedHandlers = {};
function clearMasHandlers() {
  masHandlers = {};
}

interface ServiceScopedHandlers {
  services: ConnectionServices;
  hostGoogle?: ReturnType<(typeof import("./host-google"))["hostGoogle"]>;
  hostGoogleDriveIndexToken?: ReturnType<(typeof import("./host-google"))["hostGoogleDriveIndexToken"]>;
  hostGoogleDriveIndexCheck?: ReturnType<(typeof import("./host-google"))["hostGoogleDriveIndexCheck"]>;
  hostWorkEnrollments?: ReturnType<typeof hostWork>;
  hostWorkSettlements?: ReturnType<typeof hostWorkSettlements>;
  hostT3McpServers?: ReturnType<typeof hostT3McpServers>;
  hostWorkSubscriptions?: {
    false?: ReturnType<typeof hostWorkSubscriptions>;
    true?: ReturnType<typeof hostWorkSubscriptions>;
  };
  hostWorkSelection?: {
    false?: ReturnType<typeof hostWorkSelection>;
    true?: ReturnType<typeof hostWorkSelection>;
  };
  hostWorkBundle?: {
    false?: ReturnType<typeof hostWorkBundle>;
    true?: ReturnType<typeof hostWorkBundle>;
  };
  hostFiles?: ReturnType<typeof hostFiles>;
}

let serviceHandlers: ServiceScopedHandlers | undefined;
function getServiceHandlers(): ServiceScopedHandlers {
  const services = connectionServices();
  if (serviceHandlers?.services !== services) {
    serviceHandlers = { services };
  }
  return serviceHandlers;
}

type GoogleAuthority = ReturnType<(typeof import("./google-connection-authority"))["googleConnectionAuthority"]>;
let sharedGoogleLoaded: GoogleAuthority | undefined;
let sharedGooglePromise: Promise<GoogleAuthority> | undefined;
function loadGoogleAuthority(): Promise<GoogleAuthority> {
  if (sharedGoogleLoaded) return Promise.resolve(sharedGoogleLoaded);
  return sharedGooglePromise ??= import("./google-connection-authority")
    .then(({ googleConnectionAuthority }) => {
      sharedGoogleLoaded = googleConnectionAuthority(domainRpc);
      return sharedGoogleLoaded;
    })
    .catch((error) => {
      sharedGooglePromise = undefined;
      throw error;
    });
}
const sharedGoogleProxy: GoogleAuthority = {
  owner: async (...args) => (await loadGoogleAuthority()).owner(...args),
  callback: async (...args) => (await loadGoogleAuthority()).callback(...args),
  hostToken: async (...args) => (await loadGoogleAuthority()).hostToken(...args),
  hostDriveIndexToken: async (...args) => (await loadGoogleAuthority()).hostDriveIndexToken(...args),
  hostDriveIndexCheck: async (...args) => (await loadGoogleAuthority()).hostDriveIndexCheck(...args),
  invalidateAccessToken: (ownerPrincipal, revision) => sharedGoogleLoaded?.invalidateAccessToken(ownerPrincipal, revision),
  mcpToken: async (...args) => (await loadGoogleAuthority()).mcpToken(...args),
  mcpCheck: async (...args) => (await loadGoogleAuthority()).mcpCheck(...args),
  mcpOwnerToken: async (...args) => (await loadGoogleAuthority()).mcpOwnerToken(...args),
  mcpOwnerCheck: async (...args) => (await loadGoogleAuthority()).mcpOwnerCheck(...args),
  controllerToken: async (...args) => (await loadGoogleAuthority()).controllerToken(...args),
};
function sharedGoogleAuthority(): GoogleAuthority {
  return sharedGoogleProxy;
}

let petsDomainPromise: Promise<MatrixPetsDomain> | undefined;
const loadMatrixPets = (): Promise<MatrixPetsDomain> =>
  petsDomainPromise ??= import("./matrix-pets")
    .then(({ matrixPets }) => matrixPets(domainRpc, createServiceRoleClient))
    .catch((error) => {
      petsDomainPromise = undefined;
      throw error;
    });
const lazyMatrixPets: MatrixPetsDomain = async (owner, req, res) => (await loadMatrixPets())(owner, req, res);

let petChatPromise: Promise<ReturnType<(typeof import("./matrix-pet-chat"))["matrixPetChat"]>> | undefined;
const loadMatrixPetChat = () =>
  petChatPromise ??= import("./matrix-pet-chat")
    .then(({ matrixPetChat }) => matrixPetChat({}))
    .catch((error) => {
      petChatPromise = undefined;
      throw error;
    });
const lazyMatrixPetsWithChat: MatrixPetsDomain = async (owner, req, res) =>
  res.action === "chat" || res.action === "chat_history"
    ? (await loadMatrixPetChat())(owner, req, res)
    : (await loadMatrixPets())(owner, req, res);

let driveShareStorageCache:
  | { env: readonly (string | undefined)[]; storage: ReturnType<typeof driveShareStorageConfig> }
  | undefined;
function cachedDriveShareStorage(): ReturnType<typeof driveShareStorageConfig> {
  if (driveShareStorageCache && envTupleMatches(DRIVE_SHARE_ENV_KEYS, driveShareStorageCache.env)) {
    return driveShareStorageCache.storage;
  }
  const env = snapshotEnvTuple(DRIVE_SHARE_ENV_KEYS);
  const storage = driveShareStorageConfig(process.env);
  driveShareStorageCache = { env, storage };
  return storage;
}

/**
 * One MAS client per process (reliability R6). Every route here used to build its own `masAuthority`
 * per request, so the operator-token cache inside it never lived past one request: each custody or
 * lease call paid an OIDC discovery, a client-credentials grant and its admin reads from cold, about a
 * million MAS admin requests in 48 hours. A shared client keeps the discovery documents and the
 * bounded operator grant (at most five minutes, ten seconds short of MAS's own expiry, dropped on a
 * 401/403) and coalesces concurrent grants. It is keyed by the `MatrixAuthorityConfig` instance
 * returned by `authorityConfig()`, which rotates whenever any env var in `AUTHORITY_ENV_KEYS`
 * changes (secrets included) without serializing secrets into cache keys. Admin reads stay fresh:
 * nothing here caches a user's status, token introspection, or allowance identity; only validated
 * static `/api/admin/v1/site-config` `server_name` metadata is cached with a bounded TTL inside the
 * config-keyed client.
 */
let lastSharedMasConfig: MatrixAuthorityConfig | undefined;
function sharedMasAuthority(config: MatrixAuthorityConfig): MasAuthority {
  if (lastSharedMasConfig !== config) {
    lastSharedMasConfig = config;
    // The handlers below close over the client they were built with. Drop them with it, so a rotated
    // secret's client (and its operator grant) is not reachable from an idle route's handler either.
    clearMasHandlers();
  }
  return processSharedMasAuthority(config);
}

const domainRpc: Rpc = async (name, args, options) => {
  const service = createServiceRoleClient();
  if (!service) throw unavailable("not_configured");
  const query = service.schema("atum").rpc(name, args);
  const { data, error } = await (options?.signal ? query.abortSignal(options.signal) : query);
  if (error) {
    // Preserve only the closed first-value reason needed for failure settlement.
    if ((name === "prepare_app_onboarding_first_value_delivery"
      || (name === "app_bot_onboarding_first_value" && args.p_operation === "authorize"))
      && isProfileMismatchError(error)) throw new Error("profile_mismatch");
    if (name.startsWith("apple_")) throw appleRpcError(error);

    // Server-first rollout: only a confirmed missing 0680, 0679, 0678 or 0424 function permits an
    // old-schema call. Network/permission/allocation failures never take this path.
    if (error.code === "42883" || error.code === "PGRST202") {
      if (name === "matrix_me_read" || name === "matrix_identity_handle") return {legacy:true};
      if (
        name === "work_phone_hosts_admitted"
        || name === "work_phone_mint_admitted"
        || name === "work_phone_revoke_admitted"
        || name === "company_work_admitted"
        || name === "company_work_client_identity_admitted"
        || name === "company_work_capabilities_list"
      ) {
        if (error.code === "42883" && !isMissingPgWrapperRpcError(name, error)) throw domainRpcError(name, error);
        throw Object.assign(domainRpcError(name, error), { code: error.code });
      }
      if (
        name === "matrix_contacts_admitted"
        || name === "company_people_roles_admitted"
        || name === "company_bot_fleet_admitted"
        || name === "company_board_wave_a_admitted"
        || name === "company_base_mac_admitted"
        || name === "chat_memory_list_admitted"
      ) {
        if (!isMissingPgWrapperRpcError(name, error)) throw domainRpcError(name, error);
        throw Object.assign(domainRpcError(name, error), { code: error.code, missingRpc: name });
      }
      if (name === "matrix_pet_rounds_left" && Object.hasOwn(args, "p_credit")) {
        console.warn("atum_matrix_pet_credit_rounds_unavailable");
        return { free: await domainRpc("matrix_pet_rounds_left", { p_owner: args.p_owner }, options), credit: 0 };
      }
      if (["matrix_resolve_principal_named","company_ai_identity_bound_named","company_private_cos_identity_bound_named"].includes(name)) {
        const {p_display_name: _profile,...legacyArgs}=args;
        return domainRpc(name.replace(/_named$/u,""),legacyArgs,options);
      }
    }
    if (name.startsWith("matrix_agent_job_")) throw macJobRpcError(error);
    if (name.startsWith("app_bot_intake_") && error.code === "55P03") throw new AppBotError(503, "app_intake_busy");
    if (name.startsWith("app_bot_")) throw botRpcError(error);
    if (name.startsWith("bot_api_")) {
      const failure = mapRpcError(error);
      const code = failure.status === 409 ? "lease_lost"
        : failure.status === 400 ? "invalid_request"
          : failure.status === 403 ? "access_revoked"
            : failure.status === 401 ? "unauthenticated" : "unavailable";
      throw new AppBotError(failure.status, code,
        failure.retryAfter === undefined ? undefined : failure.retryAfter * 1000);
    }
    if (name.startsWith("alias_")) throw matrixAliasRpcError(error);
    if (name === "company_s2_adoption_controller") {
      if (error.message === "company_rollout_held") throw new Error("company_rollout_held");
      if (error.code === "55000" || error.code === "PT409"
        || error.message?.startsWith("company_adoption_")) throw new MatrixAuthorityError(409);
    }
    throw domainRpcError(name, error);
  }
  return data;
};

export async function handleAppBotsHost(request: Request, path: readonly string[]) {
  try {
    const config = cachedAuthorityConfig();
    if (!config) throw new AppBotError(503, "unavailable");
    const mas = sharedMasAuthority(config);
    const current = masHandlers;
    if (!current.appBotsHost) {
      const { appBotsHost } = await import("./app-bots/host");
      current.appBotsHost ??= appBotsHost(config, mas, {
        rpc: domainRpc, enabled: () => process.env.ATUM_APP_BOTS_ENABLED === "true",
        publicOrigin: () => launchIssuerOrigin(process.env),
        conversationKey: () => {
          const key = process.env.ATUM_APP_BOT_CONVERSATION_KEY;
          if (!key || !/^[A-Za-z0-9_-]{43}$/u.test(key)) return null;
          const decoded = Buffer.from(key, "base64url");
          return decoded.byteLength === 32 ? decoded : null;
        },
      });
    }
    return await current.appBotsHost(request, path);
  } catch (error) { return botFailure(error); }
}

/** The chat view (atum.agent-chats/1) for both fronts. One per MAS client, so its in-memory owner
 * tokens (never persisted) live as long as the shared client does. The flag and the Synapse origin are
 * read at call time; neither is a secret. */
function chatsDomain(mas: MasAuthority): MatrixChatsDomain {
  return masHandlers.chats ??= matrixChats({ rpc: domainRpc, mas, report: consoleDiagnostics,
    enabled: () => process.env.ATUM_MATRIX_CHATS_ENABLED === "true",
    homeserverUrl: () => process.env.ATUM_MATRIX_HOMESERVER_URL });
}

type SimpleServiceHostKey =
  | "hostGoogle" | "hostGoogleDriveIndexToken" | "hostGoogleDriveIndexCheck"
  | "hostWorkEnrollments" | "hostWorkSettlements" | "hostT3McpServers" | "hostFiles";
type RelayServiceHostKey = "hostWorkSubscriptions" | "hostWorkSelection" | "hostWorkBundle";
type MasServiceHostKey = "hostChats" | "hostProfiles" | "hostContacts" | "hostChatMemory";
type DirectMasRouteKey =
  | "ownerChatsMcp" | "googleMcp" | "audienceMcp" | "companyBotFleet" | "companyBoardWaveA"
  | "matrixContacts" | "companyPeopleRoles" | "matrixWorkPhone" | "matrixWorkMobileSync" | "matrixChatMemory";

type SupervisorAuth = (req: Request) => ReturnType<ConnectionServices["authenticateSupervisor"]>;
const envOn = (name: string) => process.env[name] === "true";
const allEnvOn = (...names: string[]) => () => names.every(envOn);
const strangerParticipantsNow = () => parseStrangerParticipants(process.env.ATUM_MATRIX_STRANGER_BOT_PARTICIPANTS, {
  allowAll: envOn("ATUM_MATRIX_STRANGER_BOT_ALLOW_ALL"),
});
const requireServiceClient = () => {
  const service = createServiceRoleClient();
  if (!service) throw unavailable("not_configured");
  return service;
};

async function runServiceHost(
  request: Request,
  key: SimpleServiceHostKey,
  build: (authenticateSupervisor: SupervisorAuth) =>
    ((req: Request) => Promise<Response>) | Promise<(req: Request) => Promise<Response>>,
): Promise<Response> {
  try {
    const slot = getServiceHandlers();
    if (!slot[key]) {
      const built = await build(req => slot.services.authenticateSupervisor(req));
      slot[key] ??= built;
    }
    return await slot[key]!(request);
  } catch (error) { return hostBoundaryFailure(error); }
}

async function runWorkRelayHost(
  request: Request,
  key: RelayServiceHostKey,
  build: (authenticateSupervisor: SupervisorAuth, supportsOpenCodeGo: boolean) => (req: Request) => Promise<Response>,
): Promise<Response> {
  try {
    const slot = getServiceHandlers();
    const supportsOpenCodeGo = request.headers.get(WORK_RELAY_OPENCODE_GO_HEADER) === "1";
    const flag = supportsOpenCodeGo ? "true" : "false";
    slot[key] ??= {};
    slot[key][flag] ??= build(req => slot.services.authenticateSupervisor(req), supportsOpenCodeGo);
    return await slot[key][flag](request);
  } catch (error) { return hostBoundaryFailure(error); }
}

async function runMasServiceHost<K extends MasServiceHostKey>(
  key: K,
  build: (config: MatrixAuthorityConfig, mas: MasAuthority, authenticateSupervisor: SupervisorAuth) => NonNullable<MasScopedHandlers[K]>["handle"],
  ...args: Parameters<NonNullable<MasScopedHandlers[K]>["handle"]>
): Promise<Response> {
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    const services = connectionServices();
    if (masHandlers[key]?.services !== services) {
      masHandlers[key] = {
        services,
        handle: build(config, mas, req => services.authenticateSupervisor(req)),
      } as MasScopedHandlers[K];
    }
    return await (masHandlers[key]!.handle as (...a: unknown[]) => Promise<Response>)(...args);
  } catch (error) { return hostBoundaryFailure(error); }
}

async function runCachedMasRoute<K extends DirectMasRouteKey>(
  key: K,
  opts: {
    gate?: () => boolean;
    onDisabled?: () => Response;
    onError: () => Response;
    build: (config: MatrixAuthorityConfig, mas: MasAuthority) =>
      NonNullable<MasScopedHandlers[K]> | Promise<NonNullable<MasScopedHandlers[K]>>;
  },
  ...args: Parameters<NonNullable<MasScopedHandlers[K]>>
): Promise<Response> {
  if (opts.gate && !opts.gate()) return (opts.onDisabled ?? opts.onError)();
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    const current = masHandlers;
    if (!current[key]) {
      const built = await opts.build(config, mas);
      current[key] ??= built;
    }
    return await (current[key] as (...a: unknown[]) => Promise<Response>)(...args);
  } catch { return opts.onError(); }
}

/** G14 host backend: reuse the shared owner reader, never a controller credential. */
export const handleHostChats = (request: Request): Promise<Response> =>
  runMasServiceHost("hostChats", (config, mas, authenticateSupervisor) =>
    hostChats({ issuer: config.issuer, rpc: domainRpc, mas, chats: chatsDomain(mas), authenticateSupervisor }), request);

/** G14's other host backends (0473). Each is a thin composition: the host headers and one bearer reach SQL,
 * never a controller credential, and the Google refresh token never leaves this process. */
export const handleHostGoogle = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostGoogle", async authenticateSupervisor => {
    const { hostGoogle } = await import("./host-google");
    return hostGoogle({ authenticateSupervisor, hostToken: sharedGoogleAuthority().hostToken });
  });
export const handleHostGoogleDriveIndexToken = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostGoogleDriveIndexToken", async authenticateSupervisor => {
    const { hostGoogleDriveIndexToken } = await import("./host-google");
    return hostGoogleDriveIndexToken({ authenticateSupervisor, hostDriveIndexToken: sharedGoogleAuthority().hostDriveIndexToken });
  });
export const handleHostGoogleDriveIndexCheck = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostGoogleDriveIndexCheck", async authenticateSupervisor => {
    const { hostGoogleDriveIndexCheck } = await import("./host-google");
    return hostGoogleDriveIndexCheck({ authenticateSupervisor, hostDriveIndexCheck: sharedGoogleAuthority().hostDriveIndexCheck });
  });
/** Bound host/process Matrix token broker; widens to company/member ONLY when ATUM_COMPANY_S2_RUNTIME_ENABLED=true. */
export async function handleHostMatrixToken(request: Request): Promise<Response> {
  try {
    const mas = sharedMasAuthority(authorityConfig());
    const current = masHandlers;
    const tokenMint = current.hermesTokenMint ??= (...args) => hermesMatrixToken(domainRpc, process.env, mas)(...args);
    if (!companyS2RuntimeEnabled()) {
      const services = connectionServices();
      if (current.hostMatrixTokenPersonal?.services !== services) {
        const { hostGoogle } = await import("./host-google");
        if (current.hostMatrixTokenPersonal?.services !== services) {
          current.hostMatrixTokenPersonal = {
            services,
            handle: hostGoogle({ authenticateSupervisor: req => services.authenticateSupervisor(req), hostToken: tokenMint }),
          };
        }
      }
      return await current.hostMatrixTokenPersonal.handle(request);
    }
    masHandlers.hostMatrixTokenS2 ??= hostMatrixToken({
      companyS2RuntimeEnabled,
      enrollments: () => runtimeConnectionEnrollments(domainRpc),
      checkRuntime: async credential => await domainRpc("agent_runtime_credential_check", { p_credential: credential }) as RuntimeMintBinding,
      hostToken: tokenMint,
    });
    return await masHandlers.hostMatrixTokenS2(request);
  } catch (error) { return hostBoundaryFailure(error); }
}
/** Self-work slice A (lane P): work.agent.enrollment for the cloud stager, on the Google broker's host admission. */
export const handleHostWorkEnrollments = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostWorkEnrollments", authenticateSupervisor =>
    hostWork({ authenticateSupervisor, enrollments: credential => workAgentEnrollments(domainRpc, process.env, providerCustody)(credential) }));
/** atum.work-route/1.1: work.agent.settlements for the cloud stager, on the same host admission. */
export const handleHostWorkSettlements = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostWorkSettlements", authenticateSupervisor =>
    hostWorkSettlements({ authenticateSupervisor, settlements: workAgentSettlements(domainRpc) }));
export const handleHostT3McpServers = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostT3McpServers", authenticateSupervisor =>
    hostT3McpServers({ authenticateSupervisor, servers: workT3McpServers(domainRpc, providerCustody) }));
/** atum.work-route/1.2: work.agent.subscriptions for the cloud stager, on the same host admission. */
export const handleHostWorkSubscriptions = (request: Request): Promise<Response> =>
  runWorkRelayHost(request, "hostWorkSubscriptions", (authenticateSupervisor, supportsOpenCodeGo) =>
    hostWorkSubscriptions({ authenticateSupervisor, subscriptions: workAgentSubscriptions(domainRpc, supportsOpenCodeGo) }));
export const handleHostWorkSelection = (request: Request): Promise<Response> =>
  runWorkRelayHost(request, "hostWorkSelection", (authenticateSupervisor, supportsOpenCodeGo) =>
    hostWorkSelection({ authenticateSupervisor, selection: workAgentSelection(domainRpc, supportsOpenCodeGo) }));
/** REQ-INFRA-OPT-VERCEL-POLL-01 Wave 2A: single-round-trip host bundle reusing selection, subscriptions, and t3-mcp-servers readers. */
export const handleHostWorkBundle = (request: Request): Promise<Response> =>
  runWorkRelayHost(request, "hostWorkBundle", (authenticateSupervisor, supportsOpenCodeGo) =>
    hostWorkBundle({
      authenticateSupervisor,
      selection: workAgentSelection(domainRpc, supportsOpenCodeGo),
      subscriptions: workAgentSubscriptions(domainRpc, supportsOpenCodeGo),
      servers: workT3McpServers(domainRpc, providerCustody),
    }));
export const handleHostFiles = (request: Request): Promise<Response> =>
  runServiceHost(request, "hostFiles", authenticateSupervisor => hostFiles({ authenticateSupervisor, rpc: domainRpc }));
export const handleHostProfiles = (request: Request): Promise<Response> =>
  runMasServiceHost("hostProfiles", (config, mas, authenticateSupervisor) =>
    hostProfiles({ issuer: config.issuer, rpc: domainRpc, mas, avatar: matrixAgentAvatar(domainRpc, createServiceRoleClient), authenticateSupervisor }), request);
export const handleHostContacts = (request: Request): Promise<Response> =>
  runMasServiceHost("hostContacts", (_config, mas, authenticateSupervisor) =>
    hostContacts({ rpc: domainRpc, synapse: mas, authenticateSupervisor }), request);
export async function handleHostDiscovery(request: Request, catalog: "store" | "apps"): Promise<Response> {
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    const services = connectionServices();
    if (masHandlers.hostDiscovery?.services !== services) masHandlers.hostDiscovery = { services };
    masHandlers.hostDiscovery[catalog] ??= hostDiscovery({
      issuer: config.issuer, rpc: domainRpc, mas, store: matrixStore(domainRpc),
      apps: matrixAppWorkspace(createServiceRoleClient),
      authenticateSupervisor: req => services.authenticateSupervisor(req),
    }, catalog);
    return await masHandlers.hostDiscovery[catalog](request);
  } catch (error) { return hostBoundaryFailure(error); }
}

/** Agent-source templates per app: `atum.app_agent_sources_read()` in shadow/enforce with bundled fallback; bundled-only in off (plan 2.6, B6). */
const agentSourceRegistrationsNow = () => agentSourceRegistrations(createServiceRoleClient(), process.env);

/** Slug to app id by identity (plan 2.6): any app the database knows; `missing` and `unavailable` stay apart. */
const appIdentityLookup = async (slug: string) => {
  const service = createServiceRoleClient();
  if (!service) return { status: "unavailable" as const };
  return appIdentityBySlug(slug, service);
};

function sourceProjector(mas: MasAuthority): AgentSourceProjector {
  const verifyAppRoom = appBotRoomVerifier(mas);
  return (owner, agentPrincipal, host) => listAgentSources({ rpc: domainRpc, verifyAppRoom, registrations: agentSourceRegistrationsNow },
    owner, agentPrincipal, host);
}

const cloudDomain = matrixCloudDomain(domainRpc, {
  enabled: () => process.env.ATUM_MATRIX_CLOUD_ENABLED === "true",
  // Drive's account route (POST drive/account): its own gate, independent of the cloud's.
  driveEnabled: () => process.env.ATUM_MATRIX_DRIVE_ENABLED === "true",
  ownerAllowed: (principal) => cloudOpenFor(process.env, principal),
  // The owner reader (not a cloud assistant) stays owner-by-owner behind ATUM_MATRIX_CLOUD_OWNERS.
  readerAllowed: (principal) => cloudReaderOpenFor(process.env, principal),
  workspaces: cloudWorkspaces(domainRpc),
  get driveServerUrl() { return process.env.ATUM_DRIVE_SERVER_URL; },
  mas: () => sharedMasAuthority(authorityConfig()),
});

/** The one structural line a 503 leaves when it is answered outside the handler that normally writes it. */
function log503(route: string, reason: string, started: number, error?: unknown) {
  try {
    consoleDiagnostics("atum_matrix_503", { route, reason, ms: elapsedMs(started),
      ...failureFields(reason, masFailureOf(error) ?? requestMasFailure()) });
  } catch { /* diagnostics never change the outcome */ }
}

/** A controller-side 503 for something thrown outside the controller's own handler: the structural line,
 * and a body that names the closed reason. */
function controllerUnavailable(error: unknown, route: string, started: number) {
  const reason = unavailableReasonOf(error);
  log503(route, reason, started, error);
  return new Response(JSON.stringify({ error: "matrix_503", details: { reason } }), { status: 503,
    headers: { "Cache-Control": "no-store", "Content-Type": "application/json" } });
}

// The two launch flags are also the operator assertion that 0286 and the
// distinct client-side room classifier are present. Keep discovery and the
// controller routes on this single predicate so 1.5/1.2 cannot be advertised
// against a channel-only authority.
function companyConversationAuthorityEnabled() {
  return process.env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true"
    && process.env.ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED === "true"
    && process.env.ATUM_MATRIX_COMPANY_CONVERSATIONS_ENABLED === "true"
    && process.env.ATUM_MATRIX_COMPANY_CONVERSATION_CLASSIFIER_READY === "true";
}

// Release B's two controller namespaces. Each carries its own operator switch
// and the company workspace's, like every other company surface: a namespace
// that is off answers the same 503 as any unavailable dependency.
function companyAIEnabled() {
  return process.env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true"
    && process.env.ATUM_MATRIX_COMPANY_AI_ENABLED === "true";
}
function companyPrivateCosEnabled() {
  return companyAIEnabled()
    && process.env.ATUM_MATRIX_COMPANY_PRIVATE_COS_ENABLED === "true";
}
function companyBoardWaveAEnabled() {
  return companyBoardEnabled() && process.env.ATUM_TEAM_SPACE_BOT_FLEET_ENABLED === "true";
}
function companyBoardExecutionEnabled() {
  return companyBoardEnabled() && process.env.ATUM_MATRIX_COMPANY_BOARD_EXECUTION_ENABLED === "true";
}
function companyBoardEnabled() {
  return process.env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true"
    && process.env.ATUM_MATRIX_COMPANY_BOARD_ENABLED === "true";
}

/** The two Synapse reads the verified-event adapters use: the same dedicated
 * room-verifier bearer as app-bot start-chat and the canonical room bind. A
 * missing or broken verifier answers unavailable; it never invents facts. */
function verifiedSynapse(mas: MasAuthority): CompanyVerifiedSynapse {
  // Lazy: a missing verifier is only discovered on the first actual read, so a
  // request without a controller bearer is still refused as 403 before the flag
  // or credential check, and an unconfigured verifier still fails closed 503.
  const read = () => {
    if (!mas.synapseRoomState || !mas.synapseRoomEvent) throw unavailable("not_configured");
    return {
      roomState: (roomId: string) => mas.synapseRoomState!(roomId),
      roomEvent: (roomId: string, eventId: string) => mas.synapseRoomEvent!(roomId, eventId),
    };
  };
  return {
    roomState: (roomId) => read().roomState(roomId),
    roomEvent: (roomId, eventId) => read().roomEvent(roomId, eventId),
  };
}

/** One controller surface per Company AI namespace, gated at call time so a
 * changed flag never needs a new handler. */
const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
function companyAIController(config: MatrixAuthorityConfig, mas: MasAuthority) {
  const identity = companyAIIdentityController({ issuer: config.issuer }, mas, domainRpc, companyAIEnabled);
  const execution = companyAIExecutionController(domainRpc,
    { readCompanyAIEvent: companyAIEventReader({ rpc: domainRpc, synapse: verifiedSynapse(mas) }) },
    companyAIEnabled);
  const context = companyAIContextController(
    domainRpc,
    companyAIEnabled,
    () => process.env.ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED === "true",
  );
  const publication = companyAIPublicationController(domainRpc, companyAIEnabled);
  const membership = companyAIMembershipController(domainRpc, companyAIEnabled);
  const funding = companyAIFundingExecutionController(domainRpc,
    () => companyAIEnabled() && process.env.ATUM_MATRIX_COMPANY_FUNDING_ENABLED === "true");
  const proactive = companyAIProactiveController(domainRpc,
    { readCompanyAIEvent: companyAIEventReader({ rpc: domainRpc, synapse: verifiedSynapse(mas) }) },
    companyAIEnabled);
  let onboardingPromise: Promise<ReturnType<(typeof import("./company-onboarding"))["companyOnboardingController"]>> | undefined;
  const getOnboarding = () =>
    onboardingPromise ??= import("./company-onboarding")
      .then(({ companyOnboardingController }) => companyOnboardingController(domainRpc, companyAIEnabled))
      .catch((error) => { onboardingPromise = undefined; throw error; });
  const botDefinition = companyBotDefinitionController(domainRpc, companyAIEnabled);
  const botReconcile = companyBotReconcileController(domainRpc, mas, companyAIEnabled, {
    s2RuntimeEnabled: companyS2RuntimeEnabled,
  });
  return async (request: Request, path: readonly string[]): Promise<Response> => {
    if (path.length === 1) {
      if (path[0] === "work") return identity(request, path);
      if (path[0] === "membership-work" || path[0] === "channel-members"
        || path[0] === "membership-plan" || path[0] === "membership")
        return membership(request, path);
      if (path[0] === "intake") return execution(request, path);
      if (path[0] === "publish-check") return publication(request, path);
      if (path[0] === "onboarding-welcome") return (await getOnboarding())(request, path);
      if (path[0] === "bot-profile-reconcile") return botReconcile(request, "reconcile");
      if (path[0] === "bot-profile-reconcile-work") return botReconcile(request, "work");
    }
    if (path.length === 2 && path[0] === "onboarding-owner-dm") return (await getOnboarding())(request, path);
    if (path.length === 2 && path[0] === "funding") return funding(request, path);
    if (path.length === 3 && path[0] === "executors" && UUID.test(path[1] ?? "")) {
      if (path[2] === "lease" || path[2] === "session" || path[2] === "custody")
        return identity(request, path.slice(1));
      if (path[2] === "native" || path[2] === "home" || path[2] === "recovery" || path[2] === "presentation-cleanup") return execution(request, path);
      if (path[2] === "agent" || path[2] === "invocations") return execution(request, path.slice(1));
      if (path[2] === "context" || path[2] === "channel-roster" || path[2] === "channel-roster-v2") return context(request, path.slice(1));
      if (path[2] === "proactive") return proactive(request, path.slice(1));
      if (path[2] === "bot-definition") return botDefinition(request, path[1]!);
    }
    // The namespace is closed: a near miss is invalid, never another handler's path.
    return companyAIReply({ schemaVersion: 1, error: { code: "invalid" } }, 400);
  };
}

/** Additive company host seam: controller routes and personal G12 stay separate. */
export async function handleMatrixCompanyHost(request:Request):Promise<Response> {
  return matrixCompanyHostRequest(request,'execute');
}
export async function handleMatrixCompanyHostBinding(request:Request):Promise<Response> {
  return matrixCompanyHostRequest(request,'binding');
}
export async function handleMatrixCompanyHostSource(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, 'source');
}
export async function handleMatrixCompanyHostTurn(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, 'turn');
}
export async function handleMatrixCompanyHostRelay(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, 'relay');
}
export async function handleMatrixCompanyHostHealth(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, 'health');
}
export async function handleMatrixCompanyHostRooms(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, 'rooms');
}

export async function handleMatrixCompanyBoardExecutionHost(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, "board-execution");
}
export async function handleMatrixCompanyHostPeople(request: Request): Promise<Response> {
  return matrixCompanyHostRequest(request, "people");
}

function companyHostEvidence(credential: string) {
  const matrix = verifiedSynapse(sharedMasAuthority(authorityConfig()));
  let verifiedSenderUserId: string | null = null;
  const rpc: Rpc = async (name, args) => {
    if (name !== 'company_board_verified_room' && name !== 'company_board_verified_facts')
      throw new MatrixAuthorityError(403);
    const result = await domainRpc('company_host_facts', { p_credential: credential,
      p_kind: name === 'company_board_verified_room' ? 'room' : 'event',
      p_input: { companyId: args.p_company, channelId: args.p_channel, roomId: args.p_room ?? null,
        senderUserId: args.p_sender_user ?? null, cardId: args.p_card ?? null } });
    if (name === 'company_board_verified_facts'
      && typeof args.p_sender_user === 'string'
      && result && typeof result === 'object' && !Array.isArray(result)
      && (result as { senderUserId?: unknown }).senderUserId === args.p_sender_user) {
      verifiedSenderUserId = args.p_sender_user;
    }
    return result;
  };
  return { matrix, verify: companyBoardEvidenceVerifier({ rpc, synapse: matrix }), senderUserId: () => verifiedSenderUserId };
}

async function cachedBridgeEnrollments(slot: NonNullable<MasScopedHandlers["companyHost"]>) {
  const path = process.env.ATUM_HOST_BRIDGE_CONFIG;
  if (!path) {
    delete slot.bridgeConfig;
    return loadConnectionEnrollments(undefined);
  }
  // Deployment tools may preserve mtime and size when replacing a revoked
  // enrollment. Include file identity and change time, and reject a raced read.
  const versionOf = async () => {
    const info = await stat(path, { bigint: true });
    return [info.dev, info.ino, info.ctimeNs, info.mtimeNs, info.size].join("/");
  };
  try {
    const version = await versionOf();
    if (process.env.ATUM_HOST_BRIDGE_CONFIG !== path) throw new MatrixAuthorityError(503);
    if (slot.bridgeConfig?.path === path && slot.bridgeConfig.version === version) {
      return slot.bridgeConfig.enrollments;
    }
    const raw = await readFile(path, "utf8");
    if (await versionOf() !== version || process.env.ATUM_HOST_BRIDGE_CONFIG !== path)
      throw new MatrixAuthorityError(503);
    const enrollments = loadConnectionEnrollments(raw);
    slot.bridgeConfig = { path, version, enrollments };
    return enrollments;
  } catch (error) {
    delete slot.bridgeConfig;
    throw error;
  }
}

function cachedCompanyHostRoute(mode: CompanyHostMode): ReturnType<typeof companyHostRoute> {
  const slot = masHandlers.companyHost ??= { routes: {} };
  const existing = slot.routes[mode];
  if (existing) return existing;
  const route = companyHostRoute({
    rpc: domainRpc,
    boardExecutionEnabled: companyBoardExecutionEnabled,
    boardWaveAEnabled: companyBoardWaveAEnabled,
    companyS2RuntimeEnabled,
    enrollments: async s2 => s2
      ? runtimeConnectionEnrollments(domainRpc)
      : cachedBridgeEnrollments(masHandlers.companyHost ??= { routes: {} }),
    verifyEvidence(input, credential) {
      const activeRequest = companyHostRequestStore.getStore();
      if (!activeRequest) throw new MatrixAuthorityError(503);
      return companyHostEvidence(credential).verify(input.call.payload,
        { controller: input.binding.agent, credentialDigest: input.processCredentialId },
        companyHostEvidenceSource(activeRequest, input.source));
    },
    async verifySource(source, binding, credential, turnV2) {
      if ("channelId" in binding) return companyAgentChannelSource({ rpc: domainRpc,
        synapse: verifiedSynapse(sharedMasAuthority(authorityConfig())) }, source, binding, credential);
      const { matrix, verify, senderUserId } = companyHostEvidence(credential);
      const channel = verifiedChannelBinding(await matrix.roomState(source.room), source.room);
      if (channel?.companyId !== binding.companyId) throw new MatrixAuthorityError(403);
      const verified = await verify({ ...channel, eventId: source.event },
        { controller: binding.agent, credentialDigest: createHash("sha256").update(credential).digest("hex") }, source);
      if (verified.agentPrincipal !== binding.agent ||
        verified.authorityGeneration !== binding.authorityGeneration) throw new MatrixAuthorityError(403);
      const sender = senderUserId();
      const includeSender = mode === "people" || turnV2 === true;
      if (includeSender && !sender) throw new MatrixAuthorityError(403);
      return { room: source.room, event: source.event, channelId: channel.channelId,
        memberPrincipal: verified.memberPrincipal, admissionGeneration: verified.admissionGeneration,
        channelGeneration: verified.channelGeneration, threadRootEventId: verified.threadRootEventId,
        originServerTs: Date.parse(String(verified.at)),
        ...(includeSender ? { senderUserId: sender } : {}) };
    },
    async roomState(room) {
      return verifiedSynapse(sharedMasAuthority(authorityConfig())).roomState(room);
    },
    async roomEvent(room, event) {
      return verifiedSynapse(sharedMasAuthority(authorityConfig())).roomEvent(room, event);
    },
    async joinedMembers(room) {
      const matrix = verifiedSynapse(sharedMasAuthority(authorityConfig()));
      const snapshot = await matrix.roomState(room);
      if (!snapshot || typeof snapshot !== "object" || Array.isArray(snapshot)
        || !Array.isArray((snapshot as { state?: unknown }).state)) {
        throw new MatrixAuthorityError(503);
      }
      const joined = new Set<string>();
      for (const event of (snapshot as { state: unknown[] }).state) {
        if (!event || typeof event !== "object" || Array.isArray(event)) continue;
        const rec = event as Record<string, unknown>;
        if (rec.type === "m.room.tombstone") throw new MatrixAuthorityError(403);
        if (rec.type !== "m.room.member" || typeof rec.state_key !== "string") continue;
        const content = rec.content && typeof rec.content === "object" && !Array.isArray(rec.content)
          ? rec.content as Record<string, unknown>
          : null;
        if (content?.membership === "join") joined.add(rec.state_key);
        else joined.delete(rec.state_key);
      }
      return joined;
    },
    async refreshCheckpoint(input, credential) {
      const mas = sharedMasAuthority(authorityConfig());
      const scope = masHandlers;
      const homeserverUrl = process.env.ATUM_MATRIX_HOMESERVER_URL;
      const raw = await domainRpc("company_host_checkpoint", { p_credential: credential, p_request: input, p_record: null }) as {
        roomId: string; readerUserId: string; principal: string; issuer: string; masUser: string;
      };
      if (raw.principal !== input.binding.agent || !homeserverUrl || homeserverUrl !== process.env.ATUM_MATRIX_HOMESERVER_URL
        || sharedMasAuthority(authorityConfig()) !== mas || scope !== masHandlers) throw new MatrixAuthorityError(503);
      const current = scope.companyHost ??= { routes: {} };
      if (current.checkpointSessions?.origin !== homeserverUrl || current.checkpointSessions.mas !== mas) {
        current.checkpointSessions = {
          origin: homeserverUrl,
          mas,
          value: chatViewSessions({ mas, rpc: domainRpc, homeserverUrl }),
        };
      }
      const http = current.checkpointSessions.value
        .http({ principal: raw.principal, issuer: raw.issuer, masUser: raw.masUser });
      const checkpoint = await readProjectSourceCheckpoint({ http, roomId: raw.roomId, readerUserId: raw.readerUserId });
      await domainRpc("company_host_checkpoint", { p_credential: credential, p_request: input, p_record: { ...checkpoint, provenance: "matrix_sync" } });
    },
  }, mode);
  slot.routes[mode] = route;
  return route;
}

async function matrixCompanyHostRequest(
  request: Request,
  mode: CompanyHostMode,
): Promise<Response> {
  return masRequestScope(() => companyHostRequestStore.run(request, async () => {
    try {
      return await cachedCompanyHostRoute(mode)(request);
    } catch (error) { return hostBoundaryFailure(error); }
  }));
}

export function handleMatrixCloudController(request: Request, path: readonly string[]) {
  // One request scope, so a 503 line written after a controller turned the failure into a Response still names the MAS phase.
  return masRequestScope(() => cloudControllerRequest(request, path));
}
async function cloudControllerRequest(request: Request, path: readonly string[]) {
  const started = performance.now();
  try {
    if (path.length === 1 && path[0] === "company-private-cos" && !companyPrivateCosEnabled()) {
      return companyAIReply({ schemaVersion: 1, error: { code: "not_found" } }, 404);
    }
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    if (path[0] === "company-ai") {
      if (!companyAIEnabled()) throw unavailable("not_configured");
      masHandlers.companyAI ??= companyAIController(config, mas);
      return await lineFor503Response(await masHandlers.companyAI(request, path.slice(1)),
        controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
    }
    if (path[0] === "company-s2-adoption") {
      if (!companyS2RuntimeEnabled()) throw unavailable("not_configured");
      masHandlers.companyS2Adoption ??= companyS2AdoptionController(domainRpc, companyS2RuntimeEnabled, mas);
      return await lineFor503Response(await masHandlers.companyS2Adoption(request, path.slice(1)),
        controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
    }
    if (path[0] === "company-private-cos") {
      if (!companyPrivateCosEnabled()) throw unavailable("not_configured");
      if (path.length === 4 && path[1] === "executors" && UUID.test(path[2] ?? "") && path[3] === "bot-definition") {
        masHandlers.companyPrivateCosBotDef ??= companyBotDefinitionController(domainRpc, companyPrivateCosEnabled);
        return await lineFor503Response(
          await masHandlers.companyPrivateCosBotDef(request, path[2]!),
          controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
      }
      masHandlers.companyPrivateCos ??= companyPrivateCosController(domainRpc,
        companyPrivateCosEventReader({ rpc: domainRpc, synapse: verifiedSynapse(mas), report: consoleDiagnostics }),
        companyPrivateCosEnabled, { issuer: config.issuer,
          agentUser: (username, displayName) => mas.agentUser(username, displayName),
          session: (action, binding) => mas.session(action, binding),
          userStatus: binding => mas.userStatus(binding),
          ...(mas.userProfile ? {userProfile: mas.userProfile} : {}),
          userMatrixId: binding => mas.userMatrixId
            ? mas.userMatrixId(binding) : Promise.reject(unavailable("not_configured")),
        }, consoleDiagnostics);
      return await lineFor503Response(
        await masHandlers.companyPrivateCos(request, path.slice(1)),
        controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
    }
    if (path[0] === "company-board") {
      if (!companyBoardEnabled()) throw unavailable("not_configured");
      masHandlers.companyBoard ??= companyBoardControllerRoute(domainRpc,
        { verify: companyBoardEvidenceVerifier({ rpc: domainRpc, synapse: verifiedSynapse(mas) }) });
      return await lineFor503Response(await masHandlers.companyBoard(
        request, path.slice(1)), controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
    }
    // The company controllers catch their own errors and RETURN a 503, so the line is written here.
    // (matrixCloudController writes its own, for the same reason, so it is not wrapped.)
    if (path[0] === "company-channel-rooms") {
      masHandlers.companyChannelRooms ??= matrixCompanyChannelRoomController(
        config,mas,domainRpc,
        () => process.env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true" &&
          process.env.ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED === "true",
        companyConversationAuthorityEnabled,
      );
      return await lineFor503Response(await masHandlers.companyChannelRooms(request,path.slice(1)),
        controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
    }
    if (path[0] === "company-project-readers") {
      masHandlers.companyProjectReaders ??= matrixCompanyProjectReaderController(
        config,mas,domainRpc,{
        enabled: () => process.env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true" &&
          process.env.ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED === "true" &&
          process.env.ATUM_MATRIX_COMPANY_PROJECT_READER_ENABLED === "true",
        driveServerUrl: () => process.env.ATUM_DRIVE_SERVER_URL,
        briefEnabled: () => process.env.ATUM_MATRIX_COMPANY_PROJECT_BRIEF_ENABLED === "true",
        homeserverUrl: () => process.env.ATUM_MATRIX_HOMESERVER_URL,
        },
      );
      return await lineFor503Response(await masHandlers.companyProjectReaders(request,path.slice(1)),
        controllerRoute(path), started, consoleDiagnostics, requestMasFailure);
    }
    if (!masHandlers.cloudController || !envTupleMatches(DOMAIN_SIGNER_ENV_KEYS, masHandlers.cloudController.signerEnv)) {
      delete masHandlers.cloudController;
      const signerEnv = snapshotEnvTuple(DOMAIN_SIGNER_ENV_KEYS);
      const handle = matrixCloudController(config, mas, domainRpc,
        () => process.env.ATUM_MATRIX_CLOUD_ENABLED === "true",
        (principal, kind) => kind === "owner_reader" ? cloudReaderOpenFor(process.env, principal) : cloudOpenFor(process.env, principal), {},
        lazyMatrixPets, matrixAppWorkspace(createServiceRoleClient),
        matrixAgentAvatar(domainRpc, createServiceRoleClient), consoleDiagnostics,
        sharedGoogleAuthority(), chatsDomain(mas), managedBrainRuntime.recall,
        cloudGroupPlatform({ rpc: domainRpc, mas, homeserverUrl: () => process.env.ATUM_MATRIX_HOMESERVER_URL,
          report: consoleDiagnostics }), {
          archive: agentHomeArchive({ rpc: domainRpc, createClient: createServiceRoleClient,
            sealingRoot: () => process.env.ATUM_AGENT_HOME_SEALING_ROOT }),
          signer: createAgentHomePlatformSigner(process.env),
        }, sourceProjector(mas));
      masHandlers.cloudController = { signerEnv, handle };
    }
    return await masHandlers.cloudController.handle(request, path);
  } catch (error) { return controllerUnavailable(error, controllerRoute(path), started); }
}

export function handleMatrixCompanyRoomController(request: Request) {
  return masRequestScope(() => companyRoomControllerRequest(request));
}
async function companyRoomControllerRequest(request: Request) {
  const started = performance.now();
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    masHandlers.companyRooms ??= matrixCompanyRoomController(config, mas, domainRpc,
      () => process.env.ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED === "true" &&
        process.env.ATUM_MATRIX_COMPANY_ROOMS_ENABLED === "true");
    return await lineFor503Response(await masHandlers.companyRooms(request),
      "controller/company-rooms", started, consoleDiagnostics, requestMasFailure);
  } catch (error) { return controllerUnavailable(error, "controller/company-rooms", started); }
}

// S1 owner routes: device services and where an agent answers, open for every owner while the cloud is enabled.
function s1Domain(mas: MasAuthority) {
  const open = (owner: { principal: string }) => cloudOpenFor(process.env, owner.principal);
  const modelSyncOpen = (owner: { principal: string }) => open(owner) && envOn("ATUM_MATRIX_MODEL_CHOICE_SYNC_ENABLED");
  const google = sharedGoogleAuthority();
  const sources = sourceProjector(mas);
  return {
    deviceServices: matrixDeviceServices(domainRpc, { open, mas: () => mas,
      prepare: (owner, device) => nativeMacRuntime(domainRpc).prepare(owner, device),
      teardown: device => nativeMacRuntime(domainRpc).teardown(device),
      workCustody: () => providerCustody(process.env) }),
    audience: matrixAudience(domainRpc, mas),
    guests: matrixGuests(domainRpc, { open, introEnabled: () => envOn("ATUM_MATRIX_GUEST_INTRO_ENABLED"), mas: () => mas }),
    peerBots: matrixPeerBots(domainRpc, { open, enabled: () => envOn("ATUM_MATRIX_PEER_BOT_ENABLED"), mas: () => mas }),
    strangers: matrixStrangersOwner(domainRpc, {
      open,
      enabled: () => envOn("ATUM_MATRIX_STRANGER_BOT_ENABLED"),
      reachEnabled: () => envOn("ATUM_MATRIX_CONTACT_REACH_ENABLED"),
      promotionEnabled: () => envOn("ATUM_MATRIX_STRANGER_PROMOTION_ENABLED"),
      participants: strangerParticipantsNow,
      mas: () => mas,
    }),
    answering: matrixAnswering(domainRpc, { open }),
    serviceStatus: matrixAgentServiceStatus(domainRpc, { open }),
    dailyCapNotice: matrixDailyCapNotice(domainRpc, { open }),
    macJobs: matrixMacJobs(domainRpc),
    sweep: matrixAgentSweep(domainRpc, { inlinePublish: runAgentHomeSweepPublicationInline, sources }),
    sources: matrixAgentSources({ rpc: domainRpc, verifyAppRoom: appBotRoomVerifier(mas), registrations: agentSourceRegistrationsNow }),
    executionPolicy: matrixExecutionPolicy(domainRpc, { open }),
    home: matrixAgentHome(domainRpc, {
      publicationEnabled: () => envOn("ATUM_AGENT_HOME_PUBLICATION_ENABLED"),
      platformSigner: createAgentHomePlatformSigner(process.env),
      rateLimit: (owner, kind) => consumeAgentHomeAuthority(requireServiceClient(), owner.principal, kind),
      archive: agentHomeArchive({ rpc: domainRpc, createClient: createServiceRoleClient, sealingRoot: () => process.env.ATUM_AGENT_HOME_SEALING_ROOT }),
      inlinePublish: runAgentHomePublicationInline,
    }),
    browserImport: matrixBrowserImport(domainRpc),
    modelChoice: matrixManagedModel(domainRpc, { open: modelSyncOpen }),
    agentModelBootstrap: matrixAgentModelBootstrap(domainRpc, { open: modelSyncOpen }),
    google: google.owner,
    providerConnections: providerConnections(domainRpc),
    chatGptRelay: chatGptRelay(domainRpc),
  };
}

/** Public no-store Web OAuth callback. State is a random capability whose digest
 * is consumed by the private provider; no browser or MAS session participates.
 * A browser (`Accept: text/html`) gets a short page for the same result; programs get the JSON. */
export async function handleGoogleConnectionCallback(request: Request) {
  const { googleCallbackPage, wantsHtml } = await import("./google-connection-authority");
  const result = await sharedGoogleAuthority().callback(request);
  return wantsHtml(request) ? await googleCallbackPage(result) : result;
}

/** Public: GET /api/matrix/v1/cloud/controller-keys (no bearer; a device pins these keys). */
export async function handleMatrixControllerKeys(request: Request) {
  return matrixControllerKeys(domainRpc, () => cloudEnabled(process.env))(request);
}

// After a Matrix link confirm or withdrawal responds, deliver its lifecycle event
// with the same function the app-lifecycle cron uses. Readiness turns "ready" only
// once claim.redeemed is delivered; only then may the durable first-value worker
// ask the provider's existing bot session to publish in the canonical room. The
// cron stays the restart and retry backstop for both obligations.
const deliverAppLifecycleAfterResponse = appOnboardingDeliveryAfterResponse({
  after, createClient: createServiceRoleClient,
});

export function handleTeamSpaceWave2Bridge(request: Request) {
  return teamSpaceWave2Bridge(domainRpc, process.env)(request);
}

export async function handleDriveShares(request: Request, route: Parameters<ReturnType<typeof matrixDriveShares>>[1], grantId?: string) {
  const early = driveShareEarlyRefusal(request);
  if (early) return early;
  const storage = cachedDriveShareStorage();
  if (!storage) return forwardDisabled();
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    if (masHandlers.driveShares?.storage !== storage) {
      masHandlers.driveShares = { storage, handle: matrixDriveShares({
        storage, admission: nativeDomainAdmission(config), mas, rpc: domainRpc,
      }) };
    }
    return await masHandlers.driveShares.handle(request, route, grantId);
  } catch {
    return forwardDisabled();
  }
}

export async function handleMatrixDomain(request: Request, resource: MatrixResource) {
  const started = performance.now();
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    if (!masHandlers.domain || !envTupleMatches(DOMAIN_SIGNER_ENV_KEYS, masHandlers.domain.signerEnv)) {
      delete masHandlers.domain;
      const signerEnv = snapshotEnvTuple(DOMAIN_SIGNER_ENV_KEYS);
      const rpc = domainRpc;
      const hermes: ReturnType<typeof hermesSignup> = (owner, agent) => hermesSignup(rpc, mas)(owner, agent);
      let botUserPromise: Promise<AppBotsUserDomain> | undefined;
      const botUserDomain: AppBotsUserDomain = async (owner, req, res, transport) => {
        botUserPromise ??= import("./app-bots/user")
          .then(({ appBotsUser }) => appBotsUser(rpc, {
            enabled: () => process.env.ATUM_APP_BOTS_ENABLED === "true",
            appId: appIdentityLookup,
            publicOrigin: () => launchIssuerOrigin(process.env),
            verifyStartRoom: appBotRoomVerifier(mas),
          }))
          .catch((error) => { botUserPromise = undefined; throw error; });
        return (await botUserPromise)(owner, req, res, transport);
      };
      let companyWorkspacePromise: Promise<MatrixCompanyWorkspace> | undefined;
      const lazyCompanyWorkspace: MatrixCompanyWorkspace = async (owner, req, res) => {
        companyWorkspacePromise ??= Promise.all([
          import("./matrix-company-workspace"),
          import("./matrix-company-email-invitations"),
          import("./company-email-invitation-mail"),
        ])
          .then(([{ matrixCompanyWorkspace }, { companyEmailInvitations }, { inviteMailConfiguration }]) =>
            matrixCompanyWorkspace(
              rpc,
              () => envOn("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED"),
              () => envOn("ATUM_MATRIX_COMPANY_FUNDING_ENABLED"),
              { enabled: allEnvOn("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", "ATUM_MATRIX_COMPANY_DRIVE_FILES_ENABLED"),
                driveServerUrl: () => process.env.ATUM_DRIVE_SERVER_URL },
              { enabled: allEnvOn("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "ATUM_MATRIX_COMPANY_PROJECT_SOURCES_ENABLED") },
              { enabled: allEnvOn("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", "ATUM_MATRIX_COMPANY_PROJECT_READER_ENABLED") },
              { enabled: allEnvOn("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED", "ATUM_MATRIX_COMPANY_PROJECT_READER_ENABLED", "ATUM_MATRIX_COMPANY_PROJECT_BRIEF_ENABLED") },
              {
                adminEnabled: () => envOn("ATUM_MATRIX_COMPANY_TEAM_ADMIN_ENABLED"),
                channelAdmissionSupported: () => true,
                companyConversationsSupported: companyConversationAuthorityEnabled,
                channelAdmissionEnabled: allEnvOn("ATUM_MATRIX_COMPANY_CHANNEL_ADMISSION_ENABLED", "ATUM_MATRIX_COMPANY_PRIVATE_CHANNELS_READY"),
                companyConversationsEnabled: companyConversationAuthorityEnabled,
                roomControllerReady: () => envOn("ATUM_MATRIX_COMPANY_CHANNEL_ROOMS_ENABLED"),
                inviteLinkPepper: () => process.env.ATUM_MATRIX_COMPANY_INVITE_LINK_PEPPER,
                inviteLinkOrigin: () => publicSiteOrigin(process.env),
                emailInvitations: companyEmailInvitations({ rpc, mas, config: {
                  enabled: () => envOn("ATUM_MATRIX_COMPANY_EMAIL_INVITATIONS_ENABLED"),
                  verifiedFactsEnabled: () => false,
                  deliveryConfigured: () => inviteMailConfiguration(process.env) !== null && Boolean(process.env.ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY),
                  inviteLinkPepper: () => process.env.ATUM_MATRIX_COMPANY_INVITE_LINK_PEPPER,
                  encryptionKey: () => process.env.ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY,
                } }),
              },
              {
                enabled: allEnvOn("ATUM_MATRIX_COMPANY_WORKSPACE_ENABLED", "ATUM_MATRIX_COMPANY_FUNDING_ENABLED"),
                options: (actor) => ({
                  actorPrincipal: actor.principal, rpc,
                  checkoutOrigin: matrixProtonCheckoutConfig(process.env)?.checkoutOrigin ?? null,
                  topUpAdapter: matrixCompanyProtonCheckout(rpc),
                }),
              },
              { enabled: companyBoardEnabled, executionEnabled: companyBoardExecutionEnabled },
              { enabled: companyAIEnabled },
              { enabled: companyPrivateCosEnabled },
              mas,
            ))
          .catch((error) => { companyWorkspacePromise = undefined; throw error; });
        return (await companyWorkspacePromise)(owner, req, res);
      };
      // One lifecycle domain serves both the phone's /agents/lifecycle and the cloud placement of POST /agents.
      const lifecycle = matrixAgentLifecycle(rpc, mas, {
        open: owner => cloudOpenFor(process.env, owner.principal),
        pending: reason => consoleDiagnostics("atum_matrix_provision_pending", { kind: "agent", reason }),
      });
      const handle = matrixDomainHandler(
        config, mas, rpc,
        matrixAppLinks(rpc, (slug) => resolveAppRegistration(slug, requireServiceClient()), matrixAppLinkingEnabled,
          appIdentityLookup, deliverAppLifecycleAfterResponse),
        matrixAppWorkspace(createServiceRoleClient),
        {
          enabled: () => envOn("ATUM_MATRIX_APP_PROXIES_ENABLED"),
          turn: matrixAppTurn(rpc),
          knownAppId: appIdentityLookup,
          resolveVersion: async (slug) => {
            const registration = await resolveAppRegistration(slug, requireServiceClient());
            return registration.status === "ready" ? { appId: registration.appId, appVersionId: registration.appVersionId,
              displayName: registration.specialist.name } : null;
          },
        },
        matrixAgentDefinitions(rpc, createServiceRoleClient), undefined, matrixWallet(rpc), undefined, cloudDomain,
        matrixStore(rpc), matrixProtonCheckout(rpc),
        lazyCompanyWorkspace,
        matrixAliasDirectory(rpc, {
          contacts: matrixAliasContacts({ rpc, mas }),
          contactInvitations: contactEmailInvitations({ rpc, accountData: mas.synapseUserAccountData, config: {
            enabled: () => envOn("ATUM_MATRIX_COMPANY_EMAIL_INVITATIONS_ENABLED"),
            autoConnectEnabled: () => envOn("ATUM_MATRIX_CONTACT_AUTO_CONNECT_ENABLED"),
            inviteLinkPepper: () => process.env.ATUM_MATRIX_COMPANY_INVITE_LINK_PEPPER,
            encryptionKey: () => process.env.ATUM_MATRIX_COMPANY_EMAIL_INVITATION_KEY,
          } }),
          peopleSearch: matrixPeopleSearch({ mas, consume: owner => consumeUserSearch(requireServiceClient(), owner) }),
        }),
        lazyMatrixPetsWithChat,
        botUserDomain,
        s1Domain(mas),
        matrixOfficialAccounts(rpc, () => envOn("ATUM_MATRIX_OFFICIAL_ACCOUNTS_ENABLED")),
        lifecycle,
        cloudSignup(rpc, { hermes, continueAfterResponse: after, enabled: () => cloudEnabled(process.env),
          report: (state, fields) => consoleDiagnostics("atum_cloud_signup", { state, ...fields }) }),
        cloudAgentCreate(rpc, lifecycle, { hermes, enabled: () => cloudEnabled(process.env),
          report: (event, fields) => consoleDiagnostics("atum_cloud_agent_create", { event, ...fields }) }),
        chatsDomain(mas),
        managedBrainRuntime.recall,
        applePurchases(domainRpc),
        matrixAgentAttribution(rpc),
        matrixPublicAgentStart(rpc, {
          enabled: () => envOn("ATUM_MATRIX_STRANGER_BOT_ENABLED"),
          reachEnabled: () => envOn("ATUM_MATRIX_CONTACT_REACH_ENABLED"),
          participants: strangerParticipantsNow,
          mas: () => mas,
        }),
      );
      masHandlers.domain = { signerEnv, handle };
    }
    return await masHandlers.domain.handle(request, resource);
  } catch (error) {
    // Thrown before the handler could answer (configuration, building it): the handler's own
    // structural line never ran, so this one stands in for it.
    const reason = unavailableReasonOf(error);
    log503(resourceRoute(resource), reason, started, error);
    return new Response(JSON.stringify({ error: "matrix_503",
      ...(typeof resource === "object" && resource.kind === "apple-purchases" ? { details: { reason: "unavailable" } }
        : publishesUnavailableReason(resource) ? { details: { reason } } : {}) }),
    { status: 503, headers: { "Cache-Control": "no-store", "Content-Type": "application/json", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer" } });
  }
}

/** Separate public-client grant and exact Origin policy; no browser cookie session. */
export async function handleMatrixBrowserDomain(request: Request, resource: MatrixResource) {
  const started = performance.now();
  try {
    const config = authorityConfig();
    if (!config.browser) {
      log503(resourceRoute(resource), "not_configured", started);
      return matrixBrowserUnavailable();
    }
    if (request.method === "OPTIONS") return matrixBrowserPreflight(request, config.browser);
    const mas = sharedMasAuthority(config);
    masHandlers.browser ??= matrixDomainHandler(config, mas, domainRpc,
      undefined, undefined, undefined, matrixAgentDefinitions(domainRpc, createServiceRoleClient),
      undefined, matrixWallet(domainRpc), config.browser, cloudDomain);
    return await masHandlers.browser(request, resource);
  } catch (error) {
    log503(resourceRoute(resource), unavailableReasonOf(error), started, error);
    return matrixBrowserUnavailable();
  }
}

const accountDeletionEnabled = () => process.env.ATUM_ACCOUNT_DELETION_ENABLED === "true";

export async function handleAccountDeletion(request: Request) {
  const disabled = () => {
    const bearer = accountDeletionBearer(request);
    return typeof bearer === "string" ? deletionUnavailable() : bearer;
  };
  if (!accountDeletionEnabled()) return disabled();
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    if (!masHandlers.deletion) {
      const keys = masJwks(config.issuer);
      const token = config.accountDeletionSynapseAdminToken;
      if (!mas.fenceAccount || !token || token.length > 8192 || /\s|\0/u.test(token)) return disabled();
      masHandlers.deletion = accountDeletionHandler({
        config, mas, rpc: domainRpc, enabled: accountDeletionEnabled,
        verifyIdToken: (jws) => verifyMasIdToken(jws, keys),
        fenceMatrix: async (issuer, subject) => {
          invalidateMatrixDomainNamedIdentity(masHandlers.domain?.handle, issuer, subject);
          invalidateMatrixDomainNamedIdentity(masHandlers.browser, issuer, subject);
          await mas.fenceAccount!(issuer, subject);
        },
        // Drive's lease in services/drive-ingress/src/ingress.ts expires within four
        // seconds of its last authority query starting. This wait starts after SQL commits.
        drainDrive: () => new Promise<void>((resolve) => setTimeout(resolve, 5000)),
      });
    }
    return masHandlers.deletion(request);
  } catch {
    return disabled();
  }
}

export const handleAccountDeletionProgress = accountDeletionProgressHandler({
  rpc: domainRpc,
  enabled: accountDeletionEnabled,
  consume: async (requestId, source) => {
    const service = createServiceRoleClient();
    if (!service) throw unavailable("not_configured");
    return consumeAccountDeletionStatus(service, requestId, source);
  },
  source: (request) => inviteLandingSource(request.headers),
});

/** Public exact Apple V2 route; only verified signed payloads reach the service RPC. */
export function handleAppleNotifications(request: Request) { return appleNotifications(request, domainRpc); }
/** Scheduled/operator Apple reconciliation through the same service-only ledger RPCs. */
export function runAppleReconciliationJob(options: Omit<AppleReconciliationOptions, "rpc" | "serverEnvironment">) {
  return runAppleReconciliation({ ...options, rpc: domainRpc, serverEnvironment: appleEnvironment() });
}

let ownerTurnModulePromise: Promise<typeof import("./google/owner-turn")> | undefined;
const synapseBoundaryOf = (mas: MasAuthority) => async (room: string) => {
  if (!mas.synapseRoomPosition) throw new Error("owner_turn_required");
  const { streamPosition } = await (ownerTurnModulePromise ??= import("./google/owner-turn").catch((error) => {
    ownerTurnModulePromise = undefined;
    throw error;
  }));
  return streamPosition(await mas.synapseRoomPosition(room));
};

/** Personal runtime or human Matrix bearer, through the shared owner reader. */
export const handleOwnerChatsMcp = (request: Request): Promise<Response> =>
  runCachedMasRoute("ownerChatsMcp", {
    gate: () => process.env.ATUM_OWNER_CHATS_MCP_ENABLED !== "false",
    onError: () => ownerChatsMcpFailure(503),
    build: (config, mas) => ownerChatsMcp({ issuer: config.issuer, mas, chats: chatsDomain(mas), rpc: domainRpc }),
  }, request);

/** Native Google MCP keeps OAuth custody at Shell and uses the shared MAS/Synapse readers. */
export const handleGoogleMcp = (request: Request): Promise<Response> =>
  runCachedMasRoute("googleMcp", {
    gate: () => envOn("ATUM_GOOGLE_MCP_ENABLED"),
    onError: () => ownerChatsMcpFailure(503),
    build: async (config, mas) => {
      const [{ googleMcp }, google] = await Promise.all([
        import("./google-mcp"),
        Promise.resolve(sharedGoogleAuthority()),
      ]);
      return googleMcp({
        issuer: config.issuer, mas, rpc: domainRpc,
        token: (owner, agent) => google.mcpToken(owner, agent),
        check: (owner, agent, revision) => google.mcpCheck(owner, agent, revision),
        ownerToken: google.mcpOwnerToken, ownerCheck: google.mcpOwnerCheck,
        boundary: synapseBoundaryOf(mas),
      });
    },
  }, request);

/** Direct human-owner learning MCP over Shell -> G14 mTLS. */
export async function handleAgentLearningMcp(request: Request): Promise<Response> {
  if (!envOn("ATUM_AGENT_LEARNING_MCP_ENABLED")) return ownerChatsMcpFailure(503);
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    const services = connectionServices();
    const { resolvePrimaryAgentLearning, agentLearning } = services;
    if (!resolvePrimaryAgentLearning || !agentLearning) return ownerChatsMcpFailure(503);
    if (masHandlers.agentLearningMcp?.services !== services
      || masHandlers.agentLearningMcp.resolve !== resolvePrimaryAgentLearning
      || masHandlers.agentLearningMcp.call !== agentLearning) {
      masHandlers.agentLearningMcp = {
        services, resolve: resolvePrimaryAgentLearning, call: agentLearning,
        handle: agentLearningMcp({ issuer: config.issuer, mas, rpc: domainRpc, resolvePrimaryAgentLearning, agentLearning }),
      };
    }
    return await masHandlers.agentLearningMcp.handle(request);
  } catch { return ownerChatsMcpFailure(503); }
}

/** Owner session or MAS human bearer, using the same identity boundary as carry. */
export async function handleGoogleProposals(request: Request, proposalId?: string, action?: string): Promise<Response> {
  try {
    const mas = sharedMasAuthority(authorityConfig());
    const current = masHandlers;
    const services = connectionServices();
    if (current.googleProposals?.services !== services) {
      const { googleProposalRoute } = await import("./google-proposals");
      const google = sharedGoogleAuthority();
      current.googleProposals = {
        services,
        handle: googleProposalRoute({
          services, rpc: domainRpc, ownerToken: google.mcpOwnerToken, ownerCheck: google.mcpOwnerCheck,
          boundary: synapseBoundaryOf(mas),
        }),
      };
    }
    return await current.googleProposals.handle(request, proposalId, action);
  } catch (error) { return hostBoundaryFailure(error); }
}

export const handleAudienceMcp = (request: Request): Promise<Response> =>
  runCachedMasRoute("audienceMcp", {
    gate: () => envOn("ATUM_AUDIENCE_SCOPES_ENABLED"),
    onError: () => ownerChatsMcpFailure(503),
    build: (config, mas) => audienceMcp({ issuer: config.issuer, mas, rpc: domainRpc }),
  }, request);

export const handleCompanyBotFleet = (...args: Parameters<ReturnType<typeof companyBotFleet>>): Promise<Response> =>
  runCachedMasRoute("companyBotFleet", {
    gate: () => envOn("ATUM_TEAM_SPACE_BOT_FLEET_ENABLED"),
    onDisabled: () => fleetFailure(404),
    onError: () => fleetFailure(503),
    build: (config, mas) => companyBotFleet(config, mas, domainRpc),
  }, ...args);

export const handleCompanyBoardWaveA = (request: Request, companyId: string): Promise<Response> =>
  runCachedMasRoute("companyBoardWaveA", {
    gate: companyBoardWaveAEnabled,
    onDisabled: () => fleetFailure(404),
    onError: () => fleetFailure(503),
    build: (config, mas) => companyBoardWaveA(config, mas, domainRpc, companyBoardWaveAEnabled, companyBoardExecutionEnabled),
  }, request, companyId);

export const handleMatrixContacts = (...args: Parameters<ReturnType<typeof matrixContacts>>): Promise<Response> =>
  runCachedMasRoute("matrixContacts", {
    gate: () => envOn("ATUM_MATRIX_CONTACTS_ENABLED"),
    onDisabled: () => contactsErrorResponse(404, "not_found"),
    onError: () => contactsErrorResponse(503, "unavailable"),
    build: (config, mas) => matrixContacts(config, mas, domainRpc, () => true),
  }, ...args);

export const handleCompanyPeopleRoles = (...args: Parameters<ReturnType<typeof companyPeopleRoles>>): Promise<Response> =>
  runCachedMasRoute("companyPeopleRoles", {
    gate: () => envOn("ATUM_MATRIX_COMPANY_PEOPLE_ROLES_ENABLED"),
    onDisabled: () => companyPeopleRolesErrorResponse(404, "not_found"),
    onError: () => companyPeopleRolesErrorResponse(503, "unavailable"),
    build: (config, mas) => companyPeopleRoles(config, mas, domainRpc, () => true),
  }, ...args);

export const handleMatrixWorkPhone = (request: Request, action: WorkPhoneRouteAction): Promise<Response> =>
  runCachedMasRoute("matrixWorkPhone", {
    onError: () => workPhoneErrorResponse("unavailable"),
    build: (config, mas) => matrixWorkPhone(config, mas, domainRpc),
  }, request, action);

export const handleMatrixWorkMobileSync = (request: Request, action: WorkMobileSyncRouteAction): Promise<Response> =>
  runCachedMasRoute("matrixWorkMobileSync", {
    gate: () => envOn("ATUM_WORK_PHONE_ENABLED"),
    onDisabled: () => workMobileSyncErrorResponse("capability_off"),
    onError: () => workMobileSyncErrorResponse("unavailable"),
    build: (config, mas) => matrixWorkMobileSync(config, mas, domainRpc),
  }, request, action);

export async function handleMatrixCompanyWork(request: Request, action: CompanyWorkRouteAction): Promise<Response> {
  try {
    const config = authorityConfig();
    const mas = sharedMasAuthority(config);
    const current = masHandlers;
    if (!current.matrixCompanyWork) {
      const { matrixCompanyWork } = await import("./company-work");
      current.matrixCompanyWork = matrixCompanyWork(config, mas, domainRpc);
    }
    return await current.matrixCompanyWork(request, action);
  } catch { return companyWorkErrorResponse("unavailable"); }
}

/** REQ-AGENT-INCOGNITO-01 Wave P2a: Owner chat-memory route (`atum.chat-memory/1`), safe default OFF. */
export const handleMatrixChatMemory = (request: Request): Promise<Response> =>
  runCachedMasRoute("matrixChatMemory", {
    gate: () => envOn("ATUM_CHAT_MEMORY_ENABLED"),
    onError: () => chatMemoryErrorResponse("unavailable"),
    build: (config, mas) => matrixChatMemory({
      config, mas, rpc: domainRpc, enabled: () => true,
      homeserverUrl: () => process.env.ATUM_MATRIX_HOMESERVER_URL,
      report: consoleDiagnostics,
    }),
  }, request);

/** REQ-AGENT-INCOGNITO-01 Wave P2d: Host-to-Shell chat-memory bridge (`/api/matrix/v1/cloud/host/chat-memory/*`). */
export const handleHostChatMemory = (request: Request, action: readonly string[]): Promise<Response> =>
  runMasServiceHost("hostChatMemory", (config, mas, authenticateSupervisor) =>
    hostChatMemory({ issuer: config.issuer, rpc: domainRpc, mas, authenticateSupervisor }), request, action);
