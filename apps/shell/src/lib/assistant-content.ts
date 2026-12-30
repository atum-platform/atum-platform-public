import { createHash } from "node:crypto";

export const MAX_SKILL_BUNDLE_REQUEST_BYTES = 3 * 1024 * 1024;
export const SKILL_BUNDLE_BUCKET = "assistant-skills";

const MAX_SKILL_FILES = 512;
const MAX_SKILL_RAW_BYTES = 2 * 1024 * 1024;
const MAX_SKILL_PATH_BYTES = 300;
const MAX_BASE64_BYTES = Math.ceil(MAX_SKILL_RAW_BYTES / 3) * 4;
const SHA256 = /^[a-f0-9]{64}$/;
const CANONICAL_BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/;

export interface SkillBundleFile {
  path: string;
  content_base64: string;
}

export interface SkillBundle {
  schema_version: 1;
  sha256: string;
  files: SkillBundleFile[];
}

export interface MemorySnapshot {
  memory: string[];
  user: string[];
}

function record(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function hasExactKeys(value: Record<string, unknown>, keys: readonly string[]): boolean {
  return Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key));
}

function hasUnpairedSurrogate(value: string): boolean {
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = value.charCodeAt(index + 1);
      if (!(next >= 0xdc00 && next <= 0xdfff)) return true;
      index += 1;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return true;
    }
  }
  return false;
}

function validSkillPath(path: unknown): path is string {
  if (typeof path !== "string" || path.length === 0 || Buffer.byteLength(path, "utf8") > MAX_SKILL_PATH_BYTES
    || path.includes("\\") || /\p{Cc}/u.test(path) || hasUnpairedSurrogate(path)) return false;
  const parts = path.split("/");
  if (path.startsWith("/") || parts.some((part) => part === "" || part === "." || part === "..")) return false;
  return !parts.some((part) => {
    if (/[<>:"|?*]/u.test(part) || /[. ]$/u.test(part) || /^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])(?:\..*)?$/iu.test(part)) return true;
    const lowercase = part.toLocaleLowerCase("en-US");
    return lowercase === ".git" || lowercase === ".ssh" || lowercase === ".env" || lowercase.startsWith(".env.")
      || lowercase === "auth.json" || lowercase === "credentials.json" || lowercase.endsWith(".pem") || lowercase.endsWith(".key");
  });
}

function decodeCanonicalBase64(value: unknown): Buffer | null {
  if (typeof value !== "string" || value.length > MAX_BASE64_BYTES || !CANONICAL_BASE64.test(value)) return null;
  const raw = Buffer.from(value, "base64");
  return raw.toString("base64") === value ? raw : null;
}

/** Hashes canonical UTF-8 paths and raw bytes using the Hermes portability contract. */
export function hashSkillBundleFiles(files: ReadonlyArray<{ path: string; raw: Uint8Array }>): string {
  const hash = createHash("sha256");
  const canonical = [...files].sort((left, right) => Buffer.compare(Buffer.from(left.path, "utf8"), Buffer.from(right.path, "utf8")));
  for (const file of canonical) {
    hash.update(file.path, "utf8");
    hash.update("\0", "utf8");
    hash.update(file.raw);
    hash.update("\0", "utf8");
  }
  return hash.digest("hex");
}

/** Returns a normalized v1 bundle only when its shape, files, and integrity hash are valid. */
export function validateSkillBundle(value: unknown): SkillBundle | null {
  if (!record(value) || !hasExactKeys(value, ["schema_version", "sha256", "files"])
    || value.schema_version !== 1 || typeof value.sha256 !== "string" || !SHA256.test(value.sha256)
    || !Array.isArray(value.files) || value.files.length > MAX_SKILL_FILES) return null;

  const paths = new Set<string>();
  const files: SkillBundleFile[] = [];
  const rawFiles: Array<{ path: string; raw: Buffer }> = [];
  let totalRawBytes = 0;

  for (const file of value.files) {
    if (!record(file) || !hasExactKeys(file, ["path", "content_base64"]) || !validSkillPath(file.path) || typeof file.content_base64 !== "string"
      || paths.has(file.path)) return null;
    const raw = decodeCanonicalBase64(file.content_base64);
    if (raw === null || raw.length > MAX_SKILL_RAW_BYTES - totalRawBytes) return null;
    paths.add(file.path);
    totalRawBytes += raw.length;
    files.push({ path: file.path, content_base64: file.content_base64 });
    rawFiles.push({ path: file.path, raw });
  }

  if (!paths.has("SKILL.md") || hashSkillBundleFiles(rawFiles) !== value.sha256) return null;
  return { schema_version: 1, sha256: value.sha256, files };
}

export function validMemorySnapshot(value: unknown): value is MemorySnapshot {
  if (!record(value) || !hasExactKeys(value, ["memory", "user"]) || !Array.isArray(value.memory) || !Array.isArray(value.user)
    || value.memory.length > MAX_SKILL_FILES || value.user.length > MAX_SKILL_FILES) return false;
  if (new Set(value.memory).size !== value.memory.length || new Set(value.user).size !== value.user.length) return false;
  let totalBytes = (Math.max(0, value.memory.length - 1) + Math.max(0, value.user.length - 1)) * 4;
  for (const entry of [...value.memory, ...value.user]) {
    if (typeof entry !== "string" || !entry.trim() || entry !== entry.trim() || entry.includes("\0") || hasUnpairedSurrogate(entry)) return false;
    totalBytes += Buffer.byteLength(entry, "utf8");
    if (totalBytes > 65536) return false;
  }
  return true;
}
