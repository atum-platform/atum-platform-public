import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import type { IncomingMessage, ServerResponse } from 'node:http';
import { createServer } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  configuredConnectionTransports,
  connectionTransportConfig,
  readBridgeBinding,
} from './connection-transport.ts';
import { BoundaryError, connectionServices, bridgeVersion } from './connection-device-flow.ts';

const validBinding = {
  owner: '10000000-0000-4000-8000-000000000001',
  agent: '20000000-0000-4000-8000-000000000002',
  computer: '30000000-0000-4000-8000-000000000003',
  incarnation: '40000000-0000-4000-8000-000000000004',
  generation: 7,
  audience: 'owner',
  desired: 'running',
  runtime: 'hermes',
  state: 'active',
} as const;

async function withLocalBridge(
  handler: (req: IncomingMessage, rawBody: string, res: ServerResponse) => void,
  run: (transport: ReturnType<typeof configuredConnectionTransports>) => Promise<void>,
) {
  const dir = mkdtempSync(join(tmpdir(), 'shell-conn-transport-'));
  const cert = join(dir, 'cert.pem');
  const key = join(dir, 'key.pem');
  const credential = join(dir, 'credential');
  let server: ReturnType<typeof createServer> | undefined;
  try {
    execFileSync(
      'openssl',
      ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', key, '-out', cert, '-days', '1',
        '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost'],
      { stdio: 'ignore' },
    );
    writeFileSync(credential, 'synthetic_shell_credential_1234567890', { mode: 0o600 });
    server = createServer(
      { cert: readFileSync(cert), key: readFileSync(key), ca: readFileSync(cert), requestCert: true, rejectUnauthorized: true },
      async (req, res) => {
        const chunks: Buffer[] = [];
        for await (const chunk of req) chunks.push(Buffer.from(chunk));
        handler(req, Buffer.concat(chunks).toString('utf8'), res);
      },
    );
    server.listen(0, 'localhost');
    await once(server, 'listening');
    const address = server.address() as { port: number };
    const url = `https://localhost:${address.port}`;
    const transport = configuredConnectionTransports(connectionTransportConfig({
      ATUM_HOST_BRIDGE_URL: url,
      ATUM_G14_URL: url,
      ATUM_SHELL_MTLS_CERT_FILE: cert,
      ATUM_SHELL_MTLS_KEY_FILE: key,
      ATUM_HOST_BRIDGE_CA_FILE: cert,
      ATUM_SHELL_BRIDGE_CREDENTIAL_FILE: credential,
    }));
    try {
      await run(transport);
    } finally {
      transport.destroy();
    }
  } finally {
    if (server) await new Promise<void>(resolve => server!.close(() => resolve()));
    rmSync(dir, { recursive: true, force: true });
  }
}

test('missing configuration fails closed before any request or registration',()=>{
 assert.throws(()=>connectionTransportConfig({}),BoundaryError);
 assert.throws(()=>connectionServices(),BoundaryError);
});
test('bridge refuses absent version and malformed owner bindings',async()=>{
 for(const response of [Response.json({data:{}}),Response.json({contract_version:'wrong',data:{}})]){
  await assert.rejects(readBridgeBinding(response),BoundaryError);
 }
});
test('configuration refuses insecure URLs and embedded credentials',()=>{
 for(const url of ['http://bridge.test','https://user:password@bridge.test','https://bridge.test/?token=x']){
  assert.throws(()=>connectionTransportConfig({ATUM_HOST_BRIDGE_URL:url}),BoundaryError);
 }
});
test('versioned W3 authority refusals stay denied, unknown responses stay unavailable',async()=>{
  const response=(status:number,code:string,version=bridgeVersion)=>Response.json({contract_version:version,
    error:{kind:'refused',code,retryable:false}},{status,headers:{'X-Atum-Contract-Version':version}});
  for(const code of ['credential_denied','runtime_stale','runtime_ineligible','binding_denied'])
    await assert.rejects(readBridgeBinding(response(403,code)),error=>error instanceof BoundaryError && error.status===403);
  for(const r of [response(503,'authority_unavailable'),response(403,'unknown'),response(403,'runtime_stale','wrong')])
    await assert.rejects(readBridgeBinding(r),error=>error instanceof BoundaryError && error.status===503);
});

