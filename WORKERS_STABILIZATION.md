# Cloudflare Workers: first-response stability checks

Use this checklist for a Workers release and when agents report the CRM is slow or stuck. The CRM's production runtime is Cloudflare Workers; do not use the Vercel deployment as the production check for this service.

## Post-deploy smoke test

1. In Cloudflare **Workers & Pages → carrybee-lead-crm → Deployments**, confirm the latest deployment is **Healthy** and its source commit is the commit intended for release.
2. Run the lightweight unauthenticated checks against the production Worker:

   ```sh
   CRM_BASE_URL=https://<the-production-workers-host> npm run smoke:workers
   ```

   The test checks Worker liveness plus that lead list, lead counts, Command Center, and Reports APIs still reject unauthenticated requests. It has a 10-second per-request timeout by default. It does not sign in, read leads, or write CRM data. Set `SMOKE_TIMEOUT_MS` to change the timeout.
3. Sign in with a designated test account in the browser and perform these read-only / low-risk checks: open the dashboard, open All Leads, search for a known lead, change page, and open then close a lead. Confirm no browser console errors. If verifying the save path, use an approved test lead and make a reversible change, then verify it appears after save.
4. Check Worker **Logs / Invocations** around the test time for `api.server_error`, `api.unhandled_exception`, or `api.slow_request`. Each API response includes `X-Request-ID`; Cloudflare `cf-ray` is used as the ID when available. Include that ID and the approximate time in any incident report. Logs intentionally omit request bodies and lead data.

## What the health endpoint means

`GET /api/health` is a liveness check: a 200 response means the Worker routed and executed the app. It deliberately does not contact Supabase, so it does **not** prove database readiness, sign-in, or that a lead can be saved. The two API checks cover unauthenticated access control only. The browser checks cover the authenticated UI path.

## Incident triage

- **No health response / timeout:** check the latest Worker deployment and Cloudflare invocation errors first.
- **Health is 200 but protected APIs fail:** inspect the matching request ID in Worker logs, then check Supabase reachability and authentication configuration. Do not disable authentication or switch to downloading all leads as a workaround.
- **Slow requests:** correlate `api.slow_request` duration and route with Cloudflare metrics and Supabase query performance. This log is emitted for handlers taking at least two seconds; it does not itself identify a slow SQL statement.
- **Unexpected errors:** retain the request ID, route, time, status, and affected workflow. Avoid putting lead names, phones, tokens, or full request URLs into support messages.
- **Rollback:** if the issue began with a release and blocks the team, use Cloudflare's deployment controls to roll back to the last known healthy Worker version, then investigate the failed release separately.

This checklist does not claim the current production deployment has been independently verified; run it against the actual Workers production hostname after deploying the intended commit.
