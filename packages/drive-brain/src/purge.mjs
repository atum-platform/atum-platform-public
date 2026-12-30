// Operator only: stop the account service first in PGLite mode; native owner lock enforces this.
// Accepts Brain/... or any configured root path (.md, .mdx, .txt) and resolves both
// the new real slug and legacy sha256(source) fallback cleanly.
import { fileURLToPath } from 'node:url';
import { DriveBrain, loadServiceConfig } from './index.mjs';
import { formatStructuredLog, safeErrorCode } from './cli.mjs';

export async function runPurgeCli(configPath, sourcePath, {
  pinPath = undefined,
  sourceId = undefined,
  writeOut = line => process.stdout.write(line),
  writeErr = line => console.error(line),
} = {}) {
  let brain = null;
  try {
    if (!configPath) throw Error('config_or_file_missing');
    if (!sourcePath) throw Error('brain_source_path_required');
    const config = await loadServiceConfig(configPath);
    brain = new DriveBrain({ ...config, ...(pinPath ? { pinPath } : {}) });
    await brain.open();
    const result = await brain.purge(sourcePath, ...(sourceId ? [{ sourceId }] : []));
    writeOut(JSON.stringify({
      event: 'drive_brain_purged',
      mode: brain.mode,
      source: result.source ?? brain.source,
      sourcePath: result.sourcePath,
      deleted: result.deleted,
      realSlug: result.realSlug,
      legacySlug: result.legacySlug,
      purgedSlugs: result.purgedSlugs,
    }) + '\n');
    return result;
  } catch (error) {
    writeErr(formatStructuredLog('drive_brain_purge_failed', {
      code: safeErrorCode(error),
      mode: brain?.mode ?? 'unknown',
    }));
    throw error;
  } finally {
    await brain?.close();
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  try {
    const args = process.argv.slice(2);
    const sourceIdx = args.indexOf('--source');
    let sourceId;
    if (sourceIdx >= 0) {
      sourceId = args[sourceIdx + 1];
      args.splice(sourceIdx, 2);
    }
    await runPurgeCli(args[0], args[1], { ...(sourceId ? { sourceId } : {}) });
  } catch {
    process.exitCode = 1;
  }
}
