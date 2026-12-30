import { companyWorkAssertionSigner } from "@/lib/atum-company-work-assertion";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const RESPONSE_HEADERS = {
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
} as const;

export async function GET(): Promise<Response> {
  try {
    return Response.json(companyWorkAssertionSigner(process.env).jwks, {
      status: 200,
      headers: RESPONSE_HEADERS,
    });
  } catch {
    return Response.json(
      { error: "unavailable" },
      {
        status: 503,
        headers: RESPONSE_HEADERS,
      },
    );
  }
}
