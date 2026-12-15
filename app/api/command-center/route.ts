import { NextResponse } from 'next/server';
import { createAdminClient } from '@/lib/supabase/admin';
import { createClient } from '@/lib/supabase/server';
import type { CommandCenterData, DateMode } from '@/lib/command-center-types';

export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';

const DATE_RE = /^\d{4}-\d{2}-\d{2}$/;

export async function GET(req: Request) {
  const url = new URL(req.url);
  const after13 = url.searchParams.get('after13nov') === '1' || url.searchParams.get('after13nov') === 'true';
  const requestedMode = url.searchParams.get('dateMode');
  const dateMode: DateMode = requestedMode === 'activity' || requestedMode === 'milestone'
    ? requestedMode
    : 'registration';

  const supabaseAuth = await createClient();
  const { data: { user }, error: authError } = await supabaseAuth.auth.getUser();
  if (authError || !user) return NextResponse.json({ error: 'Sign in required' }, { status: 401 });

  const admin = createAdminClient();
  const { data: me, error: memberError } = await admin
    .from('team_members')
    .select('id,role,is_main_admin,admin_access')
    .eq('auth_user_id', user.id)
    .eq('active', true)
    .maybeSingle();
  if (memberError) return NextResponse.json({ error: 'Unable to verify access' }, { status: 500 });
  const member = me as any;
  const isLead = !!member && (!!member.is_main_admin || !!member.admin_access || /lead|admin/i.test(member.role || ''));
  if (!isLead) return NextResponse.json({ error: 'Lead/Admin access required' }, { status: 403 });

  // Resolve date defaults using the CRM's Dhaka date, then ask PostgreSQL to
  // aggregate in place. Only the compact summary JSON crosses to the Worker.
  const utcToday = new Date().toISOString().slice(0, 10);
  let crmToday = utcToday;
  try {
    const { data: todayResult } = await admin.rpc('crm_today' as any);
    if (todayResult && DATE_RE.test(String(todayResult))) crmToday = String(todayResult);
  } catch {
    // A UTC date fallback still lets the dashboard render if the helper RPC is unavailable.
  }

  const fromDefaultDate = new Date(`${crmToday}T00:00:00Z`);
  fromDefaultDate.setUTCDate(fromDefaultDate.getUTCDate() - 29);
  const fromDefault = fromDefaultDate.toISOString().slice(0, 10);
  let from = url.searchParams.get('from') || fromDefault;
  let to = url.searchParams.get('to') || crmToday;
  if (!DATE_RE.test(from)) from = fromDefault;
  if (!DATE_RE.test(to)) to = crmToday;
  if (after13 && from < '2026-11-14') from = '2026-11-14';
  if (from > to) [from, to] = [to, from];

  const { data: summary, error: summaryError } = await admin.rpc('command_center_summary' as any, {
    p_from: from,
    p_to: to,
    p_date_mode: dateMode,
    p_crm_today: crmToday,
    p_after13nov: after13,
  });
  if (summaryError) {
    console.error('Command Center aggregation failed:', summaryError.message);
    return NextResponse.json({ error: 'Could not calculate Command Center summary. Please retry.' }, { status: 500 });
  }

  return NextResponse.json({
    ok: true,
    data: summary as CommandCenterData,
    isLead,
    meta: { from, to, after13nov: after13, dateMode },
  }, { headers: { 'Cache-Control': 'private, no-store' } });
}
