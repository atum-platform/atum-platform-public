import { BotApiAllowedUpdatesSchema } from "./bot-api-chips.js";
import { BOT_API_MATRIX_RICH_KEY, BotApiMatrixRichSchema } from "./bot-api-rich.js";
import {
  ATUM_PANEL_CONTEXT_MAX_BYTES,
  AtumPanelContextSchema,
  parseAtumPanelContext,
  BOT_API_VERSION,
  BOT_API_MAX_SAFE_ID,
  BOT_API_PAIRWISE_ID_MAX,
  BOT_API_IMAGE_MAX_BYTES,
  BOT_API_IMAGE_MAX_PIXELS,
  BotApiParseModeSchema,
  BotApiUserSchema,
  BotApiPrivateChatSchema,
  BotApiGroupChatSchema,
  BotApiChatSchema,
  BotApiPhotoSizeSchema,
  BotApiInlineKeyboardButtonSchema,
  BotApiInlineKeyboardMarkupSchema,
  BotApiReplyMessageSchema,
  BotApiMessageSchema,
  BotApiChipRefreshSchema,
  BotApiChipRefreshUpdateSchema,
  BotApiReportBindingRequestSchema,
  BotApiReportBindingResultSchema,
  BotApiChipDismissSchema,
  BotApiMessageUpdateSchema,
  BotApiChipDismissUpdateSchema,
  BotApiUpdateSchema,
  BotApiFileSchema,
  BotApiWebhookInfoSchema,
  BotApiResponseParametersSchema,
  BotApiErrorSchema,
  botApiSuccessSchema,
  BotApiBooleanResponseSchema,
  BotApiUserResponseSchema,
  BotApiMessageResponseSchema,
  BotApiFileResponseSchema,
  BotApiWebhookInfoResponseSchema,
  BotApiSetChatChipsResponseSchema,
  BotApiCapabilitiesResponseSchema,
  BotApiChatIdSchema,
  BotApiSendMessageRequestSchema,
  BotApiSendPhotoRequestSchema,
  BotApiSendChatActionRequestSchema,
  BotApiGetFileRequestSchema,
  BotApiSetWebhookRequestSchema,
  BotApiDeleteWebhookRequestSchema,
  BotApiEmptyRequestSchema,
  BOT_API_SUPPORTED_METHODS,
  BotApiSupportedMethodSchema,
  BotApiMethodRequestSchemas,
  BotApiMethodResponseSchemas,
  BotApiIdempotencyKeySchema,
} from "@atum-platform/app-protocol";
import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

// The app-facing 1.1 wire lives in the public app protocol (wire slice 1).
export {
  BOT_API_VERSION,
  BOT_API_MAX_SAFE_ID,
  BOT_API_PAIRWISE_ID_MAX,
  BOT_API_IMAGE_MAX_BYTES,
  BOT_API_IMAGE_MAX_PIXELS,
  BotApiParseModeSchema,
  BotApiUserSchema,
  BotApiPrivateChatSchema,
  BotApiGroupChatSchema,
  BotApiChatSchema,
  BotApiPhotoSizeSchema,
  BotApiInlineKeyboardButtonSchema,
  BotApiInlineKeyboardMarkupSchema,
  BotApiReplyMessageSchema,
  BotApiMessageSchema,
  BotApiChipRefreshSchema,
  BotApiChipRefreshUpdateSchema,
  BotApiReportBindingRequestSchema,
  BotApiReportBindingResultSchema,
  BotApiChipDismissSchema,
  BotApiMessageUpdateSchema,
  BotApiChipDismissUpdateSchema,
  BotApiUpdateSchema,
  BotApiFileSchema,
  BotApiWebhookInfoSchema,
  BotApiResponseParametersSchema,
  BotApiErrorSchema,
  botApiSuccessSchema,
  BotApiBooleanResponseSchema,
  BotApiUserResponseSchema,
  BotApiMessageResponseSchema,
  BotApiFileResponseSchema,
  BotApiWebhookInfoResponseSchema,
  BotApiSetChatChipsResponseSchema,
  BotApiCapabilitiesResponseSchema,
  BotApiChatIdSchema,
  BotApiSendMessageRequestSchema,
  BotApiSendPhotoRequestSchema,
  BotApiSendChatActionRequestSchema,
  BotApiGetFileRequestSchema,
  BotApiSetWebhookRequestSchema,
  BotApiDeleteWebhookRequestSchema,
  BotApiEmptyRequestSchema,
  BOT_API_SUPPORTED_METHODS,
  BotApiSupportedMethodSchema,
  BotApiMethodRequestSchemas,
  BotApiMethodResponseSchemas,
  BotApiIdempotencyKeySchema,
  AtumPanelContextSchema,
  parseAtumPanelContext,
};
export type {
  AtumPanelContext,
  BotApiParseMode,
  BotApiUser,
  BotApiChat,
  BotApiMessage,
  BotApiUpdate,
  BotApiFile,
  BotApiSupportedMethod,
} from "@atum-platform/app-protocol";