test('checkRuntime sends payment-authority host profile header, contract version, bearer, and empty object body', async () => {
  const seen: Array<{ method: string | undefined; url: string | undefined; headers: IncomingMessage['headers']; body: string }> = [];
  await withLocalBridge(
    (req, rawBody, res) => {
      seen.push({ method: req.method, url: req.url, headers: req.headers, body: rawBody });
      res.setHeader('X-Atum-Contract-Version', bridgeVersion);
      res.setHeader('content-type', 'application/json');
      if (req.url === '/v1/runtime/credential/check') {
        res.end(JSON.stringify({ contract_version: bridgeVersion, data: { ...validBinding, extra: 'ignored' } }));
        return;
      }
      res.end(JSON.stringify({ contract_version: bridgeVersion, data: { ok: true } }));
    },
    async (transport) => {
      const binding = await transport.checkRuntime('rt_cred_abc123-XYZ_9');
      assert.deepEqual(binding, validBinding);

      await transport.control('drain', { owner: validBinding.owner, requestId: validBinding.agent });
      await transport.control('resume', { owner: validBinding.owner, requestId: validBinding.agent });
    },
  );

  assert.equal(seen.length, 3);
  const [checkReq, drainReq, resumeReq] = seen;
  assert.ok(checkReq && drainReq && resumeReq);
  assert.equal(checkReq.method, 'POST');
  assert.equal(checkReq.url, '/v1/runtime/credential/check');
  assert.equal(checkReq.body, '{}');
  assert.equal(checkReq.headers['x-atum-host-profile'], 'atum.payment-authority/1');
  assert.equal(checkReq.headers['x-atum-contract-version'], bridgeVersion);
  assert.equal(checkReq.headers.authorization, 'Bearer rt_cred_abc123-XYZ_9');

  // Shell control and supervisor resume routes remain unchanged (no host-profile header).
  assert.equal(drainReq.url, '/v1/shell/drain');
  assert.equal(drainReq.headers['x-atum-host-profile'], undefined);
  assert.equal(resumeReq.url, '/v1/supervisor/resume');
  assert.equal(resumeReq.headers['x-atum-host-profile'], undefined);
});

test('checkRuntime preserves 401/403/503 status mapping and binding validation', async () => {
  let requests = 0;
  let nextResponse: { status: number; version?: string; body: unknown } = {
    status: 200,
    version: bridgeVersion,
    body: { contract_version: bridgeVersion, data: validBinding },
  };

  await withLocalBridge(
    (_req, _rawBody, res) => {
      requests += 1;
      res.statusCode = nextResponse.status;
      if (nextResponse.version !== undefined) {
        res.setHeader('X-Atum-Contract-Version', nextResponse.version);
      }
      res.setHeader('content-type', 'application/json');
      res.end(JSON.stringify(nextResponse.body));
    },
    async (transport) => {
      for (const badCredential of ['', 'bad token', 'bad:token', 'x'.repeat(8193)]) {
        await assert.rejects(
          transport.checkRuntime(badCredential),
          error => error instanceof BoundaryError && error.status === 401,
        );
      }
      assert.equal(requests, 0, 'invalid runtime credentials must fail with 401 before any bridge call');

      for (const status of [401, 403]) {
        nextResponse = {
          status,
          version: bridgeVersion,
          body: {
            contract_version: bridgeVersion,
            error: { kind: 'refused', code: 'credential_denied', retryable: false },
          },
        };
        await assert.rejects(
          transport.checkRuntime('valid_runtime_cred_1'),
          error => error instanceof BoundaryError && error.status === 403,
        );
      }

      nextResponse = {
        status: 503,
        version: bridgeVersion,
        body: {
          contract_version: bridgeVersion,
          error: { kind: 'unavailable', code: 'authority_unavailable', retryable: true },
        },
      };
      await assert.rejects(
        transport.checkRuntime('valid_runtime_cred_2'),
        error => error instanceof BoundaryError && error.status === 503,
      );

      for (const invalidBinding of [
        { ...validBinding, owner: 'not-a-uuid' },
        { ...validBinding, generation: -1 },
        { ...validBinding, audience: 'company' },
        { ...validBinding, runtime: 'other' },
        { ...validBinding, state: 'stopped' },
        { ...validBinding, desired: 'stopped' },
      ]) {
        nextResponse = {
          status: 200,
          version: bridgeVersion,
          body: { contract_version: bridgeVersion, data: invalidBinding },
        };
        await assert.rejects(
          transport.checkRuntime('valid_runtime_cred_3'),
          error => error instanceof BoundaryError && error.status === 503,
        );
      }
    },
  );
});
