import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { companyStore } from './matrix-company-store.ts';
import { verifyStoreAssertion } from '@atum/store-contract/service-assertion';
const f = JSON.parse(readFileSync(new URL('../../../../spec/company-store/v1/examples.json', import.meta.url), 'utf8'));
const actor = { principal: '42000000-0000-4000-8000-000000000010', issuer: 'https://mas.test', subject: 'owner' }, company = '42000000-0000-4000-8000-000000000011';
const key = 'company-store-test-key-at-least-32-bytes';
function request(body?: any, wire = '1') {
    return new Request('https://shell.test/company/store', {
        method: body ? 'POST' : 'GET', headers: { 'X-Atum-Company-Store': wire, ...(body ? { 'Content-Type': 'application/json', 'Idempotency-Key': body.idempotencyKey } : {}) }, ...(body ? { body: JSON.stringify(body) } : {}),
    });
}
function setup({ canAct = true, kinds = ['agent'], items = [f.item], refused = false, failFinish = false }: any = {}) {
    const calls: any[] = [], sent: any[] = [];
    const run = companyStore(async (name, args) => {
        calls.push({ name, args });
        if (name === 'company_store_authorize') {
            if (args.p_write && !canAct)
                throw { status: 403 };
            return { canAct };
        }
        if (name === 'company_store_runtime')
            return { kinds, agents: [] };
        if (name === 'company_store_replay')
            return null;
        if (name === 'company_store_begin')
            return { agentId: f.purchase.assistantId, result: null };
        if (name === 'company_store_finish' && failFinish)
            throw new Error('sensitive receipt failure');
        if (name === 'company_store_shortfall')
            return refused ? 123 : 0;
        if (name === 'company_hire_begin') return { state: 'create', username: 'agent-stable', displayName: 'Researcher' };
        if (name === 'company_hire_bound') return { agent: { id: f.purchase.assistantId }, agentId: f.purchase.assistantId };
        return {};
    }, () => ({ origin: 'https://market.test', key }), async (url, options) => {
        sent.push({ url, options });
        if (String(url).includes('/by-key/')) return Response.json({
            offerId:f.purchase.offerId,offerVersion:f.purchase.offerVersion,assistantId:f.purchase.assistantId,
            amountMicroProtons:321,result:{outcome:'refused',code:'insufficient_protons'},
        });
        if (String(url).endsWith('/catalog'))
            return Response.json({ items });
        if (String(url).endsWith('/entitlements'))
            return Response.json({ entitlements: [] });
        return Response.json(refused ? { outcome: 'refused', code: 'insufficient_protons' } : { outcome: 'purchased', purchase: f.purchase, entitlement: f.entitlement });
    }, () => true, { agentUser: async (username, name) => { calls.push({ name: "MAS", args: { username, name } }); return { id: "mas123", matrixUser: "@researcher:test" }; } });
    return { run, calls, sent };
}
test('no negotiation, malformed caller payer: refused without RPC/signature', async () => {
    const { run, calls, sent } = setup();
    await assert.rejects(run(actor, request(undefined, '2'), { action: 'store-catalog', id: company }));
    await assert.rejects(run(actor, request({ ...f.request, principal: actor.principal }), { action: 'store-purchases', id: company }));
    assert.equal(calls.length, 0);
    assert.equal(sent.length, 0);
});
test('member browses but cannot cause a purchase signature', async () => {
    const { run, sent } = setup({ canAct: false });
    const result = await (await run(actor, request(), { action: 'store-catalog', id: company })).json();
    assert.equal(result.viewer.canAct, false);
    assert.equal('balance' in result, false);
    const before = sent.length;
    await assert.rejects(run(actor, request(f.request), { action: 'store-purchases', id: company }));
    assert.equal(sent.length, before);
});
test('dark runtime and personal-only offer refuse before begin or money POST', async () => {
    for (const option of [{ kinds: [] }, { items: [{ ...f.item, audiences: ['personal'] }] }]) {
        const { run, calls, sent } = setup(option);
        const value = await (await run(actor, request(f.request), { action: 'store-purchases', id: company })).json();
        assert.equal(value.code, 'offer_unavailable');
        assert(!calls.some(c => c.name === 'company_store_begin'));
        assert(!sent.some(c => c.options.method === 'POST'));
    }
});
test('owner/admin purchase signs company payer and verified agent only, then persists receipt', async () => {
    const { run, calls, sent } = setup();
    const result = await (await run(actor, request(f.request), { action: 'store-purchases', id: company })).json();
    assert.equal(result.agentId, f.purchase.assistantId);
    const post = sent.find(c => c.options.method === 'POST'), body = post.options.body;
    const identity = verifyStoreAssertion(new Headers(post.options.headers).get('X-Atum-Store-Assertion')!, { method: 'POST', path: '/atum-store/purchases', body }, key);
    assert.equal(identity.principal, company);
    assert.equal(identity.assistantId, f.purchase.assistantId);
    assert.equal(JSON.parse(body).consentRenewal, true);
    assert(!('target' in JSON.parse(body)));
    assert(calls.some(c => c.name === 'company_store_finish'));
});
test('insufficient result includes only SQL-derived shortfall', async () => {
    const { run, calls } = setup({ refused: true });
    const result = await (await run(actor, request(f.request), { action: 'store-purchases', id: company })).json();
    assert.equal(result.shortfallMicroProtons, 123);
    assert.equal(calls.find(c=>c.name==='company_store_shortfall').args.p_amount,f.item.offer.priceMicroProtons);
    assert(!calls.some(c=>c.name==='MAS'));
    assert(!calls.some(c=>c.name==='company_hire_begin'));
});
test('catalog outage is unavailable, never an empty success', async () => {
    const { run } = setup({ items: [{ ...f.item, offer: { ...f.item.offer, priceMicroProtons: -1 } }] });
    await assert.rejects(run(actor, request(), { action: 'store-catalog', id: company }));
});
test('recovery validates upstream errors as unavailable', async () => {
    const run = companyStore(async (name) => {
        if (name === 'company_store_authorize')
            return { canAct: true, role: 'owner' };
        if (name === 'company_store_runtime')
            return { kinds: [], agents: [] };
        return { requestId: f.request.idempotencyKey, agentId: f.purchase.assistantId };
    }, () => ({ origin: 'https://market.test', key }), async () => Response.json({ invalid: true }));
    await assert.rejects(run(actor, request(), { action: 'store-purchase', id: company, storeId: f.purchase.id }), (error: any) => error.status === 503);
});