export const BOT_API_MATRIX_METADATA_VERSION = "io.atum.bot_api/1" as const;
export const BOT_API_INGRESS_UPLOAD_TTL_SECONDS = 10 * 60;
export const BOT_API_SIGNED_MEDIA_URL_TTL_SECONDS = 10 * 60;
const uuid = z.string().uuid(), sha256 = z.string().regex(/^[a-f0-9]{64}$/), iso = z.string().datetime({ offset: true });
const positive = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const unix = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const validUnicode = (v: string): boolean => { for (let i=0;i<v.length;i+=1) { const n=v.charCodeAt(i); if(n>=0xd800&&n<=0xdbff){const x=v.charCodeAt(++i);if(!(x>=0xdc00&&x<=0xdfff))return false;}else if(n>=0xdc00&&n<=0xdfff)return false;} return true; };
const text = z.string().min(1).check(utf16Max(4096)).refine(validUnicode), caption = z.string().min(1).check(utf16Max(1024)).refine(validUnicode);
const networkUrl = z.string().url().refine(v=>{const u=new URL(v);return u.protocol==="https:"&&!u.port&&!u.username&&!u.password&&!u.hash;});
const buttonUrl = z.string().url().refine(v=>{const u=new URL(v);return u.protocol==="https:"&&!u.username&&!u.password;});
const webhookHostname = z.string().check(utf16Max(253)).regex(/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/u);



export const BotApiCredentialTokenSchema=z.string().regex(/^atum_[A-Za-z0-9]{12}_[A-Za-z0-9_-]{43}$/);
export const BotApiCredentialRecordSchema=z.strictObject({key_id:z.string().regex(/^[A-Za-z0-9]{12}$/),app_id:uuid,bot_id:uuid,sha256_digest:sha256,prefix:z.string().regex(/^atum_[A-Za-z0-9]{12}$/),created_at:iso,expires_at:iso.nullable(),revoked_at:iso.nullable(),last_used_at:iso.nullable()});
export const BotApiRpcErrorCodeSchema=z.enum(["bot_api_unauthorized","bot_api_unknown_app","bot_api_invalid","bot_api_webhook_url_denied","bot_api_access_revoked","bot_api_id_exhausted","bot_api_stale_epoch","bot_api_lease_lost","bot_api_idempotency_conflict","bot_api_not_reservable","bot_api_file_forbidden","bot_api_file_expired","bot_api_rate_limited","bot_api_not_found","bot_api_revision_conflict"]);
const ingressObjectRef=z.string().regex(/^bot-api-ingress\/[0-9a-f-]{36}\/[A-Za-z0-9_.-]{16,192}$/);
export const BotApiIngressPhotoSchema=z.strictObject({object_ref:ingressObjectRef,sha256,mime:z.enum(["image/jpeg","image/png","image/webp"]),width:z.number().int().positive().max(65535),height:z.number().int().positive().max(65535),size:z.number().int().positive().max(BOT_API_IMAGE_MAX_BYTES)}).refine(v=>v.width*v.height<=BOT_API_IMAGE_MAX_PIXELS);
/**
 * `atum.panel-context/1` negotiation (spec/bot-api/v1.7). Desktop sends the header to ask for the
 * manifest's `panel_context` sibling. Shell returns it on `GET /bots` to say its parser accepts the
 * draft field; that response header is version support and grants nothing.
 */
export const PANEL_CONTEXT_PROFILE = "atum.panel-context/1" as const;
export const PANEL_CONTEXT_NEGOTIATION_HEADER = "Atum-Panel-Context-Profile" as const;
/** `io.atum.app_bot.panel_context` on the person's own `m.room.message`. Matrix content stays private. */
export const BOT_API_MATRIX_PANEL_CONTEXT_KEY = "io.atum.app_bot.panel_context" as const;
const panelContextUuid = z.string().regex(/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/);
export const BotApiMatrixPanelContextSchema = z.strictObject({ v: z.literal(1), app_id: panelContextUuid, ...AtumPanelContextSchema.shape })
  .refine(value => value.entity === undefined || value.path !== undefined, { message: "entity requires a path" })
  .refine(value => new TextEncoder().encode(JSON.stringify(value)).length <= ATUM_PANEL_CONTEXT_MAX_BYTES, { message: "panel context is too large" });
