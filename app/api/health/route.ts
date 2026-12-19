import { NextResponse } from 'next/server';
import { observeApiRequest } from '@/lib/api-observability';

export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';

async function health() {
  // Liveness only: this confirms the Worker can execute the application route.
  // It intentionally does not touch Supabase or expose dependency details.
  return NextResponse.json({ ok: true, service: 'carrybee-lead-crm' });
}

export function GET(req: Request) {
  return observeApiRequest(req, '/api/health', health, { privateNoStore: true });
}
