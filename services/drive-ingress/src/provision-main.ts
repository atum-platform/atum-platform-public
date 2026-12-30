import { createServer, type Server } from "node:http";

import { companyFileBroker } from "./company-file-broker.ts";
import { companyBrainRoute } from "./company-brain-route.ts";
import { companyBrainScan, startCompanyBrainScan } from "./company-brain-scan.ts";
import { teamSpaceFileBackfill } from "./team-space-file-backfill.ts";
import { BoundedStagedSpaces, startStagingSweeper } from "./company-file-sweeper.ts";
import { closeOpenCloudPrivatePool } from "./opencloud-private.ts";
import { drainCompanySpaceProvisioning, drainDriveProvisioning, driveProvisionWorkerConfig, ProvisioningError } from "./provision.ts";
import { DEFAULT_SHUTDOWN_GRACE_MS, installShutdownHandlers, sleepAbortable } from "./shutdown.ts";

// The per-person quota is required here: without it the worker would publish unlimited spaces.
const config = driveProvisionWorkerConfig();
let backfill: ReturnType<typeof teamSpaceFileBackfill> | undefined;
let broker: Server | undefined;
let sweeper: ReturnType<typeof startStagingSweeper> | undefined;
let brainScan: ReturnType<typeof startCompanyBrainScan> | undefined;

if (config.companySpaceQuotaBytes !== undefined) {
  const stagedSpaces = new BoundedStagedSpaces();
  const storage = { gatewayUrl: config.gatewayUrl, dataOrigin: config.companyDataOrigin!,
    serviceAccountId: config.serviceAccountId, serviceAccountSecret: config.serviceAccountSecret };
  const indexText = process.env.ATUM_TEAM_SPACE_FILE_SEARCH === "true" && Boolean(config.companyFilesIngress);
  if (indexText && config.companyFilesIngress) {
    backfill = teamSpaceFileBackfill({ supabaseUrl: config.supabaseUrl, ingress: config.companyFilesIngress, storage });
  }
  const brain = { supabaseUrl: config.supabaseUrl, ingress: config.companyFilesIngress, storage };
  broker = createServer(companyBrainRoute(brain, companyFileBroker({
    supabaseUrl: config.supabaseUrl,
    supabaseApiKey: config.supabaseServiceRoleKey,
    authorityToken: config.supabaseServiceRoleKey,
    ...(config.companyFilesIngress ? { ingress: config.companyFilesIngress } : {}),
    storage,
    stagedSpaces,
    indexText,
  })));
  // v2 uploads stage first; anything a dead upload leaves in staging is deleted once it is older than the session.
  sweeper = startStagingSweeper({ storage, spaces: stagedSpaces });
  if (brain.ingress) brainScan = startCompanyBrainScan(companyBrainScan(brain));
  await new Promise<void>((resolve, reject) => {
    broker!.once("error", reject);
    broker!.listen(config.companyFilesPort!, "127.0.0.1", () => { broker!.off("error", reject); resolve(); });
  });
  console.warn(`company_file_broker_ready port=${config.companyFilesPort}`);
}
const intervalMs = Number(process.env.ATUM_DRIVE_PROVISION_POLL_MS ?? "2000");
if (!Number.isSafeInteger(intervalMs) || intervalMs < 250 || intervalMs > 60000) throw new Error("invalid_ATUM_DRIVE_PROVISION_POLL_MS");

const stopController = new AbortController();
let markLoopDone = () => {};
const loopDone = new Promise<void>(resolve => { markLoopDone = resolve; });

const shutdown = installShutdownHandlers({
  servers: broker ? [broker] : [],
  onStop: () => {
    stopController.abort();
    sweeper?.stop();
    brainScan?.stop();
  },
  afterClose: async () => {
    await Promise.race([
      loopDone,
      new Promise<void>(resolve => {
        const timer = setTimeout(resolve, DEFAULT_SHUTDOWN_GRACE_MS);
        timer.unref();
      }),
    ]);
    await closeOpenCloudPrivatePool();
  },
  exit: code => process.exit(code),
});

try {
  while (!stopController.signal.aborted) {
    // Every queued item in one round (first connects arrive in bursts), then the poll interval.
    try {
      await drainDriveProvisioning(config);
      if (stopController.signal.aborted) break;
      await drainCompanySpaceProvisioning(config);
    }
    catch (error) {
      // A lost settle acknowledgement leaves a bounded SQL lease. Retry through
      // reconciliation after expiry; do not kill the only queue consumer.
      if (!(error instanceof ProvisioningError) || !error.retry) throw error;
      console.warn("drive_provision_retry", error.code);
    }
    if (backfill && !stopController.signal.aborted) {
      try { await backfill(); }
      catch { console.warn("company_file_search_backfill_retry"); }
    }
    await sleepAbortable(intervalMs, stopController.signal);
  }
} finally {
  markLoopDone();
}
if (shutdown.isShuttingDown()) await shutdown.shutdown("SIGTERM");
