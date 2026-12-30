import { handleMatrixCompanyBaseMac } from "@/lib/company-base-mac";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

async function handle(
  request: Request,
  context: { params: Promise<{ companyId: string }> },
) {
  const { companyId } = await context.params;
  return handleMatrixCompanyBaseMac(request, companyId);
}

export const GET = handle;
export const POST = handle;
export const DELETE = handle;
