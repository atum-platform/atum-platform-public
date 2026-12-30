import { hashSkillBundleFiles } from "./assistant-content.ts";

export const ACCOUNT_PET_BUCKET = "account-pets";
export const MAX_ACCOUNT_PET_REQUEST_BYTES = 4_300_000;
const MAX_RAW_BYTES = 3 * 1024 * 1024;
const MAX_METADATA_BYTES = 16 * 1024;
const MAX_SPEC_BYTES = 256 * 1024;
const SHA256 = /^[a-f0-9]{64}$/u;
const BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/u;

export interface AccountPetBundle {
  schema_version: 1;
  sha256: string;
  files: Array<{ path: "pet.json" | "spritesheet.webp" | "spritesheet.png" | "spec.json"; content_base64: string }>;
}

function record(value: unknown): value is Record<string, unknown> { return value !== null && typeof value === "object" && !Array.isArray(value); }
function exact(value: Record<string, unknown>, keys: readonly string[]) { return Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key)); }
function decoded(value: unknown): Buffer | null {
  if (typeof value !== "string" || !BASE64.test(value)) return null;
  const raw = Buffer.from(value, "base64");
  return raw.toString("base64") === value ? raw : null;
}
function canonical(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(canonical);
  if (record(value)) return Object.fromEntries(Object.keys(value).sort().map((key) => [key, canonical(value[key])]));
  return value;
}
function validCanonicalJson(raw: Buffer, maximum: number, requireCanonical = true): Record<string, unknown> | null {
  if (raw.length > maximum) return null;
  try {
    const value = JSON.parse(raw.toString("utf8"));
    return record(value) && raw.equals(Buffer.from(raw.toString("utf8"), "utf8")) && (!requireCanonical || raw.equals(Buffer.from(JSON.stringify(canonical(value)), "utf8"))) ? value : null;
  } catch { return null; }
}

/** Validates the cosmetic-only pet bundle; no arbitrary file tree is accepted. */
export function validateAccountPetBundle(value: unknown): AccountPetBundle | null {
  if (!record(value) || !exact(value, ["schema_version", "sha256", "files"]) || value.schema_version !== 1
    || typeof value.sha256 !== "string" || !SHA256.test(value.sha256) || !Array.isArray(value.files) || value.files.length < 2 || value.files.length > 3) return null;
  const files: AccountPetBundle["files"] = [];
  const rawFiles: Array<{ path: string; raw: Buffer }> = [];
  const paths = new Set<string>();
  let total = 0;
  for (const file of value.files) {
    if (!record(file) || !exact(file, ["path", "content_base64"]) || typeof file.path !== "string" || typeof file.content_base64 !== "string" || paths.has(file.path)
      || !["pet.json", "spritesheet.webp", "spritesheet.png", "spec.json"].includes(file.path)) return null;
    const raw = decoded(file.content_base64);
    if (!raw || raw.length > MAX_RAW_BYTES - total) return null;
    paths.add(file.path); total += raw.length;
    files.push({ path: file.path as AccountPetBundle["files"][number]["path"], content_base64: file.content_base64 });
    rawFiles.push({ path: file.path, raw });
  }
  const spritePath = paths.has("spritesheet.webp") ? "spritesheet.webp" : "spritesheet.png";
  const petRaw = rawFiles.find((file) => file.path === "pet.json")?.raw;
  // Hash spec bytes exactly as exported by Hermes: Python and JS format
  // floats differently (1.0 versus 1). Re-encoding here breaks real voxel pets.
  // Python's canonical geometry keeps 1.0; JSON.stringify rewrites it as 1.
  // Validate the known fields but hash the exact exported bytes, as for spec.
  const pet = petRaw ? validCanonicalJson(petRaw, MAX_METADATA_BYTES, false) : null;
  const specRaw = rawFiles.find((file) => file.path === "spec.json")?.raw;
  if (!pet || Object.keys(pet).some(key => !["spritesheetPath", "createdBy", "generator", "lookOrigin", "spriteVersionNumber", "lookYawSteps", "lookPitchSteps", "size", "extraRows"].includes(key))
    || pet.spritesheetPath !== spritePath || (pet.createdBy !== undefined && (typeof pet.createdBy !== "string" || Buffer.byteLength(pet.createdBy, "utf8") > 256))
    || ["generator", "lookOrigin"].some(key => pet[key] !== undefined && (typeof pet[key] !== "string" || Buffer.byteLength(pet[key] as string,"utf8") > 64))
    || ["spriteVersionNumber", "lookYawSteps", "lookPitchSteps"].some(key => pet[key] !== undefined && (!Number.isInteger(pet[key]) || Number(pet[key]) < 1 || Number(pet[key]) > 32))
    || (pet.size !== undefined && (typeof pet.size !== "number" || !Number.isFinite(pet.size) || pet.size < 0.5 || pet.size > 2))
    || (pet.extraRows !== undefined && (!Array.isArray(pet.extraRows) || pet.extraRows.length < 1 || pet.extraRows.length > 2
      || new Set(pet.extraRows).size !== pet.extraRows.length || pet.extraRows.some(row => !["sleep", "carried"].includes(String(row)))))
    || (specRaw !== undefined && !validCanonicalJson(specRaw, MAX_SPEC_BYTES, false))
    || !paths.has("pet.json") || (paths.has("spritesheet.webp") === paths.has("spritesheet.png")) || total > MAX_RAW_BYTES
    || hashSkillBundleFiles(rawFiles) !== value.sha256) return null;
  return { schema_version: 1, sha256: value.sha256, files };
}
