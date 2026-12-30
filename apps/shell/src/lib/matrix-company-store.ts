import { CompanyStoreCatalogSchema, CompanyStorePurchaseRequestSchema, CompanyStoreResultSchema, CompanyStoreAgentsSchema } from '@atum/protocol';
import {
  parseStoreCapabilities,
  STORE_CAPABILITIES_HEADER,
  storeList,
  storeEntitlementWithSource,
  storeUuid,
  projectOwnership,
} from '@atum/protocol/store-contract';
import { boundedText, matrixStoreConfig, projectStoreCatalog, type MatrixStoreConfig } from './matrix-store.ts';
import { storeSender } from './matrix-store-transport.ts';
import { createMatrixAgent, type MasAuthority, MatrixAuthorityError, type Rpc, type DomainIdentity } from './matrix-authority.ts';
export type CompanyStoreAction = 'store-catalog' | 'store-purchases' | 'store-purchase' | 'store-entitlements' | 'store-cancel' | 'store-agents' | 'store-receipts';
export interface CompanyStoreResource {
    action: CompanyStoreAction;
    id?: string;
    storeId?: string;
}
export function companyStore(rpc: Rpc, config: () => MatrixStoreConfig | null = () => matrixStoreConfig(process.env), transport: typeof fetch = fetch, enabled: () => boolean = () => process.env.ATUM_COMPANY_STORE_ENABLED !== 'false', mas?: Pick<MasAuthority, 'agentUser'>) {
    return async (actor: DomainIdentity, request: Request, resource: CompanyStoreResource): Promise<Response> => {
        const reply = (value: unknown) => new Response(JSON.stringify(value), { headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'X-Atum-Company-Store': '1' } });
        if (!enabled() || request.headers.get('X-Atum-Company-Store') !== '1')
            throw new MatrixAuthorityError(404);
        const company = resource.id;
        if (!storeUuid(company) || new URL(request.url).search || (resource.storeId !== undefined && !storeUuid(resource.storeId)))
            throw new MatrixAuthorityError(400);
        const write = resource.action === 'store-cancel' || resource.action === 'store-purchases';
        if (request.method !== (write ? 'POST' : 'GET') ||
            ['store-cancel', 'store-purchase'].includes(resource.action) !== (resource.storeId !== undefined))
            throw new MatrixAuthorityError(400);
        const raw = await boundedText(request, 4096);
        let intent: ReturnType<typeof CompanyStorePurchaseRequestSchema.parse> | undefined;
        if (write) {
            if (request.headers.get('content-type') !== 'application/json')
                throw new MatrixAuthorityError(400);
            try {
                const body = JSON.parse(raw);
                if (resource.action === 'store-purchases') {
                    intent = CompanyStorePurchaseRequestSchema.parse(body);
                    if (request.headers.get('idempotency-key') !== intent.idempotencyKey)
                        throw new Error();
                }
                else if (!body || Array.isArray(body) || Object.keys(body).length)
                    throw new Error();
            }
            catch {
                throw new MatrixAuthorityError(400);
            }
        }
        else if (raw)
            throw new MatrixAuthorityError(400);
        const args = { p_actor: actor.principal, p_company: company };
        // Never sign a company assertion before SQL has verified current membership/authority.
        const viewer = await rpc('company_store_authorize', { ...args, p_write: write });
        if (typeof viewer?.canAct !== 'boolean' || (write && !viewer.canAct))
            throw new MatrixAuthorityError(403);
        if (resource.action === 'store-receipts')
            return reply(await rpc('company_store_receipts', args));
        const runtime = await rpc('company_store_runtime', args);
        if (!runtime || !Array.isArray(runtime.kinds) || !Array.isArray(runtime.agents))
            throw new MatrixAuthorityError(503);
        try {
            CompanyStoreAgentsSchema.parse({ agents: runtime.agents });
        }
        catch {
            throw new MatrixAuthorityError(503);
        }
        if (!runtime.kinds.every((kind: unknown) => kind === 'agent' || kind === 'skill'))
            throw new MatrixAuthorityError(503);
        if (resource.action === 'store-agents')
            return reply({ agents: runtime.agents });
        const configured = config();
        if (!configured)
            throw new MatrixAuthorityError(503);
        const caps = [...new Set([...parseStoreCapabilities(request.headers.get(STORE_CAPABILITIES_HEADER)), 'store.ownership.1'])].sort();
        const send = storeSender(configured, company, request, caps, transport);
        const call = async (method: 'GET' | 'POST', path: string, body = '', agent: string | null = null, key?: string): Promise<any> => {
            const response = await send(method, path, body, agent, key);
            if (response.status !== 200 || !response.headers.get('content-type')?.startsWith('application/json')) {
                await response.body?.cancel();
                throw new MatrixAuthorityError(response.status === 409 ? 409 : response.status === 404 ? 404 : response.status === 403 ? 403 : 503);
            }
            try {
                return JSON.parse(await boundedText(response, 1024 * 1024));
            }
            catch {
                throw new MatrixAuthorityError(503);
            }
        };
        const catalog = async () => {
            const value = await call('GET', '/atum-store/catalog');
            try {
                // Audience and delivery are independent: personal readiness can never authorize a company sale.
                const rows = storeList(value, 'items', v => v).filter((v: any) => Array.isArray(v?.audiences) && v.audiences.includes('company'));
                return projectStoreCatalog({ items: rows }, caps, "company").filter(i => i.kind !== 'pet').map(item => ({ ...item,
                    deliverable: runtime.kinds.includes(item.kind) && item.deliverable === true,
                }));
            }
            catch {
                throw new MatrixAuthorityError(503);
            }
        };
        if (resource.action === 'store-catalog') {
            const items = await catalog();
            const inventory = await call('GET', '/atum-store/entitlements');
            let entitlements;
            try {
                entitlements = storeList(inventory, 'entitlements', storeEntitlementWithSource);
            }
            catch {
                throw new MatrixAuthorityError(503);
            }
            try {
                return reply(CompanyStoreCatalogSchema.parse({ profile: 'atum.company-store/1', viewer: { canAct: viewer.canAct }, items: items.map(item => ({ ...item, ownership: projectOwnership(item, entitlements, null) })) }));
            }
            catch {
                throw new MatrixAuthorityError(503);
            }
        }
        if (resource.action === 'store-entitlements') {
            try {
                return reply({ entitlements: storeList(await call('GET', '/atum-store/entitlements'), 'entitlements', storeEntitlementWithSource) });
            }
            catch (error) {
                if (error instanceof MatrixAuthorityError)
                    throw error;
                throw new MatrixAuthorityError(503);
            }
        }
        if (resource.action === 'store-cancel') {
            const inventory = storeList(await call('GET', '/atum-store/entitlements'), 'entitlements', storeEntitlementWithSource);
            if (!inventory.some(e => e.id === resource.storeId))
                throw new MatrixAuthorityError(403);
            const cancelled = storeEntitlementWithSource(await call('POST', `/atum-store/entitlements/${resource.storeId}/cancel`, '{}'));
            if (cancelled.id !== resource.storeId || cancelled.subscription?.state !== 'cancelled')
                throw new MatrixAuthorityError(503);
            try {
                await rpc('company_store_cancel_record', { ...args, p_entitlement: resource.storeId, p_agent: cancelled.assistantId, p_role: viewer.role });
            }
            catch {
                // Marketplace already cancelled. An audit failure cannot undo it.
                console.error('company_store_cancel_record_failed');
            }
            return reply(cancelled);
        }
        if (resource.action === 'store-purchase') {
            try {
                const receipt = await rpc('company_store_recover', { ...args, p_purchase: resource.storeId });
                let result;
                try {
                    result = CompanyStoreResultSchema.parse(await call('GET', `/atum-store/purchases/${resource.storeId}`));
                }
                catch (error) {
                    if (error instanceof MatrixAuthorityError)
                        throw error;
                    throw new MatrixAuthorityError(503);
                }
                if (result.outcome !== 'purchased' || result.purchase.id !== resource.storeId || result.purchase.assistantId !== receipt.agentId)
                    throw new MatrixAuthorityError(503);
                await rpc('company_store_finish', { ...args, p_key: receipt.requestId, p_result: result });
                return reply({ ...result, agentId: receipt.agentId });
            }
            catch (error) {
                if (error instanceof MatrixAuthorityError)
                    throw error;
                throw new MatrixAuthorityError(503);
            }
        }
        if (!intent)
            throw new MatrixAuthorityError(400);
        const { idempotencyKey, ...purchaseIntent } = intent;
        // Recover a previously authorized attempt before consulting today's catalog.
        // Delisting or a delivery outage must not strand an uncertain paid purchase.
        const replay = await rpc('company_store_replay', { ...args, p_key: idempotencyKey, p_intent: purchaseIntent });
        if (replay !== null && (!replay || !storeUuid(replay.agentId)))
            throw new MatrixAuthorityError(503);
        let recovered: any = null;
        let refusalAmount: number | undefined;
        if (replay) {
            const lookup = await call('GET', `/atum-store/purchases/by-key/${idempotencyKey}`, '', replay.agentId);
            if (!lookup || !Object.hasOwn(lookup, 'result')) throw new MatrixAuthorityError(503);
            if (lookup.result === null && replay.result) throw new MatrixAuthorityError(503);
            if (lookup.result !== null) {
                // The signed, principal-scoped lookup is the existence check. A 503 is never absence.
                if (lookup.offerId !== intent.offerId || lookup.offerVersion !== intent.offerVersion || lookup.assistantId !== replay.agentId)
                    throw new MatrixAuthorityError(409);
                recovered = CompanyStoreResultSchema.parse(lookup.result);
                refusalAmount = lookup.amountMicroProtons;
            }
        }
        const items = recovered ? [] : await catalog(), item = items.find(i => i.offer?.id === intent!.offerId);
        if (!recovered && (!item || !item.deliverable))
            return reply({ outcome: 'refused', code: 'offer_unavailable' });
        if (!recovered && item!.kind === 'agent' && item!.offer?.billingInterval !== 'month')
            return reply({ outcome: 'refused', code: 'offer_unavailable' });
        if (!recovered && ('hire' in intent.target ? item!.kind !== 'agent' : !runtime.agents.some((a: any) => a.agentId === (intent!.target as {
            agentId: string;
        }).agentId)))
            throw new MatrixAuthorityError(403);
        if (!replay && 'hire' in intent.target) {
            const shortfall = await rpc('company_store_shortfall', { ...args, p_amount: item!.offer!.priceMicroProtons });
            if (!Number.isSafeInteger(shortfall) || shortfall < 0) throw new MatrixAuthorityError(503);
            if (shortfall > 0) return reply({ outcome: 'refused', code: 'insufficient_protons', shortfallMicroProtons: shortfall });
            if (!mas) throw new MatrixAuthorityError(503);
            const reservation = await rpc('company_hire_begin', { ...args, p_offer: intent.offerId, p_request: idempotencyKey });
            if (reservation?.state === 'bound') {
                if (!storeUuid(reservation.agentId)) throw new MatrixAuthorityError(503);
            } else {
                // Reuse personal hire's MAS lost-reply recovery and validation. Only
                // the SQL reservation/binding and owning principal differ.
                await createMatrixAgent({ ...actor, principal: company }, idempotencyKey, reservation?.displayName, {
                    mas: mas as MasAuthority, reservation,
                    rpc: async (_name, bind) => {
                        const bound = await rpc('company_hire_bound', { p_company: company, p_request: idempotencyKey,
                            p_issuer: bind.p_issuer, p_mas_user: bind.p_mas_user, p_matrix_user: bind.p_matrix_user });
                        if (!storeUuid(bound?.agentId) || bound?.agent?.id !== bound.agentId) throw new MatrixAuthorityError(503);
                        return { state: 'bound', agent: { id: bound.agentId, principal: company, matrixUser: bind.p_matrix_user } };
                    },
                });
            }
        }
        const begun = replay ?? await rpc('company_store_begin', { ...args, p_key: idempotencyKey, p_intent: purchaseIntent });
        if (begun?.outcome === 'refused')
            return reply(begun);
        if (!storeUuid(begun?.agentId))
            throw new MatrixAuthorityError(503);
        if (begun.result && !recovered)
            return reply({ ...CompanyStoreResultSchema.parse(begun.result), agentId: begun.agentId });
        const result = recovered ?? CompanyStoreResultSchema.parse(await call('POST', '/atum-store/purchases', JSON.stringify({
            idempotencyKey, offerId: intent.offerId, offerVersion: intent.offerVersion, assistantId: begun.agentId,
            ...(intent.consentRenewal ? { consentRenewal: true } : {}),
        }), begun.agentId, idempotencyKey));
        if (result.outcome === 'purchased') {
            if (result.purchase.idempotencyKey !== idempotencyKey || result.purchase.offerId !== intent.offerId || result.purchase.offerVersion !== intent.offerVersion || result.purchase.assistantId !== begun.agentId)
                throw new MatrixAuthorityError(503);
        }
        if (result.outcome === 'purchased' || result.outcome === 'already_owned')
            try {
                await rpc('company_store_finish', { ...args, p_key: idempotencyKey, p_result: result });
            }
            catch {
                // The charge succeeded. Key replay can repair its receipt; never report a denial.
                console.error('company_store_receipt_record_failed');
            }
        if (result.outcome === 'refused' && result.code === 'insufficient_protons') {
            if (refusalAmount === undefined) {
                const lookup = await call('GET', `/atum-store/purchases/by-key/${idempotencyKey}`, '', begun.agentId);
                if (lookup?.result?.outcome !== 'refused' || lookup.result.code !== 'insufficient_protons' ||
                    lookup.offerId !== intent.offerId || lookup.offerVersion !== intent.offerVersion || lookup.assistantId !== begun.agentId)
                    throw new MatrixAuthorityError(503);
                refusalAmount = lookup.amountMicroProtons;
            }
            const amount = refusalAmount;
            if (!Number.isSafeInteger(amount) || amount! < 0) throw new MatrixAuthorityError(503);
            const shortfall = await rpc('company_store_shortfall', { ...args, p_amount: amount });
            if (!Number.isSafeInteger(shortfall) || shortfall < 0)
                throw new MatrixAuthorityError(503);
            return reply({ ...result, agentId: begun.agentId, shortfallMicroProtons: shortfall });
        }
        return reply({ ...result, agentId: begun.agentId });
    };
}
