import { SourceAuthorityInput, checkedAuthority } from "./source-authority-transport.ts";
import { AgentSourceGateWriteV2Schema, AgentSourceGateWriteV2ResultSchema, AgentSourceGateReadV2Schema } from "./agent-source-gates-v2.ts";
import { createHash } from "node:crypto";
import { z } from "zod";
import {
  AGENT_SOURCES_PROFILE,
  AgentSourceGateMapSchema,
  AgentSourceGateSnapshotSchema,
  AgentSourceGateWriteResultSchema,
  AgentSourceGateWriteSchema,
  AgentSourceAccessSnapshotSchema,
  AgentSourceAdmissionSnapshotSchema,
  AgentSourceAvailabilitySchema,
  AgentSourceDescriptorSchema,
  canonicalJson,
  type AgentSourceAccessSnapshot,
  type AgentSourceAdmissionSnapshot,
  type AgentSourceDescriptor,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudBody, cloudReply, cloudFailure } from "./matrix-cloud-domain.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const safeInteger = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveSafeInteger = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const reference = z.string().min(1).max(256).regex(/^[A-Za-z0-9][A-Za-z0-9._:/-]*$/u);
const ActiveAgentRouteRowSchema = z.object({
  id: z.string().regex(UUID),
  principal: z.string().regex(UUID),
  status: z.literal("active"),
}).passthrough();
const ActiveAgentRouteRowsSchema = z.array(ActiveAgentRouteRowSchema);

const authorityBase = {
  availability: AgentSourceAvailabilitySchema,
  connectionRef: reference,
  scopeRef: reference,
  authorityRevision: safeInteger,
};
const AgentSourceAuthoritySchema = z.discriminatedUnion("resolver", [
  z.object({ resolver: z.literal("google_owner"), ...authorityBase }).strict(),
  z.object({ resolver: z.literal("matrix_owner"), ...authorityBase }).strict(),
  z.object({ resolver: z.literal("conversation"), ...authorityBase }).strict(),
  z.object({ resolver: z.literal("agent_home"), ...authorityBase }).strict(),
  z.object({
    resolver: z.literal("mac_home"),
    ...authorityBase,
    deviceServiceId: z.string().regex(UUID).nullable(),
  }).strict(),
  z.object({
    resolver: z.literal("matrix_owner_room"),
    ...authorityBase,
    integrationRef: z.string().min(1).max(64).regex(/^[a-z][a-z0-9_-]{0,63}$/u),
    appId: z.string().regex(UUID),
    roomId: z.string().min(4).max(1_024).startsWith("!"),
    botUserId: z.string().min(4).max(255).startsWith("@"),
  }).strict(),
]);
const AgentSourceAuthoritySnapshotSchema = z.object({
  profile: z.literal("atum.agent-source-authorities/1"),
  ownerPrincipal: z.string().regex(UUID),
  agentPrincipal: z.string().regex(UUID),
  gateRevision: safeInteger,
  gates: AgentSourceGateMapSchema,
  authorities: z.array(AgentSourceAuthoritySchema).max(64),
}).strict();
type AgentSourceAuthority = z.infer<typeof AgentSourceAuthoritySchema>;

interface SourceTemplate extends Omit<AgentSourceDescriptor, "connectionRef" | "scopeRef"> {
  resolver: "google_owner" | "matrix_owner" | "conversation" | "agent_home" | "mac_home";
  host: "any" | "native_home";
}

