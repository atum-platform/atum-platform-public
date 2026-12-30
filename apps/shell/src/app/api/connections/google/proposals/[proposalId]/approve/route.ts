import { handleGoogleProposals } from '@/lib/matrix-domain-server';
export const maxDuration = 120;
export const runtime = 'nodejs';
export async function POST(request: Request, context: {params: Promise<{proposalId: string}>}) {
  return handleGoogleProposals(request, (await context.params).proposalId, 'approve');
}
