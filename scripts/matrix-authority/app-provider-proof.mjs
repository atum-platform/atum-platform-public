// Real canonical SQL + native HTTP handler + shared DNS-pinned provider transport.
// MAS introspection, approved runtime lookup and the external provider are fixtures.
import assert from 'node:assert/strict'
import { createHash, randomUUID } from 'node:crypto'
import { createServer } from 'node:http'
import { once } from 'node:events'
import { createRequire } from 'node:module'
import { mkdirSync, mkdtempSync, unlinkSync, rmdirSync } from 'node:fs'
import { fileURLToPath, pathToFileURL } from 'node:url'

export async function appProviderProof(sql, queryAsync, { owner, peer, app, version, actor, input, invoke }) {
  const q = value => value === null ? 'null' : `'${String(typeof value === 'object' ? JSON.stringify(value) : value).replaceAll("'", "''")}'`
  const statement = (name, args) => `begin; set local role service_role; select coalesce(to_jsonb(atum.${name}(${args.map(q).join(',')})),'null'::jsonb); commit;`
  const text = 'Only explicitly addressed text 🐬'
  const mentionedUserIds = [actor.user]
  const hash = createHash('sha256').update(JSON.stringify(['app-text-v1', text, mentionedUserIds])).digest('hex')
  const newTurn = () => {
    const patch = { eventId: `$provider-${randomUUID()}`, requestHash: hash }
    const claim = invoke(patch)
    invoke({ ...patch, operation: 'dispatch', invocationId: claim.invocationId })
    return claim
  }
  const begin = (claim, overrides = {}) => statement('matrix_app_provider_begin',
    [overrides.owner ?? owner, overrides.app ?? app, overrides.version ?? version, claim.invocationId, overrides.hash ?? hash])
  const profile = sql(`select coalesce(to_json(room_context_profile),'null'::json) from atum.apps where id=${q(app)}`).trim()
  const unsupported = newTurn()
  assert.throws(() => sql(begin(unsupported)), /matrix_denied/, 'missing v1 profile refuses before send')
  sql(`update atum.apps set room_context_profile='atum.turn-room/1' where id=${q(app)}`)
  const root = fileURLToPath(new URL('../../', import.meta.url))
  mkdirSync(`${root}/apps/shell/.cache`, { recursive: true })
  const directory = mkdtempSync(`${root}/apps/shell/.cache/matrix-provider-`)
  const bundle = `${directory}/proof.mjs`
  let server
  let built = false
  try {
    const claim = newTurn()
    for (const patch of [{ owner: peer }, { app: randomUUID() }, { version: randomUUID() }, { hash: 'f'.repeat(64) }]) {
      assert.throws(() => sql(begin(claim, patch)), /matrix_denied/)
    }
    for (const mutation of [
      `update atum.principals set state='suspended' where id=${q(owner)}`,
      `update atum.principals set state='suspended' where id=${q(actor.agent)}`,
      `update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second' where id=${q(actor.executor)}`,
      `update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second' where fence=${q(claim.invocationId)}`,
      `update atum.app_installations set link_epoch=link_epoch+1 where id=${q(actor.binding.installationId)}`,
      `update atum.apps set room_context_profile='atum.turn-room/2' where id=${q(app)}`,
      `update atum.apps set status='disabled', disabled_at=clock_timestamp(), disabled_reason='fixture' where id=${q(app)}`,
    ]) {
      // Failure closes this connection/transaction; no fixture authority is changed.
      assert.throws(() => sql(begin(claim).replace('begin;', `begin; ${mutation};`)), /matrix_denied/)
    }
    const competing = await Promise.all([queryAsync(begin(claim)), queryAsync(begin(claim))])
    assert.equal(competing.filter(result => result.code === 0).length, 1, JSON.stringify(competing))
    assert.match(competing.find(result => result.code !== 0).stderr, /matrix_denied/)
    const grant = JSON.parse(competing.find(result => result.code === 0).stdout.trim())
    assert.deepEqual(Object.keys(grant).sort(), ['installationId', 'linkEpoch', 'subjectId', 'validForMs'])
    assert.ok(Number.isSafeInteger(grant.validForMs) && grant.validForMs > 0 && grant.validForMs <= 120000)
    assert.equal(grant.installationId, actor.binding.installationId)
    assert.equal(grant.linkEpoch, actor.binding.linkEpoch)
    assert.match(grant.subjectId, /^ps_/)
    assert.throws(() => sql(begin(claim)), /matrix_denied/)
    const pendingPatch = { eventId: '$provider-not-dispatched', requestHash: hash }
    const pending = invoke(pendingPatch)
    assert.throws(() => sql(begin(pending)), /matrix_denied/)
    console.log('Matrix provider SQL: exact owner/app/version/hash, active scope, expiry, v1-only and competing-send fence PASS')

    // Resolve the existing test toolchain, not a new product dependency.
    const require = createRequire(import.meta.url)
    const fromVitest = createRequire(require.resolve('vitest', { paths: [`${root}/apps/shell`] }))
    const fromVite = createRequire(fromVitest.resolve('vite'))
    const { build } = fromVite('esbuild')
    await build({ stdin: { contents: `export { matrixDomainHandler, MatrixAuthorityError } from './matrix-authority';
      export { matrixAppTurn } from './matrix-app-turn';`, resolveDir: `${root}/apps/shell/src/lib`, loader: 'ts' },
      outfile: bundle, platform: 'node', target: 'node24', format: 'esm', bundle: true, packages: 'external',
      tsconfig: `${root}/apps/shell/tsconfig.json`, plugins: [{ name: 'server-only-fixture', setup(builder) {
        builder.onResolve({ filter: /^server-only$/ }, () => ({ path: 'server-only', namespace: 'fixture' }))
        builder.onLoad({ filter: /.*/, namespace: 'fixture' }, () => ({ contents: 'export {}' }))
      } }] })
    built = true
    const { matrixDomainHandler, MatrixAuthorityError, matrixAppTurn } = await import(pathToFileURL(bundle).href)
    const received = []
    server = createServer(async (req, res) => {
      const chunks = []; for await (const chunk of req) chunks.push(chunk)
      const body = JSON.parse(Buffer.concat(chunks).toString())
      received.push({ body, authorization: req.headers.authorization })
      const complete = { message_id: 'provider-message-not-the-invocation', text: 'Provider fixture answered explicit text' }
      res.writeHead(200, { 'content-type': 'text/event-stream', 'atum-protocol-version': '0' })
      res.end(`event: message.complete\ndata: ${JSON.stringify(complete)}\n\n`)
    })
    server.listen(0, '127.0.0.1'); await once(server, 'listening')
    const runtime = { kind: 'remote', appId: app, appVersionId: version, roomProfile: 'atum.turn-room/1',
      baseUrl: new URL(`http://127.0.0.1:${server.address().port}`), token: 'fixture-provider-only' }
    const rpcTrace = []
    const rpc = async (name, args) => {
      const values = name === 'matrix_resolve_principal' ? [args.p_issuer, args.p_subject]
        : name === 'matrix_app_provider_mas_binding' ? [args.p_owner, args.p_app, args.p_invocation]
        : [args.p_owner, args.p_app, args.p_version, args.p_invocation, args.p_request_hash]
      assert.ok(['matrix_resolve_principal', 'matrix_app_provider_mas_binding', 'matrix_app_provider_begin'].includes(name))
      const result = await queryAsync(statement(name, values))
      rpcTrace.push({ name, code: result.code, error: result.stderr, now: Date.now(),
        value: result.code === 0 ? JSON.parse(result.stdout.trim()) : null })
      if (result.code !== 0) throw new MatrixAuthorityError(/matrix_denied/.test(result.stderr) ? 403 : 503)
      return JSON.parse(result.stdout.trim())
    }
    const subject = sql(`select to_json(subject) from atum.principal_identities where principal=${q(owner)} and issuer='https://mas.example.test'`).trim()
    const deliver = matrixAppTurn(rpc, async () => runtime)
    const handle = matrixDomainHandler({ issuer: 'https://mas.example.test', nativeClientId: 'native' }, {
      introspect: async () => ({ active: true, client_id: 'native', token_type: 'access_token', sub: JSON.parse(subject),
        scope: 'openid', nbf: Date.now()/1000-10, exp: Date.now()/1000+3600 }),
      session: async () => { throw Error('turn must not issue MAS credentials') },
      userStatus: async binding => {
        rpcTrace.push({ name: 'mas.userStatus', binding })
        assert.deepEqual(binding, { issuer: 'https://mas.example.test', masUser: actor.mas })
        return 'active'
      },
    }, rpc, undefined, undefined, { enabled: () => true, knownAppId: () => app,
      resolveVersion: async () => ({ appId: app, appVersionId: version }), turn: async (...args) => {
        try { return await deliver(...args) }
        catch (error) { rpcTrace.push({ deliveryError: String(error.stack) }); throw error }
      } })
    const real = newTurn()
    const send = () => handle(new Request('https://api.fixture/turns', { method: 'POST',
      headers: { authorization: 'Bearer fixture-domain-only', 'content-type': 'application/json' },
      body: JSON.stringify({ invocationId: real.invocationId, text, mentionedUserIds }) }), { kind: 'app-proxy', slug: 'river', action: 'turn' })
    const responses = await Promise.all([send(), send()])
    assert.deepEqual(responses.map(r => r.status).sort(), [200, 403], JSON.stringify(rpcTrace))
    assert.deepEqual(await responses.find(r => r.status === 200).json(), { text: 'Provider fixture answered explicit text' })
    assert.equal(received.length, 1)
    const bindings = rpcTrace.filter(entry => entry.name === 'matrix_app_provider_mas_binding')
    const activeBindings = bindings.filter(entry => entry.code === 0)
    const statuses = rpcTrace.filter(entry => entry.name === 'mas.userStatus')
    assert.ok(activeBindings.length >= 1, JSON.stringify(rpcTrace))
    assert.equal(statuses.length, activeBindings.length, JSON.stringify(rpcTrace))
    assert.ok(activeBindings.every(entry => entry.value?.masUser === actor.mas && entry.value?.agentPrincipal === actor.agent))
    assert.ok(statuses.every(entry => entry.binding?.masUser === actor.mas))
    const expected = { profile: 'atum.turn-room/1', turn_id: real.invocationId, conversation_id: real.invocationId,
      subject: { subject_id: grant.subjectId, installation_id: grant.installationId, link_epoch: grant.linkEpoch, locale: 'vi', display_name: 'Atum user' },
      invocation: { kind: 'mention', text }, quote: null,
      context: { channel: 'atum', client: 'desktop', room: { policy: 'addressed_only' }, capabilities: { version: 1, enabled: [] } } }
    assert.deepEqual(received[0], { body: expected, authorization: 'Bearer fixture-provider-only' })
    assert.ok(!JSON.stringify(received).includes(owner) && !JSON.stringify(received).includes(input.roomId)
      && !JSON.stringify(received).includes(actor.user))
    assert.equal((await send()).status, 403)
    console.log('Matrix provider seam: actual SQL + MAS-domain handler + shared HTTP/SSE; competing requests produce exactly one privacy-minimal provider call PASS')
  } finally {
    if (server) { server.closeAllConnections(); await new Promise(resolve => server.close(resolve)) }
    if (built) unlinkSync(bundle)
    rmdirSync(directory)
    sql(`update atum.apps set room_context_profile=${q(JSON.parse(profile))} where id=${q(app)}`)
  }
}
