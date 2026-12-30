// @vitest-environment node
import { readFileSync } from 'node:fs';
import { createHash, X509Certificate } from 'node:crypto';
import { APPLE_ROOT_CA_G3 } from '@/lib/apple/root-ca';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { Environment, NotificationTypeV2, VerificationException, VerificationStatus } from '@apple/app-store-server-library';
import { appleEnvironment, appleNotifications, appleRpcError, applePurchases, appleTransactionResponse, appleVerifier, type AppleEnvironment, type AppleResource, type AppleVerifier } from '@/lib/apple-purchases';
import { MatrixAuthorityError, matrixDomainHandler, type MasAuthority, type Rpc } from '@/lib/matrix-authority';

vi.mock('server-only', () => ({}));
const state = vi.hoisted(() => ({ handler: vi.fn() }));
vi.mock('@/lib/matrix-domain-server', () => ({ handleMatrixDomain: (...args: unknown[]) => state.handler(...args),
  handleAppleNotifications: (...args: unknown[]) => state.handler(...args) }));
import * as products from './route';
import * as account from '../account-token/route';
import * as transactions from '../transactions/route';
import * as notifications from '@/app/api/payments/apple/notifications/route';
afterEach(() => vi.clearAllMocks());
const root = new URL('../../../../../../../../../../spec/mobile-purchases/v1/fixtures/', import.meta.url);
const fixture = (name: string): any => JSON.parse(readFileSync(new URL(name, root), 'utf8'));
// v1.3 wire projection of the frozen internal/RPC fixtures.
const publicResponse = (value: any): any => {
  const result = structuredClone(value);
  if (Array.isArray(result.products)) result.products = result.products.map(({paidMicroProtons,bonusMicroProtons,...p}: any) =>
    ({...p,microProtons:paidMicroProtons+bonusMicroProtons}));
  if (result.credited) result.credited = {microProtons:result.credited.paidMicroProtons+result.credited.bonusMicroProtons};
  if (result.balances) result.balances = {available:result.balances.available,held:result.balances.held};
  return result;
};
const owner = { issuer: 'https://mas.example/', subject: 'owner', principal: '20000000-0000-4000-8000-000000000001' };
const req = (path: string, body?: unknown, authorized = true) => new Request(`https://api.example${path}`, {
  method: body === undefined ? 'GET' : 'POST', headers: { 'X-Atum-Wallet-Projection': '1.3', ...(authorized ? { authorization: 'Bearer test-only' } : {}),
    ...(body === undefined ? {} : { 'content-type': 'application/json' }) }, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
});
const base = '/api/matrix/v1/store/apple/';
function setup(answer: unknown, decoded: any = fixture('transaction.facts.json').transaction, environment: AppleEnvironment = 'sandbox') {
  const calls: { name: string; args: Record<string, unknown> }[] = [];
  const rpc: Rpc = async (name, args) => { calls.push({ name, args }); return name==='apple_purchase_context'?{environment,sandboxAllowed:true}:typeof answer === 'function' ? answer(name,args) : answer; };
  const verify: AppleVerifier = { verifyAndDecodeTransaction: vi.fn(async () => decoded), verifyAndDecodeNotification: vi.fn(async () => ({
    notificationUUID: 'a0000000-0000-4000-8000-000000000001', notificationType: 'ONE_TIME_CHARGE', signedDate: 1791200000000,
    data: { environment: Environment.SANDBOX, bundleId: 'com.atum.mobile', appAppleId: 6819235537, signedTransactionInfo: 'a.b.c' },
  } as any)) };
  const domain = applePurchases(rpc, () => environment, () => verify);
  const config = { issuer: owner.issuer, nativeClientId: 'native', iosDomainClientId: 'ios-domain' };
  const mas = { introspect: async () => ({ active: true, client_id: 'ios-domain', sub: owner.subject,
    token_type: 'access_token', scope: 'openid', nbf: Date.now()/1000-10, exp: Date.now()/1000 + 3600 }), userStatus: async () => 'active' } as unknown as MasAuthority;
  const authRpc: Rpc = async (name,args) => name.startsWith('matrix_resolve_principal') ? owner : rpc(name,args);
  const handle = matrixDomainHandler(config,mas,authRpc,undefined,undefined,undefined,undefined,() => {},undefined,undefined,
    undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,undefined,domain);
  state.handler.mockImplementation((request: Request, resource: AppleResource) => handle(request,resource));
  return { domain, rpc, calls, verify, handle };
}
it('routes expose only their frozen method and delegate to the existing native authority', async () => {
  state.handler.mockResolvedValue(new Response('{}'));
  for (const [module, action, method] of [[products,'products','GET'],[account,'account-token','GET'],[transactions,'transactions','POST']] as const) {
    const request = req(base+action, method === 'POST' ? fixture('transaction.request.json') : undefined);
    await (module as any)[method](request);
    expect(state.handler).toHaveBeenLastCalledWith(request,{ kind:'apple-purchases',action });
    expect(Object.keys(module).filter(k => /^[A-Z]+$/u.test(k))).toEqual([method]);
    expect(module.runtime).toBe('nodejs'); expect(module.dynamic).toBe('force-dynamic');
  }
  const request = req('/api/payments/apple/notifications',fixture('notification.request.json'),false);
  await notifications.POST(request); expect(state.handler).toHaveBeenLastCalledWith(request);
});
it.each(['products-open.response.json','products-closed.response.json'])('produces d1 %s through MAS authority', async file => {
  setup(fixture(file), undefined, fixture(file).environment); const response = await products.GET(req(base+'products'));
  expect(response.status).toBe(200); expect(await response.json()).toEqual(publicResponse(fixture(file)));
  expect(response.headers.get('cache-control')).toContain('no-store');
});
it('rejects the malformed product fixture rather than exposing it', async () => {
  setup(fixture('products-wrong-product-id.response.json'));
  const response = await products.GET(req(base+'products')); expect(response.status).toBe(503);
  expect(await response.json()).toEqual({error:'matrix_503',details:{reason:'unavailable'}});
});
it('passes verified prorated refund facts to the existing V2 RPC', async () => {
  const facts = { ...fixture('transaction.facts.json').transaction, revocationDate: 1791200000000,
    revocationType: 'REFUND_PRORATED', revocationPercentage: 40000 };
  const f = setup({ recorded: true }, facts);
  const original = await f.verify.verifyAndDecodeNotification('a.b.c');
  vi.mocked(f.verify.verifyAndDecodeNotification).mockResolvedValue({ ...original, notificationType: NotificationTypeV2.REFUND });
  const response = await appleNotifications(req('/api/payments/apple/notifications', fixture('notification.request.json'), false),
    f.rpc, () => 'sandbox', () => f.verify);
  expect(response.status).toBe(200);
  expect(f.calls[0]).toMatchObject({ name: 'apple_record_transaction_v12', args: {
    p_transaction: { revocationType: 'REFUND_PRORATED', revocationPercentage: 40000 },
    p_notification: { notificationType: 'REFUND' },
  } });
});
it('server token belongs to the resolved principal and exact environment', async () => {
  const f=setup(fixture('account-token.response.json')); const response=await account.GET(req(base+'account-token'));
  expect(response.status).toBe(200);expect(await response.json()).toEqual(fixture('account-token.response.json'));
  expect(f.calls).toEqual([{name:'apple_purchase_context',args:{p_owner:owner.principal,p_server_environment:'sandbox'}},{name:'apple_account_token',args:{p_owner:owner.principal,p_environment:'sandbox'}}]);
});
it.each(['transaction-credited.response.json','transaction-replayed.response.json','transaction-needs-support.response.json'])('produces d1 %s only after RPC completion', async file => {
  const f=setup(fixture(file));const response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
  expect(response.status).toBe(200);expect(await response.json()).toEqual(publicResponse(fixture(file)));
  expect(f.calls[0]?.name).toBe('apple_record_transaction_v12');expect(f.calls[0]?.args.p_caller).toBe(owner.principal);
  expect((f.calls[0]?.args.p_transaction as any).appAccountToken).toBe(fixture('transaction.facts.json').transaction.appAccountToken);
  expect(JSON.stringify(f.calls)).not.toContain('signedTransaction');
});
it('a missing account token is refused for credit through a durable needs_support outcome', async () => {
  const f=setup(fixture('transaction-needs-support.response.json'),fixture('transaction-without-account-token.facts.json').transaction);
  const response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
  expect(response.status).toBe(200);expect(await response.json()).toEqual(fixture('transaction-needs-support.response.json'));
  expect((f.calls[0]?.args.p_transaction as any).appAccountToken).toBeNull();
});
it.each(['transaction-wrong-bundle.facts.json','transaction-xcode-to-sandbox.facts.json','transaction-sandbox-to-production.facts.json'])('refuses %s before any ledger RPC', async file => {
  const facts=fixture(file);const f=setup(fixture('transaction-credited.response.json'),facts.transaction);
  const environment=facts.serverEnvironment==='Production'?'production':'sandbox';
  const domain=applePurchases(f.rpc,()=>environment,()=>f.verify);
  await expect(domain(owner,req(base+'transactions',fixture('transaction.request.json')),{kind:'apple-purchases',action:'transactions'}))
    .rejects.toMatchObject({status:file.includes('bundle')?422:409});expect(f.calls).toHaveLength(0);
});
it('Xcode is not a server environment, and local testing returns 409 without invoking a bypass verifier', async () => {
  expect(()=>appleEnvironment({ATUM_APPLE_ENVIRONMENT:fixture('transaction-xcode-server.facts.json').serverEnvironment})).toThrow();
  for(const environment of ['Xcode','LocalTesting']) {
    const f=setup(null);const jws='e30.'+Buffer.from(JSON.stringify({environment})).toString('base64url')+'.c2ln';
    const response=await transactions.POST(req(base+'transactions',{signedTransaction:jws}));
    expect(response.status).toBe(409);expect(await response.json()).toEqual(fixture('error-environment-mismatch.response.json'));
    expect(f.verify.verifyAndDecodeTransaction).not.toHaveBeenCalled();
  }
});
it('never accepts a caller-named principal or extras, malformed body, or JWS larger than 16 KiB', async () => {
  for(const body of [fixture('transaction-names-principal.request.json'),{},null,{signedTransaction:'a.b.c',environment:'sandbox'},
    {signedTransaction:'a'.repeat(16384)+'.b.c'},{signedTransaction:'invalid'}]) {
    const f=setup(null);const response=await transactions.POST(req(base+'transactions',body));
    expect(response.status).toBe(400);expect(f.calls).toHaveLength(0);expect(f.verify.verifyAndDecodeTransaction).not.toHaveBeenCalled();
  }
});
it('auth failure reaches neither verifier nor purchase RPC', async () => {
  const f=setup(null);expect((await transactions.POST(req(base+'transactions',fixture('transaction.request.json'),false))).status).toBe(401);
  expect(f.calls).toHaveLength(0);expect(f.verify.verifyAndDecodeTransaction).not.toHaveBeenCalled();
});
it.each([[VerificationStatus.INVALID_ENVIRONMENT,409,'environment_mismatch'],[VerificationStatus.INVALID_APP_IDENTIFIER,422,'wrong_bundle'],
  [VerificationStatus.INVALID_CERTIFICATE,422,'invalid_signature'],[VerificationStatus.RETRYABLE_VERIFICATION_FAILURE,503,'unavailable']])