export type BotApiMatrixPanelContext = z.infer<typeof BotApiMatrixPanelContextSchema>;
const panelContextKind = (v: { kind: string; panel_context?: unknown }): boolean => v.panel_context === undefined || v.kind !== "start";
const panelContextKindError = { message: "panel context requires a message draft", path: ["panel_context"] };
const ingressDraft=z.strictObject({sender_principal_ref:z.string().min(1).check(utf16Max(1024)),display_name:z.string().refine(v=>[...v].length<=64&&!/[\u0000-\u001f\u007f]/u.test(v)).optional(),timestamp:unix,kind:z.enum(["text","photo","start"]),text:text.optional(),caption:caption.optional(),reply_source_event_ref:z.string().min(1).check(utf16Max(255)).optional(),photo:z.array(BotApiIngressPhotoSchema).min(1).max(4).optional(),panel_context:z.exactOptional(AtumPanelContextSchema)});
export const BotApiIngressDraftSchema=ingressDraft.refine(panelContextKind,panelContextKindError);
export const BotApiIngressAdmitRequestSchema=z.strictObject({protocol:z.literal(BOT_API_VERSION),operation:z.literal("atum.bot_api_ingress_admit"),app_id:uuid,source_transport:z.literal("client_sync"),room_ref:z.string().min(1).check(utf16Max(255)),event_ref:z.string().min(1).check(utf16Max(255)),source_kind:z.enum(["message","start"]),admitted_room_ref:z.string().min(1).check(utf16Max(255)),draft:BotApiIngressDraftSchema.optional()});
export const BotApiIngressAdmitResponseSchema=z.strictObject({admission_id:uuid,app_id:uuid,bot_id:uuid,mode:z.enum(["legacy_turn","bot_api"]),update:BotApiUpdateSchema.nullable(),duplicate:z.boolean()});
export const BotApiHostIngressPhotoSchema=BotApiIngressPhotoSchema;
export const BotApiHostIngressDraftSchema=ingressDraft.omit({photo:true}).refine(panelContextKind,panelContextKindError);
export const BotApiHostIngressAdmitRequestSchema=z.strictObject({room_ref:z.string().min(1).check(utf16Max(255)),event_ref:z.string().min(1).check(utf16Max(255)),source_kind:z.enum(["message","start"]),admitted_room_ref:z.string().min(1).check(utf16Max(255)),draft:BotApiHostIngressDraftSchema,photo:z.array(BotApiHostIngressPhotoSchema).min(1).max(4).optional()});
export const BotApiHostIngressAdmitResponseSchema=z.strictObject({duplicate:z.boolean(),update_id:positive});
export const BotApiHostIngressPhotoUploadRequestSchema=z.strictObject({mime:z.enum(["image/jpeg","image/png","image/webp"]),size:z.number().int().positive().max(BOT_API_IMAGE_MAX_BYTES),sha256});
export const BotApiHostIngressPhotoUploadResponseSchema=z.strictObject({upload_url:networkUrl,object_ref:ingressObjectRef,expires_at:iso});
export const BotApiWebhookInfoReadRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_webhook_info"),app_id:uuid});
export const BotApiWebhookInfoReadResponseSchema=z.strictObject({config_epoch:positive,info:BotApiWebhookInfoSchema});
export const BotApiWebhookSetRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_webhook_set"),app_id:uuid,expected_epoch:positive,url:networkUrl.nullable(),secret_token:z.string().regex(/^[A-Za-z0-9_-]{1,256}$/).nullable(),allowed_updates:BotApiAllowedUpdatesSchema,drop_pending:z.boolean().default(false),max_connections:z.number().int().min(1).max(8).default(8)});
export const BotApiWebhookSetResponseSchema=z.strictObject({config_epoch:positive,dropped:z.number().int().nonnegative(),resumed:z.boolean()});
export const BotApiWebhookClaimRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_webhook_claim"),app_id:uuid,lease_owner:z.string().min(1).check(utf16Max(128)),limit:z.number().int().min(1).max(8).default(8)});
export const BotApiWebhookLeaseSchema=z.strictObject({delivery_id:uuid,app_id:uuid,bot_id:uuid,chat_id:BotApiChatIdSchema,update_id:positive,config_epoch:positive,lease_owner:z.string().min(1).check(utf16Max(128)),lease_fence:positive,lease_expires_at:iso,attempt:z.number().int().positive(),endpoint:networkUrl,allowed_hosts:z.array(webhookHostname).max(8).default([]),secret_token:z.string().regex(/^[A-Za-z0-9_-]{1,256}$/),exact_body:z.string().check(utf16Min(2)),exact_body_sha256:sha256,
  // 0628 "seen": the admitted Matrix user message (absent for /start, chip_dismiss, or a pre-0628 claim).
  read_room_ref:z.string().min(1).check(utf16Max(255)).optional(),read_event_ref:z.string().regex(/^\$[!-~]{1,1023}$/).optional()});
