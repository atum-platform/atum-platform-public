import { handleAppConnectStatus } from "../../../../_lib/app-surface-handlers";

type Context = { params: Promise<{ app: string }> };
export async function GET(request: Request, context: Context) {
  return handleAppConnectStatus(request, (await context.params).app);
}