('maps official verifier status %s without leaking signed data',async (status,http,reason)=>{
  const f=setup(null);vi.mocked(f.verify.verifyAndDecodeTransaction).mockRejectedValue(new VerificationException(status as VerificationStatus));
  const response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
  expect(response.status).toBe(http);expect(await response.json()).toEqual({error:`matrix_${http}`,details:{reason}});expect(f.calls).toHaveLength(0);
});
it('real Apple verifier refuses the illustrative JWS fixture; it is not cryptographic evidence', async () => {
  await expect(appleVerifier('sandbox').verifyAndDecodeTransaction(fixture('transaction.request.json').signedTransaction)).rejects.toBeInstanceOf(VerificationException);
});
it('never emits finish on a failed commit or invalid/missing-finish database result',async()=>{
  for(const answer of [()=>{throw Error('private database detail');},fixture('transaction-without-finish.response.json'),{state:'guessed'}]) {
    setup(answer);const response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
    expect(response.status).toBe(503);expect(await response.json()).toEqual({error:'matrix_503',details:{reason:'unavailable'}});
  }
  expect(()=>appleTransactionResponse(fixture('transaction-without-finish.response.json'))).toThrow();
});
it('records V2 through the same atomic credit RPC, with no caller; acknowledges only after it resolves',async()=>{
  let commit!: (value:unknown)=>void; const f=setup(()=>new Promise(resolve=>{commit=resolve;}));
  let settled=false;const pending=appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),f.rpc,()=> 'sandbox',()=> f.verify).then(r=>{settled=true;return r;});
  await vi.waitFor(()=>expect(f.calls).toHaveLength(1));expect(settled).toBe(false);
  expect(f.calls[0]?.args.p_caller).toBeNull();expect(f.calls[0]?.args.p_notification).toMatchObject({notificationType:'ONE_TIME_CHARGE'});
  commit({recorded:true});expect((await pending).status).toBe(200);
});
it.each(['TEST','REFUND','REFUND_REVERSED','REFUND_DECLINED','CONSUMPTION_REQUEST','UNKNOWN'])('persists %s for Phase 1 without external API calls',async type=>{
  const f=setup({recorded:true});const original=await f.verify.verifyAndDecodeNotification('a.b.c');
  vi.mocked(f.verify.verifyAndDecodeNotification).mockResolvedValue({...original,notificationType:type} as any);
  const response=await appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),f.rpc,()=> 'sandbox',()=> f.verify);
  expect(response.status).toBe(200);expect(f.calls[0]?.args.p_notification).toMatchObject({notificationType:type});
});
it('V2 database failure returns 503 so Apple retries; no guessed 200',async()=>{
  const f=setup(()=>{throw Error('private SQL');});
  expect((await appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),f.rpc,()=> 'sandbox',()=> f.verify)).status).toBe(503);
});
it('unset configuration fails closed and sandbox cannot target the production runtime/project',()=>{
  for(const env of [{},{ATUM_APPLE_ENVIRONMENT:'Xcode'},
    {ATUM_APPLE_ENVIRONMENT:'sandbox',NEXT_PUBLIC_SUPABASE_URL:'https://fixtureprojectref000.supabase.co'}]) expect(()=>appleEnvironment(env)).toThrow();
});
it('closed checkout denies token issuance in the frozen error envelope',async()=>{
  setup(()=>{throw new MatrixAuthorityError(403,undefined,undefined,undefined,'checkout_closed');});
  const response=await account.GET(req(base+'account-token'));expect(response.status).toBe(403);
  expect(await response.json()).toEqual({error:'matrix_403',details:{reason:'checkout_closed'}});
});
it('both signed fields honor d1 16 KiB limits and reject extra notification fields',async()=>{
  for(const body of [{signedPayload:'a'.repeat(16384)+'.b.c'},{...fixture('notification.request.json'),principal:owner.principal}]) {
    const f=setup({recorded:true});
    const response=await appleNotifications(req('/api/payments/apple/notifications',body,false),f.rpc,()=> 'sandbox',()=> f.verify);
    expect(response.status).toBe(400);expect(f.calls).toHaveLength(0);expect(f.verify.verifyAndDecodeNotification).not.toHaveBeenCalled();
  }
});