export const BotApiWebhookClaimResponseSchema=z.array(BotApiWebhookLeaseSchema).max(8);
const completion=z.enum(["accepted","retry","paused","dead_letter","terminal_not_received","quarantined"]);
export const BotApiWebhookCompleteRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_webhook_complete"),app_id:uuid,delivery_id:uuid,lease_owner:z.string().min(1).check(utf16Max(128)),lease_fence:positive,config_epoch:positive,outcome:completion,retry_at:iso.optional(),reason:z.string().min(1).check(utf16Max(256)).optional(),http_status:z.number().int().min(100).max(599).optional()});
export const BotApiWebhookCompleteResponseSchema=z.strictObject({state:completion,update_id:positive});
export const BotApiHostWebhookClaimRequestSchema=z.strictObject({owner:z.string().min(1).check(utf16Max(128)),limit:z.number().int().min(1).max(8)});
export const BotApiHostWebhookCompleteRequestSchema=BotApiWebhookCompleteRequestSchema.omit({operation:true,app_id:true});
export const BotApiChatResolveRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_chat_resolve"),app_id:uuid,chat_id:BotApiChatIdSchema});
export const BotApiChatResolveResponseSchema=z.strictObject({app_id:uuid,bot_id:uuid,chat_id:BotApiChatIdSchema,room_ref:z.string().min(1).check(utf16Max(255)),device_generation:positive});
export const BotApiOutboundPhotoInputSchema=z.strictObject({object_ref:z.string().min(1).check(utf16Max(1024)),sha256,mime:z.enum(["image/jpeg","image/png","image/webp"]),width:z.number().int().positive().max(65535),height:z.number().int().positive().max(65535),size:z.number().int().positive().max(BOT_API_IMAGE_MAX_BYTES)}).refine(v=>v.width*v.height<=BOT_API_IMAGE_MAX_PIXELS);
export const BotApiOutboundReserveRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_outbound_reserve"),app_id:uuid,bot_id:uuid,chat_id:BotApiChatIdSchema,room_ref:z.string().min(1).check(utf16Max(255)),method:z.enum(["sendMessage","sendPhoto","sendChatAction"]),request:z.record(z.string(),z.unknown()),request_sha256:sha256,idempotency_key:BotApiIdempotencyKeySchema.optional(),device_generation:positive});
const outboundState=z.enum(["reserved","leased","confirmed","unknown","failed","access_revoked"]);
export const BotApiOutboundReserveResponseSchema=z.strictObject({outbound_id:uuid,bot_id:uuid,message:BotApiMessageSchema.optional(),state:outboundState,duplicate:z.boolean(),matrix_txn_id:z.string().regex(/^atum-bot-[A-Za-z0-9_-]{16,192}$/)});
export const BotApiOutboundIdempotencyLookupRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_outbound_idempotency_lookup"),app_id:uuid,idempotency_key:BotApiIdempotencyKeySchema,request_sha256:sha256});
export const BotApiOutboundIdempotencyLookupResponseSchema=BotApiOutboundReserveResponseSchema.nullable();
export const BotApiOutboundLeaseRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_outbound_lease"),app_id:uuid,outbound_id:uuid,lease_owner:z.string().min(1).check(utf16Max(128))});
export const BotApiOutboundLeaseResponseSchema=z.strictObject({outbound_id:uuid,app_id:uuid,bot_id:uuid,chat_id:BotApiChatIdSchema,admitted_room_ref:z.string().min(1).check(utf16Max(255)),method:z.enum(["sendMessage","sendPhoto","sendChatAction","chatChipsSignal"]),request:z.record(z.string(),z.unknown()),message:BotApiMessageSchema.optional(),matrix_transaction_id:z.string().regex(/^atum-bot-[A-Za-z0-9_-]{16,192}$/),device_generation:positive,lease_owner:z.string().min(1).check(utf16Max(128)),lease_fence:positive,lease_expires_at:iso});
export const BotApiOutboundClaimRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_outbound_claim"),app_id:uuid,owner:z.string().min(1).check(utf16Max(128)),limit:z.number().int().min(1).max(100).default(25)});
export const BotApiOutboundClaimResponseSchema=z.array(BotApiOutboundLeaseResponseSchema).max(100);
export const BotApiOutboundPublishRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_outbound_publish"),app_id:uuid,bot_id:uuid,outbound_id:uuid,lease_owner:z.string().min(1).check(utf16Max(128)),lease_fence:positive,outcome:z.enum(["confirmed","unknown","failed","access_revoked"]),matrix_event_ref:z.string().min(1).check(utf16Max(255)).optional()});
export const BotApiOutboundPublishResponseSchema=z.strictObject({state:z.enum(["confirmed","unknown","failed","access_revoked"]),message_id:positive.optional()});
export const BotApiHostOutboundPhotoSchema=z.strictObject({url:networkUrl,mime_type:z.enum(["image/jpeg","image/png","image/webp"]),file_ref:z.string().regex(/^mref_[A-Za-z0-9_-]{16,192}$/),width:z.number().int().positive().max(65535),height:z.number().int().positive().max(65535),sha256,size:z.number().int().positive().max(BOT_API_IMAGE_MAX_BYTES)}).refine(v=>v.width*v.height<=BOT_API_IMAGE_MAX_PIXELS);
export const BotApiHostOutboundClaimRequestSchema=z.strictObject({owner:z.string().min(1).check(utf16Max(128)),limit:z.number().int().min(1).max(100)});
export const BotApiHostOutboundCompleteRequestSchema=BotApiOutboundPublishRequestSchema.omit({operation:true,app_id:true});
export const BotApiMediaFetchRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_media_fetch"),app_id:uuid,file_id:z.string()});
export const BotApiMediaResolvePathRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_media_resolve_path"),file_path:z.string().regex(/^media\/[A-Za-z0-9/_.-]{1,384}$/)});
export const BotApiMediaResponseSchema=z.strictObject({app_id:uuid,bot_id:uuid,chat_id:BotApiChatIdSchema,file_id:z.string(),file_unique_id:z.string(),file_path:z.string(),file_size:z.number().int().positive(),object_ref:z.string(),sha256:sha256.optional(),mime_type:z.enum(["image/jpeg","image/png","image/webp"]),expires_at:iso});
export const BotApiRateLimitCheckRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_ratelimit_check"),app_id:uuid,bucket:z.enum(["token_api","chat_send","chat_action","chat_chips","webhook_config"]),subject:z.string().min(1).check(utf16Max(255)),cost:z.number().int().positive().default(1)});
export const BotApiFailedTokenRateLimitCheckRequestSchema=z.strictObject({operation:z.literal("atum.bot_api_failed_token_ratelimit_check"),bucket:z.enum(["failed_token_ip","failed_token_key"]),subject:z.string().min(1).check(utf16Max(255)),cost:z.number().int().positive().default(1)});
export const BotApiRateLimitCheckResponseSchema=z.strictObject({allowed:z.boolean(),retry_after:z.number().int().nonnegative(),remaining:z.number().int().nonnegative()});
export const BotApiAdminIssueTokenSchema=z.strictObject({app_id:uuid,expires_at:iso.nullable().default(null)}), BotApiAdminRotateTokenSchema=z.strictObject({app_id:uuid,predecessor_key_id:z.string(),overlap_seconds:z.number().int().min(0).max(86399).default(86399)}), BotApiAdminRevokeTokenSchema=z.strictObject({app_id:uuid,key_id:z.string()}), BotApiAdminPauseSchema=z.strictObject({app_id:uuid,reason:z.string().min(1).check(utf16Max(256))}), BotApiAdminDeliveryActionSchema=z.strictObject({app_id:uuid,delivery_id:uuid,reason:z.string().min(1).check(utf16Max(256))});
export const BotApiOperatorSetModeResponseSchema=z.strictObject({app_id:uuid,bot_id:uuid,mode:z.enum(["legacy_turn","bot_api"])});
export const BotApiHealthSummarySchema=z.strictObject({bot_id:uuid,pending_count:z.number().int().nonnegative(),oldest_pending_age_s:z.number().int().nonnegative().nullable(),dead_letter_count:z.number().int().nonnegative(),last_2xx_at:iso.nullable(),endpoint_state:z.enum(["unset","active","paused","revoked"])});

