import type { IncomingMessage, ServerResponse } from "node:http";

import { companyBrainRpc, manifestFile, UUID, type CompanyBrainConfig } from "./company-brain-rpc.ts";
import { companyFileStorage } from "./company-file-storage.ts";

const BRAIN = new RegExp(`^/atum/company-files/brain/v1/(${UUID})/revisions/([1-9][0-9]{0,8})$`);
const BEARER = new RegExp(`^Bearer (${UUID})$`);
type Handler = (request: IncomingMessage, response: ServerResponse) => Promise<void>;

function refuse(response: ServerResponse, status: 403 | 503) {
  const body = status === 403 ? { errcode: "matrix_denied", reason: "denied" }
    : { errcode: "matrix_unavailable", reason: "provider_unavailable" };
  const payload = JSON.stringify({ schemaVersion: 1, status, headers: { cacheControl: "no-store" }, body });
  response.writeHead(status, { "cache-control": "no-store", "content-type": "application/json",
    "content-length": String(Buffer.byteLength(payload)) });
  response.end(payload);
}

export function companyBrainRoute(config: CompanyBrainConfig, legacy: Handler, requestImpl = fetch): Handler {
  const rpc = companyBrainRpc(config, requestImpl);
  return async (request, response) => {
    const route = BRAIN.exec(request.url ?? "");
    if (!route) return legacy(request, response);
    const headers = request.headers;
    const grant = BEARER.exec(headers.authorization ?? "")?.[1];
    if (!grant || request.method !== "GET" || headers.cookie !== undefined || headers.origin !== undefined
      || headers["x-atum-principal"] !== undefined) return refuse(response, 403);
    try {
      // Only SQL can distinguish a single-use brain grant from another UUID.
      const file = await rpc("read_check", { p_grant: grant, p_file: route[1], p_revision: Number(route[2]) });
      if (typeof file?.spaceId !== "string" || !file.spaceId || typeof file.path !== "string"
        || !file.path.startsWith("Shared/")) return refuse(response, 403);
      const path = file.path.slice("Shared/".length);
      if (!manifestFile({ ...file, path })) return refuse(response, 403);
      const { shared } = await companyFileStorage(config.storage);
      const bytes = await shared.readAt(file.spaceId, path, file);
      response.writeHead(200, { "cache-control": "no-store", "content-type": "application/octet-stream",
        "content-length": String(bytes.length), "x-atum-company-file-sha256": file.sha256 });
      response.end(bytes);
    } catch (error) {
      if (response.headersSent || response.destroyed) { response.destroy(); return; }
      const denied = error instanceof Error && ["brain_read_denied", "company_file_version_changed",
        "company_file_metadata_mismatch", "company_file_size_limit", "company_file_path_invalid",
        "company_file_space_mismatch", "company_file_space_invalid"].includes(error.message);
      refuse(response, denied ? 403 : 503);
    }
  };
}
