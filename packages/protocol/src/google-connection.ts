import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

// atum.google-connection/2 (spec/google-connection/v2): the truthful custody of the owner's
// Google account after migration 0290. The wire profile is still /1 — no message shape changed —
// while the document version is 2 because /1's sandbox custody row is superseded. These are the
// shapes the Shell and the controller exchange, plus the turn credential the hydrate header
// carries; nothing here reads a real token.
export const GOOGLE_CONNECTION_PROFILE = "atum.google-connection/1" as const;
export const GOOGLE_CONNECTION_CUSTODY_PROFILE = "atum.google-connection/2" as const;
export const GOOGLE_TURN_TOKEN_FILE = "google_token.json" as const;
export const GOOGLE_TURN_CLIENT_FILE = "google_client_secret.json" as const;
export const GOOGLE_MANAGED_PLACEHOLDER = "atum-cloud-managed" as const;
export const GOOGLE_TOKEN_URI = "https://oauth2.googleapis.com/token" as const;
export const GOOGLE_TURN_CREDENTIAL_MODE = 0o600 as const;
export const GOOGLE_TURN_CREDENTIAL_MAX_BYTES = 16_384 as const;
export const GOOGLE_ACCESS_TOKEN_MAX_MS = 3_600_000 as const;
export const GOOGLE_ACCESS_SCOPES = [
  "openid",
  "https://www.googleapis.com/auth/userinfo.email",
  "https://www.googleapis.com/auth/gmail.readonly",
  "https://www.googleapis.com/auth/gmail.send",
  "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
  "https://www.googleapis.com/auth/calendar.events",
  "https://www.googleapis.com/auth/drive.readonly",
  "https://www.googleapis.com/auth/gmail.modify",
  "https://www.googleapis.com/auth/calendar",
  "https://www.googleapis.com/auth/drive",
  "https://www.googleapis.com/auth/contacts.readonly",
  "https://www.googleapis.com/auth/spreadsheets",
  "https://www.googleapis.com/auth/documents",
] as const;

const MAX_SAFE = Number.MAX_SAFE_INTEGER;
const timestamp = z.number().int().min(0).max(MAX_SAFE);
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const accessToken = z.string().check(utf16Min(20)).check(utf16Max(4_096)).regex(/^[A-Za-z0-9._-]+$/u);
const profile = z.literal(GOOGLE_CONNECTION_PROFILE);

export const GoogleAccessScopeSchema = z.enum(GOOGLE_ACCESS_SCOPES);
const unique = (values: readonly unknown[]) => new Set(values).size === values.length;
export const GoogleScopeSetSchema = z.array(GoogleAccessScopeSchema).length(GOOGLE_ACCESS_SCOPES.length)
  .refine(unique, "scopes must be unique");
const GoogleTokenScopesSchema = z.array(GoogleAccessScopeSchema).min(1).max(GOOGLE_ACCESS_SCOPES.length)
  .refine(unique, "scopes must be unique");
const approvedAgents = z.tuple([z.literal("main")]);

export const GoogleTokenFileSchema = z.object({
  type: z.literal("authorized_user"),
  token: accessToken,
  expiry: z.string().regex(/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$/u),
  refresh_token: z.literal(GOOGLE_MANAGED_PLACEHOLDER),
  client_id: z.literal(GOOGLE_MANAGED_PLACEHOLDER),
  client_secret: z.literal(GOOGLE_MANAGED_PLACEHOLDER),
  token_uri: z.literal(GOOGLE_TOKEN_URI),
  scopes: GoogleTokenScopesSchema.optional(),
}).strict();

export const GoogleClientFileSchema = z.object({
  installed: z.object({
    client_id: z.literal(GOOGLE_MANAGED_PLACEHOLDER),
    client_secret: z.literal(GOOGLE_MANAGED_PLACEHOLDER),
    auth_uri: z.literal("https://accounts.google.com/o/oauth2/auth"),
    token_uri: z.literal(GOOGLE_TOKEN_URI),
    redirect_uris: z.tuple([z.literal("http://localhost")]),
  }).strict(),
}).strict();