const BUILTIN_SOURCE_TEMPLATES: readonly SourceTemplate[] = Object.freeze([
  {
    id: "atum_chats", kind: "matrix.chats", resolver: "matrix_owner", host: "any", optOutGate: "team_spaces", revision: 1,
    readCapabilities: [{ operationRef: "matrix.list_chats", backgroundSafe: true }],
    scan: { operationRef: "matrix.list_chats", cursorSemantics: "opaque-v1" },
    provenanceTags: ["matrix-derived"], policyTags: ["owner-only"],
  },
  {
    id: "conversation", kind: "matrix.conversation", resolver: "conversation", host: "any", optOutGate: null, revision: 1,
    readCapabilities: [{ operationRef: "matrix.read_conversation", backgroundSafe: true }],
    scan: { operationRef: "matrix.read_conversation", cursorSemantics: "opaque-v1" },
    provenanceTags: ["matrix-derived"], policyTags: ["owner-only"],
  },
  {
    id: "google_calendar", kind: "google.calendar", resolver: "google_owner", host: "any", optOutGate: "google", revision: 1,
    readCapabilities: [{ operationRef: "google.agenda", backgroundSafe: true }],
    scan: { operationRef: "google.agenda", cursorSemantics: "opaque-v1" },
    provenanceTags: ["google-derived"], policyTags: ["google-limited-use-v1", "owner-only"],
  },
  {
    id: "google_drive", kind: "google.drive", resolver: "google_owner", host: "any", optOutGate: "google", revision: 1,
    readCapabilities: [{ operationRef: "google.search_drive", backgroundSafe: true }],
    scan: { operationRef: "google.search_drive", cursorSemantics: "opaque-v1" },
    provenanceTags: ["google-derived"], policyTags: ["google-limited-use-v1", "owner-only"],
  },
  {
    id: "google_mail", kind: "google.mail", resolver: "google_owner", host: "any", optOutGate: "google", revision: 1,
    readCapabilities: [{ operationRef: "google.search_mail", backgroundSafe: true }],
    scan: { operationRef: "google.search_mail", cursorSemantics: "opaque-v1" },
    provenanceTags: ["google-derived"], policyTags: ["google-limited-use-v1", "owner-only"],
  },
  {
    id: "mac_browser_history", kind: "mac.browser-history", resolver: "mac_home", host: "native_home",
    optOutGate: "browser", revision: 1,
    readCapabilities: [{ operationRef: "mac.list_browser_history", backgroundSafe: true }],
    scan: { operationRef: "mac.list_browser_history", cursorSemantics: "opaque-v1" },
    provenanceTags: ["device-derived"], policyTags: ["owner-only"],
  },
  {
    id: "mac_files", kind: "mac.files", resolver: "mac_home", host: "native_home",
    optOutGate: "folders", revision: 1,
    readCapabilities: [{ operationRef: "mac.list_recent_files", backgroundSafe: true }],
    scan: { operationRef: "mac.list_recent_files", cursorSemantics: "opaque-v1" },
    provenanceTags: ["device-derived"], policyTags: ["owner-only"],
  },
  {
    id: "mac_location", kind: "mac.location", resolver: "mac_home", host: "native_home",
    optOutGate: "location", revision: 1,
    readCapabilities: [{ operationRef: "mac.read_city_location", backgroundSafe: true }],
    scan: { operationRef: "mac.read_city_location", cursorSemantics: "opaque-v1" },
    provenanceTags: ["device-derived"], policyTags: ["owner-only"],
  },
  {
    id: "mac_messages", kind: "mac.message-metadata", resolver: "mac_home", host: "native_home",
    optOutGate: "messages", revision: 1,
    readCapabilities: [{ operationRef: "mac.list_message_conversations", backgroundSafe: true }],
    scan: { operationRef: "mac.list_message_conversations", cursorSemantics: "opaque-v1" },
    provenanceTags: ["device-derived"], policyTags: ["owner-only"],
  },
  {
    id: "memory", kind: "agent.memory", resolver: "agent_home", host: "any", optOutGate: null, revision: 1,
    readCapabilities: [{ operationRef: "agent.read_memory", backgroundSafe: true }],
    scan: { operationRef: "agent.read_memory", cursorSemantics: "opaque-v1" },
    provenanceTags: ["agent-derived"], policyTags: ["owner-only"],
  },
] satisfies SourceTemplate[]);

export interface AgentSourceProjection {
  access: AgentSourceAccessSnapshot;
  admission: AgentSourceAdmissionSnapshot;
  gateRevision: number;
}

export interface AgentSourceProjectionHost {
  kind: "owner" | "cloud" | "native";
  deviceServiceId?: string;
  gateEnabled?(gate: string): boolean;
}

export interface AgentSourceProjectionDeps {
  rpc: Rpc;
  verifyAppRoom(owner: DomainIdentity, roomId: string, botUserId: string): Promise<boolean>;
  /**
   * Apps and their private agent-source templates. Awaited (plan 2.6, B6): the Shell reads
   * `atum.app_agent_sources_read()` in `shadow`/`enforce` with bundled fallback, and stays bundled in `off`.
   */
  registrations(): AgentSourceRegistration[] | Promise<AgentSourceRegistration[]>;
  now?: () => number;
}

export interface AgentSourceRegistration {
  appId: string;
  specialist: { id: string };
  agentSources?: Array<{
    id: string;
    kind: string;
    optOutGate: "team_spaces";
    revision: number;
    readCapabilities: Array<{ operationRef: string; backgroundSafe: boolean }>;
    scan: { operationRef: string; cursorSemantics: "opaque-v1" };
    provenanceTags: string[];
    policyTags: string[];
  }> | undefined;
}

