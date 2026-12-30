// Pin compatibility evidence, NOT acceptance of the requested deletion contract.
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { mkdir, writeFile, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { promisify } from 'node:util';
import test from 'node:test';
import { provision, gbrainEnvironment } from '../src/gbrain.mjs';
import { layout } from '../src/paths.mjs';
import { binary, needBinary, pin, tempRoot, removeRoot } from './helpers.mjs';
const run = promisify(execFile);

test('pin evidence: native non-Git import is searchable but native sync cannot withdraw a deleted file',
  { skip: needBinary, timeout: 180000 }, async () => {
    const root = tempRoot('drive-pin-proof-');
    const paths = layout(join(root, 'private-brain'));
    const brain = join(root, 'Drive', 'Brain');
    const cli = args => run(binary, args, { cwd: paths.gbrainHome,
      env: gbrainEnvironment(paths), timeout: 90000, maxBuffer: 16 * 1024 * 1024 });
    try {
      await mkdir(brain, { recursive: true });
      const note = join(brain, 'launch.md');
      await writeFile(note, '# Launch\n\nThe zephyrlantern launch is on 24 November.\n');
      await provision({ binary, paths, tag: pin.gbrain.tag });
      await cli(['import', brain, '--no-embed', '--json']);
      const search = await cli(['call', 'search', JSON.stringify({ query: 'zephyrlantern' })]);
      assert.match(search.stdout, /zephyrlantern/);
      assert.match(search.stdout, /launch/);
      await rm(note);
      await assert.rejects(cli(['sync', '--repo', brain, '--no-pull', '--no-embed', '--json']),
        error => /git|repo/i.test(String(error.stderr) + String(error.stdout)));
      const stale = await cli(['call', 'search', JSON.stringify({ query: 'zephyrlantern' })]);
      assert.match(stale.stdout, /zephyrlantern/, 'deletion is not withdrawn by import; pin cannot pass acceptance');
      await assert.rejects(import('node:fs/promises').then(fs => fs.stat(join(brain, '.git'))), { code: 'ENOENT' });
    } finally { removeRoot(root); }
  });
