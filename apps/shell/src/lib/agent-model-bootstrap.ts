import { createHash } from "node:crypto";
import {
  AGENT_MODEL_BOOTSTRAP_AGENTS_MAX,
  AgentModelBootstrapSchema,
  type AgentModelBootstrap,
} from "@atum/protocol";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { cloudFailure, cloudReply, cloudResponseHeaders } from "./matrix-cloud-domain.ts";
import { presentManagedOffers } from "./managed-model-display.ts";
import type { DomainIdentity, Rpc } from "./matrix-authority.ts";

export type MatrixAgentModelBootstrapResource = "agent-model-bootstrap";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu;
const NON_NEGATIVE_INT = /^(?:0|[1-9][0-9]{0,15})$/u;
const ALLOWED_PARAMS = new Set(["principals", "includeAccount", "sinceRevision"]);

interface BootstrapQuery {
  principals: string[] | null;
  includeAccount: boolean;
  sinceRevision: number | null;
}

function parseBootstrapQuery(url: URL): BootstrapQuery {
  const seen = new Set<string>();
  for (const key of url.searchParams.keys()) {
    if (!ALLOWED_PARAMS.has(key) || seen.has(key)) {
      throw new CloudAuthorityError(400, "invalid");
    }
    seen.add(key);
  }

  let principals: string[] | null = null;
  if (seen.has("principals")) {
    const raw = url.searchParams.get("principals") ?? "";
    if (!raw) throw new CloudAuthorityError(400, "invalid");
    const items = raw.split(",").map((part) => part.trim().toLowerCase());
    if (
      items.length === 0
      || items.length > AGENT_MODEL_BOOTSTRAP_AGENTS_MAX
      || items.some((id) => !UUID.test(id))
      || new Set(items).size !== items.length
    ) {
      throw new CloudAuthorityError(400, "invalid");
    }
    principals = items;
  }

  let includeAccount = false;
  if (seen.has("includeAccount")) {
    const raw = url.searchParams.get("includeAccount");
    if (raw === "1") includeAccount = true;
    else if (raw === "0") includeAccount = false;
    else throw new CloudAuthorityError(400, "invalid");
  }

  let sinceRevision: number | null = null;
  if (seen.has("sinceRevision")) {
    const raw = url.searchParams.get("sinceRevision") ?? "";
    if (!NON_NEGATIVE_INT.test(raw)) throw new CloudAuthorityError(400, "invalid");
    const parsed = Number(raw);
    if (!Number.isSafeInteger(parsed) || parsed < 0) throw new CloudAuthorityError(400, "invalid");
    sinceRevision = parsed;
  }

  return { principals, includeAccount, sinceRevision };
}

function normalizeEtag(tag: string): string {
  const trimmed = tag.trim();
  return trimmed.startsWith("W/") ? trimmed.slice(2) : trimmed;
}

function ifNoneMatchMatches(header: string | null, etag: string): boolean {
  if (!header) return false;
  const target = normalizeEtag(etag);
  return header
    .split(",")
    .map((part) => part.trim())
    .some((part) => part.length > 0 && part !== "*" && normalizeEtag(part) === target);
}

function computeBootstrapEtag(
  ownerPrincipal: string,
  includeAccount: boolean,
  payload: AgentModelBootstrap,
): string {
  const canonical = {
    owner: ownerPrincipal,
    includeAccount,
    profile: payload.profile,
    snapshotRevision: payload.snapshotRevision,
    agents: payload.agents,
    ...(payload.accountSnapshot
      ? { accountSnapshot: { ...payload.accountSnapshot, issuedAt: 0 } }
      : {}),
  };
  const digest = createHash("sha256").update(JSON.stringify(canonical)).digest("base64url").slice(0, 22);
  return `"mb1-${payload.snapshotRevision}-${digest}"`;
}

/**
 * Consolidated `GET /api/matrix/v1/agents/model-bootstrap`:
 * Single-RPC agent model offer, destination choices, Work selection + V2 efforts,
 * merged plan eligibility + live-ranked machines, home placement summary, and
 * optional embedded `accountSnapshot`.
 *
 * Returns `304 Not Modified` strictly when `If-None-Match` matches the full
 * content-hashed `ETag` (covering owner, `includeAccount`, ordered principals,
 * and every per-device liveness state), and if `?sinceRevision=N` is also
 * supplied, when `snapshotRevision === N`. Bare `?sinceRevision=N` never
 * produces `304`. Never emits Google state, OAuth tokens, or content.
 */
export function matrixAgentModelBootstrap(
  rpc: Rpc,
  configuration: { open(owner: DomainIdentity): boolean },
) {
  return async (owner: DomainIdentity, request: Request): Promise<Response> => {
    try {
      if (!configuration.open(owner)) throw new CloudAuthorityError(503, "unavailable");
      if (request.method !== "GET" || request.body !== null) {
        throw new CloudAuthorityError(400, "invalid");
      }

      const query = parseBootstrapQuery(new URL(request.url));
      const raw = await rpc("matrix_agents_model_bootstrap", {
        p_owner: owner.principal,
        p_agents: query.principals,
        p_include_account: query.includeAccount,
      });

      const parsed = AgentModelBootstrapSchema.safeParse(raw);
      if (!parsed.success) throw new CloudAuthorityError(503, "unavailable");

      if (query.includeAccount && !parsed.data.accountSnapshot) {
        throw new CloudAuthorityError(503, "unavailable");
      }
      if (!query.includeAccount && parsed.data.accountSnapshot !== undefined) {
        throw new CloudAuthorityError(503, "unavailable");
      }
      if (query.principals !== null) {
        if (
          parsed.data.agents.length !== query.principals.length
          || parsed.data.agents.some((entry, idx) => entry.agentPrincipal !== query.principals![idx])
        ) {
          throw new CloudAuthorityError(503, "unavailable");
        }
      }

      const projected: AgentModelBootstrap = {
        ...parsed.data,
        agents: parsed.data.agents.map((entry) => ({
          ...entry,
          cloudOffer: {
            ...entry.cloudOffer,
            models: presentManagedOffers(entry.cloudOffer.models, entry.cloudOffer.choice.model),
          },
        })),
      };

      const etag = computeBootstrapEtag(owner.principal, query.includeAccount, projected);
      const ifNoneMatch = request.headers.get("if-none-match");
      const hasIfNoneMatch = ifNoneMatch !== null && ifNoneMatch.trim().length > 0;
      const etagMatched = hasIfNoneMatch && ifNoneMatchMatches(ifNoneMatch, etag);
      const revisionMatched = query.sinceRevision === null || projected.snapshotRevision === query.sinceRevision;

      if (etagMatched && revisionMatched) {
        return new Response(null, {
          status: 304,
          headers: {
            "Cache-Control": "no-store",
            "ETag": etag,
            "X-Atum-Snapshot-Revision": String(projected.snapshotRevision),
            "X-Content-Type-Options": cloudResponseHeaders["X-Content-Type-Options"],
            "Referrer-Policy": cloudResponseHeaders["Referrer-Policy"],
          },
        });
      }

      const response = cloudReply(projected);
      response.headers.set("ETag", etag);
      response.headers.set("X-Atum-Snapshot-Revision", String(projected.snapshotRevision));
      return response;
    } catch (error) {
      return cloudFailure(error);
    }
  };
}