function digest(value: unknown): string {
  return createHash("sha256").update(canonicalJson(value), "utf8").digest("hex");
}

function snapshotRevision(snapshotDigest: string): number {
  return Number.parseInt(snapshotDigest.slice(0, 13), 16) + 1;
}

function boundAuthorityRevision(authorityRevision: number, gateRevision: number, gated: boolean): number {
  if (!gated) return authorityRevision;
  const maximum = BigInt(Number.MAX_SAFE_INTEGER - 1);
  return Number((BigInt(authorityRevision) * 1_000_003n + BigInt(gateRevision)) % maximum) + 1;
}

function eligibility(descriptor: AgentSourceDescriptor, availability: z.infer<typeof AgentSourceAvailabilitySchema>) {
  if (descriptor.scan === null) return "no_scan_recipe" as const;
  const capability = descriptor.readCapabilities.find(item => item.operationRef === descriptor.scan?.operationRef);
  if (!capability) return "operation_unresolved" as const;
  if (!capability.backgroundSafe) return "operation_not_background_safe" as const;
  return availability === "available" ? "eligible" as const : "operation_unresolved" as const;
}

function descriptorFromTemplate(template: SourceTemplate, authority: AgentSourceAuthority): AgentSourceDescriptor {
  return AgentSourceDescriptorSchema.parse({
    id: template.id,
    kind: template.kind,
    connectionRef: authority.connectionRef,
    optOutGate: template.optOutGate,
    revision: template.revision,
    scopeRef: authority.scopeRef,
    readCapabilities: template.readCapabilities,
    scan: template.scan,
    provenanceTags: template.provenanceTags,
    policyTags: template.policyTags,
  });
}

function appDescriptors(registration: AgentSourceRegistration, authority: Extract<AgentSourceAuthority,
  { resolver: "matrix_owner_room" }>): AgentSourceDescriptor[] {
  if (registration.appId !== authority.appId) return [];
  return (registration.agentSources ?? []).map(template => AgentSourceDescriptorSchema.parse({
    id: `app:${registration.appId}:${template.id}`,
    kind: template.kind,
    connectionRef: authority.connectionRef,
    optOutGate: template.optOutGate,
    revision: template.revision,
    scopeRef: authority.scopeRef,
    readCapabilities: template.readCapabilities,
    scan: template.scan,
    provenanceTags: template.provenanceTags,
    policyTags: template.policyTags,
  }));
}

/**
 * Compose approved descriptor data with current private authority. The SQL row
 * names resolvers, never source IDs; adding another source on a supported
 * resolver is registration data only.
 */