it('the deployed embedded trust anchor is the pinned Apple Root CA G3',()=>{
  const der=Buffer.from(APPLE_ROOT_CA_G3,'base64');const certificate=new X509Certificate(der);
  expect(createHash('sha256').update(der).digest('hex')).toBe('63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179');
  expect(certificate.ca).toBe(true);expect(certificate.subject).toContain('Apple Root CA - G3');
});
const unsignedJws=(value:unknown)=>'e30.'+Buffer.from(JSON.stringify(value)).toString('base64url')+'.c2ln';
it('production selects the Sandbox verifier only after checking the hinted token owner',async()=>{
  const calls: Array<{name:string,args:Record<string,unknown>}>=[];
  const facts=fixture('transaction.facts.json').transaction;
  const verify=vi.fn(async()=>facts);
  const chooser=vi.fn(()=>({verifyAndDecodeTransaction:verify,verifyAndDecodeNotification:vi.fn()}));
  const domain=applePurchases(async(name,args)=>{calls.push({name,args});return name==='apple_sandbox_eligible'?true:JSON.parse(readFileSync(new URL('../../../../../../../../../../spec/mobile-purchases/v1.2/fixtures/sandbox-credited.response.json',import.meta.url),'utf8'));},()=> 'production',chooser);
  const response=await domain(owner,req(base+'transactions',{signedTransaction:unsignedJws(facts)}),{kind:'apple-purchases',action:'transactions'});
  expect(response).toMatchObject({state:'credited',credited:{microProtons:100000000000}});
  expect(calls[0]).toEqual({name:'apple_sandbox_eligible',args:{p_owner:null,p_token:facts.appAccountToken}});
  expect(chooser).toHaveBeenCalledWith('sandbox');
  expect(calls[1]).toMatchObject({name:'apple_record_transaction_v12',args:{p_server_environment:'production',p_environment:'sandbox',p_caller:owner.principal}});
});
it('production refuses an ineligible Sandbox owner before selecting any verifier',async()=>{
  const chooser=vi.fn();const facts=fixture('transaction.facts.json').transaction;
  const domain=applePurchases(async()=>false,()=> 'production',chooser);
  await expect(domain(owner,req(base+'transactions',{signedTransaction:unsignedJws(facts)}),{kind:'apple-purchases',action:'transactions'}))
    .rejects.toMatchObject({status:409,reason:'environment_mismatch'});
  expect(chooser).not.toHaveBeenCalled();
});
it('the closed cap error never returns finish and Production uses its own verifier without Sandbox admission',async()=>{
  const facts={...fixture('transaction.facts.json').transaction,environment:Environment.PRODUCTION};
  const chooser=vi.fn(()=>({verifyAndDecodeTransaction:async()=>facts,verifyAndDecodeNotification:vi.fn()}));
  const rpc=vi.fn(async()=>{throw new MatrixAuthorityError(403,undefined,undefined,undefined,'sandbox_cap_exceeded');});
  const domain=applePurchases(rpc,()=> 'production',chooser);
  await expect(domain(owner,req(base+'transactions',{signedTransaction:unsignedJws(facts)}),{kind:'apple-purchases',action:'transactions'}))
    .rejects.toMatchObject({status:403,reason:'sandbox_cap_exceeded'});
  expect(chooser).toHaveBeenCalledWith('production');expect(rpc.mock.calls).toHaveLength(1);
});
it('production verifies a Sandbox TEST notice as metadata only without a token or credit',async()=>{
  const note={notificationUUID:'43600000-0000-4000-8000-000000000099',notificationType:'TEST',signedDate:1791200000000,
    data:{environment:Environment.SANDBOX,bundleId:'com.atum.mobile',appAppleId:6819235537}};
  const verifier={verifyAndDecodeTransaction:vi.fn(),verifyAndDecodeNotification:vi.fn(async()=>note)};
  const chooser=vi.fn(()=>verifier),rpc=vi.fn(async()=>({recorded:true}));
  const response=await appleNotifications(req('/api/payments/apple/notifications',{signedPayload:unsignedJws(note)},false),rpc,()=> 'production',chooser);
  expect(response.status).toBe(200);expect(chooser).toHaveBeenCalledWith('sandbox');
  expect(verifier.verifyAndDecodeTransaction).not.toHaveBeenCalled();expect(rpc).toHaveBeenCalledExactlyOnceWith('apple_record_transaction_v12',expect.objectContaining({p_environment:'sandbox',p_server_environment:'production',p_transaction:null}));
});
it('allowlisted production catalogue uses the Sandbox flag; other principals remain closed',async()=>{
  for(const allowed of [true,false]) {
    const catalog=fixture(allowed?'products-open.response.json':'products-closed.response.json');
    const domain=applePurchases(async name=>name==='apple_purchase_context'?{environment:catalog.environment,sandboxAllowed:allowed}:catalog,()=> 'production');
    expect(await domain(owner,req(base+'products'),{kind:'apple-purchases',action:'products'})).toEqual(publicResponse(catalog));
  }
});
it('a Sandbox cap refusal uses the amended native envelope with no finish',async()=>{
  setup(()=>{throw new MatrixAuthorityError(403,undefined,undefined,undefined,'sandbox_cap_exceeded');});
  const response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
  expect(response.status).toBe(403);expect(await response.json()).toEqual(JSON.parse(readFileSync(new URL('../../../../../../../../../../spec/mobile-purchases/v1.2/fixtures/sandbox-cap.response.json',import.meta.url),'utf8')));
});
it('a production Sandbox V2 purchase cannot select a verifier for a non-allowlisted owner',async()=>{
  const facts=fixture('transaction.facts.json').transaction,chooser=vi.fn(),rpc=vi.fn(async()=>false);
  const body={signedPayload:unsignedJws({notificationType:'ONE_TIME_CHARGE',data:{environment:'Sandbox',signedTransactionInfo:unsignedJws(facts)}})};
  const response=await appleNotifications(req('/api/payments/apple/notifications',body,false),rpc,()=> 'production',chooser);
  expect(response.status).toBe(409);expect(chooser).not.toHaveBeenCalled();expect(rpc).toHaveBeenCalledTimes(1);
});
it.each(['verified-app-id-present.facts.json','verified-app-id-absent.facts.json'])('accepts the clarified signed-identity rule: %s',async file=>{
  const verified=JSON.parse(readFileSync(new URL('../../v1.2/fixtures/'+file,root),'utf8'));
  setup(fixture('transaction-credited.response.json'),verified.transaction);
  const response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
  expect(response.status).toBe(200);
});
it('rejects a present wrong appAppleId and d1-incompatible internal pack IDs',async()=>{
  const wrong=JSON.parse(readFileSync(new URL('../../v1.2/fixtures/verified-wrong-app-id.facts.json',root),'utf8'));
  let f=setup(null,wrong.transaction);
  let response=await transactions.POST(req(base+'transactions',fixture('transaction.request.json')));
  expect(response.status).toBe(422);expect(await response.json()).toEqual({error:'matrix_422',details:{reason:'wrong_bundle'}});expect(f.calls).toHaveLength(0);
  f=setup(JSON.parse(readFileSync(new URL('../../v1.2/fixtures/products-hyphenated-pack-id.response.json',root),'utf8')));
  response=await products.GET(req(base+'products'));expect(response.status).toBe(503);
});

