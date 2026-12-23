import { NextResponse } from 'next/server';

type RouteHandler = () => Promise<Response>;

function requestIdFor(request: Request): string {
  // Cloudflare provides a Ray ID at the edge; accept only a bounded safe token.
  const edgeId = request.headers.get('cf-ray') || '';
  if (/^[A-Za-z0-9._-]{1,100}$/.test(edgeId)) return edgeId;
  return globalThis.crypto.randomUUID();
}

function emit(level: 'info' | 'warn' | 'error', record: Record<string, unknown>) {
  const line = JSON.stringify({ timestamp: new Date().toISOString(), level, ...record });
  if (level === 'error') console.error(line);
  else if (level === 'warn') console.warn(line);
  else console.log(line);
}

/**
 * Add a safe correlation ID to API responses, log unexpected failures without
 * dumping request bodies/lead data, and flag slow handlers in Workers logs.
 * Set API_USAGE_LOGGING=1 temporarily to emit per-route status, handler time,
 * and response-body byte counts. The usage event contains no query/body/user data.
 */
export async function observeApiRequest(
  request: Request,
  route: string,
  handler: RouteHandler,
  options: { privateNoStore?: boolean; slowMs?: number } = {},
): Promise<Response> {
  const requestId = requestIdFor(request);
  const startedAt = Date.now();
  let response: Response;

  try {
    response = await handler();
  } catch (error) {
    emit('error', {
      event: 'api.unhandled_exception',
      requestId,
      route,
      method: request.method,
      errorType: error instanceof Error ? error.name : 'UnknownError',
    });
    response = NextResponse.json(
      { error: 'An unexpected server error occurred. Please retry.', requestId },
      { status: 500 },
    );
  }

  const durationMs = Date.now() - startedAt;
  if (response.status >= 500) {
    emit('error', {
      event: 'api.server_error',
      requestId,
      route,
      method: request.method,
      status: response.status,
      durationMs,
    });
  } else if (durationMs >= (options.slowMs ?? 2000)) {
    emit('warn', {
      event: 'api.slow_request',
      requestId,
      route,
      method: request.method,
      status: response.status,
      durationMs,
    });
  }

  const headers = new Headers(response.headers);
  headers.set('X-Request-ID', requestId);
  if (options.privateNoStore) headers.set('Cache-Control', 'private, no-store');

  if (process.env.API_USAGE_LOGGING === '1') {
    if (!response.body) {
      emit('info', {
        event: 'api.usage', requestId, route, method: request.method,
        status: response.status, handlerMs: durationMs, responseBytes: 0,
      });
      return new Response(null, { status: response.status, statusText: response.statusText, headers });
    }

    let responseBytes = 0;
    const startedAt = Date.now();
    const countedBody = response.body.pipeThrough(new TransformStream<Uint8Array<ArrayBufferLike>, Uint8Array<ArrayBufferLike>>({
      transform(chunk, controller) {
        responseBytes += chunk.byteLength;
        controller.enqueue(chunk);
      },
      flush() {
        emit('info', {
          event: 'api.usage', requestId, route, method: request.method,
          status: response.status, handlerMs: durationMs,
          streamMs: Date.now() - startedAt, responseBytes,
        });
      },
    }));
    return new Response(countedBody as unknown as BodyInit, { status: response.status, statusText: response.statusText, headers });
  }

  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}
