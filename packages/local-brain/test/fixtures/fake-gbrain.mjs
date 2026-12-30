// An offline stand-in for the pinned GBrain binary, for bounded-brain.test.mjs only. It
// speaks just enough of the CLI and MCP surface that the service uses on a fresh root:
//   init ... --path <p>   create the datastore directory and .gbrain/config.json
//   config set ...        no-op
//   serve --fail-fast     MCP over stdio: initialize, tools/call get_page / put_page
// The service strips the environment, so the wrapper bounded-brain.test.mjs writes sets:
//   FAKE_GBRAIN_MODE     normal (exit on stdin EOF, as real `gbrain serve` does) | slow
//                        (exit 1.5 s after EOF) | wedge (ignore EOF and SIGTERM) | mute
//                        (never answer initialize) | mute-init (stall provisioning)
//   FAKE_GBRAIN_PIDFILE  where `serve` writes its pid

import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const mode = process.env.FAKE_GBRAIN_MODE ?? 'normal';
const [command, ...rest] = process.argv.slice(2);

if (command === 'init' && mode === 'mute-init') {
  process.on('SIGTERM', () => {});
  writeFileSync(process.env.FAKE_GBRAIN_PIDFILE, `${process.pid}\n`);
  await new Promise((resolve) => setTimeout(resolve, 30_000));
  process.exit(3);
}
if (command === 'init') {
  mkdirSync(rest[rest.indexOf('--path') + 1], { recursive: true });
  mkdirSync(join(process.env.GBRAIN_HOME, '.gbrain'), { recursive: true });
  writeFileSync(join(process.env.GBRAIN_HOME, '.gbrain', 'config.json'), '{}\n');
  process.stdout.write('{"ok":true}\n');
  process.exit(0);
}
if (command === 'config') process.exit(0);
if (command !== 'serve') {
  process.stderr.write(`fake gbrain: unsupported ${command}\n`);
  process.exit(3);
}

if (process.env.FAKE_GBRAIN_PIDFILE) writeFileSync(process.env.FAKE_GBRAIN_PIDFILE, `${process.pid}\n`);
const pages = new Map();
const reply = (id, result) => process.stdout.write(`${JSON.stringify({ jsonrpc: '2.0', id, result })}\n`);
const text = (value, isError = false) => ({ content: [{ type: 'text', text: JSON.stringify(value) }], isError });
let buffer = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', (chunk) => {
  buffer += chunk;
  let nl;
  while ((nl = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0, nl).trim();
    buffer = buffer.slice(nl + 1);
    if (!line) continue;
    const msg = JSON.parse(line);
    if (msg.id === undefined) continue;
    if (msg.method === 'initialize') {
      if (mode !== 'mute') reply(msg.id, { protocolVersion: msg.params.protocolVersion, serverInfo: { name: 'fake-gbrain', version: '0' }, capabilities: {} });
    } else if (msg.method === 'tools/call') {
      const { name, arguments: args } = msg.params;
      if (name === 'get_page') reply(msg.id, pages.has(args.slug) ? text(pages.get(args.slug)) : text({ error: 'page_not_found', message: 'no page' }, true));
      else if (name === 'put_page') {
        pages.set(args.slug, { slug: args.slug, content: args.content });
        reply(msg.id, text({ ok: true }));
      } else reply(msg.id, text({ error: 'unsupported', message: name }, true));
    }
  }
});
process.stdin.on('end', () => {
  if (mode === 'slow') setTimeout(() => process.exit(0), 1_500);
  else if (mode === 'wedge' || mode === 'mute') {
    process.on('SIGTERM', () => {});
    setInterval(() => {}, 1_000);
  } else process.exit(0);
});
if (mode === 'mute') process.on('SIGTERM', () => {});
