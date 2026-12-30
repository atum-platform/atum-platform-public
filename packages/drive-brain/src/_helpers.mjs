// Internal shared helpers for drive-brain: O_NOFOLLOW 0600 private file readers
// and canonical path isolation utilities.
import { closeSync, constants as fsConstants, fstatSync, openSync, readFileSync } from 'node:fs';
import { open as fsOpen, realpath } from 'node:fs/promises';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';

const privateReadFlags = fsConstants.O_RDONLY | fsConstants.O_NOFOLLOW | fsConstants.O_NONBLOCK;

export function isPrivateStat(stat) {
  return (stat.mode & 0o077) === 0
    && (typeof process.getuid === 'function' && stat.uid === process.getuid());
}

export function readPrivateFileSync(filePath, errorCode = 'database_url_file_unsafe') {
  let fd = null;
  try {
    if (!fsConstants.O_NOFOLLOW) throw Error(errorCode);
    fd = openSync(filePath, privateReadFlags);
    const st = fstatSync(fd);
    if (!st.isFile() || (st.mode & 0o7777) !== 0o600) {
      throw Error(errorCode);
    }
    return readFileSync(fd, 'utf8').trim();
  } catch (error) {
    if (error?.message === errorCode) throw error;
    if (error?.code === 'ELOOP' || error?.code === 'EMLINK') throw Error(errorCode);
    throw error;
  } finally {
    if (fd !== null) closeSync(fd);
  }
}

export async function readPrivateFileAsync(filePath, {
  maxBytes,
  requireNonEmpty = false,
  trim = false,
  errorFactory,
}) {
  if (typeof filePath !== 'string' || !isAbsolute(filePath)) {
    throw errorFactory();
  }
  let handle;
  try {
    if (!fsConstants.O_NOFOLLOW) throw errorFactory();
    handle = await fsOpen(filePath, privateReadFlags);
  } catch {
    throw errorFactory();
  }
  try {
    const stat = await handle.stat();
    if (
      !stat.isFile()
      || (requireNonEmpty && stat.size === 0)
      || stat.size > maxBytes
      || !isPrivateStat(stat)
    ) {
      throw errorFactory();
    }
    const raw = await handle.readFile('utf8');
    const out = trim ? raw.trim() : raw;
    if (requireNonEmpty && !out) throw errorFactory();
    return out;
  } finally {
    await handle.close();
  }
}

export function overlapsCanonicalAtumDrive(candidatePath) {
  const parts = resolve(candidatePath).split(sep).filter(Boolean);
  const segs = parts[0] === 'private' && parts[1] === 'srv' ? parts.slice(1) : parts;
  if (segs.length === 0) return true;
  if (segs[0] === 'srv') {
    if (segs.length === 1) return true;
    if (segs[1] === 'atum') {
      if (segs.length <= 3) return true;
      if (segs[3].toLowerCase() === 'drive') return true;
    }
  }
  return false;
}

export async function resolveExistingRealPath(targetPath) {
  const resolved = resolve(targetPath);
  let probe = resolved;
  const suffix = [];
  while (true) {
    try {
      const real = await realpath(probe);
      return suffix.length > 0 ? join(real, ...suffix.reverse()) : real;
    } catch {
      const parent = dirname(probe);
      if (parent === probe) return resolved;
      suffix.push(relative(parent, probe));
      probe = parent;
    }
  }
}
