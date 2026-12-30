import { companyFileSearchText } from "./company-file-broker.ts";
import { companyFileStorage, type CompanyFileStorageConfig } from "./company-file-storage.ts";
import { validResource } from "./workspace-rules.ts";

interface BackfillConfig {
  supabaseUrl: string;
  ingress: { apiKey: string; authorityToken: string };
  storage: CompanyFileStorageConfig;
}

export function teamSpaceFileBackfill(config: BackfillConfig, request = fetch, openStorage = companyFileStorage) {
  let nextPrune = 0;
  let after: { id: string; version: number } | undefined;
  const rpc = async (name: string, args: object) => {
    const response = await request(new URL(`rest/v1/rpc/${name}`, config.supabaseUrl), {
      method: "POST", cache: "no-store", redirect: "error", signal: AbortSignal.timeout(7000),
      headers: { authorization: `Bearer ${config.ingress.authorityToken}`, apikey: config.ingress.apiKey,
        "content-type": "application/json", "content-profile": "atum", "accept-profile": "atum" },
      body: JSON.stringify(args),
    });
    if (!response.ok) {
      await response.body?.cancel();
      throw Error("company_file_index_unavailable");
    }
    return await response.json() as unknown;
  };
  return async () => {
    if (Date.now() >= nextPrune) {
      await rpc("team_space_file_index_prune", {});
      nextPrune = Date.now() + 60_000;
    }
    const raw = await rpc("team_space_file_index_backfill", { p_after: after?.id ?? null, p_after_version: after?.version ?? null });
    if (raw === null) {
      after = undefined;
      return;
    }
    if (typeof raw !== "object") throw Error("company_file_index_unavailable");
    const file = raw as Record<string, unknown>;
    if (typeof file.id !== "string" || !/^[a-f0-9-]{36}$/u.test(file.id)
      || (file.version !== 1 && file.version !== 2) || !validResource(file.resource)
      || typeof file.size !== "number" || !Number.isInteger(file.size) || file.size < 0 || file.size > 524288
      || typeof file.sha256 !== "string" || !/^[a-f0-9]{64}$/u.test(file.sha256)
      || typeof file.spaceId !== "string" || typeof file.etag !== "string" || typeof file.contentType !== "string") throw Error("company_file_index_unavailable");
    // Move the cursor even if this object cannot be read. A subsequent pass can retry it.
    after = { id: file.id, version: file.version };
    const storage = await openStorage(config.storage);
    const bytes = await storage.download(file.spaceId, file.resource, file.etag, file.size, file.sha256);
    await rpc("team_space_file_index_backfill_settle", {
      p_file: file.id, p_version: file.version, p_sha256: file.sha256, p_etag: file.etag,
      p_text: companyFileSearchText(bytes, file.contentType) ?? "",
    });
  };
}
