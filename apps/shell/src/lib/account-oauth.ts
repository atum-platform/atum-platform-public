/** Account OAuth custody. Uses 0335's envelope and account record, not host storage.
 * Transport must authenticate owner sign-in or a generation-fenced owner computer BEFORE calling.
 * The token endpoint is injected: tests never call a real provider.
 */
import { openProviderKey, sealProviderKey, type ProviderCustody } from './provider-connection-custody.ts';

export interface OAuthTokens { access_token: string; refresh_token: string; expires_at_ms: number; lifetime_seconds: number }
export interface BorrowedToken {
  connection_id: string; revision: number; access_token: string; expires_at_ms: number; lifetime_seconds: number;
}
export interface ComputerAuthority { owner: string; audience: string; generation: number }
export interface OAuthDependencies {
  rpc(name: string, input: Record<string, unknown>): Promise<unknown>;
  custody: ProviderCustody;
  tokenEndpoint(input: URLSearchParams, signal: AbortSignal): Promise<Response>;
  /** Rechecks current generation on each mint, including AFTER network I/O. Never trust body fields. */
  authorizeComputer(authority: ComputerAuthority): Promise<boolean>;
  now?: () => number;
}

function record(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error('invalid_response');
  return value as Record<string, unknown>;
}
/** Expiry comes from the credential: the earlier of JWT exp and response expires_in. */
export function oauthTokens(value: unknown, now: number): OAuthTokens {
  const body = record(value);
  if (typeof body.access_token !== 'string' || typeof body.refresh_token !== 'string'
      || !body.access_token || !body.refresh_token) throw new Error('invalid_tokens');
  const claims = record(JSON.parse(Buffer.from(body.access_token.split('.')[1] ?? '', 'base64url').toString()));
  if (typeof claims.exp !== 'number' || typeof claims.iat !== 'number'
      || !Number.isFinite(claims.exp) || !Number.isFinite(claims.iat) || claims.exp <= claims.iat) throw new Error('invalid_expiry');
  let expiry = claims.exp * 1000;
  if (body.expires_in !== undefined) {
    if (typeof body.expires_in !== 'number' || !Number.isFinite(body.expires_in) || body.expires_in <= 0) throw new Error('invalid_expiry');
    expiry = Math.min(expiry, now + body.expires_in * 1000);
  }
  if (expiry <= now) throw new Error('expired_token');
  return { access_token: body.access_token, refresh_token: body.refresh_token,
    expires_at_ms: expiry, lifetime_seconds: Math.ceil((claims.exp - claims.iat)) };
}

export function accountOAuth(deps: OAuthDependencies) {
  const now = deps.now ?? Date.now;
  const seal = (owner: string, tokens: OAuthTokens) => sealProviderKey(JSON.stringify(tokens), deps.custody, 'openai_codex', owner);
  const open = (owner: string, sealed: string) => record(JSON.parse(openProviderKey(sealed, deps.custody, 'openai_codex', owner))) as unknown as OAuthTokens;
  async function authorized(authority: ComputerAuthority) {
    if (authority.audience !== 'owner' || !await deps.authorizeComputer(authority)) throw new Error('denied');
  }
  return {
    /** Shell-authenticated owner only: accepts the result of device/browser login once. */
    async connect(owner: string, result: unknown) {
      const tokens = oauthTokens(result, now());
      return deps.rpc('provider_oauth_connect', {p_owner: owner, p_sealed: seal(owner, tokens),
        p_key_version: deps.custody.keyVersion, p_expiry: new Date(tokens.expires_at_ms).toISOString(), p_lifetime: tokens.lifetime_seconds});
    },
    async disconnect(owner: string) {
      await deps.rpc('provider_oauth_disconnect', {p_owner: owner});
      // The provisioner must notify computers; unreachable writers remove at their next 5-minute tick.
      return {state: 'disconnected', revocation: 'local', issuedTokensValidUntilExpiry: true};
    },
    async mint(authority: ComputerAuthority): Promise<BorrowedToken | {state: string}> {
      await authorized(authority);
      const prepared = record(await deps.rpc('provider_oauth_prepare', {p_owner: authority.owner}));
      if (!['cached', 'refresh'].includes(String(prepared.state))) return {state: String(prepared.state)};
      const tokens = open(authority.owner, String(prepared.sealed));
      if (prepared.state === 'cached') {
        await authorized(authority);
        if (tokens.expires_at_ms <= now()) return {state: 'expired'};
        return {connection_id: String(prepared.connectionId), revision: Number(prepared.revision),
          access_token: tokens.access_token, expires_at_ms: tokens.expires_at_ms, lifetime_seconds: tokens.lifetime_seconds};
      }
      const finish = (outcome: string, extra: Record<string, unknown> = {}) => deps.rpc('provider_oauth_finish', {
        p_owner: authority.owner, p_connection: prepared.connectionId, p_attempt: prepared.attempt, p_outcome: outcome, ...extra});
      // Leave enough lease for request/body timeout, sealing and completion RPC.
      const leaseUntil = Date.parse(String(prepared.leaseUntil));
      if (!Number.isFinite(leaseUntil) || leaseUntil - now() <= 60_000) {
        await finish('retry');
        return {state: 'degraded'};
      }
      let response: Response;
      try {
        response = await deps.tokenEndpoint(new URLSearchParams({grant_type: 'refresh_token',
          refresh_token: tokens.refresh_token, client_id: 'app_EMoamEEZ73f0CkXaXp7hrann'}), AbortSignal.timeout(30_000));
      } catch {
        await finish('ambiguous');
        return {state: 'degraded'};
      }
      if (!response.ok) {
        // No upstream body, exception, ciphertext, or credential enters logs/audit/results.
        const outcome = response.status === 429 ? 'retry' : response.status >= 500 ? 'ambiguous' : 'reconnect';
        await finish(outcome);
        return {state: outcome === 'reconnect' ? 'reconnect' : 'degraded'};
      }
      let fresh: OAuthTokens;
      try { fresh = oauthTokens(await response.json(), now()); }
      catch { await finish('ambiguous'); return {state: 'degraded'}; }
      const committed = await finish('success', {p_sealed: seal(authority.owner, fresh),
        p_expiry: new Date(fresh.expires_at_ms).toISOString(), p_lifetime: fresh.lifetime_seconds});
      if (committed !== true) return {state: 'stale'};
      await authorized(authority);
      return {connection_id: String(prepared.connectionId), revision: Number(prepared.revision) + 1,
        access_token: fresh.access_token, expires_at_ms: fresh.expires_at_ms, lifetime_seconds: fresh.lifetime_seconds};
    },
  };
}
