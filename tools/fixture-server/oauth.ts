/**
 * Fixture OAuth authorization server behind `/auth` (the fixture build rewrites
 * `auth.exa.ai` here). It implements discovery, dynamic client registration,
 * authorization code + PKCE (S256), refresh with rotation, and revocation.
 *
 * Browser-facing URLs always point at `--public-base` (default
 * `http://10.0.2.2:8787`), because the app's browser is not rewritten and the
 * emulator reaches the host at 10.0.2.2.
 */

import { Buffer } from "node:buffer";
import { createHash } from "node:crypto";
import {
    escapeHtml,
    jsonResponse,
    logRequest,
    readJsonObject,
    type JsonObject,
    type RouteContext,
    type RouteGroup,
} from "./shared.ts";

const APP_REDIRECT_URI = "com.searchapk.app:/oauth2redirect";
const AUTH_CODE_TTL_MS = 15 * 60_000;

type ClientRecord = {
    clientId: string;
    clientName: string;
    redirectUris: string[];
    createdAt: number;
};

type CodeRecord = {
    clientId: string;
    redirectUri: string;
    challenge: string;
    state: string;
    expiresAt: number;
};

type TokenBundle = {
    accessToken: string;
    refreshToken: string;
    expiresIn: number;
};

function base64Url(value: string | Uint8Array): string {
    const buffer = typeof value === "string" ? Buffer.from(value, "utf8") : Buffer.from(value);
    return buffer
        .toString("base64")
        .replaceAll("+", "-")
        .replaceAll("/", "_")
        .replace(/=+$/, "");
}

function randomToken(bytes: number): string {
    return base64Url(crypto.getRandomValues(new Uint8Array(bytes)));
}

/** RFC 7636 S256: BASE64URL(SHA256(ASCII(verifier))). */
function s256(verifier: string): string {
    return base64Url(createHash("sha256").update(verifier, "ascii").digest());
}

function jsonHeaders(extra: Record<string, string> = {}): Record<string, string> {
    return { "cache-control": "no-store", pragma: "no-cache", ...extra };
}

function htmlResponse(status: number, html: string): Response {
    return new Response(html, {
        status,
        headers: {
            "content-type": "text/html; charset=utf-8",
            "cache-control": "no-store",
        },
    });
}

function oauthError(error: string, description: string, status = 400): Response {
    return jsonResponse({ error, error_description: description }, status, jsonHeaders());
}

/** Appends query parameters to the custom-scheme redirect URI. */
function withQuery(uri: string, params: Record<string, string>): string {
    const separator = uri.includes("?") ? "&" : "?";
    const query = Object.entries(params)
        .map(([name, value]) => `${encodeURIComponent(name)}=${encodeURIComponent(value)}`)
        .join("&");
    return `${uri}${separator}${query}`;
}

/**
 * OAuth state for one fixture-server process. Registered clients survive as the
 * `mcp_fx…` id prefix (the app caches its client id; after a server restart an
 * authorize request with that id must still work).
 */
export class FixtureAuth {
    private readonly clients = new Map<string, ClientRecord>();
    private readonly codes = new Map<string, CodeRecord>();
    private readonly accessTokens = new Map<string, { clientId: string; expiresAt: number }>();
    private readonly refreshTokens = new Map<string, { clientId: string }>();

    constructor(
        private readonly accessTtlSeconds: number,
        private readonly issuer: string,
    ) {}

    isKnownClient(clientId: string | null): boolean {
        if (!clientId) return false;
        return this.clients.has(clientId) || (clientId.startsWith("mcp_fx") && clientId.length > 10);
    }

    isAllowedRedirect(clientId: string, redirectUri: string): boolean {
        const client = this.clients.get(clientId);
        if (client) return client.redirectUris.includes(redirectUri);
        // After a restart the registered record is gone but the app still has the id.
        return redirectUri === APP_REDIRECT_URI;
    }

    register(input: JsonObject): ClientRecord {
        const redirectUris = Array.isArray(input.redirect_uris)
            ? input.redirect_uris.filter((value): value is string => typeof value === "string" && value.length > 0)
            : [];
        const client: ClientRecord = {
            clientId: `mcp_fx${randomToken(18)}`,
            clientName: typeof input.client_name === "string" ? input.client_name : "Fixture client",
            redirectUris: redirectUris.length > 0 ? redirectUris : [APP_REDIRECT_URI],
            createdAt: Date.now(),
        };
        this.clients.set(client.clientId, client);
        return client;
    }