test('cancel records verified company entitlement and pre-call role', async () => {
    const calls: any[] = [];
    const cancelled = { ...f.entitlement, subscription: { ...f.entitlement.subscription, state: 'cancelled' } };
    const run = companyStore(async (name, args) => {
        calls.push({ name, args });
        if (name === 'company_store_authorize') return { canAct: true, role: 'admin' };
        if (name === 'company_store_runtime') return { kinds: [], agents: [] };
        return {};
    }, () => ({ origin: 'https://market.test', key }), async (_url, options) =>
        Response.json(options?.method === 'POST' ? cancelled : { entitlements: [f.entitlement] }));
    const response = await run(actor, request({}), { action: 'store-cancel', id: company, storeId: f.entitlement.id });
    assert.equal(response.status, 200);
    const audit = calls.find(c => c.name === 'company_store_cancel_record');
    assert.equal(audit.args.p_agent, f.entitlement.assistantId);
    assert.equal(audit.args.p_role, 'admin');
});

test('receipt failure after charge still returns purchased and logs only a marker', async (t) => {
    const log = t.mock.method(console, 'error', () => {});
    const { run, sent } = setup({ failFinish: true });
    const response = await run(actor, request(f.request), { action: 'store-purchases', id: company });
    assert.equal(response.status, 200);
    const result = await response.json();
    assert.equal(result.outcome, 'purchased');
    assert.equal(result.purchase.id, f.purchase.id);
    assert.equal(sent.filter(c => c.options.method === 'POST').length, 1);
    assert.deepEqual(log.mock.calls.map(c => c.arguments), [['company_store_receipt_record_failed']]);
});