it.each([
  ['apple_environment_mismatch', 'P0001', 409, 'environment_mismatch'],
  ['apple_sandbox_cap_exceeded', 'P0001', 403, 'sandbox_cap_exceeded'],
  ['apple_checkout_closed', 'P0001', 403, 'checkout_closed'],
  ['matrix_denied', '42501', 403, 'denied'],
  ['private SQL with account/token details', '55P03', 503, 'unavailable'],
  ['private SQL with account/token details', 'PGRST202', 503, 'unavailable'],
])('logs one redacted notification failure for %s', async (message, code, status, reason) => {
  const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  const f = setup(() => { throw appleRpcError({message, code}); });
  const body = fixture('notification.request.json');
  const response = await appleNotifications(req('/api/payments/apple/notifications', body, false), f.rpc, () => 'sandbox', () => f.verify);
  expect(response.status).toBe(status);
  expect(warn).toHaveBeenCalledExactlyOnceWith(JSON.stringify({event:'atum_apple_notification_failure',
    route:'/api/payments/apple/notifications', reason, postgresCode:code, notificationType:'ONE_TIME_CHARGE'}));
  const line = String(warn.mock.calls[0]?.[0]);
  for (const sensitive of [body.signedPayload, owner.principal, 'private SQL', 'appAccountToken', 'notificationUUID'])
    expect(line).not.toContain(sensitive);
});
it('notification failures before verified decoding log no untrusted type or error text', async () => {
  const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  const f = setup(null);
  vi.mocked(f.verify.verifyAndDecodeNotification).mockRejectedValue(new Error('JWS token account private detail'));
  const response = await appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),f.rpc,()=> 'sandbox',()=>f.verify);
  expect(response.status).toBe(503);
  expect(warn).toHaveBeenCalledExactlyOnceWith(JSON.stringify({event:'atum_apple_notification_failure',
    route:'/api/payments/apple/notifications',reason:'unavailable',postgresCode:null,notificationType:null}));
});
it('logs only a closed type and structural database code for unexpected values', async () => {
  const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  const f = setup(() => { throw appleRpcError({message:'private SQL',code:owner.principal}); });
  const note = await f.verify.verifyAndDecodeNotification('a.b.c');
  vi.mocked(f.verify.verifyAndDecodeNotification).mockResolvedValue({...note,notificationType:owner.principal} as any);
  expect((await appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),f.rpc,()=> 'sandbox',()=>f.verify)).status).toBe(503);
  expect(warn).toHaveBeenCalledExactlyOnceWith(JSON.stringify({event:'atum_apple_notification_failure',
    route:'/api/payments/apple/notifications',reason:'unavailable',postgresCode:null,notificationType:'UNKNOWN'}));
});
it('a successful notification does not log a failure and a broken logger cannot suppress retries', async () => {
  const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
  const f = setup({recorded:true});
  expect((await appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),f.rpc,()=> 'sandbox',()=>f.verify)).status).toBe(200);
  expect(warn).not.toHaveBeenCalled();
  warn.mockImplementation(() => { throw Error('logger failure'); });
  const broken = setup(() => { throw appleRpcError({message:'private SQL',code:'40001'}); });
  expect((await appleNotifications(req('/api/payments/apple/notifications',fixture('notification.request.json'),false),broken.rpc,()=> 'sandbox',()=>broken.verify)).status).toBe(503);
  expect(warn).toHaveBeenCalledTimes(1);
});
it('passes a verified US Sandbox storefront to the capped authority without finishing a support outcome', async () => {
  const facts = {...fixture('transaction.facts.json').transaction,storefront:'USA'};
  const credited = JSON.parse(readFileSync(new URL('../../../../../../../../../../spec/mobile-purchases/v1.2/fixtures/sandbox-credited.response.json',import.meta.url),'utf8'));
  const f = setup(credited, facts);
  expect(await f.domain(owner,req(base+'transactions',fixture('transaction.request.json')),{kind:'apple-purchases',action:'transactions'})).toEqual(publicResponse(credited));
  expect(f.calls[0]?.args.p_transaction).toMatchObject({storefront:'USA'});
});