export const BotApiMatrixButtonMetadataSchema=z.strictObject({label:z.string().min(1).check(utf16Max(64)),kind:z.literal("url"),url:buttonUrl});
export const BotApiMatrixMetadataSchema=z.strictObject({version:z.literal(BOT_API_MATRIX_METADATA_VERSION),bot_id:uuid,public_message_id:positive,keyboard:z.array(z.array(BotApiMatrixButtonMetadataSchema).min(1).max(4)).min(1).max(8).optional(),photo:z.strictObject({file_ref:z.string(),width:z.number().int().positive(),height:z.number().int().positive(),mime_type:z.enum(["image/jpeg","image/png","image/webp"]),caption:z.string().check(utf16Max(1024)).optional()}).optional(),fallback_text:z.string().min(1).check(utf16Max(4096)).optional()});
export const BotApiMatrixEventContentSchema=z.strictObject({msgtype:z.enum(["m.text","m.image"]),body:text,format:z.literal("org.matrix.custom.html").optional(),formatted_body:z.string().min(1).check(utf16Max(16384)).optional(),url:z.string().regex(/^mxc:\/\//).optional(),info:z.strictObject({mimetype:z.enum(["image/jpeg","image/png","image/webp"]),size:z.number().int().positive().max(BOT_API_IMAGE_MAX_BYTES),w:z.number().int().positive(),h:z.number().int().positive()}).optional(),"io.atum.bot_api":BotApiMatrixMetadataSchema});
export const BotApiMatrixRichEventContentSchema=BotApiMatrixEventContentSchema.extend({[BOT_API_MATRIX_RICH_KEY]:BotApiMatrixRichSchema.optional()});
export const BotApiInternalOperationSchema=z.discriminatedUnion("operation",[BotApiIngressAdmitRequestSchema,BotApiWebhookInfoReadRequestSchema,BotApiWebhookSetRequestSchema,BotApiWebhookClaimRequestSchema,BotApiWebhookCompleteRequestSchema,BotApiChatResolveRequestSchema,BotApiOutboundReserveRequestSchema,BotApiOutboundIdempotencyLookupRequestSchema,BotApiOutboundLeaseRequestSchema,BotApiOutboundClaimRequestSchema,BotApiOutboundPublishRequestSchema,BotApiMediaFetchRequestSchema,BotApiMediaResolvePathRequestSchema,BotApiRateLimitCheckRequestSchema,BotApiFailedTokenRateLimitCheckRequestSchema]);

export const BOT_API_FORBIDDEN_PUBLIC_KEYS=["matrix_user_id","matrix_room_id","matrix_event_id","matrix_device_id","matrix_access_token","mas_subject","memory","memories","room_history","history","personal_context","context_summary"] as const;
export const BOT_API_FORBIDDEN_PUBLIC_VALUE_PATTERNS=[/(?:^|\s)@[A-Za-z0-9._=\/-]+:[A-Za-z0-9.-]+(?:$|\s)/u,/![A-Za-z0-9]+:[A-Za-z0-9.-]+/u,/\$[A-Za-z0-9]+:[A-Za-z0-9.-]+/u,/mxc:\/\/[A-Za-z0-9.:-]+\/[A-Za-z0-9_-]+/u] as const;
export function findForbiddenBotApiPublicKeys(value:unknown):string[]{const out=new Set<string>();const walk=(v:unknown):void=>{if(Array.isArray(v))return v.forEach(walk);if(!v||typeof v!=="object")return;for(const[k,x]of Object.entries(v)){if((BOT_API_FORBIDDEN_PUBLIC_KEYS as readonly string[]).includes(k))out.add(k);walk(x);}};walk(value);return [...out].sort();}
export function findForbiddenBotApiPublicValues(value:unknown):string[]{const out=new Set<string>();const walk=(v:unknown):void=>{if(typeof v==="string"){for(const p of BOT_API_FORBIDDEN_PUBLIC_VALUE_PATTERNS)if(p.test(v))out.add(p.source);}else if(Array.isArray(v))v.forEach(walk);else if(v&&typeof v==="object")Object.values(v).forEach(walk);};walk(value);return [...out].sort();}

export type BotApiCredentialRecord=z.infer<typeof BotApiCredentialRecordSchema>; export type BotApiHealthSummary=z.infer<typeof BotApiHealthSummarySchema>; export type BotApiMatrixMetadata=z.infer<typeof BotApiMatrixMetadataSchema>;