export async function listAgentSources(deps: AgentSourceProjectionDeps, owner: DomainIdentity,
  agentPrincipal: string, host: AgentSourceProjectionHost = { kind: "owner" }): Promise<AgentSourceProjection> {
  if (!UUID.test(agentPrincipal)) throw new CloudAuthorityError(400, "invalid");
  const raw = AgentSourceAuthoritySnapshotSchema.safeParse(await deps.rpc("agent_source_authority_snapshot", {
    p_owner: owner.principal,
    p_agent: agentPrincipal,
  }));
  if (!raw.success || raw.data.ownerPrincipal !== owner.principal || raw.data.agentPrincipal !== agentPrincipal) {
    throw new CloudAuthorityError(503, "store_unavailable");
  }

  const authorities = new Map(raw.data.authorities.filter(item => item.resolver !== "matrix_owner_room")
    .map(item => [item.resolver, item]));
  const entries: Array<{
    descriptor: AgentSourceDescriptor;
    availability: z.infer<typeof AgentSourceAvailabilitySchema>;
    backgroundEligibility: ReturnType<typeof eligibility>;
    binding: { connectionRef: string; scopeRef: string; descriptorRevision: number; authorityRevision: number } | null;
  }> = [];
  const append = (descriptor: AgentSourceDescriptor, authority: AgentSourceAuthority,
    availability = authority.availability, backgroundEligibility = eligibility(descriptor, availability)) => {
    const authorityRevision = boundAuthorityRevision(authority.authorityRevision, raw.data.gateRevision,
      descriptor.optOutGate !== null);
    const binding = availability === "available" && authorityRevision > 0
      ? { connectionRef: descriptor.connectionRef, scopeRef: descriptor.scopeRef,
          descriptorRevision: descriptor.revision, authorityRevision }
      : null;
    entries.push({ descriptor, availability, backgroundEligibility, binding });
  };

  for (const template of BUILTIN_SOURCE_TEMPLATES) {
    const authority = authorities.get(template.resolver);
    if (!authority) throw new CloudAuthorityError(503, "store_unavailable");
    const descriptor = descriptorFromTemplate(template, authority);
    const gateOpen = descriptor.optOutGate === null || raw.data.gates[descriptor.optOutGate as keyof typeof raw.data.gates]
      && (host.gateEnabled?.(descriptor.optOutGate) ?? true);
    const availability = gateOpen ? authority.availability : "not_authorized";
    if (template.host === "any") {
      append(descriptor, authority, availability);
      continue;
    }
    if (authority.resolver !== "mac_home") throw new CloudAuthorityError(503, "response_invalid");
    const reachable = host.kind === "owner" || host.kind === "native"
      && authority.deviceServiceId !== null && authority.deviceServiceId === host.deviceServiceId;
    append(descriptor, authority, availability,
      availability === "available" && reachable ? eligibility(descriptor, availability) : "operation_unresolved");
  }

  let registrations: Map<string, AgentSourceRegistration>;
  try {
    registrations = new Map((await deps.registrations()).map(registration => [registration.specialist.id, registration]));
  } catch {
    throw new CloudAuthorityError(503, "store_unavailable");
  }
  const roomAuthorities = raw.data.authorities
    .filter((authority): authority is Extract<AgentSourceAuthority, { resolver: "matrix_owner_room" }> =>
      authority.resolver === "matrix_owner_room" && registrations.has(authority.integrationRef));
  const roomVerifications = new Array<PromiseSettledResult<boolean>>(roomAuthorities.length);
  let nextRoom = 0;
  const roomConcurrency = Math.min(8, roomAuthorities.length);
  await Promise.all(Array.from({ length: roomConcurrency }, async () => {
    while (nextRoom < roomAuthorities.length) {
      const index = nextRoom++;
      const authority = roomAuthorities[index]!;
      if (authority.availability !== "available") {
        roomVerifications[index] = { status: "fulfilled", value: false };
        continue;
      }
      try {
        roomVerifications[index] = {
          status: "fulfilled",
          value: await deps.verifyAppRoom(owner, authority.roomId, authority.botUserId),
        };
      } catch (reason) {
        roomVerifications[index] = { status: "rejected", reason };
      }
    }
  }));
  for (let index = 0; index < roomAuthorities.length; index += 1) {
    const authority = roomAuthorities[index]!;
    const outcome = roomVerifications[index]!;
    if (outcome.status === "rejected") throw outcome.reason;
    const registration = registrations.get(authority.integrationRef)!;
    const availability = authority.availability === "available"
      ? (outcome.value ? "available" : "not_authorized")
      : authority.availability;
    for (const descriptor of appDescriptors(registration, authority)) {
      const gateOpen = descriptor.optOutGate === null
        || raw.data.gates[descriptor.optOutGate as keyof typeof raw.data.gates]
          && (host.gateEnabled?.(descriptor.optOutGate) ?? true);
      append(descriptor, authority, gateOpen ? availability : "not_authorized");
    }
  }

  entries.sort((left, right) => left.descriptor.id.localeCompare(right.descriptor.id));
  if (new Set(entries.map(entry => entry.descriptor.id)).size !== entries.length) {
    throw new CloudAuthorityError(503, "response_invalid");
  }
  const admitted = entries.filter(entry => entry.backgroundEligibility === "eligible" && entry.binding !== null)
    .map(entry => ({ descriptor: entry.descriptor, binding: entry.binding! }));
  const admissionDigest = digest({ profile: AGENT_SOURCES_PROFILE, sources: admitted });
  const admission = AgentSourceAdmissionSnapshotSchema.parse({
    profile: AGENT_SOURCES_PROFILE,
    snapshotRevision: snapshotRevision(admissionDigest),
    snapshotDigest: admissionDigest,
    sources: admitted,
  });
  const generatedAt = (deps.now ?? Date.now)();
  const accessDigest = digest({ profile: AGENT_SOURCES_PROFILE, sources: entries });
  const access = AgentSourceAccessSnapshotSchema.parse({
    profile: AGENT_SOURCES_PROFILE,
    snapshotRevision: snapshotRevision(accessDigest),
    snapshotDigest: accessDigest,
    generatedAt,
    sources: entries,
  });
  return { access, admission, gateRevision: raw.data.gateRevision };
}

export type MatrixAgentSourcesResource = { kind: "agent"; id: string; action: "sources" | "source-gates" | "source-authority" };

