import {createPrivateKey, createPublicKey, createHash, randomUUID, sign} from 'node:crypto';

const seedPrefix = Buffer.from('302e020100300506032b657004220420', 'hex');
const ownerId = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u;

/** Purpose-separated Ed25519 seed, same encoding/custody pattern as platform signing. */
export function connectAssertionSigner(env: Record<string, string | undefined>) {
  const encoded = env.ATUM_CONNECT_ASSERTION_PRIVATE_KEY ?? '';
  const seed = Buffer.from(encoded, 'base64url');
  if (seed.length !== 32 || seed.toString('base64url') !== encoded) throw new Error('connect_signer_unavailable');
  const key = createPrivateKey({key: Buffer.concat([seedPrefix, seed]), format:'der', type:'pkcs8'});
  const publicKey = createPublicKey(key);
  const kid = createHash('sha256').update(publicKey.export({format:'der',type:'spki'})).digest('base64url');
  if (env.ATUM_CONNECT_ASSERTION_KEY_ID !== kid) throw new Error('connect_signer_unavailable');
  const issuer = env.ATUM_CONNECT_ASSERTION_ISSUER;
  const audience = env.ATUM_CONNECT_ASSERTION_AUDIENCE;
  for (const value of [issuer, audience]) {
    if (!value || new URL(value).protocol !== 'https:' || new URL(value).origin !== value) throw new Error('connect_policy_unavailable');
  }
  const jwks = {keys:[{...publicKey.export({format:'jwk'}), kid, alg:'EdDSA', use:'sig'}]};
  return {
    jwks,
    mint(owner: string, now = Math.floor(Date.now()/1000)) {
      if (!ownerId.test(owner)) throw new Error('invalid_connect_owner');
      const encode = (value: unknown) => Buffer.from(JSON.stringify(value)).toString('base64url');
      const payload = `${encode({alg:'EdDSA',typ:'atum-relay-assertion+jwt',kid})}.${encode({iss:issuer,aud:audience,sub:owner,iat:now,exp:now+60,jti:randomUUID()})}`;
      return {assertion:`${payload}.${sign(null,Buffer.from(payload),key).toString('base64url')}`};
    },
  };
}
