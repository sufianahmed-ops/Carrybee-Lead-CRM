import { NextResponse } from 'next/server';
import { createAdminClient } from '@/lib/supabase/admin';
import { createClient } from '@/lib/supabase/server';
import type { CommandCenterData, DateMode } from '@/lib/command-center-types';
import { observeApiRequest } from '@/lib/api-observability';

export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';

async function getCommandCenter(req: Request) {
  const url = new URL(req.url);
  const fromParam = url.searchParams.get('from');
  const toParam = url.searchParams.get('to');
  const after13 = url.searchParams.get('after13nov') === '1' || url.searchParams.get('after13nov') === 'true';
  const requestedMode = url.searchParams.get('dateMode');
  const dateMode: DateMode = requestedMode === 'activity' || requestedMode === 'milestone' ? requestedMode : 'registration';

  // Authenticate the user session, then enforce the Lead/Admin boundary before
  // using the service-role client to invoke the private aggregation function.
  const supabaseAuth = await createClient();
  const { data: { user }, error: authError } = await supabaseAuth.auth.getUser();
  if (authError || !user) return NextResponse.json({ error: 'Sign in required' }, { status: 401 });

  const admin = createAdminClient();
  const { data: me, error: memberError } = await admin
    .from('team_members')
    .select('id,role,is_main_admin,admin_access,team')
    .eq('auth_user_id', user.id)
    .eq('active', true)
    .maybeSingle();
  if (memberError) return NextResponse.json({ error: 'Unable to verify access' }, { status: 500 });
  const isLead = !!me && (!!me.is_main_admin || !!me.admin_access || /lead|admin/i.test(me.role || ''));
  if (!isLead) return NextResponse.json({ error: 'Lead/Admin access required' }, { status: 403 });

  const { data: todayValue, error: todayError } = await admin.rpc('crm_today' as any);
  if (todayError || !todayValue) return NextResponse.json({ error: 'Unable to determine CRM date' }, { status: 503 });
  const crmToday = String(todayValue).slice(0, 10);

  // Default to the most recent 30 CRM-local days. Bound the optional post-cutoff
  // range before calling SQL so the RPC only scans the date window requested.
  const toDefault = crmToday;
  const fromDate = new Date(`${crmToday}T00:00:00Z`);
  fromDate.setUTCDate(fromDate.getUTCDate() - 29);
  const fromDefault = fromDate.toISOString().slice(0, 10);
  let from = fromParam || fromDefault;
  let to = toParam || toDefault;
  if (from > to) [from, to] = [to, from];
  if (after13 && from < '2026-11-14') from = '2026-11-14';

  const { data: result, error } = await admin.rpc('command_center_summary' as any, {
    p_from: from,
    p_to: to,
    p_date_mode: dateMode,
    p_crm_today: crmToday,
    p_after13nov: after13,
  } as any);
  if (error || !result || typeof result !== 'object') {
    console.error('Command Center aggregation RPC failed', error?.message || 'Empty result');
    return NextResponse.json({ error: 'Unable to load Command Center summary' }, { status: 503 });
  }

  // The database function returns only aggregate JSON, not lead rows. Keep its
  // metadata aligned with the validated request params and the established API type.
  const data = result as CommandCenterData;
  data.meta = { ...data.meta, from, to, after13nov: after13, dateMode };
  return NextResponse.json({ ok: true, data, isLead, meta: { from, to, after13nov: after13, dateMode } });
}

export function GET(req: Request) {
  return observeApiRequest(req, '/api/command-center', () => getCommandCenter(req), { privateNoStore: true });
}
