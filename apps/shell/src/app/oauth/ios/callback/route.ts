import { iosOAuthCallbackPage } from "@/lib/mobile-sign-in";

// The shared HTTPS callback of every iOS MAS grant, including the independent
// Drive grant (spec/mobile-native-api/v1 §3, §4; spec/mobile-drive/v1 §1).
// The handler never reads the request, so the code and state in its query stay out
// of application logs. Middleware lets it through with no session and no cookie.
export const dynamic = "force-dynamic";
export function GET() { return iosOAuthCallbackPage(); }
