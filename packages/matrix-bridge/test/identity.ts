import { DeviceId, UserId, OlmMachine, StoreHandle, initAsync } from '@matrix-org/matrix-sdk-crypto-wasm'
import { installNodeWebEnvironment } from '../src/web/node-web-environment.ts'
import { deriveSecret, workloadKey } from '../src/web/sealed-file.ts'

// Purely local Rust identity. No sync or homeserver.
process.once('message', async ({ directory, key, userId, deviceId }) => {
  try {
    const env = await installNodeWebEnvironment({ directory, key })
    await initAsync()
    const store = await StoreHandle.openWithKey('crypto-' + deviceId, deriveSecret(workloadKey(key), 'rust-crypto-store'))
    const machine = await OlmMachine.initFromStore(new UserId(userId), new DeviceId(deviceId), store)
    const keys = machine.identityKeys
    process.send?.({ ed: keys.ed25519.toBase64(), curve: keys.curve25519.toBase64(),
      databases: (await indexedDB.databases()).map(db => db.name), restored: env.indexedDB.stats().restored })
    process.once('message', () => {
      machine.close()
      env.release()
      process.exit(0)
    })
  } catch {
    process.send?.({ failed: true }, undefined, undefined, () => process.exit(1))
  }
})