export const GoogleHydrateCredentialsSchema = z.object({
  [GOOGLE_TURN_TOKEN_FILE]: GoogleTokenFileSchema,
  [GOOGLE_TURN_CLIENT_FILE]: GoogleClientFileSchema,
}).strict();

export const GoogleTokenResponseSchema = z.object({
  profile,
  state: z.literal("active"),
  accessToken,
  expiresAt: timestamp,
  scopes: GoogleScopeSetSchema,
  latchState: z.literal("latched"),
  modelPolicy: z.literal("google_protected_only"),
}).strict();

export const GoogleStatusResponseSchema = z.union([
  z.object({
    profile, revision: z.number().int().min(0).max(MAX_SAFE), state: z.literal("disconnected"),
    scopes: z.array(GoogleAccessScopeSchema).max(0), approvedAgents, latchState: z.literal("none"),
    modelPolicy: z.literal("none"),
  }).strict(),
  z.object({
    profile, revision: z.number().int().min(1).max(MAX_SAFE), state: z.literal("disconnected"),
    scopes: z.array(GoogleAccessScopeSchema).max(0), approvedAgents, latchState: z.literal("latched"),
    modelPolicy: z.literal("google_protected_only"),
  }).strict(),
  z.object({
    profile, revision: z.number().int().min(1).max(MAX_SAFE), state: z.literal("ready"),
    scopes: GoogleScopeSetSchema, approvedAgents, latchState: z.enum(["none", "latched"]),
    modelPolicy: z.literal("google_protected_only"), connectedAt: timestamp,
  }).strict(),
  z.object({
    profile, revision: z.number().int().min(1).max(MAX_SAFE), state: z.literal("attention"),
    scopes: GoogleScopeSetSchema, approvedAgents, latchState: z.enum(["none", "latched"]),
    modelPolicy: z.literal("google_protected_only"),
    reason: z.enum(["revocation_unknown", "provider_unavailable"]),
  }).strict(),
]);

export const GoogleConnectRequestSchema = z.object({
  profile, requestId: uuid, returnTo: z.enum(["desktop", "mobile"]),
}).strict();

export const GoogleConnectResponseSchema = z.object({
  profile, state: z.literal("authorization_required"), operationId: uuid,
  authorizeUrl: z.string().check(utf16Min(20)).check(utf16Max(4_096)).regex(/^https:\/\/accounts[.]google[.]com\/o\/oauth2\/v2\/auth[?][!-~]+$/u),
  expiresAt: timestamp,
}).strict();

export const GoogleCallbackResultSchema = z.union([
  z.object({ profile, state: z.literal("connected"), operationId: uuid }).strict(),
  z.object({ profile, state: z.literal("refused"), operationId: uuid,
    reason: z.enum(["invalid", "expired", "provider_refused", "provider_unavailable"]) }).strict(),
]);

export const GoogleDisconnectRequestSchema = z.object({
  profile, requestId: uuid, expectedRevision: z.number().int().min(0).max(MAX_SAFE),
}).strict();

export const GoogleDisconnectResponseSchema = z.object({
  profile, state: z.literal("revoking"), operationId: uuid, revision: z.number().int().min(1).max(MAX_SAFE),
}).strict();

export const GoogleOwnerTokenRequestSchema = z.object({ profile, requestId: uuid }).strict();

export const GoogleControllerTokenRequestSchema = z.object({
  profile, operation: z.literal("mint"), requestId: uuid, executorId: uuid, leaseToken: uuid, invocationId: uuid,
}).strict();

export const GoogleLatchRequestSchema = z.object({ profile, requestId: uuid }).strict();

export const GoogleLatchResponseSchema = z.object({
  profile, state: z.literal("latched"), latchedAt: timestamp, modelPolicy: z.literal("google_protected_only"),
}).strict();

