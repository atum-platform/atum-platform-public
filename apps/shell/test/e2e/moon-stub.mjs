import { createServer } from "node:http";

const artifactId = "44444444-4444-4444-8444-444444444444";
const token = "action-workspace-e2e";
const port = Number(process.env.PORT ?? 3013);
const origin = `http://127.0.0.1:${port}`;

function artifact() {
  return {
    artifact_id: artifactId,
    type: "reading",
    title: "Lá số của Minh",
    url: `${origin}/s/report`,
    status: "ready",
    embed: {
      url: `${origin}/atum/embed/reading/${token}`,
      kind: "reading",
      expires_at: new Date(Date.now() + 5 * 60_000).toISOString(),
    },
  };
}

function json(response, status, body) {
  response.writeHead(status, {
    "atum-protocol-version": "0",
    "cache-control": "private, no-store",
    "content-type": "application/json",
  });
  response.end(JSON.stringify(body));
}

createServer(async (request, response) => {
  const url = new URL(request.url ?? "/", origin);
  if (url.pathname === "/health") return json(response, 200, { ok: true });
  if (url.pathname === `/atum/embed/reading/${token}`) {
    response.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "private, no-store" });
    return response.end("<!doctype html><html><body><main><h1>Moon reading</h1><p>A read-only chart inside Atum Viewer.</p></main></body></html>");
  }
  if (request.headers.authorization !== "Bearer moon-action-workspace-e2e-token") {
    return json(response, 401, { error: "unauthorized" });
  }
  if (url.pathname === "/api/atum/turn" && request.method === "POST") {
    let body = "";
    for await (const chunk of request) body += chunk;
    const turn = JSON.parse(body);
    response.writeHead(200, {
      "atum-protocol-version": "0",
      "cache-control": "private, no-store",
      "content-type": "text/event-stream; charset=utf-8",
    });
    response.end([
      `event: artifact\ndata: ${JSON.stringify({ ...artifact(), presentation: { intent: "open" } })}\n\n`,
      `event: message.complete\ndata: ${JSON.stringify({ message_id: turn.turn_id, text: "Your requested resource is ready." })}\n\n`,
    ].join(""));
    return;
  }
  if (url.pathname === "/api/atum/intake/status") return json(response, 200, { complete: true, missing: [] });
  if (url.pathname === "/api/atum/artifacts") return json(response, 200, { artifacts: [artifact()] });
  if (url.pathname === `/api/atum/artifacts/${artifactId}`) return json(response, 200, { artifact: artifact() });
  return json(response, 404, { error: "not_found" });
}).listen(port, "127.0.0.1");
