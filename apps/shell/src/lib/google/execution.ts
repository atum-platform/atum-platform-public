import type { MatrixGoogleToolRequest } from './matrix-google-tool-request';
export interface GoogleToolExecution {
  access: { accessToken: string; expiresAt: number; scopes: string[] };
  request: MatrixGoogleToolRequest;
  executorId: string;
  invocationId: string;
  timeZone?: string;
  internalSweep?: boolean;
  signal: AbortSignal;
}
export interface GoogleAttachment { filename: string; mimeType: string; bytes: Buffer }
export interface GoogleToolExecutor { execute(input: GoogleToolExecution): Promise<unknown> }
