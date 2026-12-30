import type { MatrixCloudResource } from "./matrix-authority.ts";

/** One-segment owner resources by path. The shell middleware must admit each one;
 * middleware.matrix-routes.test.ts checks them member by member. */
export const MATRIX_CLOUD_RESOURCES: Readonly<Record<string, MatrixCloudResource>> = {
  status: "cloud-status", disclosure: "cloud-disclosure", trial: "cloud-trial", funding: "cloud-funding",
  enrollments: "cloud-enrollments", stop: "cloud-stop", "file-grants": "cloud-file-grants", "file-status": "cloud-file-status", workspaces: "cloud-workspaces",
};
/** `enrollments/{enrollmentId}/{action}`; the bare enrollment path revokes it. */
export const MATRIX_CLOUD_ENROLLMENT_ACTIONS = ["handoff", "verification"] as const;

/** Exact owner route inventory; execution credentials never enter this domain. */
export function matrixCloudResource(path: readonly string[]): MatrixCloudResource | null {
  if (path.length === 1) return MATRIX_CLOUD_RESOURCES[path[0] ?? ""] ?? null;
  const id = path[1] ?? "";
  if (path[0] !== "enrollments" || !/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/.test(id)) return null;
  if (path.length === 2) return {kind: "cloud-enrollment", id, action: "revoke"};
  const action = path.length === 3 ? MATRIX_CLOUD_ENROLLMENT_ACTIONS.find((name) => name === path[2]) : undefined;
  return action ? {kind: "cloud-enrollment", id, action} : null;
}
