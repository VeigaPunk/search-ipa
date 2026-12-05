/**
 * Shared plumbing for the fixture server's route groups: response helpers, JSON
 * parsing, request logging and SSE writing.
 */

export const REQUEST_ID = "fx";
export const API_KEY = "fixture-key";
export const DEFAULT_PORT = 8787;

export type JsonObject = Record<string, unknown>;

export type RouteContext = {
    req: Request;
    url: URL;
};

export type RouteGroup = {
    prefix: string;
    handle: (context: RouteContext) => Promise<Response>;
};

/** One line per request: method, path, and the scenario the fixture chose. */
export function logRequest(method: string, pathname: string, scenario: string): void {
    console.log(`[fixture] ${method} ${pathname} scenario=${scenario}`);
}

export function jsonResponse(
    body: unknown,
    status = 200,
    extraHeaders: Record<string, string> = {},
): Response {
    return new Response(JSON.stringify(body), {
        status,
        headers: {
            "content-type": "application/json; charset=utf-8",
            "x-request-id": REQUEST_ID,
            ...extraHeaders,
        },
    });
}

export function errorResponse(status: number, tag: string, message: string): Response {
    return jsonResponse({ requestId: REQUEST_ID, error: message, tag }, status);
}

export function apiKeyFrom(req: Request): string | null {
    const headerKey = req.headers.get("x-api-key");
    if (headerKey) return headerKey;
    const authorization = req.headers.get("authorization");
    if (authorization && authorization.toLowerCase().startsWith("bearer ")) {
        return authorization.slice("bearer ".length).trim();
    }
    return null;
}

export async function readJsonObject(
    req: Request,
): Promise<{ ok: true; value: JsonObject } | { ok: false }> {
    const text = await req.text();
    if (!text.trim()) return { ok: false };
    try {
        const parsed = JSON.parse(text);
        if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return { ok: false };
        return { ok: true, value: parsed as JsonObject };
    } catch {
        return { ok: false };
    }
}

export function escapeHtml(value: string): string {
    return value
        .replaceAll("&", "&amp;")
        .replaceAll("<", "&lt;")
        .replaceAll(">", "&gt;")
        .replaceAll('"', "&quot;")
        .replaceAll("'", "&#39;");
}

export type SseWriter = (chunk: unknown) => Promise<void>;

/**
 * A cancellable `text/event-stream` response. By default each event is a bare
 * `data:` line (Exa's answer stream); `eventName` prefixes `event: <name>`
 * (MCP's streamable HTTP transport).
 */
export function sseResponse(
    req: Request,
    produce: (write: SseWriter, isClosed: () => boolean) => Promise<void>,
    options: { eventName?: string; headers?: Record<string, string> } = {},
): Response {
    const encoder = new TextEncoder();
    let cancelled = false;
    const eventPrefix = options.eventName ? `event: ${options.eventName}\n` : "";

    const stream = new ReadableStream<Uint8Array>({
        async start(controller) {
            const isClosed = () => cancelled || req.signal.aborted;
            const write: SseWriter = async (chunk) => {
                if (isClosed()) return;
                try {
                    controller.enqueue(encoder.encode(`${eventPrefix}data: ${JSON.stringify(chunk)}\n\n`));
                } catch {
                    cancelled = true;
                }
            };
            try {
                await produce(write, isClosed);
            } catch (error) {
                if (!isClosed()) {
                    console.error("[fixture] stream failed:", error);
                }
            } finally {
                if (!isClosed()) {
                    try {
                        controller.close();
                    } catch {
                        // Client already disconnected.
                    }
                }
            }
        },
        cancel() {
            cancelled = true;
        },
    });

    return new Response(stream, {
        status: 200,
        headers: {
            "content-type": "text/event-stream; charset=utf-8",
            "cache-control": "no-cache, no-transform",
            connection: "keep-alive",
            "x-accel-buffering": "no",
            "x-request-id": REQUEST_ID,
            ...options.headers,
        },
    });
}
