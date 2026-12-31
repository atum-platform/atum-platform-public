import { accessSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import type { BridgeOptions, Bridge } from './api.ts'
import { assignment, ownerTurns } from './turn.ts'
import { executorStorageKey, startMatrixEngineHost, SdkTokenSink, SessionKeeper, SessionKeeperError,
  createBoundSessionSource } from './engine/engine-host'
import { sealedLabel, sealedPath, workloadKey } from './web/sealed-file.ts'

/** Attach to an independently enrolled agent. No enrollment, join, raw queue or snapshot API. */
export async function startOwnerBridge(options: BridgeOptions): Promise<Bridge> {
  try {
    const a = Object.freeze(assignment.parse(options.assignment))
    const { executorId, agentUserId, deviceId } = a
    const { baseUrl, store: { directory }, agentFingerprint } = options
    const server = new URL(baseUrl)
    if (server.protocol !== 'https:' || server.origin !== baseUrl || !agentFingerprint) throw Error()
    // Missing crypto state must not mint a replacement identity on a previously enrolled device.
    for (const suffix of ['', '-meta']) {
      accessSync(sealedPath(directory, 'idb', sealedLabel('idb', 'crypto-' + deviceId + '::matrix-sdk-crypto' + suffix)))
    }
    const key = workloadKey(options.store.key)
    let valid = true
    const isBound = () => valid && options.isBound() === true
    const request = async () => {
      if (!isBound()) throw Error()
      const s = await options.session(executorId)
      if (!isBound() || s.matrixSession !== a.matrixSession || s.executorId !== executorId ||
        s.userId !== agentUserId || s.deviceId !== deviceId) {
        valid = false
        throw new SessionKeeperError('session_authority_withdrawn')
      }
      return s
    }
    const initial = await request()
    const sink = new SdkTokenSink({ assignment: a, isBound })
    const source = createBoundSessionSource({ assignment: a, isBound, request })
    const keeper = new SessionKeeper({ executorId, source, sink, onStop: () => void sink.stop() })
    const engine = startMatrixEngineHost({
      entry: fileURLToPath(new URL('./engine-child.mjs', import.meta.url)),
      store: { directory, key },
      configuration: sink.configuration(initial, { baseUrl, storageKey: executorStorageKey(key) }),
      refresh: handle => sink.refresh(handle),
      fault: code => options.fault?.(code)
    })
    try {
      sink.bind(engine, keeper, initial)
      void engine.exited.then(() => { valid = false; key.fill(0) })
      await engine.environment
      const deadline = Date.now() + 90_000
      while (!sink.ready()) {
        if (!isBound() || Date.now() >= deadline || engine.snapshot()?.state === 'error') throw Error()
        await new Promise(resolve => setTimeout(resolve, 100))
      }
      const devices = await sink.command({ kind: 'devices', userId: agentUserId })
      if (!sink.ready() || !Array.isArray(devices) || !devices.some(d => d.userId === agentUserId &&
        d.deviceId === deviceId && d.fingerprint === agentFingerprint)) throw Error()
      return {
        ...ownerTurns(a, directory, key, sink, options.admission, agentFingerprint),
        ready: () => sink.ready(),
        async stop() {
          await sink.stop()
          await engine.exited
          key.fill(0)
        }
      }
    } catch {
      engine.kill()
      await engine.exited
      key.fill(0)
      throw Error()
    }
  } catch {
    throw Error('bridge_start_failed')
  }
}
