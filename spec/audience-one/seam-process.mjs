import { spawnSync } from "node:child_process";

export const DEFAULT_SEAM_CHILD_TIMEOUT_MS = 60_000;

function displayCommand(command, args) {
  return [command, ...args].map((part) => JSON.stringify(part)).join(" ");
}

export function spawnSeamSync(command, args, options = {}) {
  const timeout = options.timeout ?? DEFAULT_SEAM_CHILD_TIMEOUT_MS;
  const result = spawnSync(command, args, {
    ...options,
    encoding: null,
    timeout,
  });

  if (result.error) {
    const code = result.error.code ?? result.error.name;
    const detail = code === "ETIMEDOUT"
      ? `timed out after ${timeout}ms`
      : `failed before exit (${code})`;
    throw new Error(
      `seam child ${detail}: ${displayCommand(command, args)}\n${result.error.message}`,
      { cause: result.error },
    );
  }

  return result;
}
