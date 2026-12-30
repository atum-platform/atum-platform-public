/** Reusable local fixture factory for an encrypted-runtime app-bot proof. */
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { bundleNativeAppBotsBridge } from "./build-app-bots-native-bridge.mjs";
import { startNativeAppBotsPostgres } from "./app-bots-native-postgres.mjs";

/**
 * Creates the real native database and HTTPS production host.  The caller
 * owns disposable MAS user creation and passes the returned exact users to
 * `createNativeAppBotsMasAuthority`; this helper cannot discover or reuse an
 * account and therefore cannot accidentally target a non-proof account.
 */
export async function launchNativeAppBotsFixture(options) {
  const platform = options.platform ?? process.cwd();
  const directory = await mkdtemp(join(platform, "apps/shell/.native-app-bot-fixture-"));
  let database, bridge;
  try {
    const entry = join(directory, "bridge.mjs");
    await bundleNativeAppBotsBridge(entry);
    const api = await import(pathToFileURL(entry).href);
    database = await startNativeAppBotsPostgres({ platform, ...(options.postgres ?? {}) });
    if (options.people?.length) await api.seedNativeAppBotAdmission(database.pool, {
      operator: options.operator, issuer: options.issuer, hostId: options.hostId, token: options.token,
      masUsers: options.masUsers, people: options.people,
    });
    else await api.seedNativeAppBotsHost(database.pool, {
      operator: options.operator, issuer: options.issuer, hostId: options.hostId, token: options.token, masUsers: options.masUsers,
    });
    // The MAS adapter is part of the bundled production bridge. Let callers
    // construct it from that exact export before the HTTPS host is created;
    // this avoids a second, non-production implementation in runtime proofs.
    const mas = options.mas ?? options.masFactory?.(api);
    if (!mas) throw new Error("native_app_bot_mas_required");
    bridge = await api.createNativeAppBotsBridge({ pool: database.pool, mas, hostId: options.hostId,
      token: options.token, issuer: options.issuer, conversationKey: options.conversationKey,
      certificate: options.certificate, privateKey: options.privateKey, resolve: options.resolve,
      avatarAssets: options.avatarAssets ?? api.loadNativeAppBotAvatarAssets(platform), port: options.port,
    });
    return {
      ...bridge,
      database,
      api,
      async close() { await bridge.close(); await database.close(); await rm(directory, { recursive: true, force: true }); },
    };
  } catch (error) {
    await bridge?.close(); await database?.close(); await rm(directory, { recursive: true, force: true });
    throw error;
  }
}
