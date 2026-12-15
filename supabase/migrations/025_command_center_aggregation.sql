-- Command Center summary runs inside PostgreSQL so the Worker receives only
-- the already-aggregated dashboard JSON, not thousands of lead rows.
-- The function is intentionally executable only by service_role; the API route
-- verifies the signed-in user is an active Lead/Admin before calling it.
create or replace function public.command_center_summary(
  p_from date,
  p_to date,
  p_date_mode text,
  p_crm_today date,
  p_after13nov boolean
)
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $function$
with
picked as materialized (
  select
    s.lead_id, s.business_id, s.business_name, s.merchant_name, s.phone_clean,
    s.source, s.registration_date, s.assign_date, s.current_status, s.stage,
    s.tab, s.is_final, s.current_owner, s.first_contact_date, s.last_status_date,
    s.next_due_date, s.due_state, s.first_trip_date, s.care_end_date,
    s.qualified_at, s.qualified_by_name, s.product_category, s.parcel_volume,
    s.zone, s.area, s.lead_generation, s.priority, s.last_reason,
    s.handover_booked_time, s.handover_accepted_date, s.trip_deadline,
    s.total_calls, s.lqt_touches, s.incubation_calls, s.sla_breach,
    s.trip_overdue, s.missing_business_id, s.duplicate_phone, s.incubation_agent
  from public.lead_list_snapshot s
  where case p_date_mode
    when 'registration' then s.registration_date between p_from and p_to
    when 'milestone' then s.first_trip_date between p_from and p_to
    else s.assign_date between p_from and p_to
  end
),
flags as materialized (
  select p.*,
    (p.first_contact_date is not null) as contacted,
    (coalesce(btrim(p.business_id), '') <> ''
      and coalesce(btrim(p.product_category), '') <> ''
      and coalesce(btrim(p.parcel_volume), '') <> ''
      and coalesce(btrim(p.zone), '') <> ''
      and coalesce(btrim(p.area), '') <> '') as verified,
    (p.current_status = 'Qualified' or p.qualified_at is not null) as qualified,
    (p.current_status = 'Onboarded (complete profile)') as onboarded,
    (p.first_trip_date is not null) as first_trip,
    (p.first_trip_date is not null and (p_crm_today - p.first_trip_date) >= 7) as activation7
  from picked p
),
metrics as (
  select
    count(*)::int as total,
    count(*) filter (where contacted)::int as contacted,
    count(*) filter (where verified)::int as verified,
    count(*) filter (where qualified)::int as qualified,
    count(*) filter (where onboarded)::int as onboarded,
    count(*) filter (where first_trip)::int as first_trip,
    count(*) filter (where activation7)::int as activation7
  from flags
),
stage_defs as (
  select * from (values
    ('registered', 1, 'New Registrations'),
    ('contacted', 2, 'Contacted'),
    ('verified', 3, 'Verified'),
    ('qualified', 4, 'Qualified'),
    ('onboarded', 5, 'Onboarded'),
    ('firstTrip', 6, 'First Trip Completed'),
    ('activation7', 7, '7-Day Activation')
  ) as d(stage_key, stage_order, label)
),
stage_rows as (
  select f.*, d.stage_key, d.stage_order,
    case d.stage_key
      when 'contacted' then true
      when 'verified' then f.contacted
      when 'qualified' then f.verified
      when 'onboarded' then f.qualified
      when 'firstTrip' then f.onboarded
      when 'activation7' then f.first_trip
      else false end as prev_reached,
    case d.stage_key
      when 'contacted' then f.contacted
      when 'verified' then f.verified
      when 'qualified' then f.qualified
      when 'onboarded' then f.onboarded
      when 'firstTrip' then f.first_trip
      when 'activation7' then f.activation7
      else true end as reached,
    case d.stage_key
      when 'contacted' then f.first_contact_date - f.registration_date
      when 'qualified' then f.qualified_at::date - f.first_contact_date
      when 'firstTrip' then f.first_trip_date - f.registration_date
      else null
    end as elapsed_days
  from flags f cross join stage_defs d
),
funnel_counts as (
  select d.stage_key, d.stage_order, d.label,
    count(*) filter (where s.reached)::int as stage_count,
    avg(s.elapsed_days::numeric) filter (where s.reached and s.elapsed_days >= 0 and s.elapsed_days < 365) as avg_days
  from stage_defs d left join stage_rows s using (stage_key, stage_order)
  group by d.stage_key, d.stage_order, d.label
),
funnel_lag as (
  select f.*,
    lag(stage_count) over (order by stage_order) as prev_count
  from funnel_counts f
),
owner_counts as (
  select stage_key, coalesce(current_owner, 'Unassigned') as owner, count(*)::int as n
  from stage_rows
  where reached
  group by stage_key, coalesce(current_owner, 'Unassigned')
),
owner_ranked as (
  select o.*, row_number() over (partition by stage_key order by n desc, owner asc) as rn
  from owner_counts o
),
owner_json as (
  select stage_key, jsonb_agg(jsonb_build_object('owner', owner, 'count', n) order by n desc, owner asc) as owners
  from owner_ranked where rn <= 3 group by stage_key
),
reason_counts as (
  select stage_key, coalesce(last_reason, current_status, 'No reason') as reason, count(*)::int as n
  from stage_rows
  where stage_order > 1 and prev_reached and not reached and is_final = 'Yes'
  group by stage_key, coalesce(last_reason, current_status, 'No reason')
),
reason_ranked as (
  select r.*, row_number() over (partition by stage_key order by n desc, reason asc) as rn
  from reason_counts r
),
reason_json as (
  select stage_key, reason, n from reason_ranked where rn = 1
),
funnel_json as (
  select jsonb_agg(jsonb_build_object(
    'key', f.stage_key,
    'label', f.label,
    'count', f.stage_count,
    'convPrev', case when f.prev_count > 0 then round(f.stage_count * 100.0 / f.prev_count, 1) else null end,
    'dropPrev', case when f.prev_count > 0 then round(100.0 - f.stage_count * 100.0 / f.prev_count, 1) else null end,
    'avgDays', case when f.avg_days is null then null else round(f.avg_days, 1) end,
    'topReason', r.reason,
    'topReasonCount', coalesce(r.n, 0),
    'owners', coalesce(o.owners, '[]'::jsonb)
  ) order by f.stage_order) as items
  from funnel_lag f
  left join reason_json r using (stage_key)
  left join owner_json o using (stage_key)
),
status_counts as (
  select coalesce(current_status, 'Unknown') as status,
    count(*)::int as n,
    round(count(*) * 100.0 / greatest((select total from metrics), 1), 1) as pct,
    bool_and(is_final = 'Yes') as is_final
  from flags group by coalesce(current_status, 'Unknown')
),
status_json as (
  select coalesce(jsonb_agg(jsonb_build_object(
    'status', status, 'count', n, 'pct', pct, 'trend', null, 'isFinal', is_final
  ) order by n desc, status), '[]'::jsonb) as items
  from status_counts
),
cohort_base as (
  select registration_date as cohort,
    count(*)::int as registered,
    count(*) filter (where contacted)::int as contacted,
    count(*) filter (where verified)::int as verified,
    count(*) filter (where qualified)::int as qualified,
    count(*) filter (where onboarded)::int as onboarded,
    count(*) filter (where first_trip)::int as first_trip,
    count(*) filter (where activation7)::int as activation7,
    avg((first_trip_date - registration_date)::numeric) filter (
      where first_trip and first_trip_date - registration_date >= 0 and first_trip_date - registration_date < 365
    ) as avg_tat
  from flags where registration_date is not null group by registration_date
),
cohort_recent as (
  select * from cohort_base order by cohort desc limit 14
),
cohort_json as (
  select coalesce(jsonb_agg(jsonb_build_object(
    'cohort', cohort,
    'registered', registered,
    'contacted', contacted, 'verified', verified, 'qualified', qualified,
    'onboarded', onboarded, 'firstTrip', first_trip, 'activation7', activation7,
    'contactedPct', round(contacted * 100.0 / nullif(registered, 0), 1),
    'verifiedPct', round(verified * 100.0 / nullif(registered, 0), 1),
    'qualifiedPct', round(qualified * 100.0 / nullif(registered, 0), 1),
    'onboardedPct', round(onboarded * 100.0 / nullif(registered, 0), 1),
    'firstTripPct', round(first_trip * 100.0 / nullif(registered, 0), 1),
    'activation7Pct', round(activation7 * 100.0 / nullif(registered, 0), 1),
    'avgDaysToFirstTrip', case when avg_tat is null then null else round(avg_tat, 1) end,
    'mature', (p_crm_today - cohort) >= 30
  ) order by cohort), '[]'::jsonb) as items
  from cohort_recent
),
team_totals as (
  select
    stage = 'LQT' as is_lqt,
    stage in ('Incubation', 'Handover') as is_inc,
    count(*)::int as registered,
    count(*) filter (where contacted)::int as contacted,
    count(*) filter (where verified)::int as verified,
    count(*) filter (where qualified)::int as qualified,
    count(*) filter (where onboarded)::int as onboarded,
    count(*) filter (where first_trip)::int as first_trip,
    count(*) filter (where activation7)::int as activation7
  from flags where stage in ('LQT', 'Incubation', 'Handover') group by stage
),
team_rollup as (
  select
    coalesce(sum(registered) filter (where is_lqt), 0)::int as lqt_registered,
    coalesce(sum(contacted) filter (where is_lqt), 0)::int as lqt_contacted,
    coalesce(sum(verified) filter (where is_lqt), 0)::int as lqt_verified,
    coalesce(sum(qualified) filter (where is_lqt), 0)::int as lqt_qualified,
    coalesce(sum(onboarded) filter (where is_lqt), 0)::int as lqt_onboarded,
    coalesce(sum(first_trip) filter (where is_lqt), 0)::int as lqt_first_trip,
    coalesce(sum(activation7) filter (where is_lqt), 0)::int as lqt_activation7,
    coalesce(sum(registered) filter (where is_inc), 0)::int as inc_registered,
    coalesce(sum(contacted) filter (where is_inc), 0)::int as inc_contacted,
    coalesce(sum(verified) filter (where is_inc), 0)::int as inc_verified,
    coalesce(sum(qualified) filter (where is_inc), 0)::int as inc_qualified,
    coalesce(sum(onboarded) filter (where is_inc), 0)::int as inc_onboarded,
    coalesce(sum(first_trip) filter (where is_inc), 0)::int as inc_first_trip,
    coalesce(sum(activation7) filter (where is_inc), 0)::int as inc_activation7
  from team_totals
),
team_metrics as (
  select tm.ord, tm.metric, tm.lqt, tm.inc,
    case when tm.ord=1 then null else coalesce(round(tm.lqt*100.0/nullif(r.lqt_registered,0),1),0) end as lqt_pct,
    case when tm.ord=1 then null else coalesce(round(tm.inc*100.0/nullif(r.inc_registered,0),1),0) end as inc_pct,
    case when tm.ord=1 then (tm.inc-tm.lqt)::numeric
      else coalesce(round(tm.inc*100.0/nullif(r.inc_registered,0),1),0)-coalesce(round(tm.lqt*100.0/nullif(r.lqt_registered,0),1),0) end as delta
  from team_rollup r
  cross join lateral (values
    (1, 'Total leads', r.lqt_registered, r.inc_registered),
    (2, 'Contacted', r.lqt_contacted, r.inc_contacted),
    (3, 'Verified', r.lqt_verified, r.inc_verified),
    (4, 'Qualified', r.lqt_qualified, r.inc_qualified),
    (5, 'Onboarded', r.lqt_onboarded, r.inc_onboarded),
    (6, 'First Trip', r.lqt_first_trip, r.inc_first_trip),
    (7, '7-Day Activation', r.lqt_activation7, r.inc_activation7)
  ) as tm(ord, metric, lqt, inc)
),
team_metric_json as (
  select coalesce(jsonb_agg(jsonb_build_object(
    'metric', metric, 'lqt', lqt, 'inc', inc,
    'lqtPct', lqt_pct, 'incPct', inc_pct, 'delta', coalesce(delta, 0)
  ) order by ord), '[]'::jsonb) as items
  from team_metrics
),
overdue as materialized (
  select * from flags where due_state = 'Overdue' and is_final = 'No'
),
aging_json as (
  select jsonb_build_array(
    jsonb_build_object('bucket', 'Overdue 1-2d', 'count', count(*) filter (where p_crm_today - next_due_date between 1 and 2)),
    jsonb_build_object('bucket', 'Overdue 3-7d', 'count', count(*) filter (where p_crm_today - next_due_date between 3 and 7)),
    jsonb_build_object('bucket', 'Overdue 8-20d', 'count', count(*) filter (where p_crm_today - next_due_date between 8 and 20)),
    jsonb_build_object('bucket', 'Overdue 20d+', 'count', count(*) filter (where p_crm_today - next_due_date > 20))
  ) as items from overdue
),
exec_base as (
  select current_owner as owner,
    count(*)::int as assigned,
    count(*) filter (where contacted)::int as contacted,
    count(*) filter (where qualified)::int as qualified,
    count(*) filter (where onboarded)::int as onboarded,
    count(*) filter (where first_trip)::int as first_trip,
    count(*) filter (where is_final = 'No')::int as pending,
    count(*) filter (where due_state = 'Overdue' and is_final = 'No')::int as overdue,
    avg((first_trip_date - registration_date)::numeric) filter (
      where first_trip and first_trip_date - registration_date >= 0 and first_trip_date - registration_date < 365
    ) as tat_avg
  from flags where current_owner is not null group by current_owner
),
exec_json as (
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', coalesce(tm.id::text, e.owner),
    'name', e.owner,
    'team', coalesce(tm.team, case
      when exists (select 1 from public.team_members m where m.active and m.name=e.owner and (m.team='LQT' or m.stage='LQT')) then 'LQT'
      when exists (select 1 from public.team_members m where m.active and m.name=e.owner and (m.team='Incubation' or m.stage='Incubation')) then 'Incubation'
      else 'Unknown' end),
    'assigned', e.assigned, 'contacted', e.contacted, 'qualified', e.qualified,
    'onboarded', e.onboarded, 'firstTrip', e.first_trip, 'pending', e.pending,
    'overdue', e.overdue,
    'onTimePct', case when e.pending > 0 then round((1 - e.overdue::numeric/e.pending)*100,1) else null end,
    'tatAvg', case when e.tat_avg is null then null else round(e.tat_avg,1) end,
    'activationRate', round(e.first_trip*100.0/nullif(e.assigned,0),1)
  ) order by e.assigned desc, e.owner), '[]'::jsonb) as items
  from (select * from exec_base order by assigned desc, owner limit 12) e
  left join lateral (select id, team from public.team_members where name=e.owner limit 1) tm on true
),
target_values as (
  select metric, max(target_value)::int as target
  from public.dashboard_targets
  where scope = 'global' and period = 'monthly' and period_date between p_from and p_to
  group by metric
),
kpi_actuals as (
  select * from (values
    ('registered', 'Registered', (select total from metrics), 2500),
    ('contacted', 'Contacted', (select contacted from metrics), 2000),
    ('verified', 'Verified', (select verified from metrics), 1500),
    ('qualified', 'Qualified', (select qualified from metrics), 1200),
    ('onboarded', 'Onboarded', (select onboarded from metrics), 1000),
    ('first_trip', 'First Trip', (select first_trip from metrics), 800),
    ('activation7', '7-Day Activation', (select activation7 from metrics), 600)
  ) as k(metric_key, label, actual, fallback_target)
),
kpi_json as (
  select coalesce(jsonb_agg(jsonb_build_object(
    'metric', k.label,
    'actual', k.actual,
    'target', coalesce(nullif(t.target,0), k.fallback_target),
    'achievement', round(k.actual*100.0/coalesce(nullif(t.target,0),k.fallback_target),1),
    'variance', k.actual-coalesce(nullif(t.target,0),k.fallback_target),
    'prev', null,
    'trend', case
      when k.actual*100.0/coalesce(nullif(t.target,0),k.fallback_target) >= 100 then 'up'
      when k.actual*100.0/coalesce(nullif(t.target,0),k.fallback_target) >= 80 then 'flat'
      else 'down' end
  ) order by k.metric_key), '[]'::jsonb) as items
  from kpi_actuals k left join target_values t on t.metric=k.metric_key
),
alert_json as (
  select coalesce(jsonb_agg(items.alert_item) filter (where items.alert_item <> 'null'::jsonb), '[]'::jsonb) as items
  from jsonb_array_elements(jsonb_build_array(
    case when (select count(*) from flags where sla_breach='Breached') > 0 then jsonb_build_object(
      'kind','sla_breach','title',(select count(*) from flags where sla_breach='Breached') || ' leads breached 20-day SLA',
      'body','LQT leads assigned >20 days ago without Qualified/Final',
      'count',(select count(*) from flags where sla_breach='Breached'),'severity','high',
      'leadIds',(select jsonb_agg(lead_id order by registration_date desc nulls last, lead_id desc) from (select lead_id,registration_date from flags where sla_breach='Breached' order by registration_date desc nulls last,lead_id desc limit 20) x)
    ) end,
    case when (select count(*) from flags where trip_overdue='Overdue') > 0 then jsonb_build_object(
      'kind','trip_overdue','title',(select count(*) from flags where trip_overdue='Overdue') || ' Incubation trips overdue (>10 days)',
      'body','Awaiting 1st Trip past deadline','count',(select count(*) from flags where trip_overdue='Overdue'),'severity','high',
      'leadIds',(select jsonb_agg(lead_id order by registration_date desc nulls last,lead_id desc) from (select lead_id,registration_date from flags where trip_overdue='Overdue' order by registration_date desc nulls last,lead_id desc limit 20) x)
    ) end,
    case when (select count(*) from flags where current_status='Qualified' and incubation_agent is null) > 0 then jsonb_build_object(
      'kind','handover_backlog','title',(select count(*) from flags where current_status='Qualified' and incubation_agent is null) || ' Qualified waiting for Incubation',
      'body','No incubation_agent assigned','count',(select count(*) from flags where current_status='Qualified' and incubation_agent is null),'severity','medium'
    ) end,
    case when (select count(*) from flags where missing_business_id='Missing' and is_final='No') > 0 then jsonb_build_object(
      'kind','data_quality','title',(select count(*) from flags where missing_business_id='Missing' and is_final='No') || ' active leads missing Business ID',
      'body','Blocks KAM handover','count',(select count(*) from flags where missing_business_id='Missing' and is_final='No'),'severity','medium',
      'leadIds',(select jsonb_agg(lead_id order by registration_date desc nulls last,lead_id desc) from (select lead_id,registration_date from flags where missing_business_id='Missing' and is_final='No' order by registration_date desc nulls last,lead_id desc limit 20) x)
    ) end,
    case when (select count(*) from flags where duplicate_phone='Duplicate') > 0 then jsonb_build_object(
      'kind','data_quality','title',(select count(*) from flags where duplicate_phone='Duplicate') || ' leads with duplicate phone',
      'body','Check for duplicate Business ID','count',(select count(*) from flags where duplicate_phone='Duplicate'),'severity','low'
    ) end,
    case when (select count(*) from overdue o where p_crm_today - o.next_due_date > 20) > 50 then jsonb_build_object(
      'kind','aging','title',(select count(*) from overdue o where p_crm_today - o.next_due_date > 20) || ' leads overdue 20+ days',
      'body','Old book needs cleanup or reassign','count',(select count(*) from overdue o where p_crm_today - o.next_due_date > 20),'severity','high'
    ) end,
    case when (select count(*) from overdue) > 100 then jsonb_build_object(
      'kind','workload','title',(select count(*) from overdue) || ' leads currently Overdue',
      'body','Consider lending help or capping auto-assign','count',(select count(*) from overdue),'severity','high'
    ) end
  )) as items(alert_item)
),
team_summary_json as (
  select jsonb_build_object(
    'registered',lqt_registered,'contacted',lqt_contacted,'verified',lqt_verified,'qualified',lqt_qualified,
    'onboarded',lqt_onboarded,'firstTrip',lqt_first_trip,'activation7',lqt_activation7
  ) as lqt,
  jsonb_build_object(
    'registered',inc_registered,'contacted',inc_contacted,'verified',inc_verified,'qualified',inc_qualified,
    'onboarded',inc_onboarded,'firstTrip',inc_first_trip,'activation7',inc_activation7
  ) as inc from team_rollup
),
bottleneck as (
  select status as stage, n as stuck_count from status_counts where not is_final order by n desc, status limit 1
)
select jsonb_build_object(
  'meta', jsonb_build_object(
    'from',p_from,'to',p_to,'after13nov',p_after13nov,
    'dateMode',p_date_mode,
    'generatedAt',to_char(clock_timestamp() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
    'totalLeads',(select total from metrics)
  ),
  'overview', jsonb_build_object(
    'kpis',(select items from kpi_json),
    'totals',jsonb_build_object(
      'registered',total,'contacted',contacted,'verified',verified,'qualified',qualified,
      'onboarded',onboarded,'firstTrip',first_trip,'activation7',activation7,
      'overallConv',round(first_trip*100.0/greatest(total,1),1)
    )
  ),
  'funnel',(select items from funnel_json),
  'statusDist',(select items from status_json),
  'cohorts',(select items from cohort_json),
  'lqtVsInc',jsonb_build_object('rows',(select items from team_metric_json),'lqt',(select lqt from team_summary_json),'inc',(select inc from team_summary_json)),
  'aging',(select items from aging_json),
  'execs',(select items from exec_json),
  'alerts',(select items from alert_json),
  'bottleneck',(select jsonb_build_object('stage',stage,'stuckCount',stuck_count) from bottleneck)
)
from metrics;
$function$;

revoke all on function public.command_center_summary(date, date, text, date, boolean) from public, anon, authenticated;
grant execute on function public.command_center_summary(date, date, text, date, boolean) to service_role;
