import "server-only";
import { canonicalJson, parseSpecialistEvent, type SpecialistEvent } from "@atum/protocol";
import { providerEndpoint, providerFetch } from "./provider-http";

/** Shared transport only: identity, context selection and settlement belong to callers. */
export class DispatchError extends Error {
  constructor(public readonly code: string, public readonly retryable = true) { super(code); }
}

function frameHasSpecialistPayload(frame: string): boolean {
  return frame.split("\n").some((line) => line.startsWith("event:") || line.startsWith("data:"));
}

function providerRequestTimedOut(error: unknown): boolean {
  return error instanceof Error && (error.name === "TimeoutError" || error.name === "AbortError");
}

export async function* remoteTurn(
  config: { baseUrl: URL; token: string },
  turnRequest: unknown,
  canonicalBody = false,
  options: { signal?: AbortSignal; maxBytes?: number; requireEventStream?: boolean } = {},
): AsyncGenerator<SpecialistEvent> {
  let response: Response;
  try {
    response = await providerFetch(providerEndpoint(config.baseUrl, "/api/atum/turn"), {
      method: "POST",
      headers: {
        authorization: `Bearer ${config.token}`,
        "content-type": "application/json",
        "atum-protocol-version": "0",
      },
      body: canonicalBody ? canonicalJson(turnRequest) : JSON.stringify(turnRequest),
      signal: options.signal ?? AbortSignal.timeout(120_000),
    });
  } catch (error) {
    if (providerRequestTimedOut(error)) throw new DispatchError("provider_timeout");
    throw new DispatchError("provider_transport_failed");
  }
  const refusal = !response.ok || !response.body ? `specialist_upstream_${response.status}`
    : response.headers.get("atum-protocol-version") !== "0" ? "specialist_protocol_header_missing"
    : options.requireEventStream && response.headers.get("content-type")?.split(";")[0]?.trim().toLowerCase() !== "text/event-stream"
      ? "malformed_provider_stream" : null;
  if (refusal) {
    await response.body?.cancel().catch(() => {});
    throw new DispatchError(refusal, !response.ok || !response.body);
  }
  const reader = response.body!.pipeThrough(new TextDecoderStream()).getReader();
  let buffer = "";
  let bytes = 0;
  let finishedReading = false;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) {
        finishedReading = true;
        break;
      }
      bytes += Buffer.byteLength(value, "utf8");
      if (options.maxBytes !== undefined && bytes > options.maxBytes) throw new DispatchError("provider_response_too_large", false);
      buffer += value;
      const frames = buffer.replaceAll("\r\n", "\n").split("\n\n");
      buffer = frames.pop() ?? "";
      for (const frame of frames) {
        if (!frame.trim() || !frameHasSpecialistPayload(frame)) continue;
        let event: SpecialistEvent;
        try {
          event = parseSpecialistEvent(frame);
        } catch {
          throw new DispatchError("malformed_provider_stream", false);
        }
        yield event;
      }
    }
    if (buffer.trim() && frameHasSpecialistPayload(buffer)) throw new DispatchError("incomplete_turn");
  } catch (error) {
    if (error instanceof DispatchError) throw error;
    if (providerRequestTimedOut(error)) throw new DispatchError("provider_timeout");
    throw new DispatchError("provider_transport_failed");
  } finally {
    if (!finishedReading) {
      try {
        await reader.cancel();
      } catch {
        // The failure already has a stable dispatch code; cleanup must not replace it.
      }
    }
    reader.releaseLock();
  }
}
