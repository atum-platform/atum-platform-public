// Test helper for invoking collapsed /api/matrix/v1/* routes through the real Next.js catch-all route handlers.
import * as rootCatchAll from "@/app/api/matrix/v1/[...path]/route";
import * as cloudHostCatchAll from "@/app/api/matrix/v1/cloud/host/[...path]/route";
import { MATRIX_V1_ROUTES, type MatrixV1HttpMethod } from "@/lib/matrix-v1-router";

type RouteParams = Record<string, string | string[] | undefined>;
type RouteContext = { params: Promise<RouteParams> };
export type MatrixV1TestHandler = (request: Request, context?: RouteContext) => Promise<Response>;

const SPECS_BY_TEMPLATE = new Map(MATRIX_V1_ROUTES.map((entry) => [entry.template, entry]));

function expandTemplate(template: string, params: RouteParams = {}): string[] {
  return template.split("/").flatMap((segment) => {
    const catchAll = /^\[\.\.\.(\w+)\]$/.exec(segment);
    if (catchAll) {
      const value = params[catchAll[1]!];
      if (Array.isArray(value)) return value;
      return typeof value === "string" && value.length > 0 ? [value] : [];
    }
    const dynamic = /^\[(\w+)\]$/.exec(segment);
    if (dynamic) {
      const value = params[dynamic[1]!];
      return [typeof value === "string" ? value : ""];
    }
    return [segment];
  });
}

export function matrixV1RouteHandler(template: string, method: MatrixV1HttpMethod): MatrixV1TestHandler {
  return async (request: Request, context?: RouteContext): Promise<Response> => {
    const resolved = context ? await context.params : {};
    const segments = expandTemplate(template, resolved);
    const isCloudHost = segments[0] === "cloud" && segments[1] === "host";
    const mod = isCloudHost ? cloudHostCatchAll : rootCatchAll;
    const path = isCloudHost ? segments.slice(2) : segments;
    return mod[method](request, { params: Promise.resolve({ path }) });
  };
}

export interface MatrixV1TestRouteModule {
  readonly [key: string]: unknown;
  readonly runtime: string;
  readonly dynamic: string;
  readonly GET: MatrixV1TestHandler;
  readonly POST: MatrixV1TestHandler;
  readonly PUT: MatrixV1TestHandler;
  readonly PATCH: MatrixV1TestHandler;
  readonly DELETE: MatrixV1TestHandler;
  readonly HEAD: MatrixV1TestHandler;
  readonly OPTIONS: MatrixV1TestHandler;
}

export function matrixV1RouteModule(template: string): MatrixV1TestRouteModule {
  const spec = SPECS_BY_TEMPLATE.get(template);
  if (!spec) throw new Error(`Unknown collapsed /api/matrix/v1 route template: ${template}`);
  const isCloudHost = template.startsWith("cloud/host/");
  const sourceMod = isCloudHost ? cloudHostCatchAll : rootCatchAll;
  const out: Record<string, unknown> = {
    runtime: sourceMod.runtime,
    dynamic: sourceMod.dynamic,
  };
  for (const method of spec.methods) {
    out[method] = matrixV1RouteHandler(template, method);
  }
  return out as unknown as MatrixV1TestRouteModule;
}
