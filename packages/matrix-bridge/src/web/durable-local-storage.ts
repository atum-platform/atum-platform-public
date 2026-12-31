import { existsSync, readFileSync } from 'node:fs'

import { seal, sealedLabel, sealedPath, unseal, writeDurably } from './sealed-file.ts'

const PURPOSE = 'storage'
const NAME = 'localStorage'

/** A browser's usual quota: 5 MiB of UTF-16 code units, keys included. */
export const LOCAL_STORAGE_QUOTA = 5 * 1024 * 1024

/**
 * `localStorage` for a headless Matrix engine under Node: the Web Storage API over one
 * sealed file (sealed-file.ts), rewritten durably at every change. The engine keeps only
 * small values here (its sync filter ids, the selected room), so a full rewrite is cheap.
 */
export class DurableLocalStorage implements Storage {
  [name: string]: unknown

  #values = new Map<string, string>()
  #used = 0
  readonly #file: string
  readonly #label = sealedLabel(PURPOSE, NAME)
  readonly #secret: Buffer
  readonly #quota: number

  constructor(directory: string, secret: Buffer, quota = LOCAL_STORAGE_QUOTA) {
    this.#secret = secret
    this.#quota = quota
    this.#file = sealedPath(directory, PURPOSE, this.#label)

    if (existsSync(this.#file)) {
      const entries = JSON.parse(unseal(secret, PURPOSE, this.#label, readFileSync(this.#file)).toString('utf8')) as unknown

      if (
        !Array.isArray(entries) ||
        !entries.every(entry => Array.isArray(entry) && typeof entry[0] === 'string' && typeof entry[1] === 'string')
      ) {
        throw new Error('durable_local_storage_invalid')
      }

      for (const [name, value] of entries as [string, string][]) {
        this.#values.set(name, value)
        this.#used += name.length + value.length
      }
    }
  }

  get length(): number {
    return this.#values.size
  }

  key(index: number): string | null {
    return [...this.#values.keys()][index] ?? null
  }

  getItem(name: string): string | null {
    return this.#values.get(String(name)) ?? null
  }

  setItem(name: string, value: string) {
    const key = String(name)
    const text = String(value)
    const previous = this.#values.get(key)
    const used = this.#used - (previous === undefined ? 0 : key.length + previous.length) + key.length + text.length

    if (used > this.#quota) {
      throw new DOMException('The quota has been exceeded.', 'QuotaExceededError')
    }

    if (previous === text) {
      return
    }

    this.#values.set(key, text)
    this.#used = used
    this.#persist()
  }

  removeItem(name: string) {
    const key = String(name)
    const previous = this.#values.get(key)

    if (previous === undefined) {
      return
    }

    this.#values.delete(key)
    this.#used -= key.length + previous.length
    this.#persist()
  }

  clear() {
    if (this.#values.size === 0) {
      return
    }

    this.#values.clear()
    this.#used = 0
    this.#persist()
  }

  #persist() {
    writeDurably(
      this.#file,
      seal(this.#secret, PURPOSE, this.#label, Buffer.from(JSON.stringify([...this.#values.entries()]), 'utf8'))
    )
  }
}
