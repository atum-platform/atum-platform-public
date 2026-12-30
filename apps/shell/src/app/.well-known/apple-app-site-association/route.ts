import { appleAppSiteAssociation } from "@/lib/mobile-sign-in";

// The iPhone's association file (spec/mobile-native-api/v1 §4). Middleware lets
// it through on every host, unredirected; the body never depends on the request.
export const dynamic = "force-dynamic";
export function GET() { return appleAppSiteAssociation(); }