    createAuthorizationCode(clientId: string, redirectUri: string, challenge: string, state: string): string {
        const code = `fxc_${randomToken(24)}`;
        this.codes.set(code, {
            clientId,
            redirectUri,
            challenge,
            state,
            expiresAt: Date.now() + AUTH_CODE_TTL_MS,
        });
        return code;
    }

    /** One-time: the code is removed whether or not the rest of the exchange validates. */
    takeAuthorizationCode(code: string): CodeRecord | undefined {
        const record = this.codes.get(code);
        this.codes.delete(code);
        if (!record || record.expiresAt < Date.now()) return undefined;
        return record;
    }

    issueTokens(clientId: string): TokenBundle {
        const now = Math.floor(Date.now() / 1000);
        const expiresIn = this.accessTtlSeconds;
        const header = { alg: "none", typ: "JWT" };
        const payload = {
            sub: "user_ada_fixture",
            email: "ada@example.com",
            name: "Ada Fixture",
            given_name: "Ada",
            family_name: "Fixture",
            iss: this.issuer,
            aud: "https://mcp.exa.ai/mcp",
            scope: "mcp:tools",
            iat: now,
            exp: now + expiresIn,
            jti: randomToken(12),
        };
        const accessToken = `${base64Url(JSON.stringify(header))}.${base64Url(JSON.stringify(payload))}.fixture-signature`;
        const refreshToken = `fxr_${randomToken(24)}`;
        this.accessTokens.set(accessToken, { clientId, expiresAt: (now + expiresIn) * 1000 });
        this.refreshTokens.set(refreshToken, { clientId });
        return { accessToken, refreshToken, expiresIn };
    }

    /** Validates and rotates the refresh token; the old token stops working. */
    rotateRefreshToken(refreshToken: string, clientId: string): TokenBundle | null {
        const record = this.refreshTokens.get(refreshToken);
        if (!record || record.clientId !== clientId) return null;
        this.refreshTokens.delete(refreshToken);
        return this.issueTokens(clientId);
    }

    isValidAccessToken(token: string): boolean {
        const record = this.accessTokens.get(token);
        if (!record) return false;
        if (record.expiresAt <= Date.now()) {
            this.accessTokens.delete(token);
            return false;
        }
        return true;
    }

    revoke(token: string): void {
        this.accessTokens.delete(token);
        this.refreshTokens.delete(token);
    }
}

function tokenResponse(bundle: TokenBundle): Response {
    return jsonResponse(
        {
            access_token: bundle.accessToken,
            token_type: "Bearer",
            expires_in: bundle.expiresIn,
            refresh_token: bundle.refreshToken,
            scope: "mcp:tools",
        },
        200,
        jsonHeaders(),
    );
}

