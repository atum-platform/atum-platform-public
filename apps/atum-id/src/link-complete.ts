import type { IncomingMessage, ServerResponse } from "node:http";
import type { AdapterPayload } from "oidc-provider";
import { createLocalJWKSet, jwtVerify } from "jose";
import { active, b64, check, now, Refusal, sha256, uuid, type Runtime, type StaticClient } from "./config.js";
import { form, json } from "./http.js";
import type { Receipt } from "./authority.js";

export const ASSERTION_TYPE = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";
export function completionDigest(url: string, token: string, id: string, secret: string) {
  return sha256(
    ["atum.id/1 link.complete", "POST", url, sha256(token), id, sha256(secret)].join("\n") + "\n",
  );
}
export function statusDigest(url: string, id: string, attempt: string) {
  return sha256(["atum.id/1 link.status", "POST", url, id, sha256(attempt)].join("\n") + "\n");
}
// Called only after signature verification, shared with the OP's public assertion hook.
export async function checkAssertion(
  c: Runtime,
  d: StaticClient,
  header: Record<string, unknown>,
  p: Record<string, unknown>,
  aud: string,
  typ: string,
  digest?: string,
) {
  const { iat, exp, jti } = p;
  check(
    header.alg === "ES256" &&
      d.jwks.keys.some((k) => k.kid === header.kid) &&
      (header.typ === typ || (typ === "JWT" && header.typ === undefined)) &&
      Object.keys(header).every((k) => ["alg", "typ", "kid"].includes(k)) &&
      p.iss === d.client_id &&
      p.sub === d.client_id &&
      p.aud === aud &&
      typeof iat === "number" &&
      Number.isInteger(iat) &&
      iat <= now() + 5 &&
      iat >= now() - 60 &&
      typeof exp === "number" &&
      Number.isInteger(exp) &&
      exp > now() &&
      exp > iat &&
      exp <= iat + 60 &&
      typeof jti === "string" &&
      /^[\w-]{22,128}$/.test(jti) &&
      Object.keys(p).every((k) =>
        ["iss", "sub", "aud", "iat", "exp", "jti", typ === "JWT" ? "nbf" : "atum_request_digest"].includes(k),
      ) &&
      (p.nbf === undefined || Number.isInteger(p.nbf)),
    401,
    "invalid_client",
  );
  check(
    await c.vault.put("Assertion", JSON.stringify([d.client_id, jti]), {}, exp + 5, { unique: true }),
    401,
    "invalid_client",
  );
  check(p.atum_request_digest === digest, 401, "invalid_client");
  return jti;
}

function receipt(r: Receipt, id: string) {
  check(
    r &&
      r.claim_id === id &&
      uuid.test(r.installation_id) &&
      Number.isInteger(r.link_epoch) &&
      r.link_epoch > 0 &&
      r.link_epoch <= 2147483647,
  );
  return { claim_id: id, installation_id: r.installation_id, link_epoch: r.link_epoch };
}
export async function handleLink(c: Runtime, req: IncomingMessage, res: ServerResponse, status: boolean) {
  check(req.method === "POST", 405);
  check(!("cookie" in req.headers) && !("origin" in req.headers) && !req.headers["sec-fetch-mode"]);
  const f = await form(req, [
    "client_id",
    "client_assertion",
    "client_assertion_type",
    "claim_id",
    status ? "link_attempt" : "claim_token",
  ]);
  const token = /^Bearer ([\w-]{43})$/.exec(req.headers.authorization ?? "")?.[1];
  if (status) check(!req.headers.authorization);
  else check(token, 401, "invalid_token");
  const d = await active(c, f.client_id);
  const client = d.client_id,
    id = f.claim_id;
  check(f.client_assertion_type === ASSERTION_TYPE && f.client_assertion && f.client_assertion.length <= 4096,
    401, "invalid_client");
  check(id && uuid.test(id));
  const url = c.issuer + (status ? "link/status" : "link/complete");
  if (status) check(f.link_attempt && b64.test(f.link_attempt));
  else check(f.claim_token && b64.test(f.claim_token));
  const digest = status
    ? statusDigest(url, id, f.link_attempt!)
    : completionDigest(url, token!, id, f.claim_token!);
  const { payload, protectedHeader } = await jwtVerify(f.client_assertion, createLocalJWKSet(d.jwks), {
    algorithms: ["ES256"],
    issuer: client,
    audience: url,
    subject: client,
  }).catch(() => {
    throw new Refusal(401, "invalid_client");
  });
  const jti = await checkAssertion(
    c,
    d,
    protectedHeader,
    payload,
    url,
    status ? "atum-id-link-status+jwt" : "atum-id-link-complete+jwt",
    digest,
  );
  if (status) {
    const r = await c.authority.claimStatus({
      client,
      claim_id: id,
      attempt_digest: sha256(f.link_attempt!),
    });
    check(
      r.claim_id === id && ["committed", "open", "fenced", "unknown"].includes(r.status),
      500,
      "server_error",
    );
    return json(
      res,
      r.status === "committed" ? { ...receipt(r, id), status: r.status } : { claim_id: id, status: r.status },
    );
  }
  const access = await c.vault.get<AdapterPayload>("AccessToken", token!);
  check(
    access &&
      access.kind === "AccessToken" &&
      access.jti === token &&
      access.clientId === client &&
      access.gty === "authorization_code" &&
      access.scope === "openid" &&
      access.grantId &&
      access.grantId === access.accountId &&
      access.extra?.purpose === "link.complete" &&
      access.extra.resource === url &&
      access.exp &&
      access.exp > now() &&
      (await c.vault.get("Grant", access.grantId)),
    401,
    "invalid_token",
  );
  const result = await c.authority.completeLink({
    client,
    token_digest: sha256(token!),
    claim_id: id,
    claim_token_digest: sha256(f.claim_token!),
    assertion_jti: jti,
    request_digest: digest,
  });
  json(res, receipt(result, id));
}