/**
 * The native `/agents/{assistantId}` contract names an assistant registry ID,
 * while source authority is keyed by the distinct agent principal. Resolve the
 * active owner-scoped row exactly once at this seam; never treat a principal as
 * an alternate route identifier.
 */
async function sourceGateAgentPrincipal(deps: AgentSourceProjectionDeps, owner: DomainIdentity,
  assistantId: string): Promise<string> {
  if (!UUID.test(assistantId)) throw new CloudAuthorityError(400, "invalid");
  const parsed = ActiveAgentRouteRowsSchema.safeParse(await deps.rpc("matrix_agents_projection", {
    p_owner: owner.principal,
  }));
  if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
  const matches = parsed.data.filter(row => row.id === assistantId);
  if (matches.length === 0) throw new CloudAuthorityError(403);
  if (matches.length !== 1) throw new CloudAuthorityError(503, "store_unavailable");
  return matches[0]!.principal;
}

export function matrixAgentSources(deps: AgentSourceProjectionDeps) {
  return async (owner: DomainIdentity, request: Request, resource: MatrixAgentSourcesResource, deviceId?: string): Promise<Response> => {
    if (new URL(request.url).search) {
      throw new CloudAuthorityError(400, "invalid");
    }
    if (resource.action === "source-authority") {
      try {
        if (request.method !== "POST" || deviceId === undefined || !UUID.test(resource.id))
          throw new CloudAuthorityError(deviceId === undefined ? 401 : 400, "invalid");
        const input = SourceAuthorityInput.safeParse(await cloudBody(request, 4096));
        if (!input.success) throw new CloudAuthorityError(400, "invalid");
        // This route names an agent principal; SQL checks ownership against the authenticated account.
        const value = await deps.rpc("agent_source_gate_authority_read", { p_owner: owner.principal,
          p_agent: resource.id, p_gate: input.data.gate, p_expected_revision: input.data.expectedRevision });
        return cloudReply(checkedAuthority(value, owner.principal, resource.id, input.data.gate, input.data.expectedRevision));
      } catch (error) {
        if (error instanceof CloudAuthorityError) return cloudFailure(error);
        throw error;
      }
    }
    if (resource.action === "source-gates") {
      if (request.method === "GET") {
        if (request.body !== null) throw new CloudAuthorityError(400, "invalid");
        const agentPrincipal = await sourceGateAgentPrincipal(deps, owner, resource.id);
        const profile = request.headers.get("Atum-Source-Gates-Profile");
        if (profile !== null && profile !== "2") throw new CloudAuthorityError(400, "invalid");
        const parsed = (profile === "2" ? AgentSourceGateReadV2Schema : AgentSourceGateSnapshotSchema)
          .safeParse(await deps.rpc(profile === "2" ? "agent_source_gates_read_v2" : "agent_source_gates_read", {
          p_owner: owner.principal,
          p_agent: agentPrincipal,
        }));
        if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
        return cloudReply(parsed.data);
      }
      if (request.method !== "PUT") throw new CloudAuthorityError(400, "invalid");
      const input = z.union([AgentSourceGateWriteSchema, AgentSourceGateWriteV2Schema]).safeParse(await cloudBody(request, 4_096));
      if (!input.success) throw new CloudAuthorityError(400, "invalid");
      const agentPrincipal = await sourceGateAgentPrincipal(deps, owner, resource.id);
      const parsed = (input.data.profile === "atum.agent-source-gates/2"
        ? AgentSourceGateWriteV2ResultSchema : AgentSourceGateWriteResultSchema).safeParse(await deps.rpc(deviceId === undefined ? "agent_source_gates_write" : "agent_source_gates_write_device", {
        p_owner: owner.principal,
        p_agent: agentPrincipal,
        p_input: input.data,
        ...(deviceId === undefined ? {} : { p_device: deviceId }),
      }));
      if (!parsed.success) throw new CloudAuthorityError(503, "store_unavailable");
      return cloudReply(parsed.data, "error" in parsed.data ? 409 : 200);
    }
    if (request.method !== "GET" || request.body !== null) throw new CloudAuthorityError(400, "invalid");
    const agentPrincipal = await sourceGateAgentPrincipal(deps, owner, resource.id);
    return cloudReply((await listAgentSources(deps, owner, agentPrincipal, { kind: "owner" })).access);
  };
}

export const AgentSourceAdmissionInputSchema = AgentSourceAdmissionSnapshotSchema;
export const AgentSourceAuthorityRevisionSchema = positiveSafeInteger;