it('serializes debt and subsequent credit as totals without bucket disclosure', () => {
  const value=fixture('transaction-credited.response.json');
  value.balances={paid:20,earned:0,promo:-100,available:-80,held:0};
  expect(appleTransactionResponse(value,true)).toEqual({...publicResponse(value),balances:{available:-80,held:0}});
  expect(JSON.stringify(appleTransactionResponse(value,true))).not.toMatch(/paid|earned|promo|bonus|rate/i);
});
it.each(['REFUND','REFUND_REVERSED'])('verifies Sandbox %s after allowlist removal, then delegates atomically', async type => {
  const facts=fixture('transaction.facts.json').transaction;
  const decoded={notificationUUID:'a0000000-0000-4000-8000-000000000019',notificationType:type,signedDate:1800000100000,
    data:{environment:Environment.SANDBOX,bundleId:'com.atum.mobile',signedTransactionInfo:'a.b.c'}};
  const jws='e30.'+Buffer.from(JSON.stringify(decoded)).toString('base64url')+'.c2ln';
  const rpc=vi.fn(async()=>({recorded:true}));
  const verifier={verifyAndDecodeTransaction:vi.fn(async()=>facts),verifyAndDecodeNotification:vi.fn(async()=>decoded as any)};
  const chooser=vi.fn(()=>verifier);
  const response=await appleNotifications(req('/api/payments/apple/notifications',{signedPayload:jws},false),rpc,()=> 'production',chooser);
  expect(response.status).toBe(200);expect(await response.json()).toEqual({recorded:true});
  expect(chooser).toHaveBeenCalledWith('sandbox');expect(verifier.verifyAndDecodeTransaction).toHaveBeenCalledOnce();
  expect(rpc).toHaveBeenCalledOnce();expect(rpc).toHaveBeenCalledWith('apple_record_transaction_v12',expect.objectContaining({
    p_environment:'sandbox',p_notification:expect.objectContaining({notificationType:type})}));
});
it('negative held value and unsafe signed totals still fail closed', () => {
  const value=fixture('transaction-credited.response.json');
  for(const balances of [{paid:0,earned:0,promo:-1,available:-1,held:-1},
    {paid:-Number.MAX_SAFE_INTEGER-1,earned:0,promo:0,available:-Number.MAX_SAFE_INTEGER-1,held:0}]) {
    expect(()=>appleTransactionResponse({...value,balances},true)).toThrow(MatrixAuthorityError);
  }
});

