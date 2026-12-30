import { handleProviderAppIntake } from "@/lib/app-intake-direct";

export const runtime = "nodejs";

export function POST(request: Request) {
  return handleProviderAppIntake(request, false);
}
