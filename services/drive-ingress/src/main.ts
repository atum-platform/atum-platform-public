import { driveShareBroker } from "./drive-share-broker.ts";
import { wireDriveWriteFromEnv } from "./drive-write-store.ts";
import { createDriveIngress, driveIngressConfig, UploadLedger } from "./ingress.ts";
import { companyFileForwarder } from "./company-file-forwarder.ts";
import { closeOpenCloudPrivatePool } from "./opencloud-private.ts";
import { installShutdownHandlers } from "./shutdown.ts";
import { taskFileBroker, taskFileBrokerConfig } from "./task-file-broker.ts";

const config = driveIngressConfig();
const port = Number(process.env.PORT ?? "8080");
if (!Number.isSafeInteger(port) || port < 1 || port > 65535) throw new Error("invalid_PORT");
const file=process.env.ATUM_DRIVE_TASK_FILES_CONFIG_FILE;
const taskFiles=file?taskFileBroker(taskFileBrokerConfig(file)):undefined;
const companyFiles=process.env.ATUM_DRIVE_COMPANY_FILES_ORIGIN
  ?companyFileForwarder(process.env.ATUM_DRIVE_COMPANY_FILES_ORIGIN):undefined;
const mountFile=process.env.ATUM_DRIVE_MOUNT_CONFIG_FILE;
const mountPrivate=mountFile?taskFileBrokerConfig(mountFile).privateFiles:undefined;
const driveShareFile = process.env.ATUM_DRIVE_SHARE_CONFIG_FILE;
const driveShares = driveShareFile ? driveShareBroker({ ...config, io: taskFileBrokerConfig(driveShareFile).privateFiles,
  metadataKey: process.env.ATUM_DRIVE_SHARE_METADATA_KEY ?? "" }) : undefined;
const uploads = new UploadLedger(config.uploadBudgetBytes ?? 2 ** 30);
const driveWrite = wireDriveWriteFromEnv(config, uploads, process.env);
const server=createDriveIngress(config,{taskFiles,companyFiles,mountPrivate,driveShares,uploads,...(driveWrite?{driveWrite}:{})});
// A whole request may take ten minutes (a slow uplink's upload); proxy()'s 30 s idle timer stops one that stalls.
server.requestTimeout=600000;server.headersTimeout=15000;
installShutdownHandlers({
  servers: [server],
  afterClose: closeOpenCloudPrivatePool,
  exit: code => process.exit(code),
});
server.listen(port, "0.0.0.0");
