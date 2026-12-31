// Compile the SDK directly from the selected public Desktop commit, never a working tree.
import { execFileSync } from 'node:child_process'
import { isBuiltin } from 'node:module'
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { build } from 'esbuild'

const desktop = '9214d3dbaf500fc5cf0a7f1fd8ade55a76fafae7'
const repo = process.argv[2]
if (!repo) throw Error('usage: node assemble.mjs <desktop-repository>')
const proof = { 'engine-host': 'src/engine/engine-host.ts', 'owner-proof': 'src/owner-proof.ts' }
const includeProof = process.argv.includes('--proof')
// esbuild embeds module paths in the child. A random directory makes identical
// inputs produce different bytes. Exclusive creation also serializes dist writes.
const sdk = '.sdk-input'
mkdirSync(sdk, { mode: 0o700 })
try {
  if (!includeProof) for (const name of Object.keys(proof)) rmSync('dist/' + name + '.mjs', { force: true })
  const archive = execFileSync('git', ['-C', repo, 'archive', desktop,
    'apps/desktop/src/matrix', 'apps/desktop/shared', 'packages/atum-kit/pet/pet.ts', 'packages/device-protocol', 'packages/app-bot-audience.ts', 'packages/model-client/src/google-path.ts'],
    { maxBuffer: 64 * 1024 * 1024 })
  execFileSync('tar', ['-x', '-C', sdk], { input: archive })
  const tsconfig = sdk + '/tsconfig.json'
  writeFileSync(tsconfig, JSON.stringify({
    extends: '../tsconfig.json', include: ['../src'],
    compilerOptions: { paths: { '@desktop/*': ['./apps/desktop/*'] } }
  }))
  const result = await build({
    tsconfig,
    entryPoints: { bridge: 'src/entry.ts', 'engine-child': 'src/engine/engine-child.ts',
      ...(includeProof ? proof : {}) },
    outdir: 'dist', outExtension: { '.js': '.mjs' },
    platform: 'node', format: 'esm', target: 'node22', bundle: true, packages: 'external',
    define: { 'process.env.NODE_ENV': '"production"' },
    plugins: [{
      name: 'sdk-subpaths',
      setup(builder) {
        builder.onResolve({ filter: /^matrix-js-sdk\/lib\// }, ({ path }) => ({
          path: path.endsWith('.js') ? path : path + (/\/(crypto-api|matrixrtc)$/.test(path) ? '/index.js' : '.js'),
          external: true
        }))
      }
    }],
    metafile: true, write: false, minifyWhitespace: true
  })
  const dependencies = Object.keys(JSON.parse(readFileSync('package.json')).dependencies)
  const imports = new Set(Object.values(result.metafile.outputs).flatMap(o => o.imports.map(i => i.path)))
  for (const id of imports) {
    if (!isBuiltin(id) && !dependencies.some(name => id === name || id.startsWith(name + '/'))) {
      throw Error('undeclared dependency ' + id)
    }
  }
  console.log([...imports].sort())
  execFileSync(process.execPath, ['node_modules/typescript/bin/tsc', '-p', tsconfig], { stdio: 'inherit' })
  mkdirSync('dist', { recursive: true })
  for (const file of result.outputFiles) writeFileSync(file.path, file.contents)
} finally {
  rmSync(sdk, { recursive: true, force: true })
}