it('produces the pinned v1.3 debt response bytes from internal ledger facts', () => {
  const expected=JSON.parse(readFileSync(new URL('../../v1.3/fixtures/credited-debt.json',root),'utf8'));
  expect(appleTransactionResponse({transactionId:'443001',state:'credited',finish:true,
    credited:{paidMicroProtons:80,bonusMicroProtons:20},balances:{paid:60,earned:0,promo:-100,available:-40,held:0}},true)).toEqual(expected);
});

it.each(['products-open.response.json','products-closed.response.json','account-token.response.json',
  'transaction-credited.response.json','transaction-replayed.response.json','transaction-needs-support.response.json'])(
  'preserves exact legacy response bytes without the header: %s', async file => {
    const action=file.startsWith('products')?'products':file.startsWith('account')?'account-token':'transactions';
    const f=setup(fixture(file),undefined,fixture(file).environment ?? 'sandbox');
    const request=req(base+action,action==='transactions'?fixture('transaction.request.json'):undefined);
    request.headers.delete('X-Atum-Wallet-Projection');
    const response=await f.handle(request,{kind:'apple-purchases',action});
    expect(response.status).toBe(200);
    expect(await response.text()).toBe(JSON.stringify(fixture(file)));
  });
it.each([undefined,'1.2','1.30'])('only exact header 1.3 opts in; legacy debt balances stay decodable (%s)', async header => {
  const value=fixture('transaction-credited.response.json');
  value.balances={paid:60,earned:0,promo:-100,available:-40,held:7};
  const f=setup(value);
  const request=req(base+'transactions',fixture('transaction.request.json'));
  if(header===undefined) request.headers.delete('X-Atum-Wallet-Projection');
  else request.headers.set('X-Atum-Wallet-Projection',header);
  const response=await f.handle(request,{kind:'apple-purchases',action:'transactions'});
  expect(response.status).toBe(200);
  expect(await response.json()).toEqual({...value,balances:{available:0,paid:0,earned:0,promo:0,held:7}});
});
it('legacy recovered wallets offset negative buckets without overstating spendable value', () => {
  const value=fixture('transaction-credited.response.json');
  value.balances={paid:60,earned:0,promo:-40,available:20,held:0};
  expect(appleTransactionResponse(value)).toEqual({...value,balances:{available:20,paid:20,earned:0,promo:0,held:0}});
});

