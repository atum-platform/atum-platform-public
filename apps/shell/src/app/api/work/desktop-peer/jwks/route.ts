import { workDesktopPeerAssertionSigner } from "@/lib/atum-work-desktop-peer-assertion";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

export async function GET(): Promise<Response> {
  try {
    return Response.json(workDesktopPeerAssertionSigner(process.env).jwks, {
      headers: { "Cache-Control": "public, max-age=60", "X-Content-Type-Options": "nosniff" },
    });
  } catch {
    return Response.json({ error: "unavailable" }, {
      status: 503, headers: { "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff" },
    });
  }
}
