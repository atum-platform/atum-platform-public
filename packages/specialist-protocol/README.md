# Atum Specialist Protocol

Use `@atum-platform/specialist-protocol` to implement an Atum specialist app. The root
entry point provides Zod schemas and TypeScript types for turn requests and
specialist SSE events. The `/adapter` entry point provides server-side request
parsers, authorization and version checks, and a typed SSE writer.

## Install

Run on Node.js 20.9 or later. Both ESM and CommonJS entry points are available.

```sh
npm install @atum-platform/specialist-protocol
```

## Handle a turn

This handler accepts the protocol-v0 turn shape and takes the configured
shared secret from its server-side caller.

```ts
import {
  ATUM_SSE_HEADERS,
  AtumSseWriter,
  hasAtumProtocolVersion,
  isAuthorizedAtumRequest,
  parseTurnRequest,
  turnRequestErrorResponse,
  unauthorizedAtumResponse,
  unsupportedAtumProtocolResponse,
} from "@atum-platform/specialist-protocol/adapter";

export async function handleTurn(request: Request, sharedSecret: string) {
  if (!isAuthorizedAtumRequest(request, sharedSecret)) {
    return unauthorizedAtumResponse();
  }
  if (!hasAtumProtocolVersion(request)) {
    return unsupportedAtumProtocolResponse();
  }
  const turn = await parseTurnRequest(request);
  if (!turn.success) return turnRequestErrorResponse(turn.error);

  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      new AtumSseWriter(controller).messageComplete({
        message_id: turn.data.turn_id,
        text: "Hello from your specialist.",
      });
      controller.close();
    },
  });
  return new Response(stream, { headers: ATUM_SSE_HEADERS });
}
```

For memory-aware turns, use `parseTurnMemoryRequest` or
`parseTurnMemoryV2Request` for the configured wire profile. Use
`parseSpecialistEvent` to decode one complete SSE event frame.

## Versioning

The package version tracks npm API releases. The `Atum-Protocol-Version`
header stays at `0` for these adapters. Memory-aware request bodies select
`atum.turn-memory/1` or `atum.turn-memory/2` through their `profile` field.
Review changes before upgrading to a new minor release while the package is
in the `0.x` series.

Licensed under Apache-2.0.
