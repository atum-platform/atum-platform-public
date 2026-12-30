import { dispatchMatrixV1, type MatrixV1HttpMethod } from "@/lib/matrix-v1-router";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const handle = (method: MatrixV1HttpMethod) =>
  async (request: Request, context: { params: Promise<{ path: string[] }> }) =>
    dispatchMatrixV1(request, (await context.params).path, method);

export const GET = handle("GET");
export const POST = handle("POST");
export const PUT = handle("PUT");
export const PATCH = handle("PATCH");
export const DELETE = handle("DELETE");
export const HEAD = handle("HEAD");
export const OPTIONS = handle("OPTIONS");
