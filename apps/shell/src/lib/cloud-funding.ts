import { MatrixAuthorityError, type DomainIdentity, type Rpc } from "./matrix-authority.ts";

/**
 * CM's server-side seam for the browser/native cloud routes.  Authentication and
 * principal resolution are composed by DA; this module deliberately accepts only the
 * resolved owner and never an owner supplied in a request body.
 */
export interface CloudFunding {
  decideTrial(owner: DomainIdentity, body: unknown): Promise<unknown>;
  setWalletFunding(owner: DomainIdentity, body: unknown): Promise<unknown>;
}

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
const object = (value: unknown): value is Record<string, unknown> => value !== null && typeof value === "object" && !Array.isArray(value);
const version = (value: unknown): value is number => typeof value === "number" && Number.isSafeInteger(value) && value > 0 && value <= 2 ** 31 - 1;
function bad(): never { throw new MatrixAuthorityError(400); }
function unavailable(): never { throw new MatrixAuthorityError(503); }

function trialInput(value: unknown) {
  if (!object(value) || typeof value.requestId !== "string" || !UUID.test(value.requestId) || !version(value.offerVersion)
    || !["accept", "decline"].includes(value.operation as string)) bad();
  const keys = Object.keys(value).sort();
  if (value.operation === "accept") {
    if (!version(value.disclosureVersion) || keys.join(",") !== "disclosureVersion,offerVersion,operation,requestId") bad();
    return { p_request_id: value.requestId, p_operation: "accept", p_offer_version: value.offerVersion, p_disclosure_version: value.disclosureVersion };
  }
  if (keys.join(",") !== "offerVersion,operation,requestId") bad();
  return { p_request_id: value.requestId, p_operation: "decline", p_offer_version: value.offerVersion, p_disclosure_version: null };
}

function fundingInput(value: unknown) {
  if (!object(value) || typeof value.requestId !== "string" || !UUID.test(value.requestId)
    || typeof value.walletForCloud !== "boolean" || Object.keys(value).sort().join(",") !== "requestId,walletForCloud") bad();
  return { p_request_id: value.requestId, p_wallet_for_cloud: value.walletForCloud };
}

function trialResult(value: unknown): unknown {
  if (!object(value) || !object(value.trial) || !["preparing", "active", "declined", "expired"].includes(value.trial.status as string)) unavailable();
  return value;
}
function fundingResult(value: unknown): unknown {
  if (!object(value) || !object(value.wallet) || typeof value.wallet.walletForCloud !== "boolean") unavailable();
  return value;
}

export function cloudFunding(rpc: Rpc): CloudFunding {
  const call = async (name: string, args: Record<string, unknown>) => {
    try { return await rpc(name, args); }
    catch (error) { if (error instanceof MatrixAuthorityError) throw error; throw new MatrixAuthorityError(503); }
  };
  return {
    async decideTrial(owner, body) { return trialResult(await call("cloud_trial_decide", { p_owner: owner.principal, ...trialInput(body) })); },
    async setWalletFunding(owner, body) { return fundingResult(await call("cloud_wallet_funding_set", { p_owner: owner.principal, ...fundingInput(body) })); },
  };
}