describe('storefront eligibility before the payment sheet (opt-in X-Atum-Apple-Storefront)', () => {
  const withStorefront = (path: string, storefront: string) => { const r = req(path); r.headers.set('X-Atum-Apple-Storefront', storefront); return r; };
  const productionOpen = () => ({ ...fixture('products-open.response.json'), environment: 'production' });
  // REQ-ASC-2519-REJECT-01 (0624): every well-formed App Store storefront is eligible on Production.
  it.each([['VNM', true], ['USA', true], ['SGP', true], ['JPN', true]] as const)('Production storefront %s eligible=%s', async (storefront, eligible) => {
    setup(productionOpen(), undefined, 'production');
    const response = await products.GET(withStorefront(base + 'products', storefront));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ ...publicResponse(productionOpen()), checkoutOpen: eligible,
      storefront: { countryCode: storefront, eligible } });
  });
  it('allowlisted Sandbox testers are eligible from any storefront', async () => {
    setup(fixture('products-open.response.json'));
    const response = await products.GET(withStorefront(base + 'products', 'USA'));
    expect(await response.json()).toEqual({ ...publicResponse(fixture('products-open.response.json')),
      storefront: { countryCode: 'USA', eligible: true } });
  });
  it('without the header the frozen legacy shape is unchanged', async () => {
    setup(productionOpen(), undefined, 'production');
    expect(await (await products.GET(req(base + 'products'))).json()).toEqual(publicResponse(productionOpen()));
  });
  it.each(['us', 'VN', 'VNMM', ''])('a malformed storefront header %j is refused', async storefront => {
    const f = setup(productionOpen(), undefined, 'production');
    const response = await products.GET(withStorefront(base + 'products', storefront));
    expect(response.status).toBe(400);
    expect(f.calls.map(c => c.name)).not.toContain('apple_products');
  });
  it.each(['USA', 'VNM', 'GBR'])('a %s Production storefront gets a purchase binding', async storefront => {
    const f = setup(fixture('account-token.response.json'), undefined, 'production');
    const response = await account.GET(withStorefront(base + 'account-token', storefront));
    expect(response.status).toBe(200);
    expect(f.calls.map(c => c.name)).toEqual(['apple_purchase_context', 'apple_account_token']);
  });
  it('a malformed storefront gets no purchase binding', async () => {
    const f = setup(fixture('account-token.response.json'), undefined, 'production');
    const response = await account.GET(withStorefront(base + 'account-token', 'usa'));
    expect(response.status).toBe(400);
    expect(f.calls.map(c => c.name)).not.toContain('apple_account_token');
  });
  it('a closed Production checkout stays closed for an eligible storefront', async () => {
    setup({ ...fixture('products-closed.response.json'), environment: 'production' }, undefined, 'production');
    const response = await products.GET(withStorefront(base + 'products', 'USA'));
    expect(await response.json()).toMatchObject({ checkoutOpen: false, storefront: { countryCode: 'USA', eligible: true } });
  });
});

it('reconciles signed Apple wallet buckets without rounding a large intermediate sum', () => {
  const value = fixture('transaction-credited.response.json');
  for (const sign of [1, -1]) {
    const paid = sign * Number.MAX_SAFE_INTEGER;
    const available = sign * 2;
    const balances = { paid, earned: available, promo: -paid, available, held: 17 };
    expect(appleTransactionResponse({ ...value, balances }, true).balances).toEqual({ available, held: 17 });
    expect(appleTransactionResponse({ ...value, balances }).balances).toEqual({
      available: Math.max(0, available), paid: 0, earned: Math.max(0, available), promo: 0, held: 17,
    });
    expect(() => appleTransactionResponse({ ...value, balances: { ...balances, available: sign } }, true))
      .toThrow(MatrixAuthorityError);
  }
});
