// Isolated broker for crash and allocation seam tests. No fixtures live in this process.
import { createServer } from 'node:http';
import { taskFileBroker } from '../src/task-file-broker.ts';
let peak = 0, largestAllocation = 0, baseline = 0;
const allocate = Buffer.allocUnsafe;
Buffer.allocUnsafe = (size: number) => { largestAllocation = Math.max(largestAllocation, size); return allocate(size); };
const timer = setInterval(() => { peak = Math.max(peak, process.memoryUsage().arrayBuffers); }, 1);
process.on('message', (message: any) => {
  if (message.config) {
    const server = createServer(taskFileBroker(message.config));
    server.listen(0, '127.0.0.1', () => process.send!({ origin: `http://127.0.0.1:${(server.address() as any).port}/` }));
  } else if (message.reset) {
    (globalThis as any).gc(); largestAllocation = 0; peak = baseline = process.memoryUsage().arrayBuffers;
    process.send!({ baseline });
  } else if (message.measure) {
    peak = Math.max(peak, process.memoryUsage().arrayBuffers);
    // External ArrayBuffer memory is released by finalizers that may run after a collection
    // returns. Collect until the reading settles under the test's bound or five seconds pass;
    // a payload that is really retained still reaches the deadline and fails the assertion.
    void (async () => {
      let retained = process.memoryUsage().arrayBuffers;
      for (const deadline = Date.now() + 5000; Date.now() < deadline;) {
        (globalThis as any).gc();
        await new Promise(resolve => setTimeout(resolve, 25));
        retained = process.memoryUsage().arrayBuffers;
        if (retained - baseline < 8 * 1024 * 1024) break;
      }
      process.send!({ peak, largestAllocation, rss: process.resourceUsage().maxRSS, retained });
    })();
  }
});
process.on('disconnect', () => { clearInterval(timer); process.exit(); });
