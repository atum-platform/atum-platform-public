// Preloaded (node --import) into the service process only, by bounded-brain.test.mjs: its
// kill() calls on GBrain take no effect, as when the engine is in uninterruptible I/O on a
// wedged host. The test process's own signals are unaffected.
import { ChildProcess } from 'node:child_process';

ChildProcess.prototype.kill = function kill() {
  return true;
};