test('failed cancel audit returns the already cancelled entitlement and logs only a marker', async (t) => {
    const log = t.mock.method(console, 'error', () => {});
    const cancelled = { ...f.entitlement, subscription: { ...f.entitlement.subscription, state: 'cancelled' } };
    let cancels = 0;
    const run = companyStore(async (name) => {
        if (name === 'company_store_authorize') return { canAct: true, role: 'admin' };
        if (name === 'company_store_runtime') return { kinds: [], agents: [] };
        if (name === 'company_store_cancel_record')
            throw new Error('sensitive audit failure');
        return {};
    }, () => ({ origin: 'https://market.test', key }), async (_url, options) => {
        if (options?.method === 'POST') {
            cancels++;
            return Response.json(cancelled);
        }
        return Response.json({ entitlements: [f.entitlement] });
    });
    const response = await run(actor, request({}), { action: 'store-cancel', id: company, storeId: f.entitlement.id });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { ...cancelled, source: 'purchase' });
    assert.equal(cancels, 1);
    assert.deepEqual(log.mock.calls.map(c => c.arguments), [['company_store_cancel_record_failed']]);
});

test('lost-response replay resumes the same key and target while catalog is unavailable', async () => {
    const calls: string[] = [], gets: string[] = [];
    const { idempotencyKey, ...intent } = f.request;
    const run = companyStore(async (name, args) => {
        calls.push(name);
        if (name === 'company_store_authorize') return { canAct: true, role: 'owner' };
        if (name === 'company_store_runtime') return { kinds: [], agents: [] };
        if (name === 'company_store_replay') {
            assert.deepEqual(args.p_intent, intent);
            assert.equal(args.p_key, idempotencyKey);
            return { agentId: f.purchase.assistantId, result: null };
        }
        if (name === 'company_store_begin') throw Error('must reuse existing reservation');
        return {};
    }, () => ({ origin: 'https://market.test', key }), async (url, options) => {
        assert.equal(options?.method, 'GET');
        assert.equal(String(url).endsWith(`/purchases/by-key/${idempotencyKey}`), true, 'does not fetch current catalog');
        gets.push(String(url));
        return Response.json({ offerId: f.purchase.offerId, offerVersion: f.purchase.offerVersion,
            assistantId: f.purchase.assistantId, amountMicroProtons: f.purchase.amountMicroProtons,
            result: { outcome: 'purchased', purchase: f.purchase, entitlement: f.entitlement } });
    });
    const result = await (await run(actor, request(f.request), { action: 'store-purchases', id: company })).json();
    assert.equal(result.outcome, 'purchased');
    assert.equal(gets.length, 1);
    assert(calls.includes('company_store_finish'));
});

test('recorded replay refreshes its receipt without another Marketplace POST', async () => {
    const run = companyStore(async (name) => {
        if (name === 'company_store_authorize') return { canAct: true };
        if (name === 'company_store_runtime') return { kinds: [], agents: [] };
        if (name === 'company_store_replay') return { agentId: f.purchase.assistantId,
            result: { outcome: 'purchased', purchase: f.purchase, entitlement: f.entitlement } };
        if(name==='company_store_finish') return {};
        throw Error('unexpected RPC');
    }, () => ({ origin: 'https://market.test', key }), async (_url,options) => {
        assert.equal(options?.method,'GET');
        return Response.json({offerId:f.purchase.offerId,offerVersion:f.purchase.offerVersion,
            assistantId:f.purchase.assistantId,amountMicroProtons:f.purchase.amountMicroProtons,
            result:{outcome:'purchased',purchase:f.purchase,entitlement:f.entitlement}});
    });
    const result = await (await run(actor, request(f.request), { action: 'store-purchases', id: company })).json();
    assert.equal(result.purchase.id, f.purchase.id);
});

