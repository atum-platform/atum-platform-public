import "server-only";

import { NextResponse } from "next/server";

import {
  readBotApiStorageRetentionReceipt,
  runBotApiStorageSweep,
} from "@/lib/bot-api/storage-sweeper";
import { isAuthorizedCronRequest } from "@/lib/cron-auth";

export const runtime = "nodejs";
export const maxDuration = 60;

async function handle(request: Request) {
  if (!isAuthorizedCronRequest(request)) {
    return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  }
  const url = new URL(request.url);
  if (url.search) {
    if (request.method !== "GET" || url.searchParams.size !== 1 || url.searchParams.get("receipt") !== "1") {
      return NextResponse.json({ error: "invalid_request" }, { status: 400 });
    }
    try {
      return NextResponse.json(await readBotApiStorageRetentionReceipt());
    } catch {
      console.error("bot API storage retention receipt unavailable");
      return NextResponse.json({ error: "storage_retention_unavailable" }, { status: 503 });
    }
  }
  try {
    const result = await runBotApiStorageSweep();
    console.info("bot API storage sweep", result);
    return NextResponse.json(result);
  } catch {
    console.error("bot API storage sweep failed");
    return NextResponse.json({ error: "storage_retention_unavailable" }, { status: 503 });
  }
}

export function GET(request: Request) {
  return handle(request);
}

export function POST(request: Request) {
  return handle(request);
}
