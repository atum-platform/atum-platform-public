import { spawnSync } from 'node:child_process'
import { closeSync, constants, existsSync, fstatSync, fsyncSync, openSync, readFileSync, statSync, unlinkSync, utimesSync, writeSync } from 'node:fs'
import path from 'node:path'

/** fsync the directory so a create or unlink survives a crash, as the sealed files do. */
function syncDirectory(directory: string) {
  const fd = openSync(directory, 'r')

  try {
    fsyncSync(fd)
  } catch (error) {
    if (!['EINVAL', 'EPERM', 'EISDIR', 'ENOTSUP'].includes((error as NodeJS.ErrnoException).code ?? '')) {
      throw error
    }
  } finally {
    closeSync(fd)
  }
}

/** The pid the lock file names, or NaN if it is gone or unreadable. */
function lockHolder(file: string): number {
  try {
    return Number.parseInt(readFileSync(file, 'utf8'), 10)
  } catch {
    return Number.NaN
  }
}

/** Renewal cadence, and the grace period for an incomplete lock-file creation. */
export const WRITER_LOCK_RENEW_MS = 5_000
export const WRITER_LOCK_STALE_MS = 20_000

export interface WriterLock {
  release(): void
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0)

    return true
  } catch (error) {
    // EPERM: a process exists that we may not signal.
    return (error as NodeJS.ErrnoException).code === 'EPERM'
  }
}

/**
 * One crypto writer per executor store. Two
 * engines on one store would fork its Olm and Megolm state, so the second is refused.
 *
 * Linux holds a kernel flock on a stable inode across PID namespaces. Other hosts
 * use an exclusive PID file renewed every five seconds and require one host/PID
 * namespace. A paused writer retains authority on either path. Released on exit
 * and on a clean release.
 */
export function acquireWriterLock(directory: string, now = () => Date.now()): WriterLock {
  if (process.platform !== 'linux') return acquirePidWriterLock(directory, now)
  // flock belongs to the open file description, which the parent retains after
  // the helper exits. It survives SIGSTOP and releases on SIGKILL across PID
  // namespaces. Never unlink this inode: doing so would permit a second writer.
  const fd = openSync(path.join(directory, 'writer.flock'), constants.O_RDWR | constants.O_CREAT | constants.O_NOFOLLOW, 0o600)
  let lock: WriterLock
  try {
    const stat = fstatSync(fd)
    if (!stat.isFile() || stat.uid !== process.getuid?.() || (stat.mode & 0o077) !== 0) throw new Error('store_writer_active')
    const result = spawnSync('flock', ['--nonblock', '3'], { env: {}, stdio: ['ignore', 'ignore', 'ignore', fd] })
    if (result.status !== 0) throw new Error(result.status === 1 ? 'store_writer_active' : 'store_writer_lock_unavailable')
    const protocol = readFileSync(fd, 'utf8')
    if (protocol !== 'atum.writer-lock/2\n') {
      // A pre-kernel writer may still be alive outside this PID namespace. Its
      // first upgrade requires the operator to stop all store writers and clear
      // the old PID file; heartbeat silence alone never proves it is dead.
      if (protocol || existsSync(path.join(directory, 'writer.lock'))) throw new Error('store_writer_active')
      writeSync(fd, 'atum.writer-lock/2\n'); fsyncSync(fd); syncDirectory(directory)
    } else {
      try { unlinkSync(path.join(directory, 'writer.lock')) }
      catch (error) { if ((error as NodeJS.ErrnoException).code !== 'ENOENT') throw error }
    }
    lock = acquirePidWriterLock(directory, now)
  } catch (error) { closeSync(fd); throw error }
  let released = false
  const release = () => {
    if (released) return
    released = true; process.removeListener('exit', release)
    try { lock.release() } finally { closeSync(fd) }
  }
  process.once('exit', release)
  return { release }
}

function acquirePidWriterLock(directory: string, now: () => number): WriterLock {
  const file = path.join(directory, 'writer.lock')

  for (let attempt = 0; attempt < 2; attempt++) {
    let fd: number

    try {
      fd = openSync(file, 'wx', 0o600)
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== 'EEXIST') {
        throw error
      }

      let holder = Number.NaN
      let touched = 0

      try {
        holder = Number.parseInt(readFileSync(file, 'utf8'), 10)
        touched = statSync(file).mtimeMs
      } catch {
        // Removed in between: try again.
      }

      if (Number.isInteger(holder) && holder > 0 ? alive(holder) : !touched || now() - touched < WRITER_LOCK_STALE_MS) {
        throw new Error('store_writer_active')
      }

      try {
        unlinkSync(file)
      } catch {
        // Someone else took it over first; the next attempt sees theirs.
      }

      continue
    }

    try {
      writeSync(fd, `${process.pid}\n`)
      fsyncSync(fd)
    } finally {
      closeSync(fd)
    }

    syncDirectory(directory)
    let released = false

    const timer = setInterval(() => {
      // Never refresh a replaced file. Another PID namespace must not share this store.
      if (released || lockHolder(file) !== process.pid) {
        clearInterval(timer)

        return
      }

      try {
        const at = new Date(now())
        utimesSync(file, at, at)
      } catch {
        // Gone: nothing to keep alive.
        clearInterval(timer)
      }
    }, WRITER_LOCK_RENEW_MS)

    timer.unref()

    const release = () => {
      if (released) {
        return
      }

      released = true
      clearInterval(timer)
      process.removeListener('exit', release)

      try {
        if (lockHolder(file) === process.pid) {
          unlinkSync(file)
          syncDirectory(directory)
        }
      } catch {
        // Already gone.
      }
    }

    process.once('exit', release)

    return { release }
  }

  throw new Error('store_writer_active')
}