test('malformed replay fails before a purchase signature', async () => {
    for (const replay of [{}, { agentId: 'wrong' }, undefined]) {
        const run = companyStore(async name => {
            if (name === 'company_store_authorize') return { canAct: true };
            if (name === 'company_store_runtime') return { kinds: [], agents: [] };
            return replay;
        }, () => ({ origin: 'https://market.test', key }), async () => { throw Error('must not sign'); });
        await assert.rejects(run(actor, request(f.request), { action: 'store-purchases', id: company }),
            (error: any) => error.status === 503);
    }
});

for (const lookup of ['absent', 'unavailable', 'refusal'] as const) test(`replay ${lookup} never bypasses first-sale checks`, async () => {
    let posts=0, shortfallAmount: unknown;
    const run=companyStore(async (name,args) => {
        if(name==='company_store_authorize') return {canAct:true,role:'owner'};
        if(name==='company_store_runtime') return {kinds:[],agents:[]};
        if(name==='company_store_replay') return {agentId:f.purchase.assistantId,result:null};
        if(name==='company_store_shortfall') { shortfallAmount=args.p_amount; return 42; }
        return {};
    },()=>({origin:'https://market.test',key}),async (url,options)=>{
        if(options?.method==='POST') { posts++; throw Error('unexpected POST'); }
        if(String(url).includes('/by-key/')) {
            if(lookup==='unavailable') return new Response('',{status:503});
            if(lookup==='absent') return Response.json({result:null});
            return Response.json({offerId:f.purchase.offerId,offerVersion:f.purchase.offerVersion,
                assistantId:f.purchase.assistantId,amountMicroProtons:123,
                result:{outcome:'refused',code:'insufficient_protons'}});
        }
        return Response.json({items:[]});
    });
    const operation=run(actor,request(f.request),{action:'store-purchases',id:company});
    if(lookup==='unavailable') await assert.rejects(operation,(e:any)=>e.status===503);
    else {
        const result=await (await operation).json();
        assert.equal(result.code,lookup==='absent'?'offer_unavailable':'insufficient_protons');
        if(lookup==='refusal') { assert.equal(result.shortfallMicroProtons,42); assert.equal(shortfallAmount,123); }
    }
    assert.equal(posts,0);
});

test('inline hire uses company owner and binds before store begin', async () => {
    const { run, calls } = setup();
    await run(actor, request(f.request), {action:'store-purchases',id:company});
    const names = calls.map(c=>c.name);
    assert(names.indexOf('company_store_shortfall') < names.indexOf('MAS'));
    assert(names.indexOf('MAS') < names.indexOf('company_store_begin'));
    const begin = calls.find(c=>c.name==='company_hire_begin').args;
    assert.equal(begin.p_actor,actor.principal); assert.equal(begin.p_company,company);
    assert.equal(begin.p_offer,f.request.offerId);
    const bound = calls.find(c=>c.name==='company_hire_bound').args;
    assert.equal(bound.p_company,company); assert.equal(bound.p_matrix_user,'@researcher:test');
    assert.equal(bound.p_request,f.request.idempotencyKey);
});

test('company publication is visible only to its audience; legacy remains personal', async () => {
    const { projectStoreCatalog } = await import('./matrix-store.ts');
    const companyItem = { ...f.item, audiences: ['company'] };
    const personalItem = { ...f.item, itemId: 'agent/personal-researcher', audiences: ['personal'] };
    const legacyItem = { ...f.item, itemId: 'agent/legacy-researcher' };
    delete legacyItem.audiences;
    const items = [companyItem, personalItem, legacyItem];
    const { run } = setup({ items });
    const catalog = await (await run(actor, request(), { action: 'store-catalog', id: company })).json();
    assert.deepEqual(catalog.items.map((i: any) => i.itemId), [companyItem.itemId]);
    assert.deepEqual(projectStoreCatalog({ items }, []).map(i => i.itemId), [personalItem.itemId, legacyItem.itemId]);
});
