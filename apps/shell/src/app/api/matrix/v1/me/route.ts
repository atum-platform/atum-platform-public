import { IDENTITY_FORWARD_WIRE, IDENTITY_FORWARD_WIRE_HEADER } from "@atum/protocol";
import { handleMatrixDomain } from "@/lib/matrix-domain-server";
import { driveShareStorageConfig } from "@/lib/matrix-drive-shares";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(request: Request) {
  const response = await handleMatrixDomain(request, "me");
  if (response.ok && driveShareStorageConfig(process.env))
    response.headers.set(IDENTITY_FORWARD_WIRE_HEADER, IDENTITY_FORWARD_WIRE);
  return response;
}
