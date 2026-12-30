import "server-only";
import { AppIntakeError, DIRECT_INTAKE_UPGRADE, getLegacyAppIntakeRuntime, requireLegacyAppIntake } from "@/lib/app-intake";
import { providerFetch } from "@/lib/provider-http";

import { NextResponse, type NextRequest } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { resolveLinkedSpecialistSubject } from "@/lib/specialists/linked-subject";
import { specialistEndpoint } from "@/lib/specialists/server";

type RouteContext = { params: Promise<{ specialist: string }> };

async function authenticatedUserId() {
  const auth = await createClient();
  if (!auth) return null;
  const { data: { user } } = await auth.auth.getUser();
  return user?.id ?? null;
}

async function upstreamJson(response: Response) {
  const text = await response.text();
  let body: unknown;
  try {
    body = text ? JSON.parse(text) : {};
  } catch {
    return NextResponse.json({ error: "specialist_invalid_response" }, { status: 502 });
  }
  return NextResponse.json(body, { status: response.status });
}

function intakeFailure(error: unknown) {
  if (error instanceof AppIntakeError) {
    if (error.status === 409) return NextResponse.json(DIRECT_INTAKE_UPGRADE, {
      status: 409, headers: { "Cache-Control": "no-store" },
    });
    if (error.status === 404) return NextResponse.json({ error: "specialist_not_configured" }, { status: 503 });
  }
  return NextResponse.json({ error: "temporarily_unavailable" }, { status: 503 });
}

export async function GET(request: NextRequest, context: RouteContext) {
  const userId = await authenticatedUserId();
  if (!userId) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const requestedUserId = request.nextUrl.searchParams.get("user_id");
  if (requestedUserId && requestedUserId !== userId) {
    return NextResponse.json({ error: "forbidden" }, { status: 403 });
  }

  const { specialist } = await context.params;
  const specialistId = specialist.toLowerCase();
  try {
    await requireLegacyAppIntake(specialistId);
    const subject = await resolveLinkedSpecialistSubject(userId, specialistId);
    if (!subject.ok) return NextResponse.json({ error: subject.error }, { status: 503 });
    const service = await getLegacyAppIntakeRuntime(specialistId);
    const url = specialistEndpoint(service.baseUrl, "/api/atum/intake/status");
    url.searchParams.set("user_id", subject.subjectId);
    const response = await providerFetch(url, {
      headers: { authorization: `Bearer ${service.token}`,
      "atum-protocol-version": "0" },
      cache: "no-store",
      signal: AbortSignal.timeout(15_000),
    });
    return upstreamJson(response);
  } catch (error) {
    if (error instanceof AppIntakeError) return intakeFailure(error);
    return NextResponse.json({ error: "specialist_unavailable" }, { status: 502 });
  }
}

export async function POST(request: NextRequest, context: RouteContext) {
  const userId = await authenticatedUserId();
  if (!userId) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const { specialist } = await context.params;
  const specialistId = specialist.toLowerCase();
  try {
    await requireLegacyAppIntake(specialistId);
    const body = await request.json().catch(() => null);
    if (!body || typeof body !== "object" || Array.isArray(body)) {
      return NextResponse.json({ error: "invalid_intake" }, { status: 400 });
    }
    const subject = await resolveLinkedSpecialistSubject(userId, specialistId);
    if (!subject.ok) return NextResponse.json({ error: subject.error }, { status: 503 });
    const service = await getLegacyAppIntakeRuntime(specialistId);
    const url = specialistEndpoint(service.baseUrl, "/api/atum/intake");
    const response = await providerFetch(url, {
      method: "POST",
      headers: {
        authorization: `Bearer ${service.token}`,
      "atum-protocol-version": "0",
        "content-type": "application/json",
      },
      body: JSON.stringify({ ...body, user_id: subject.subjectId }),
      cache: "no-store",
      signal: AbortSignal.timeout(15_000),
    });
    return upstreamJson(response);
  } catch (error) {
    if (error instanceof AppIntakeError) return intakeFailure(error);
    return NextResponse.json({ error: "specialist_unavailable" }, { status: 502 });
  }
}
