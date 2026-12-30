import {BoundaryError, boundedBody, checkRequest, failure, objectBody, ownerSession, reply, requestKey,
  type ConnectionServices} from './connection-device-flow.ts';
import type {ConnectionRpc} from './connection-receipts.ts';

export const VIDEO_WORDING_VERSION = 'minimax-video-v1';
export const VIDEO_WORDING = {
  "en": {
    "checkbox": "I agree that Atum may send my video-generation prompts and any images I provide to MiniMax through OpenRouter to make videos.",
    "disclosure": "MiniMax keeps video prompts, input images and generated videos for a time to process and deliver each job. Zero data retention is not available for video generation. My other Atum chats keep zero data retention."
  },
  "vi": {
    "checkbox": "Tôi đồng ý để Atum gửi câu lệnh tạo video và mọi hình ảnh tôi cung cấp đến MiniMax qua OpenRouter để tạo video.",
    "disclosure": "MiniMax lưu câu lệnh video, hình ảnh đầu vào và video được tạo trong một thời gian để xử lý và trả kết quả. Tính năng không lưu dữ liệu (ZDR) không áp dụng cho tạo video. Các cuộc trò chuyện Atum khác của tôi vẫn được bảo vệ không lưu dữ liệu."
  }
} as const;
export const VIDEO_WORDING_SHA256 = {
  "en": {
    "checkbox": "c6a62b6ab9e77b2cf058c155b230005a2b4af01a91c27184fdc6185ada83a5ca",
    "disclosure": "0f233f9f8402ed9dc5ed3e78370ac08ae1982ae865f1bcd257366648bb12f880"
  },
  "vi": {
    "checkbox": "8b1ddba977956f6eb18788f37a8cf103324340cb4c4ccc8c9ca419c60a65d1f1",
    "disclosure": "5edfc042a10c709893beb2f961fa06227cf62552ea7aac0b09c3b26b66e366ac"
  }
} as const;

export function videoGenerationConsentRoutes(services: ConnectionServices, rpc: ConnectionRpc) {
  return async (request: Request): Promise<Response> => {
    try {
      const owner = await ownerSession(request, services, {ownerBearer:true});
      if (!['GET','POST','DELETE'].includes(request.method)) throw new BoundaryError(400);
      checkRequest(request, request.method);
      if (request.method !== 'GET' && !await services.authorizeOwner(owner)) throw new BoundaryError(403);
      let action = 'read';
      let input: Record<string, unknown> = {};
      if (request.method === 'POST') {
        input = await objectBody(request);
        if (Object.keys(input).length !== 1 || typeof input.wordingVersion !== 'string') throw new BoundaryError(400);
        if (input.wordingVersion !== VIDEO_WORDING_VERSION) throw new BoundaryError(409);
        action = 'confirm';
      } else {
        if (await boundedBody(request)) throw new BoundaryError(400);
        if (request.method === 'DELETE') { action = 'revoke'; input = {requestId:requestKey(request)}; }
      }
      let result: unknown;
      try { result = await rpc('video_generation_consent', {p_owner:owner,p_action:action,p_input:input}); }
      catch (error) {
        const refusal = error instanceof Error && error.cause ? error.cause : error;
        if ((refusal as {code?:string})?.code === 'PT409') throw new BoundaryError(409);
        throw error;
      }
      if (!result || typeof result !== 'object') throw new BoundaryError(503);
      const row = result as Record<string,unknown>;
      if (typeof row.current !== 'boolean' || (row.revision !== null && !Number.isSafeInteger(row.revision))) throw new BoundaryError(503);
      if (action === 'confirm' && row.current !== true) throw new BoundaryError(503);
      if (action === 'revoke' && (row.current !== false || !Number.isSafeInteger(row.revision))) throw new BoundaryError(503);
      if (action !== 'revoke' && (row.provider !== 'minimax' || row.providerModel !== 'minimax/hailuo-3-max'
        || !['en','vi'].includes(row.locale as string) || !('confirmedAt' in row) || !('wordingVersion' in row)
        || (row.current && (row.wordingVersion !== VIDEO_WORDING_VERSION || (typeof row.confirmedAt !== 'string' || !Number.isFinite(Date.parse(row.confirmedAt))))))) throw new BoundaryError(503);
      return reply(result);
    } catch (error) { return failure(error); }
  };
}
