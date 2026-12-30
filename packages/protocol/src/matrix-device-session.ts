import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

// Matrix device IDs are opaque, case-sensitive strings (Matrix spec, max 255 bytes).
export const MatrixSessionDeviceIdSchema = z.string().min(1).check(utf16Max(255))
  .refine(value => new TextEncoder().encode(value).length <= 255 && !/[\x00-\x1f\x7f]/u.test(value));
export const EndOwnDeviceSessionRequestSchema = z.object({
  deviceId: MatrixSessionDeviceIdSchema,
}).strict();
export const EndOwnDeviceSessionResponseSchema = z.object({
  schemaVersion: z.literal(1),
  deviceId: MatrixSessionDeviceIdSchema,
  status: z.literal("ended"),
}).strict();
export type EndOwnDeviceSessionRequest = z.infer<typeof EndOwnDeviceSessionRequestSchema>;
export type EndOwnDeviceSessionResponse = z.infer<typeof EndOwnDeviceSessionResponseSchema>;
