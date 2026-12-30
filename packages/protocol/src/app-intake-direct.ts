import { z } from "zod";
import { isCanonicalAppLaunchOrigin } from "./app-launch.js";

export const APP_INTAKE_DIRECT_PROFILE = "atum.app-intake-direct/1" as const;
export const APP_INTAKE_NEGOTIATION_HEADER = "Atum-App-Intake-Profile" as const;
export const APP_INTAKE_PROVIDER_PATH = "/api/atum/native-intake/v1" as const;

export const AppIntakeProfileSchema = z.string().max(64).regex(/^atum\.[a-z][a-z0-9-]*\/[1-9][0-9]*$/u);
const profile = z.literal(APP_INTAKE_DIRECT_PROFILE);
const locale = z.string().min(2).max(32).regex(/^[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*$/u);
const opaque = z.string().regex(/^[A-Za-z0-9_-]{42}[AEIMQUYcgkosw048]$/u);
const timestamp = z.iso.datetime({ offset: true });
export const AppIntakeOriginSchema = z.string().refine(value => isCanonicalAppLaunchOrigin(value) && !value.endsWith("/"));
const binding = z.object({
  app_version_id: z.uuid(),
  initiation_id: z.uuid(),
  link_epoch: z.int().positive().max(2_147_483_647),
  session_id: z.uuid(),
}).strict();

const setup = { profile, app_version_id: z.uuid() };
export const AppIntakeSetupResponseSchema = z.union([
  z.object({ ...setup, state: z.enum(["connect", "waiting"]) }).strict(),
  z.object({ ...setup, state: z.literal("ready"), initiation_id: z.uuid() }).strict(),
]);

export const AppIntakeAuthorityRequestSchema = z.object({
  profile,
  app_version_id: binding.shape.app_version_id,
  initiation_id: binding.shape.initiation_id,
  locale,
}).strict();
export const AppIntakeAuthorityResponseSchema = z.object({
  profile, binding, origin: AppIntakeOriginSchema, token: opaque, issued_at: timestamp, expires_at: timestamp,
}).strict().refine(value => {
  const lifetime = Date.parse(value.expires_at) - Date.parse(value.issued_at);
  return lifetime > 0 && lifetime <= 300_000;
});

export const AppIntakeProviderRequestSchema = z.object({ profile, token: opaque }).strict();
export const AppIntakeVerificationResponseSchema = z.object({
  profile, binding, origin: AppIntakeOriginSchema, locale, expires_at: timestamp,
  installation_id: z.uuid(),
  pairwise_subject: z.string().regex(/^ps_[A-Za-z0-9_-]{43}$/u),
}).strict();

export const AppIntakeReceiptSchema = z.object({ profile, binding, receipt: opaque }).strict();
export const AppIntakeRedemptionResponseSchema = z.object({
  profile, binding, room_id: z.string().max(1024).regex(/^![!-9;-~]+:[!-~]+$/u),
}).strict();

const name = z.string().regex(/^[a-z][a-z0-9_]{0,63}$/u);
const boundedCopy = (maximum: number) => z.string().min(1).refine(value =>
  value.trim().length > 0 && Array.from(value).length <= maximum && !/[\p{Cc}]/u.test(value));
const label = boundedCopy(1000);
const revision = z.string().min(1).max(128).regex(/^[A-Za-z0-9._-]+$/u);
const field = { name, label, required: z.boolean() };
const fields = z.array(z.union([
  z.object({ ...field, type: z.enum(["text", "date", "time"]) }).strict(),
  z.object({
    ...field, type: z.literal("select"),
    options: z.array(z.object({ value: boundedCopy(512), label }).strict())
      .min(1).max(64).refine(options => new Set(options.map(option => option.value)).size === options.length),
  }).strict(),
])).min(1).max(32).refine(entries => new Set(entries.map(entry => entry.name)).size === entries.length);

export const AppIntakeFormSchema = z.object({
  profile, binding, state: z.literal("form"), schema_revision: revision, locale, fields,
}).strict();
export const AppIntakeProviderCompleteSchema = AppIntakeReceiptSchema.extend({ state: z.literal("complete") });
export const AppIntakeSubmitSchema = z.object({
  profile, schema_revision: revision,
  values: z.record(name, z.string().refine(value => Array.from(value).length <= 512)).refine(values => Object.keys(values).length <= 32),
}).strict();
export const AppIntakeValidationErrorSchema = z.object({
  profile, binding, state: z.literal("invalid"), field: name.nullable(),
}).strict();
