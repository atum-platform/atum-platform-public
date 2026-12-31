import { createCipheriv, createDecipheriv, createHash, hkdfSync, randomBytes } from 'node:crypto'
import { closeSync, fsyncSync, openSync, readdirSync, readFileSync, renameSync, unlinkSync,
  writeSync } from 'node:fs'
import path from 'node:path'

/**
 * Sealed local state. The caller supplies a dedicated 32-byte workload key
 * per executor and keeps it outside the store.
 * - Each file is AES-256-GCM under a key derived with HKDF from the workload key and its
 *   purpose. Its label (a hash of what it holds, which is also its file name) and purpose
 *   are bound as associated data: a file renamed, or moved to another purpose, fails to
 *   open. What it holds names itself inside the ciphertext, and the reader checks that the
 *   name hashes to the label.
 * - So no database name, device ID or key name appears on disk.
 * - A write is a temporary file, fsync, rename, then fsync of the directory: after it
 *   returns, the new contents survive a crash or power loss; before, the old ones do.
 */

const MAGIC = Buffer.from('ATUMSEAL1', 'ascii')
const IV_BYTES = 12
const TAG_BYTES = 16
const SALT = Buffer.from('atum.cloud-controller.sealed/1', 'ascii')

export const WORKLOAD_KEY_BYTES = 32

/** The workload key, checked: exactly 32 bytes. A copy, so the caller can wipe its own. */
export function workloadKey(value: Uint8Array): Buffer {
  if (!(value instanceof Uint8Array) || value.byteLength !== WORKLOAD_KEY_BYTES) {
    throw new Error('sealed_key_invalid')
  }

  return Buffer.from(value)
}

function derive(key: Buffer, purpose: string): Buffer {
  return Buffer.from(hkdfSync('sha256', key, SALT, Buffer.from(`seal\0${purpose}`, 'utf8'), 32))
}

function associated(purpose: string, label: string): Buffer {
  return Buffer.concat([MAGIC, Buffer.from(`\0${purpose}\0${label}`, 'utf8')])
}

/** Derive a separate 32-byte secret from the workload key, for another use than sealing
 * (for example the Rust crypto store's own passphrase key). */
export function deriveSecret(key: Buffer, use: string): Buffer {
  return Buffer.from(hkdfSync('sha256', key, SALT, Buffer.from(`derive\0${use}`, 'utf8'), 32))
}

export function seal(key: Buffer, purpose: string, label: string, plaintext: Uint8Array): Buffer {
  const iv = randomBytes(IV_BYTES)
  const cipher = createCipheriv('aes-256-gcm', derive(key, purpose), iv)
  cipher.setAAD(associated(purpose, label))
  const body = Buffer.concat([cipher.update(plaintext), cipher.final()])

  return Buffer.concat([MAGIC, iv, cipher.getAuthTag(), body])
}

export function unseal(key: Buffer, purpose: string, label: string, sealed: Uint8Array): Buffer {
  const bytes = Buffer.from(sealed.buffer, sealed.byteOffset, sealed.byteLength)

  if (bytes.length < MAGIC.length + IV_BYTES + TAG_BYTES || !bytes.subarray(0, MAGIC.length).equals(MAGIC)) {
    throw new Error('sealed_file_invalid')
  }

  const iv = bytes.subarray(MAGIC.length, MAGIC.length + IV_BYTES)
  const tag = bytes.subarray(MAGIC.length + IV_BYTES, MAGIC.length + IV_BYTES + TAG_BYTES)
  const body = bytes.subarray(MAGIC.length + IV_BYTES + TAG_BYTES)
  const decipher = createDecipheriv('aes-256-gcm', derive(key, purpose), iv)
  decipher.setAAD(associated(purpose, label))
  decipher.setAuthTag(tag)

  try {
    return Buffer.concat([decipher.update(body), decipher.final()])
  } catch {
    throw new Error('sealed_file_invalid')
  }
}

/** The label of what is named `name`: a hash, which is also its file name. */
export function sealedLabel(purpose: string, name: string): string {
  return createHash('sha256').update(`${purpose}\0${name}`, 'utf8').digest('hex').slice(0, 40)
}

/** Where the sealed file with this label lives in `directory`. */
export function sealedPath(directory: string, purpose: string, label: string): string {
  if (!/^[0-9a-f]{40}$/.test(label) || !/^[a-z]+$/.test(purpose)) {
    throw new Error('sealed_label_invalid')
  }

  return path.join(directory, `${purpose}-${label}.sealed`)
}

/** Every sealed file of `purpose` in `directory`, with its label and contents. */
export function readSealedFiles(directory: string, purpose: string): { label: string; sealed: Buffer }[] {
  const pattern = new RegExp(`^${purpose}-([0-9a-f]{40})\\.sealed$`)

  return readdirSync(directory)
    .map(entry => pattern.exec(entry))
    .filter((match): match is RegExpExecArray => match !== null)
    .sort((a, b) => a[1].localeCompare(b[1]))
    .map(match => ({ label: match[1], sealed: readFileSync(path.join(directory, match[0])) }))
}

function syncDirectory(directory: string) {
  const fd = openSync(directory, 'r')

  try {
    fsyncSync(fd)
  } catch (error) {
    // Some filesystems refuse fsync on a directory; the rename is still ordered after the
    // file's own fsync there.
    if (!['EINVAL', 'EPERM', 'EISDIR', 'ENOTSUP'].includes((error as NodeJS.ErrnoException).code ?? '')) {
      throw error
    }
  } finally {
    closeSync(fd)
  }
}

/** Replace `file` with `bytes`, durably and atomically. Synchronous on purpose: a caller
 * that must not proceed before its data is on disk (a committed IndexedDB transaction)
 * calls this before it lets anything else run. */
export function writeDurably(file: string, bytes: Uint8Array) {
  const directory = path.dirname(file)
  const temporary = path.join(directory, `.${path.basename(file)}.${randomBytes(6).toString('hex')}.tmp`)
  const fd = openSync(temporary, 'wx', 0o600)

  try {
    let offset = 0

    while (offset < bytes.byteLength) {
      offset += writeSync(fd, bytes, offset, bytes.byteLength - offset)
    }

    fsyncSync(fd)
  } catch (error) {
    closeSync(fd)
    unlinkSync(temporary)
    throw error
  }

  closeSync(fd)

  try {
    renameSync(temporary, file)
  } catch (error) {
    unlinkSync(temporary)
    throw error
  }

  syncDirectory(directory)
}

/** Remove `file` durably; a missing file is already removed. */
export function removeDurably(file: string) {
  try {
    unlinkSync(file)
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
      return
    }

    throw error
  }

  syncDirectory(path.dirname(file))
}

/** Temporary files a crash left behind mid-write. They never replaced anything, so they
 * are removed. */
export function removeInterruptedWrites(directory: string) {
  for (const entry of readdirSync(directory)) {
    if (entry.startsWith('.') && entry.endsWith('.tmp')) {
      unlinkSync(path.join(directory, entry))
    }
  }
}
