// fork({ detached: true }) gives each start a fresh POSIX session. Keep the
// leader alive until the service and its descendants exit. Losing the test's
// IPC channel (including runner cancellation or death) revokes the whole group.
import { spawn } from 'node:child_process';
import { writeSync } from 'node:fs';
import { setTimeout as sleep } from 'node:timers/promises';
import { runningPids } from '../brain-group.mjs';

if (!process.connected || process.pid <= 1) throw new Error('expected an isolated test fork');
const killGroup = () => process.kill(-process.pid, 'SIGKILL');
process.once('disconnect', killGroup);
const [node, ...args] = process.argv.slice(2);
const service = spawn(node, args, { stdio: 'inherit' });
process.on('SIGTERM', () => service.kill('SIGTERM'));
service.once('error', (error) => {
  writeSync(2, `[brain-guard] ${error.message}\n`);
  killGroup();
});
service.once('exit', async (code, signal) => {
  try {
    if (!signal && code === 2 && process.connected) {
      await new Promise((resolve) => {
        try { process.send({ type: 'service-refusal-exit' }, () => resolve()); } catch { resolve(); }
      });
    }
    const remaining = () => runningPids(process.pid).filter((pid) => pid !== process.pid);
    const deadline = performance.now() + 2_000;
    let left = remaining();
    while (left.length && performance.now() < deadline) {
      await sleep(100);
      left = remaining();
    }
    if (left.length) throw new Error(`service pid ${service.pid} left running: ${left.join(', ')}`);
    if (signal) throw new Error(`service pid ${service.pid} exited on ${signal}`);
    process.exit(code);
  } catch (error) {
    try { writeSync(2, `[brain-guard] ${error.message}\n`); } finally { killGroup(); }
  }
});