function loginPage(continueUrl: string, denyUrl: string): string {
    return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Exa Login (fixture)</title>
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100vh; display: grid; place-items: center;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    background: #0f1012; color: #f5f6f7; padding: 24px;
  }
  main {
    width: min(420px, 100%); background: #181a1d; border: 1px solid #2a2d31;
    border-radius: 24px; padding: 28px 22px; box-shadow: 0 18px 50px rgba(0,0,0,.45);
  }
  h1 { margin: 0 0 8px; font-size: 24px; letter-spacing: -.02em; }
  p { margin: 0 0 20px; color: #a9adb3; line-height: 1.5; font-size: 15px; }
  .account { color: #f5f6f7; font-weight: 600; }
  a.button {
    display: block; width: 100%; padding: 14px 16px; margin-top: 12px;
    border-radius: 14px; text-align: center; text-decoration: none;
    font-size: 16px; font-weight: 600; -webkit-tap-highlight-color: transparent;
  }
  a.primary { background: #1f40ed; color: #fff; }
  a.primary:active { background: #1834c4; }
  a.secondary { background: transparent; color: #a9adb3; border: 1px solid #33373c; }
  a.secondary:active { background: #22252a; }
  small { display: block; margin-top: 18px; color: #6f747b; line-height: 1.45; }
</style>
</head>
<body>
<main>
  <h1>Exa Login (fixture)</h1>
  <p>This page stands in for auth.exa.ai. No real account or browser sign-in is used;
     choosing Google issues a one-time authorization code to the app.</p>
  <p class="account">ada@example.com</p>
  <a class="button primary" href="${escapeHtml(continueUrl)}">Continue with Google</a>
  <a class="button secondary" href="${escapeHtml(denyUrl)}">Deny</a>
  <small>Fixture server for the searchapk <code>fixture</code> build. The code expires in 15 minutes.</small>
</main>
</body>
</html>`;
}

function invalidRequestPage(title: string, message: string): string {
    return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title)}</title>
<style>
  body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px;
         font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
         background: #0f1012; color: #f5f6f7; }
  main { width: min(420px, 100%); background: #181a1d; border: 1px solid #2a2d31;
         border-radius: 24px; padding: 28px 22px; }
  h1 { margin: 0 0 10px; font-size: 22px; }
  p { margin: 0; color: #a9adb3; line-height: 1.5; }
</style>
</head>
<body><main><h1>${escapeHtml(title)}</h1><p>${escapeHtml(message)}</p></main></body>
</html>`;
}

const METADATA_PATHS = {
    authorize: "/oauth/authorize",
    token: "/api/oauth/token",
    register: "/api/oauth/register",
    revoke: "/api/oauth/revoke",
    jwks: "/api/oauth/jwks",
} as const;

export function createAuthRoutes(auth: FixtureAuth, publicBase: string): RouteGroup {
    const base = publicBase.replace(/\/+$/, "");
    const authBase = `${base}/auth`;
    const endpoint = (path: string) => `${authBase}${path}`;

    async function metadata(pathname: string): Promise<Response> {
        logRequest("GET", pathname, "auth:metadata");
        return jsonResponse(
            {
                issuer: authBase,
                authorization_endpoint: endpoint(METADATA_PATHS.authorize),
                token_endpoint: endpoint(METADATA_PATHS.token),
                registration_endpoint: endpoint(METADATA_PATHS.register),
                revocation_endpoint: endpoint(METADATA_PATHS.revoke),
                jwks_uri: endpoint(METADATA_PATHS.jwks),
                scopes_supported: ["mcp:tools"],
                response_types_supported: ["code"],
                response_modes_supported: ["query"],
                grant_types_supported: ["authorization_code", "refresh_token"],
                token_endpoint_auth_methods_supported: ["none"],
                code_challenge_methods_supported: ["S256"],
                service_documentation: "https://exa.ai/docs",
            },
            200,
            jsonHeaders(),
        );
    }

    async function register(req: Request, pathname: string): Promise<Response> {
        const parsed = await readJsonObject(req);
        if (!parsed.ok) {
            logRequest("POST", pathname, "auth:register:bad-request");
            return oauthError("invalid_client_metadata", "A JSON object body is required");
        }
        const client = auth.register(parsed.value);
        logRequest("POST", pathname, `auth:register:${client.clientId}`);
        return jsonResponse(
            {
                client_id: client.clientId,
                client_id_issued_at: Math.floor(client.createdAt / 1000),
                client_name: client.clientName,
                redirect_uris: client.redirectUris,
                grant_types: ["authorization_code", "refresh_token"],
                response_types: ["code"],
                token_endpoint_auth_method: "none",
                application_type: "native",
                scope: "mcp:tools",
            },
            201,
            jsonHeaders(),
        );
    }

    function authorize(url: URL): Response {
        const clientId = url.searchParams.get("client_id");
        if (!auth.isKnownClient(clientId)) {
            // Exa renders a 2xx page for an authorization request it does not know;
            // the app reads that as "register again and retry".
            logRequest("GET", url.pathname, "auth:authorize:unknown-client");
            return htmlResponse(
                200,
                invalidRequestPage(
                    "Invalid authorization request",
                    `Unknown client_id. The fixture app will register a new client and retry.`,
                ),
            );
        }
        const redirectUri = url.searchParams.get("redirect_uri");
        const responseType = url.searchParams.get("response_type");
        const state = url.searchParams.get("state");
        const challenge = url.searchParams.get("code_challenge");
        const method = url.searchParams.get("code_challenge_method");
        if (
            !redirectUri ||
            !auth.isAllowedRedirect(clientId!, redirectUri) ||
            responseType !== "code" ||
            !state ||
            !challenge ||
            method !== "S256"
        ) {
            logRequest("GET", url.pathname, "auth:authorize:invalid");
            return htmlResponse(
                400,
                invalidRequestPage(
                    "Invalid authorization request",
                    "The request needs response_type=code, a registered redirect_uri, state and an S256 code_challenge.",
                ),
            );
        }

        const login = new URL(endpoint("/login"));
        for (const name of [
            "client_id",
            "redirect_uri",
            "state",
            "code_challenge",
            "code_challenge_method",
            "scope",
            "resource",
        ]) {
            const value = url.searchParams.get(name);
            if (value !== null) login.searchParams.set(name, value);
        }
        logRequest("GET", url.pathname, "auth:authorize:redirect");
        return new Response(null, {
            status: 307,
            headers: { location: login.toString(), "cache-control": "no-store" },
        });
    }

    function login(url: URL): Response {
        const clientId = url.searchParams.get("client_id");
        const redirectUri = url.searchParams.get("redirect_uri");
        const state = url.searchParams.get("state");
        const challenge = url.searchParams.get("code_challenge");
        if (
            !auth.isKnownClient(clientId) ||
            !redirectUri ||
            !auth.isAllowedRedirect(clientId!, redirectUri) ||
            !state ||
            !challenge
        ) {
            logRequest("GET", url.pathname, "auth:login:invalid");
            return htmlResponse(
                400,
                invalidRequestPage("Invalid login request", "Start sign-in again from the app."),
            );
        }

        const code = auth.createAuthorizationCode(clientId!, redirectUri, challenge, state);
        const continueUrl = withQuery(redirectUri, { code, state });
        const denyUrl = withQuery(redirectUri, { error: "access_denied", state });
        logRequest("GET", url.pathname, "auth:login:page");
        return htmlResponse(200, loginPage(continueUrl, denyUrl));
    }

    async function token(req: Request, pathname: string): Promise<Response> {
        const form = new URLSearchParams(await req.text());
        const grantType = form.get("grant_type");
        if (grantType === "authorization_code") {
            const code = form.get("code") ?? "";
            const clientId = form.get("client_id") ?? "";
            const redirectUri = form.get("redirect_uri") ?? "";
            const verifier = form.get("code_verifier") ?? "";
            const record = auth.takeAuthorizationCode(code);
            const valid =
                record !== undefined &&
                record.clientId === clientId &&
                record.redirectUri === redirectUri &&
                verifier.length > 0 &&
                s256(verifier) === record.challenge;
            if (!valid) {
                logRequest("POST", pathname, "auth:token:invalid-grant");
                return oauthError("invalid_grant", "The authorization code or PKCE verifier is invalid");
            }
            logRequest("POST", pathname, "auth:token:authorization_code");
            return tokenResponse(auth.issueTokens(clientId));
        }
        if (grantType === "refresh_token") {
            const refreshToken = form.get("refresh_token") ?? "";
            const clientId = form.get("client_id") ?? "";
            const bundle = auth.rotateRefreshToken(refreshToken, clientId);
            if (!bundle) {
                logRequest("POST", pathname, "auth:token:invalid-grant");
                return oauthError("invalid_grant", "The refresh token is invalid or was already used");
            }
            logRequest("POST", pathname, "auth:token:refresh_token");
            return tokenResponse(bundle);
        }
        logRequest("POST", pathname, "auth:token:unsupported-grant");
        return oauthError("unsupported_grant_type", `Unsupported grant_type: ${grantType ?? "(missing)"}`);
    }

    async function revoke(req: Request, pathname: string): Promise<Response> {
        const form = new URLSearchParams(await req.text());
        const token = form.get("token") ?? "";
        auth.revoke(token);
        logRequest("POST", pathname, "auth:revoke");
        return jsonResponse({}, 200, jsonHeaders());
    }

    async function handle({ req, url }: RouteContext): Promise<Response> {
        const method = req.method.toUpperCase();
        const path = url.pathname.slice("/auth".length) || "/";
        if (method === "GET" && path === "/.well-known/oauth-authorization-server") {
            return metadata(url.pathname);
        }
        if (method === "POST" && path === METADATA_PATHS.register) {
            return register(req, url.pathname);
        }
        if (method === "GET" && path === METADATA_PATHS.authorize) {
            return authorize(url);
        }
        if (method === "GET" && path === "/login") {
            return login(url);
        }
        if (method === "POST" && path === METADATA_PATHS.token) {
            return token(req, url.pathname);
        }
        if (method === "POST" && path === METADATA_PATHS.revoke) {
            return revoke(req, url.pathname);
        }
        if (method === "GET" && path === METADATA_PATHS.jwks) {
            logRequest(method, url.pathname, "auth:jwks");
            return jsonResponse({ keys: [] }, 200, jsonHeaders());
        }
        logRequest(method, url.pathname, "auth:not-found");
        return jsonResponse(
            { error: "not_found", error_description: "No fixture auth route" },
            404,
            jsonHeaders(),
        );
    }

    return { prefix: "/auth", handle };
}
