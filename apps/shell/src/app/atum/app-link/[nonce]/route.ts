import { iosAppLinkCallbackPage, isMobileSignInDocument } from "@/lib/mobile-sign-in";

export const runtime = "nodejs";

interface Context {
  params: Promise<{ nonce: string }>;
}

export async function GET(_request: Request, context: Context) {
  const { nonce } = await context.params;
  if (!isMobileSignInDocument(`/atum/app-link/${nonce}`)) {
    return new Response(null, { status: 404, headers: { "Cache-Control": "no-store" } });
  }
  return iosAppLinkCallbackPage();
}
