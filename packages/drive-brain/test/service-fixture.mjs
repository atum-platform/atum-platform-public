import { readFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { runDriveBrainService } from '../src/cli.mjs';

// The fake child appends one JSON record per line. Only a newline commits a
// record. Polls can observe a partial tail, but a stopped writer must not leave one.
export async function serviceEvents(file, { finished = false } = {}) {
  const lines = (await readFile(file, 'utf8')).split('\n');
  const tail = lines.pop();
  if (finished && tail) throw Error('incomplete_service_event');
  return lines.map(line => JSON.parse(line));
}

export async function startServiceWithHealth(config, options) {
  // Reserve the fake child's port until the kernel has bound a distinct health listener.
  const child = createServer();
  await new Promise((resolve, reject) => child.once('error', reject).listen(0, '127.0.0.1', resolve));
  const { port } = child.address();
  const { promise, resolve, reject } = Promise.withResolvers();
  let failure;
  const stopped = error => {
    failure = error;
    reject(error);
  };
  try {
    const servicePromise = runDriveBrainService(
      { healthPort: 0, ...config, port },
      { ...options, onHealthListening: resolve },
    );
    servicePromise.then(() => stopped(Error('service_exited_unexpectedly')), stopped);
    const { address, port: healthPort } = await promise;
    return {
      port, healthPort, servicePromise, config: { ...config, port, healthPort },
      healthUrl: path => `http://${address}:${healthPort}${path}`,
      assertRunning() { if (failure) throw failure; },
    };
  } finally {
    child.close();
  }
}
