// Separate --proof entry. Never exported from the installed bridge.
import { z } from 'zod'
import type { BridgeOptions } from './api.ts'
import { open } from './bridge.ts'

const id = z.string().min(1).max(256)
const owner = z.strictObject({ userId: id, deviceId: id, fingerprint: id })
const command = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('agentTrustStatus'), peer: z.strictObject({ userId: id, deviceId: id }) }),
  z.strictObject({ kind: z.literal('devices'), userId: id }),
  z.strictObject({ kind: z.literal(['securityStatus', 'agentIdentityStatus', 'recoveryCreateKey']) }),
  z.strictObject({ kind: z.literal(['recoveryCheck', 'agentIdentityCreate', 'agentIdentityRestore']), key: id }),
  z.strictObject({ kind: z.literal('verificationRespond'), id, action: z.enum(['accept', 'confirm', 'cancel']) })
])

type Agent = {
  identity: Readonly<{ userId: string; deviceId: string }>
  command(value: unknown): Promise<unknown>
}

export async function runOwnerRecoveryProof(options: Omit<BridgeOptions, 'admission'>,
  observed: unknown, exercise: (agent: Agent) => Promise<void>) {
  const parsed = owner.safeParse(observed)
  if (!parsed.success || typeof exercise !== 'function') throw Error('bridge_start_failed')
  const peer = parsed.data
  return open({ attach: options }, {
    owner: peer,
    async inspect(userId, deviceId, current, send) {
      let pending = false
      let request: { id: string; state: string } | undefined
      const agent: Agent = {
        identity: Object.freeze({ userId, deviceId }),
        async command(value) {
          if (!current() || pending) throw Error('proof_refused')
          pending = true
          try {
            const cmd = command.parse(value)
            if (cmd.kind === 'agentTrustStatus' &&
                (cmd.peer.userId !== peer.userId || cmd.peer.deviceId !== peer.deviceId)) throw Error()
            if (cmd.kind === 'devices' && cmd.userId !== userId) throw Error()
            if (cmd.kind === 'verificationRespond') {
              if (!request || request.id !== cmd.id ||
                  (cmd.action === 'accept' && request.state !== 'requested') ||
                  (cmd.action === 'confirm' && request.state !== 'compare')) throw Error()
              request = undefined
            }
            if (cmd.kind === 'securityStatus') request = undefined
            if (!current()) throw Error()
            const result = await send(cmd)
            if (!current()) throw Error()
            if (cmd.kind === 'recoveryCheck') {
              const { valid, keyId } = z.object({ valid: z.boolean(), keyId: id.optional() }).parse(result)
              if (!valid) return { valid: false }
              // Report the local backup flag for this exact key without disclosing the status snapshot.
              const status = z.object({ backup: z.boolean(), keyId: id.optional() }).parse(await send({ kind: 'ownerStatus' }))
              if (!current() || !keyId || status.keyId !== keyId) throw Error()
              return { valid, backupActive: status.backup }
            }
            if (cmd.kind === 'securityStatus') {
              const { verification: v } = z.object({ verification: z.object({
                id, state: id, incoming: z.boolean(), userId: id, deviceId: z.string()
              }).optional() }).parse(result)
              if (v && v.incoming && v.userId === peer.userId && v.deviceId === peer.deviceId &&
                  !['done', 'cancelled'].includes(v.state)) request = v
            }
            return result
          } catch { throw Error('proof_refused') }
          finally { pending = false }
        }
      }
      await exercise(Object.freeze(agent))
      if (pending || !current()) throw Error()
    }
  })
}
