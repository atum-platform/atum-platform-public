import type { MedusaRequest, MedusaResponse } from "@medusajs/framework/http";
import { principal, sendError, service } from "../../_shared";
const uuid = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i;
export async function POST(req: MedusaRequest, res: MedusaResponse) {
  try {
    const owner = principal(req),
      body = req.body as Record<string, unknown>;
    if (
      !body ||
      Object.keys(body).length !== 3 ||
      !uuid.test(String(body.taskId)) ||
      !uuid.test(String(body.assistantId)) ||
      typeof body.conversationId !== "string" ||
      !body.conversationId ||
      Buffer.byteLength(body.conversationId) > 512
    )
      return res.status(400).json({ message: "invalid_request" });
    // This endpoint is service-only. Do not add it to a public DTO or catalog response.
    res.json(
      await service(req).pinProtected(owner, {
        taskId: String(body.taskId),
        assistantId: String(body.assistantId),
        conversationId: String(body.conversationId),
      }),
    );
  } catch (error) {
    sendError(res, error);
  }
}