export const GoogleErrorSchema = z.object({
  error: z.enum(["matrix_400", "matrix_403", "matrix_409", "matrix_503"]),
  details: z.object({ reason: z.enum(["invalid", "not_connected", "not_eligible", "stale_revision", "provider_unavailable"]) }).strict(),
}).strict();

export const GoogleCustodyVectorSchema = z.union([
  z.object({ location: z.literal("database"), refreshCredential: z.literal("sealed_ciphertext"),
    accessCredential: z.literal("absent"), durable: z.literal("ciphertext_only"), maxTtlMs: z.literal(0) }).strict(),
  z.object({ location: z.literal("shell_memory"), refreshCredential: z.literal("plaintext_ephemeral"),
    accessCredential: z.literal("memory_only"), durable: z.literal("none"), maxTtlMs: z.literal(GOOGLE_ACCESS_TOKEN_MAX_MS) }).strict(),
  z.object({ location: z.literal("controller_memory"), refreshCredential: z.literal("absent"),
    accessCredential: z.literal("memory_only"), durable: z.literal("none"), maxTtlMs: z.literal(GOOGLE_ACCESS_TOKEN_MAX_MS) }).strict(),
  z.object({ location: z.literal("turn_sandbox"), refreshCredential: z.literal("absent"),
    accessCredential: z.literal("turn_file_0600"), durable: z.literal("none"), maxTtlMs: z.literal(GOOGLE_ACCESS_TOKEN_MAX_MS) }).strict(),
]);

export const GoogleTurnCredentialSchema = z.object({
  name: z.enum([GOOGLE_TURN_TOKEN_FILE, GOOGLE_TURN_CLIENT_FILE]),
  contents: z.enum(["access_token_plus_placeholders", "placeholders_only"]),
  path: z.literal("hermes_home_root"),
  mode: z.literal(GOOGLE_TURN_CREDENTIAL_MODE),
  maxBytes: z.literal(GOOGLE_TURN_CREDENTIAL_MAX_BYTES),
  lifetimeMs: z.number().int().min(1).max(GOOGLE_ACCESS_TOKEN_MAX_MS),
  durable: z.literal("none"),
  inHomeFiles: z.literal(false),
  inArchiveFiles: z.literal(false),
  inExport: z.literal(false),
  modelContext: z.literal("absent"),
  fileToolRead: z.literal("denied"),
  toolOutput: z.literal("redacted"),
  answer: z.literal("redacted"),
}).strict();

export const GoogleWireNegativeSchema = z.union([
  z.object({ wire: z.literal("shell_token_response"), refreshToken: z.literal("absent"),
    clientSecret: z.literal("absent"), accessToken: z.literal("one_hour_bearer") }).strict(),
  z.object({ wire: z.literal("controller_hydrate_header"), refreshToken: z.literal("absent"),
    clientSecret: z.literal("placeholder_only"), accessToken: z.literal("one_hour_bearer") }).strict(),
  z.object({ wire: z.literal("home_export"), refreshToken: z.literal("absent"),
    clientSecret: z.literal("absent"), accessToken: z.literal("absent") }).strict(),
  z.object({ wire: z.literal("model_context"), refreshToken: z.literal("absent"),
    clientSecret: z.literal("absent"), accessToken: z.literal("absent") }).strict(),
]);

export const GoogleReadyScopesSchema = z.object({
  count: z.literal(GOOGLE_ACCESS_SCOPES.length), scopes: GoogleScopeSetSchema,
}).strict();

export const GoogleCustodyVectorsSchema = z.object({ vectors: z.array(GoogleCustodyVectorSchema).length(4) }).strict();
export const GoogleTurnCredentialVectorsSchema = z.object({
  turnMaxMs: z.literal(GOOGLE_ACCESS_TOKEN_MAX_MS),
  maxLifetimeMs: z.number().int().min(1).max(GOOGLE_ACCESS_TOKEN_MAX_MS),
  credentials: z.array(GoogleTurnCredentialSchema).length(2),
}).strict();
export const GoogleWireNegativeVectorsSchema = z.object({ vectors: z.array(GoogleWireNegativeSchema).length(4) }).strict();
