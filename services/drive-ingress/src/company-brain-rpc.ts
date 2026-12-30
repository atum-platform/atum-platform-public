import type { CompanyFileStorageConfig } from "./company-file-storage.ts";

export interface CompanyBrainConfig {
  supabaseUrl: string;
  ingress: { apiKey: string; authorityToken: string } | undefined;
  storage: CompanyFileStorageConfig;
}

export interface BrainFile {
  resource: string;
  path: string;
  etag: string;
  size: number;
  sha256: string;
}

export const UUID = "[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}";
export const MAX_FILE = 65_536;

// Relative to Shared. Match wave_a_doc_path_valid (0614) and the manifest
// constraints. The storage adapter independently validates the full CS3 path.
export function documentPath(path: string) {
  return [...path].length <= 700 && /\.(md|txt)$/u.test(path)
    && path.split("/").every(part => part !== "." && part !== ".." && /^[\p{L}\p{Nd}_. -]+$/u.test(part));
}

export function manifestFile(file: BrainFile): boolean {
  return typeof file?.resource === "string" && file.resource.length > 0 && file.resource.length <= 512
    && typeof file.path === "string" && documentPath(file.path)
    && typeof file.etag === "string" && file.etag.length > 0 && file.etag.length <= 256
    && Number.isSafeInteger(file.size) && file.size >= 0 && file.size <= MAX_FILE
    && typeof file.sha256 === "string" && /^[0-9a-f]{64}$/u.test(file.sha256);
}

interface Binding { bindingGeneration: number; spaceId: string; baseManifest: number }
export interface ScanClaim extends Binding { company: string; claim: string; leaseSeconds: number; files: BrainFile[] }
interface Results {
  read_check: BrainFile & { spaceId: string };
  scan_claim: ScanClaim | null;
  scan_guard: Binding & { leaseRemainingMs: number };
  manifest_observe: { accepted: boolean };
}

// Deliberately no service-role credential on this interface.
export function companyBrainRpc(config: CompanyBrainConfig, request = fetch) {
  return async <K extends keyof Results>(name: K, args: object, signal?: AbortSignal): Promise<Results[K]> => {
    const ingress = config.ingress;
    if (!ingress?.authorityToken || !ingress.apiKey) throw Error("brain_unavailable");
    const timeout = AbortSignal.timeout(7000);
    const response = await request(new URL(`rest/v1/rpc/company_brain_${name}`, config.supabaseUrl), {
      method: "POST", cache: "no-store", redirect: "error", signal: signal ? AbortSignal.any([signal, timeout]) : timeout,
      headers: { authorization: `Bearer ${ingress.authorityToken}`, apikey: ingress.apiKey,
        "content-type": "application/json", "content-profile": "atum", "accept-profile": "atum" },
      body: JSON.stringify(args),
    });
    const result = await response.json();
    if (!response.ok) {
      if (response.status < 500 && (result?.message === "brain_read_denied" || result?.message === "brain_scan_superseded"))
        throw Error(result.message);
      throw Error("brain_unavailable");
    }
    return result as Results[K];
  };
}
