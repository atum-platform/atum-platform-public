import { lstatSync, readFileSync, readdirSync } from 'node:fs'
import { basename, isAbsolute } from 'node:path'
import { fileURLToPath } from 'node:url'
import { z } from 'zod'
import type { MatrixSdkHostCommand } from '@desktop/src/matrix/sdk-host-port'
import type { BridgeOptions, Bridge, InitializeOwnerBridgeOptions } from './api.ts'
import { assignment, ownerTurns } from './turn.ts'
import { executorStorageKey, startMatrixEngineHost, SdkTokenSink, SessionKeeper, SessionKeeperError,
  createBoundSessionSource } from './engine/engine-host'
import { seal, sealedLabel, sealedPath, unseal, workloadKey, writeDurably } from './web/sealed-file.ts'
import { acquireWriterLock } from './web/writer-lock.ts'

const fingerprint = z.string().regex(/^[A-Za-z0-9+/]{43}$/)
const peer = z.object({ ownerDevice: z.string().regex(/^[!-~]{1,255}$/), ownerFingerprint: fingerprint })
const completion = peer.extend({ agentFingerprint: fingerprint }).strict()

function privateFile(file: string) {
  const stat = lstatSync(file)
  if (!stat.isFile() || stat.nlink !== 1 || !stat.size || stat.uid !== process.getuid?.() || (stat.mode & 0o077)) throw Error()
}

// Withdrawal cannot wait for an external claim, session or independent observer.
async function duringStartup<T>(pending: Promise<T>, signal?: AbortSignal) {
  const deadline = AbortSignal.timeout(90_000)
  const cancel = signal ? AbortSignal.any([signal, deadline]) : deadline
  let reject!: () => void
  const interrupted = new Promise<never>((_, fail) => { reject = () => fail(Error()) })
  cancel.addEventListener('abort', reject, { once: true })
  if (cancel.aborted) reject()
  try { return await Promise.race([pending, interrupted]) }
  finally { cancel.removeEventListener('abort', reject) }
}

type Reopen = Omit<BridgeOptions, 'admission'> & { admission?: BridgeOptions['admission'] }
type Inspector = {
  owner: { userId: string; deviceId: string; fingerprint: string }
  inspect: (userId: string, deviceId: string, current: () => boolean,
    send: (command: MatrixSdkHostCommand) => Promise<unknown>) => Promise<void>
}

