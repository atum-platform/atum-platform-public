import { adminMasReader } from "@/lib/admin-mas-auth";
import { publicSignInHandlers } from "@/lib/public-sign-in";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const handlers = publicSignInHandlers(adminMasReader);
export const GET = handlers.GET;
export const OPTIONS = handlers.OPTIONS;
