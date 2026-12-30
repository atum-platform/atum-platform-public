const baseUrl = process.env.ATUM_VERIFY_BASE_URL?.replace(/\/+$/, "");
const memoryToken = process.env.ATUM_VERIFY_MEMORY_TOKEN;

if (!baseUrl || !memoryToken) {
  console.error("ATUM_VERIFY_BASE_URL and ATUM_VERIFY_MEMORY_TOKEN are required.");
  process.exit(2);
}

async function expectJson(name, token, body, expectedStatus, expectedError) {
  const response = await fetch(`${baseUrl}/api/platform/memory`, {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/json",
    },
    body,
    cache: "no-store",
  });
  const payload = await response.json().catch(() => null);
  if (response.status !== expectedStatus || payload?.error !== expectedError) {
    throw new Error(`${name}: expected ${expectedStatus} ${expectedError}, received ${response.status} ${payload?.error ?? "non-json"}`);
  }
  console.log(`PASS  ${name} — ${response.status} ${expectedError}`);
}

await expectJson(
  "invalid app credential is rejected before malformed JSON parsing",
  "atum-invalid-verification-token-never-configure",
  "{",
  401,
  "unauthorized",
);
await expectJson(
  "scoped memory credential reaches strict body validation",
  memoryToken,
  "{",
  400,
  "invalid_request",
);

console.log("App-integration HTTP boundary verified.");
