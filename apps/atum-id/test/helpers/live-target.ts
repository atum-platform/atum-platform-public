import { randomBytes, randomUUID } from "node:crypto";
import { createServer } from "node:https";
import { once } from "node:events";
import { getCACertificates, setDefaultCACertificates } from "node:tls";
import type { TestContext } from "node:test";
import type { AddressInfo } from "node:net";
import {
  FixtureAuthority, MemoryVault, createAtumIdApp, metadataDigest, random, sha256,
  type StaticClient,
} from "../../dist/index.js";
import { localTls } from "../../dist/harness/tls.js";
import { FakeMasServer } from "./fake-mas.ts";
import { SyntheticRpClient } from "./synthetic-rp.ts";
import { generateEs256KeyPair } from "./crypto.ts";
import type { OpTarget } from "./op-target.ts";

function signingKey(kid: string) {
  const pair = generateEs256KeyPair(kid);
  return { ...pair.publicJwk, ...pair.privateKey.export({ format: "jwk" }) };
}

export async function createTestTarget(t: TestContext): Promise<OpTarget> {
  const tls = localTls();
  const roots = getCACertificates();
  setDefaultCACertificates([tls.cert.toString()]);
  t.after(() => setDefaultCACertificates(roots));
  const op = createServer(tls);
  op.listen(0, "127.0.0.1");
  await once(op, "listening");
  t.after(() => new Promise<void>(resolve => op.close(() => resolve())));
  const origin = "https://127.0.0.1:" + (op.address() as AddressInfo).port;
  const issuer = origin + "/";
  const endpoints = {
    issuer, discovery: issuer + ".well-known/openid-configuration", jwks: issuer + "jwks",
    authorize: issuer + "authorize", token: issuer + "token", linkComplete: issuer + "link/complete",
    linkStatus: issuer + "link/status", upstreamCallback: issuer + "upstream/callback",
  };
  const fakeMas = new FakeMasServer();
  fakeMas.setClient({ ...fakeMas.getClient(), redirectUris: [endpoints.upstreamCallback] });
  await fakeMas.start("127.0.0.1", 0, tls);
  t.after(() => fakeMas.close());
  const upstream = fakeMas.getIssuer();
  const mas = {
    issuer: upstream, clientId: fakeMas.getClient().clientId, secret: fakeMas.getClient().clientSecret,
    authorization_endpoint: upstream + "authorize", token_endpoint: upstream + "oauth2/token",
    jwks_uri: upstream + "oauth2/keys.json", revocation_endpoint: upstream + "oauth2/revoke",
    alg: "ES256" as const,
  };
  const clients: StaticClient[] = [];
  function register(name: string, status: StaticClient["status"]) {
    const id = name + "-web-fixture";
    const rp = new SyntheticRpClient({ clientId: id, appId: randomUUID(), redirectUri: "https://" + name + ".example/auth/atum/callback" });
    const reg = { client_id: id, app_id: rp.appId, version: randomUUID(), redirect_uri: rp.redirectUri, jwks: rp.getJwks() };
    clients.push({ ...reg, status, metadata_sha256: metadataDigest(reg) });
    return rp;
  }
  const primaryClient = register("moon", "live"), secondaryClient = register("orbit", "live");
  const darkClient = register("dark", "dark"), disabledClient = register("disabled", "disabled");
  const cohortClient = register("cohort", "cohort");
  const cohortAllowedMasSub = "synthetic-allowed", cohortDeniedMasSub = "synthetic-denied";
  const principal = (sub: string) => sha256(JSON.stringify([upstream, sub]));
  const db = new FixtureAuthority(structuredClone(clients));
  db.cohort.add(cohortClient.clientId + ":" + principal(cohortAllowedMasSub));
  const vault = new MemoryVault(randomBytes(32));
  const cookieKeys = [random()];
  let signingKeys = [signingKey("op-first")];
  function install() {
    const handler = createAtumIdApp({ enabled: true, issuer, mas, clients, signingKeys, cookieKeys, vault, authority: db });
    op.removeAllListeners("request");
    op.on("request", handler);
  }
  install();
  return {
    origin, endpoints, fakeMas, primaryClient, secondaryClient, darkClient, disabledClient,
    cohortClient, cohortAllowedMasSub, cohortDeniedMasSub,
    control: {
      nowMs: () => Date.now(),
      async advanceClockSeconds(seconds) {
        t.mock.timers.enable({ apis: ["Date"], now: Date.now() });
        t.mock.timers.tick(seconds * 1000);
      },
      async restartPrimary() { install(); },
      async rotateOpKeys() {
        signingKeys.unshift(signingKey("op-rotated"));
        install();
        return { activeKid: signingKeys[0]!.kid };
      },
      async retireOldOpKeys() { signingKeys = signingKeys.slice(0, 1); install(); },
      async setClientStatus(id, status) {
        db.states.find(d => d.client_id === id)!.status = status;
      },
      async setClientJwks(id, jwks) {
        const client = clients.find(d => d.client_id === id)!;
        client.jwks = jwks;
        client.metadata_sha256 = metadataDigest(client);
        db.states.find(d => d.client_id === id)!.metadata_sha256 = client.metadata_sha256;
        install();
      },
      async setPrincipalAppLinkState(sub, client, state, epoch) {
        const key = client + ":" + principal(sub);
        const pair = db.pairs.get(key);
        if (!pair && state === "never_linked") return;
        if (!pair) throw new Error("Fixture has no approved pair");
        if (pair.atum_link_state !== state || pair.atum_link_epoch !== epoch)
          db.pairs.set(key, { ...pair, atum_link_state: state, atum_link_epoch: epoch });
      },
      async seedPendingClaim(flags) {
        const { clientId, browserAttempt } = flags;
        const claim = db.registerClaim(flags.wrongApp ? secondaryClient.clientId : clientId,
          browserAttempt, randomUUID(), random(), flags);
        return { clientId, browserAttempt, appId: clients.find(d => d.client_id === clientId)!.app_id,
          claimId: claim.claim_id, claimToken: claim.claim_token };
      },
      async snapshotState() {
        const grants = [...db.grants.values()];
        return { grantsCount: grants.length, consentReceiptsCount: db.decisions.length,
          completionReceiptsCount: grants.filter(g => g.receipt).length, outboxEventsCount: db.outbox.size,
          principalsCount: new Set(grants.map(g => g.principal)).size };
      },
      async dumpRedactedStorageAndLogs() {
        return JSON.stringify([db.decisions, ...db.grants.values(), ...db.pairs.values(), ...db.outbox]);
      },
    },
  };
}