export function open(mode: { first: InitializeOwnerBridgeOptions }): Promise<{ agentFingerprint: string }>
export function open(mode: { attach: BridgeOptions }): Promise<Bridge>
export function open(mode: { attach: Reopen }, proof: Inspector): Promise<undefined>
export async function open(mode: { first: InitializeOwnerBridgeOptions } | { attach: Reopen }, proof?: Inspector) {
  let key: Buffer | undefined
  try {
    const first = 'first' in mode ? mode.first : undefined
    const attach = 'attach' in mode ? mode.attach : undefined
    const options = first ?? attach!
    const a = Object.freeze(assignment.parse(options.assignment))
    const { executorId, agentUserId, ownerUserId, deviceId, roomId } = a
    const { baseUrl, store: { directory }, signal } = options
    const server = new URL(baseUrl)
    if (server.protocol !== 'https:' || server.origin !== baseUrl || !isAbsolute(directory)) throw Error()
    const reserved = deviceId.startsWith('ATUM_MAC_')
    if ((first || reserved) && deviceId !== 'ATUM_MAC_' + executorId) throw Error()
    const stat = lstatSync(directory)
    if (!stat.isDirectory() || stat.uid !== process.getuid?.() || (stat.mode & 0o077)) throw Error()
    const current = () => !signal?.aborted && options.isBound() === true
    if (!current()) throw Error()
    const secret = workloadKey(options.store.key)
    key = secret
    const label = sealedLabel('owner', JSON.stringify([a, baseUrl]))
    const pin = sealedPath(directory, 'owner', label)
    const databases = (authenticate = false) => {
      for (const suffix of ['', '-meta']) {
        const id = sealedLabel('idb', 'crypto-' + deviceId + '::matrix-sdk-crypto' + suffix)
        const file = sealedPath(directory, 'idb', id)
        privateFile(file)
        if (authenticate) unseal(secret, 'idb', id, readFileSync(file)).fill(0)
      }
    }
    let owner: z.infer<typeof peer> | undefined
    let agentFingerprint = attach?.agentFingerprint
    if (first) {
      owner = peer.parse(first)
      if (!(signal instanceof AbortSignal) || !secret.some(Boolean) || readdirSync(directory).length ||
          typeof first.claimInitializer !== 'function' || typeof first.readAgentFingerprint !== 'function') throw Error()
      // Reserve before waiting on the one-shot online claim. A failed or interrupted
      // attempt leaves an unreadable-as-complete pin. Never upgrade it on a retry.
      const lock = acquireWriterLock(directory)
      try {
        if (readdirSync(directory).some(f => f !== 'writer.lock' && f !== 'writer.flock')) throw Error()
        writeDurably(pin, seal(secret, 'owner', label, Buffer.from('null')))
      } finally { lock.release() }
      const claim = await duringStartup(first.claimInitializer(a), signal)
      if (!current() || claim.initializer !== true || claim.executorId !== executorId ||
          claim.userId !== agentUserId || claim.deviceId !== deviceId) throw Error()
    } else {
      databases()
      if (!agentFingerprint) throw Error()
      if (reserved) {
        privateFile(pin)
        const saved = completion.parse(JSON.parse(unseal(secret, 'owner', label, readFileSync(pin)).toString()))
        if (saved.agentFingerprint !== agentFingerprint) throw Error()
        owner = peer.parse(saved)
      }
    }

    // Only the separate lab entry can supply an inspector. Authenticate the
    // observed owner against the sealed reservation before requesting a session.
    if (proof && (!reserved || !owner || first || !(signal instanceof AbortSignal) ||
        proof.owner.userId !== ownerUserId || proof.owner.deviceId !== owner.ownerDevice ||
        proof.owner.fingerprint !== owner.ownerFingerprint)) throw Error()

    let valid = true
    const isBound = () => valid && current()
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
    const initial = await duringStartup(request(), signal)
    if (first) {
      privateFile(pin)
      if (readdirSync(directory).some(f => f !== 'writer.flock' && f !== basename(pin))) throw Error()
    } else databases()
    const sink = new SdkTokenSink({ assignment: a, isBound })
    const source = createBoundSessionSource({ assignment: a, isBound, request })
    const keeper = new SessionKeeper({ executorId, source, sink, onStop: () => void sink.stop() })
    const engine = startMatrixEngineHost({
      entry: fileURLToPath(new URL('./engine-child.mjs', import.meta.url)),
      store: { directory, key: secret },
      configuration: sink.configuration(initial, { baseUrl, storageKey: executorStorageKey(secret) }),
      refresh: handle => sink.refresh(handle),
      fault: code => options.fault?.(code)
    })
    const withdraw = () => { valid = false; void sink.stop() }
    void engine.exited.then(() => {
      valid = false
      signal?.removeEventListener('abort', withdraw)
      secret.fill(0)
    })
    // The native queue bounds stop at five seconds, then the host allows
    // five seconds before SIGKILL. A request to terminate is not an exit.
    const close = async () => {
      withdraw()
      let timer: NodeJS.Timeout | undefined
      try {
        const exit = await Promise.race([engine.exited, new Promise<never>((_, reject) => {
          timer = setTimeout(() => { engine.kill(); reject(Error('bridge_stop_failed')) }, 12_000)
        })])
        if (exit.code !== 0 || exit.signal !== null) throw Error('bridge_stop_failed')
      } finally {
        clearTimeout(timer)
        secret.fill(0)
      }
    }
    let stopping: Promise<void> | undefined
    const stop = () => stopping ??= close()
    let bound = false
    try {
      signal?.addEventListener('abort', withdraw, { once: true })
      sink.bind(engine, keeper, initial)
      bound = true
      const { restored } = await engine.environment
      if (first ? restored !== 0 : restored < 2) throw Error()
      const deadline = Date.now() + 90_000
      while (!sink.ready()) {
        if (!isBound() || Date.now() >= deadline || engine.snapshot()?.state === 'error') throw Error()
        await new Promise(resolve => setTimeout(resolve, 100))
      }
      const command = (cmd: MatrixSdkHostCommand) => sink.command(cmd, undefined, isBound)
      const room = async () => {
        if (await command({ kind: 'readAssistantRoom', roomId, ownerId: ownerUserId,
          agentId: agentUserId, forTurn: true }) !== undefined) throw Error()
        if (await command({ kind: 'peerIdentityRead', roomId, userId: ownerUserId }) !== null) throw Error()
      }
      if (owner) {
        const { ownerDevice, ownerFingerprint } = owner
        await room()
        if (first) {
          agentFingerprint = fingerprint.parse(await duringStartup(first.readAgentFingerprint(a), signal))
          if (!sink.ready()) throw Error()
        }
        const trust = await command({ kind: 'agentTrustStatus', peer: { userId: ownerUserId, deviceId: ownerDevice } })
        const keys = z.object({ ownKey: fingerprint, peerKey: fingerprint }).parse(trust)
        if (keys.ownKey !== agentFingerprint || keys.peerKey !== ownerFingerprint || keys.ownKey === keys.peerKey) throw Error()
        if (first) {
          for (const device of [{ userId: ownerUserId, deviceId: ownerDevice, fingerprint: ownerFingerprint },
            { userId: agentUserId, deviceId, fingerprint: keys.ownKey }]) {
            if (await command({ kind: 'verify', ...device }) !== null) throw Error()
          }
        }
        const peers = await command({ kind: 'devices', userId: ownerUserId })
        if (!Array.isArray(peers) || !peers.some(d => d.userId === ownerUserId && d.deviceId === ownerDevice &&
          d.fingerprint === ownerFingerprint && d.verified === true)) throw Error()
      }
      const devices = await command({ kind: 'devices', userId: agentUserId })
      if (!agentFingerprint || !sink.ready() || !Array.isArray(devices) || (first && devices.length !== 1) ||
        !devices.some(d => d.userId === agentUserId && d.deviceId === deviceId && d.fingerprint === agentFingerprint &&
          (!reserved || d.verified === true))) throw Error()
      if (first) {
        await room()
        databases(true)
        const expiry = keeper.state().expiresAt
        if (!expiry || !sink.ready() || sink.rotating()) throw Error()
        const bytes = seal(secret, 'owner', label, Buffer.from(JSON.stringify({ ...owner, agentFingerprint })))
        await stop()
        databases()
        if (!current() || Date.now() >= expiry) throw Error()
        writeDurably(pin, bytes)
        return { agentFingerprint }
      }
      if (proof) {
        let active = true
        const live = () => active && isBound() && sink.ready()
        try {
          if (!live()) throw Error()
          await duringStartup(Promise.race([
            proof.inspect(agentUserId, deviceId, live, value => sink.command(value, 30_000, live)),
            engine.exited.then(() => { throw Error() })
          ]), signal)
          if (!live()) throw Error()
        } finally { active = false }
        await stop()
        if (!current()) throw Error()
        return
      }
      if (!attach?.admission) throw Error()
      return {
        ...ownerTurns(a, directory, secret, sink, attach.admission, agentFingerprint),
        ready: () => sink.ready(),
        stop
      }
    } catch {
      if (!bound) engine.kill()
      await stop()
      throw Error()
    }
  } catch {
    key?.fill(0)
    throw Error('bridge_start_failed')
  }
}
