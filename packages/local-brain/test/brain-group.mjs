// POSIX group membership is evidence only. Never signal a PID from a snapshot.
// The guard is the session leader, so only its own children can join this group.
import { spawnSync } from 'node:child_process';

export function runningPids(pgid) {
  const ps = spawnSync('/bin/ps', ['-A', '-o', 'pid=,pgid=,stat='], {
    encoding: 'utf8', timeout: 2_000, killSignal: 'SIGKILL', maxBuffer: 4 * 1024 * 1024,
  });
  if (ps.status !== 0) throw ps.error ?? new Error(`ps failed: ${ps.stderr}`);
  const rows = [];
  for (const line of ps.stdout.trim().split('\n')) {
    const [pid, group, state] = line.trim().split(/\s+/);
    if ((pgid === undefined || +group === pgid) && +pid !== ps.pid && !state.startsWith('Z')) rows.push(+pid);
  }
  return rows;
}
