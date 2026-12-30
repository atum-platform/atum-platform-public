import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import type { createServiceRoleClient } from "./supabase/service";

const MAX_BYTES = 2 * 1024 * 1024;
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const BASE64 = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/;
const TYPES = new Set<string>(["image/jpeg", "image/png", "image/webp"]);

export type MatrixAgentAvatarInput = { type: "image/jpeg" | "image/png" | "image/webp"; base64: string } | null;
export type MatrixAgentAvatar = (
  owner: string,
  origin: string | null,
  target: string,
  avatar: MatrixAgentAvatarInput,
) => Promise<{ avatarUrl: string | null }>;

function object(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function photoType(bytes: Buffer): NonNullable<MatrixAgentAvatarInput>["type"] | null {
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return "image/jpeg";
  if ([0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a].every((byte,index) => bytes[index] === byte)) return "image/png";
  if (bytes.length >= 12 && [0x52,0x49,0x46,0x46].every((byte,index) => bytes[index] === byte)
    && [0x57,0x45,0x42,0x50].every((byte,index) => bytes[index + 8] === byte)) return "image/webp";
  return null;
}

export function matrixAgentAvatarInput(value: unknown): MatrixAgentAvatarInput {
  if (value === null) return null;
  if (!object(value) || Object.keys(value).sort().join(",") !== "base64,type"
    || typeof value.type !== "string" || !TYPES.has(value.type)
    || typeof value.base64 !== "string" || value.base64.length > Math.ceil(MAX_BYTES / 3) * 4
    || !BASE64.test(value.base64)) throw new MatrixAuthorityError(400);
  const bytes = Buffer.from(value.base64, "base64");
  if (bytes.length < 1 || bytes.length > MAX_BYTES || bytes.toString("base64") !== value.base64
    || photoType(bytes) !== value.type) throw new MatrixAuthorityError(400);
  return { type: value.type as NonNullable<MatrixAgentAvatarInput>["type"], base64: value.base64 };
}

function closedReservation(value: unknown) {
  if (!object(value) || Object.keys(value).sort().join(",") !==
      "contentType,expiresAt,storageBucket,storagePath,uploadId"
    || typeof value.uploadId !== "string" || !UUID.test(value.uploadId)
    || typeof value.storageBucket !== "string" || value.storageBucket !== "atum-avatars-v1"
    || typeof value.storagePath !== "string"
    || !/^assistants\/principals\/[0-9a-f-]{36}\/[0-9a-f-]{36}\/[0-9a-f-]{36}\.(?:jpg|png|webp)$/i.test(value.storagePath)
    || typeof value.contentType !== "string" || !TYPES.has(value.contentType)
    || typeof value.expiresAt !== "string" || !Number.isFinite(Date.parse(value.expiresAt))) {
    throw new MatrixAuthorityError(503);
  }
  return value as { uploadId: string; storageBucket: string; storagePath: string;
    contentType: NonNullable<MatrixAgentAvatarInput>["type"]; expiresAt: string };
}

function closedResult(value: unknown): { avatarUrl: string | null } {
  if (!object(value) || Object.keys(value).sort().join(",") !== "avatarUrl"
    || !(value.avatarUrl === null || typeof value.avatarUrl === "string"
      && value.avatarUrl.length <= 2_048 && /^https:\/\//.test(value.avatarUrl))) {
    throw new MatrixAuthorityError(503);
  }
  return { avatarUrl: value.avatarUrl as string | null };
}

/** One canonical avatar mutation after the caller has established the live origin/target. */
export function matrixAgentAvatar(
  rpc: Rpc,
  serviceFactory: typeof createServiceRoleClient,
): MatrixAgentAvatar {
  return async (owner, origin, target, input) => {
    if (!UUID.test(owner) || !UUID.test(target) || (origin !== null && !UUID.test(origin))) {
      throw new MatrixAuthorityError(400);
    }
    const avatar = matrixAgentAvatarInput(input);
    if (avatar === null) {
      return closedResult(await rpc("matrix_clear_agent_avatar", {
        p_owner: owner, p_origin: origin, p_target: target,
      }));
    }

    const bytes = Buffer.from(avatar.base64, "base64");
    const reservation = closedReservation(await rpc("matrix_reserve_agent_avatar_upload", {
      p_owner: owner, p_origin: origin, p_target: target, p_content_type: avatar.type,
    }));
    if (reservation.contentType !== avatar.type || Date.parse(reservation.expiresAt) <= Date.now()) {
      throw new MatrixAuthorityError(503);
    }
    const service = serviceFactory();
    if (!service) throw new MatrixAuthorityError(503);
    const bucket = service.storage.from(reservation.storageBucket);
    const { error } = await bucket.upload(reservation.storagePath, bytes, {
      contentType: avatar.type, upsert: false,
    });
    if (error) throw new MatrixAuthorityError(503);
    const publicUrl = bucket.getPublicUrl(reservation.storagePath).data.publicUrl;
    if (typeof publicUrl !== "string" || !publicUrl.startsWith("https://")
      || !publicUrl.endsWith(reservation.storagePath)) throw new MatrixAuthorityError(503);

    return closedResult(await rpc("matrix_complete_agent_avatar_upload", {
      p_owner: owner, p_origin: origin, p_target: target, p_upload: reservation.uploadId,
      p_public_url: publicUrl, p_observed_content_type: avatar.type, p_observed_byte_size: bytes.length,
    }));
  };
}
