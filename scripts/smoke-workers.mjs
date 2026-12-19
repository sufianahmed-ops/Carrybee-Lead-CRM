#!/usr/bin/env node
/** Lightweight post-deploy smoke test for the Cloudflare Workers CRM. */
const base = process.env.CRM_BASE_URL?.replace(/\/$/, '');
if (!base) {
  console.error('Set CRM_BASE_URL to the deployed Workers origin, e.g. https://crm.example.com');
  process.exit(2);
}

const timeoutMs = Number(process.env.SMOKE_TIMEOUT_MS || 10000);
const checks = [
  {
    name: 'Worker liveness',
    path: '/api/health',
    accept: async (response) => {
      if (!response.ok) return false;
      const body = await response.json();
      return body.ok === true && body.service === 'carrybee-lead-crm';
    },
    expected: 'HTTP 200 with the expected service identity',
  },
  {
    name: 'Lead API authentication boundary',
    path: '/api/leads?page=1&pageSize=1',
    accept: async (response) => response.status === 401,
    expected: 'HTTP 401 when unauthenticated',
  },
  {
    name: 'Lead counts authentication boundary',
    path: '/api/leads/counts',
    accept: async (response) => response.status === 401,
    expected: 'HTTP 401 when unauthenticated',
  },
  {
    name: 'Command Center authentication boundary',
    path: '/api/command-center',
    accept: async (response) => response.status === 401,
    expected: 'HTTP 401 when unauthenticated',
  },
  {
    name: 'Reports authentication boundary',
    path: '/api/reports',
    accept: async (response) => response.status === 401,
    expected: 'HTTP 401 when unauthenticated',
  },
];

let failures = 0;
for (const check of checks) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), timeoutMs);
  try {
    const response = await fetch(new URL(check.path, base), {
      headers: { Accept: 'application/json' },
      cache: 'no-store',
      redirect: 'manual',
      signal: controller.signal,
    });
    const requestId = response.headers.get('x-request-id');
    const passed = await check.accept(response) && !!requestId;
    console.log(`${passed ? 'PASS' : 'FAIL'} ${check.name}: HTTP ${response.status}; request=${requestId || 'missing'}`);
    if (!passed) {
      failures++;
      console.error(`  Expected ${check.expected} and an X-Request-ID response header`);
    }
  } catch (error) {
    failures++;
    console.error(`FAIL ${check.name}: ${error instanceof Error ? error.message : String(error)}`);
  } finally {
    clearTimeout(timer);
  }
}

console.log(`Smoke test complete: ${checks.length - failures}/${checks.length} passed.`);
process.exitCode = failures ? 1 : 0;
