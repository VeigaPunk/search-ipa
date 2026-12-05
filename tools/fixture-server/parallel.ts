/**
 * Fixture routes for Parallel.ai.
 *
 * `/parallel-api` stands in for https://api.parallel.ai: OpenAI Responses-compatible
 * research (`POST /v1/responses`, streaming or not), search (`POST /v1/search`), and
 * the credit-free key check (`GET /v1/monitors/stats`).
 *
 * `/parallel-auth` stands in for https://platform.parallel.ai: OAuth discovery,
 * dynamic client registration, the device authorization grant (RFC 8628) with a
 * mobile approval page, and a token endpoint that returns a freshly minted
 * Parallel API key.
 *
 * Valid API keys are the shared `fixture-key` plus any key of the shape
 * `par_fx_<24 base64url chars>_<12 hex>` whose checksum recomputes, so keys issued
 * by the token endpoint keep working across a fixture-server restart.
 *
 * Scenarios are selected by text in the question or search objective:
 * `fixture:429`, `fixture:402`, `fixture:slow`, `fixture:short`, `fixture:error`.
 */

import { Buffer } from "node:buffer";
import { createHash } from "node:crypto";
import {
    API_KEY,
    REQUEST_ID,
    apiKeyFrom,
    escapeHtml,
    jsonResponse,
    logRequest,
    readJsonObject,
    type JsonObject,
    type RouteContext,
    type RouteGroup,
} from "./shared.ts";

const API_PREFIX = "/parallel-api";
const AUTH_PREFIX = "/parallel-auth";
const DEVICE_CODE_GRANT = "urn:ietf:params:oauth:grant-type:device_code";
const DEVICE_CODE_TTL_SECONDS = 600;
const DEVICE_CODE_TTL_MS = DEVICE_CODE_TTL_SECONDS * 1000;
const USER_CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ";
const KEY_PATTERN = /^par_fx_([A-Za-z0-9_-]{24})_([0-9a-f]{12})$/;

// ---------------------------------------------------------------------------
// Small helpers (oauth.ts does not export these)
// ---------------------------------------------------------------------------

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

function randomHex(bytes: number): string {
    return Buffer.from(crypto.getRandomValues(new Uint8Array(bytes))).toString("hex");
}

/** Eight letters in two groups of four, the code shown on the approval page. */
function randomUserCode(): string {
    const letters = Array.from(
        crypto.getRandomValues(new Uint8Array(8)),
        (byte) => USER_CODE_ALPHABET[byte % USER_CODE_ALPHABET.length],
    ).join("");
    return `${letters.slice(0, 4)}-${letters.slice(4)}`;
}

function jsonHeaders(): Record<string, string> {
    return { "cache-control": "no-store", pragma: "no-cache" };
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

function slug(value: string): string {
    return value
        .toLowerCase()
        .replace(/[^a-z0-9]+/g, "-")
        .replace(/^-+|-+$/g, "")
        .slice(0, 40) || "client";
}

function keyChecksum(rand: string): string {
    return createHash("sha256").update(`parallel-fixture:${rand}`, "utf8").digest("hex").slice(0, 12);
}

function issueParallelKey(): string {
    const rand = randomToken(18);
    return `par_fx_${rand}_${keyChecksum(rand)}`;
}

function isAcceptedKey(key: string): boolean {
    if (key === API_KEY) return true;
    const match = KEY_PATTERN.exec(key);
    if (!match) return false;
    return keyChecksum(match[1]) === match[2];
}

// ---------------------------------------------------------------------------
// Response fixtures (shared by /v1/responses)
// ---------------------------------------------------------------------------

type SourceFixture = { url: string; title: string };
type CitationSpec = { phrase: string; sourceIndexes: number[] };
type UrlCitationAnnotation = {
    type: "url_citation";
    url: string;
    title: string;
    start_index: number;
    end_index: number;
};
type WebAction =
    | { type: "search"; query: string; queries: string[]; sources: null }
    | { type: "open_page"; url: string };
type WebSearchItem = {
    id: string;
    type: "web_search_call";
    status: "in_progress" | "completed";
    action: WebAction;
};
type OutputTextContent = {
    type: "output_text";
    text: string;
    annotations: UrlCitationAnnotation[];
};
type MessageItem = {
    id: string;
    type: "message";
    status: "in_progress" | "completed";
    role: "assistant";
    content: OutputTextContent[];
};
type ResponseItem = WebSearchItem | MessageItem;

type Effort = "low" | "medium" | "high";
type ResponseScenario =
    | "normal"
    | "fixture:error"
    | "fixture:429"
    | "fixture:402"
    | "fixture:slow"
    | "fixture:short";

const FOLLOW_UP_QUESTIONS = [
    "How do four-hour and two-hour battery systems compare on cost per cycle?",
    "Which markets pay the most for fast frequency response?",
    "What happens to battery storage revenue after solar saturates a grid?",
];

const FULL_ANSWER = [
    "# Grid-scale batteries are becoming the default answer to peak demand",
    "",
    "Utilities used to treat battery storage as a pilot project. In 2026 storage is the fastest technology to deploy when a grid needs more capacity at the evening peak, and the order books at the largest suppliers are sold out into 2028. The economics changed first, and the engineering followed.",
    "",
    "## Why the economics flipped",
    "",
    "The cost of a four-hour lithium-iron-phosphate system fell below $180 per kilowatt-hour at the pack level this year, while gas peakers stayed exposed to volatile fuel prices. At the same time, grid operators began paying storage for fast frequency response, a service that batteries provide faster than any thermal plant.",
    "",
    "Three forces are doing most of the work:",
    "",
    "- Cell manufacturing scaled up faster than demand, pushing prices down across every chemistry.",
    "- Interconnection queues now treat storage as a modular resource, which shortens the review path.",
    "- Utilities are signing 15-year capacity contracts instead of one-off procurements.",
    "",
    "The Energy Information Administration publishes the monthly build numbers, and the trend line is hard to argue with.",
    "",
    "## What still limits deployment",
    "",
    "Transmission is the bottleneck. A battery can be built in eighteen months, but the line that connects it to the bulk grid can take a decade. Developers have responded by siting projects next to retiring coal plants, where the interconnection already exists.",
    "",
    "| Metric | 2020 | 2026 |",
    "| --- | --- | --- |",
    "| Installed four-hour cost | $420/kWh | $175/kWh |",
    "| Typical build time | 24 months | 14 months |",
    "| Contract length | 5 years | 15 years |",
    "",
    "A rough model of the arbitrage revenue for a two-hour system looks like this:",
    "",
    "```python",
    "def daily_revenue(power_mw, spread, cycles=1.0):",
    "    energy_mwh = power_mw * 2",
    "    return energy_mwh * spread * cycles",
    "",
    "print(daily_revenue(power_mw=100, spread=85, cycles=1.3))",
    "```",
    "",
    "The remaining question is not whether storage wins at the peak, but how quickly the grid can connect it. Analysts now expect four-hour systems to supply roughly 12% of evening demand in the largest markets by 2030.",
].join("\n");

const SHORT_ANSWER =
    "Four-hour battery systems now cost about $175 per kilowatt-hour and are typically built in fourteen months, which makes them the fastest way to add evening capacity. Utilities are responding with fifteen-year capacity contracts instead of one-off pilot procurements.";

const FULL_SOURCES: SourceFixture[] = [
    {
        title: "Batteries and secure energy transitions",
        url: "https://www.iea.org/reports/batteries-and-secure-energy-transitions",
    },
    {
        title: "Battery order books fill into 2028 as utilities race to add capacity",
        url: "https://www.reuters.com/business/energy/battery-order-books-2028-2026-11-20/",
    },
    {
        title: "Lithium-ion battery pack prices fall to a new low",
        url: "https://about.bnef.com/insights/clean-energy/lithium-ion-battery-pack-prices-2026/",
    },
    {
        title: "FERC order speeds storage through interconnection queues",
        url: "https://www.ferc.gov/news-events/news/ferc-order-interconnection-queue-reforms",
    },
    {
        title: "Transmission remains the bottleneck for new generation",
        url: "https://www.eia.gov/todayinenergy/detail.php?id=61234",
    },
    {
        title: "Coal plant sites become battery storage hubs",
        url: "https://www.utilitydive.com/news/coal-plant-sites-battery-storage/",
    },
    {
        title: "Storage Futures Study: grid-scale battery deployment",
        url: "https://www.nrel.gov/news/program/2026/storage-futures-study.html",
    },
    {
        title: "Global battery storage forecast to 2030",
        url: "https://www.woodmac.com/press-releases/global-battery-storage-forecast-2030/",
    },
];

const SHORT_SOURCES: SourceFixture[] = FULL_SOURCES.slice(0, 2);

const FULL_CITATIONS: CitationSpec[] = [
    {
        phrase: "Utilities used to treat battery storage as a pilot project.",
        sourceIndexes: [0],
    },
    {
        phrase: "In 2026 storage is the fastest technology to deploy when a grid needs more capacity at the evening peak, and the order books at the largest suppliers are sold out into 2028. The economics changed first, and the engineering followed.",
        sourceIndexes: [1, 2],
    },
    {
        phrase: "The cost of a four-hour lithium-iron-phosphate system fell below $180 per kilowatt-hour at the pack level this year, while gas peakers stayed exposed to volatile fuel prices.",
        sourceIndexes: [2],
    },
    {
        phrase: "At the same time, grid operators began paying storage for fast frequency response, a service that batteries provide faster than any thermal plant.",
        sourceIndexes: [6],
    },
    {
        phrase: "Interconnection queues now treat storage as a modular resource, which shortens the review path.",
        sourceIndexes: [3],
    },
    {
        phrase: "Transmission is the bottleneck. A battery can be built in eighteen months, but the line that connects it to the bulk grid can take a decade.",
        sourceIndexes: [4],
    },
    {
        phrase: "Developers have responded by siting projects next to retiring coal plants, where the interconnection already exists.",
        sourceIndexes: [5],
    },
    {
        phrase: "| Installed four-hour cost | $420/kWh | $175/kWh |",
        sourceIndexes: [2],
    },
    {
        phrase: "The remaining question is not whether storage wins at the peak, but how quickly the grid can connect it.",
        sourceIndexes: [5, 6],
    },
];

const SHORT_CITATIONS: CitationSpec[] = [
    {
        phrase: "Four-hour battery systems now cost about $175 per kilowatt-hour and are typically built in fourteen months",
        sourceIndexes: [0],
    },
    {
        phrase: "Utilities are responding with fifteen-year capacity contracts instead of one-off pilot procurements.",
        sourceIndexes: [1],
    },
];

/**
 * Annotations carry code-point offsets while `indexOf` returns UTF-16 offsets. The
 * fixture answers are ASCII, so the two agree; assert that and that every phrase
 * exists while the module loads.
 */
function assertAnswerFixtures(
    answer: string,
    citations: CitationSpec[],
    sources: SourceFixture[],
    label: string,
): void {
    if (/[^\x00-\x7f]/.test(answer)) {
        throw new Error(`${label}: fixture answer must be ASCII for code-point citation offsets`);
    }
    for (const citation of citations) {
        if (answer.indexOf(citation.phrase) < 0) {
            throw new Error(`${label}: citation phrase not found: ${citation.phrase}`);
        }
        for (const index of citation.sourceIndexes) {
            if (index < 0 || index >= sources.length) {
                throw new Error(`${label}: citation source index out of range: ${index}`);
            }
        }
    }
}

assertAnswerFixtures(FULL_ANSWER, FULL_CITATIONS, FULL_SOURCES, "full");
assertAnswerFixtures(SHORT_ANSWER, SHORT_CITATIONS, SHORT_SOURCES, "short");

function annotationsFor(
    answer: string,
    citations: CitationSpec[],
    sources: SourceFixture[],
): UrlCitationAnnotation[] {
    return citations
        .flatMap((citation) => {
            const start = answer.indexOf(citation.phrase);
            const end = start + citation.phrase.length;
            return citation.sourceIndexes.map((sourceIndex) => ({
                type: "url_citation" as const,
                url: sources[sourceIndex].url,
                title: sources[sourceIndex].title,
                start_index: start,
                end_index: end,
            }));
        })
        .sort((left, right) => left.start_index - right.start_index || left.end_index - right.end_index);
}

const FULL_ANNOTATIONS = annotationsFor(FULL_ANSWER, FULL_CITATIONS, FULL_SOURCES);
const SHORT_ANNOTATIONS = annotationsFor(SHORT_ANSWER, SHORT_CITATIONS, SHORT_SOURCES);

const FULL_ACTIONS: WebAction[] = [
    {
        type: "search",
        query: "grid battery storage costs 2026",
        queries: ["grid battery storage costs", "battery storage 2026"],
        sources: null,
    },
    {
        type: "search",
        query: "battery storage interconnection queues",
        queries: ["battery interconnection queues", "storage grid connection"],
        sources: null,
    },
    {
        type: "search",
        query: "battery storage peak demand forecast",
        queries: ["battery peak demand", "storage forecast 2030"],
        sources: null,
    },
    { type: "open_page", url: FULL_SOURCES[0].url },
    { type: "open_page", url: FULL_SOURCES[1].url },
    { type: "open_page", url: FULL_SOURCES[4].url },
    { type: "open_page", url: FULL_SOURCES[5].url },
    // Source 7 is opened but never cited, so the read-page list has a non-cited page.
    { type: "open_page", url: FULL_SOURCES[7].url },
];

const SHORT_ACTIONS: WebAction[] = [
    {
        type: "search",
        query: "grid battery storage costs 2026",
        queries: ["battery storage costs", "grid battery 2026"],
        sources: null,
    },
    { type: "open_page", url: SHORT_SOURCES[0].url },
];

function chunkWords(text: string, wordsPerChunk: number): string[] {
    const chunks: string[] = [];
    const wordPattern = /\S+\s*/g;
    let buffer = "";
    let words = 0;
    let match: RegExpExecArray | null;
    while ((match = wordPattern.exec(text)) !== null) {
        buffer += match[0];
        words += 1;
        if (words >= wordsPerChunk) {
            chunks.push(buffer);
            buffer = "";
            words = 0;
        }
    }
    if (buffer.length > 0) chunks.push(buffer);
    return chunks;
}

const FULL_DELTAS = chunkWords(FULL_ANSWER, 6);
const SHORT_DELTAS = chunkWords(SHORT_ANSWER, 6);

const EFFORT_INITIAL_GAP_MS: Record<Effort, number> = {
    low: 0,
    medium: 500,
    high: 2000,
};

// ---------------------------------------------------------------------------
// Responses API helpers
// ---------------------------------------------------------------------------

function openAiError(message: string, status = 400): Response {
    return jsonResponse(
        {
            error: {
                message,
                type: "invalid_request_error",
                param: null,
                code: null,
            },
        },
        status,
    );
}

function questionFrom(body: JsonObject): string {
    const input = body.input;
    if (typeof input === "string") return input.trim();
    if (!Array.isArray(input)) return "";
    for (let index = input.length - 1; index >= 0; index -= 1) {
        const value = input[index];
        if (!value || typeof value !== "object" || Array.isArray(value)) continue;
        const message = value as JsonObject;
        if (message.role !== "user") continue;
        const content = message.content;
        if (typeof content === "string") return content.trim();
        if (!Array.isArray(content)) return "";
        return content
            .filter((part): part is JsonObject => !!part && typeof part === "object" && !Array.isArray(part))
            .map((part) => part.text)
            .filter((text): text is string => typeof text === "string")
            .join("")
            .trim();
    }
    return "";
}

const RESPONSE_SCENARIOS = [
    "fixture:error",
    "fixture:429",
    "fixture:402",
    "fixture:slow",
    "fixture:short",
] as const;

function responseScenario(question: string): ResponseScenario {
    for (const scenario of RESPONSE_SCENARIOS) {
        if (question.includes(scenario)) return scenario;
    }
    return "normal";
}

function effortFrom(body: JsonObject): Effort {
    const reasoning = body.reasoning;
    if (!reasoning || typeof reasoning !== "object" || Array.isArray(reasoning)) return "medium";
    const effort = (reasoning as JsonObject).effort;
    return effort === "low" || effort === "high" ? effort : "medium";
}

function wantsJsonSchema(body: JsonObject): boolean {
    const text = body.text;
    if (!text || typeof text !== "object" || Array.isArray(text)) return false;
    const format = (text as JsonObject).format;
    if (!format || typeof format !== "object" || Array.isArray(format)) return false;
    return (format as JsonObject).type === "json_schema";
}

function echoedTools(body: JsonObject): unknown[] {
    if (!Array.isArray(body.tools)) return [];
    const webSearch = body.tools.find(
        (tool) =>
            !!tool &&
            typeof tool === "object" &&
            !Array.isArray(tool) &&
            (tool as JsonObject).type === "web_search",
    );
    return webSearch === undefined ? [] : [webSearch];
}

function responseObject(input: {
    id: string;
    createdAt: number;
    status: "in_progress" | "completed" | "failed";
    effort: Effort;
    instructions: string | null;
    tools: unknown[];
    output: ResponseItem[];
    error: JsonObject | null;
}): JsonObject {
    return {
        id: input.id,
        object: "response",
        created_at: input.createdAt,
        status: input.status,
        model: "parallel",
        output: input.output,
        usage: null,
        effort_used: input.effort,
        error: input.error,
        incomplete_details: null,
        instructions: input.instructions,
        metadata: {},
        tools: input.tools,
        reasoning: null,
        text: null,
        previous_response_id: null,
    };
}

function webSearchItem(
    id: string,
    status: "in_progress" | "completed",
    action: WebAction,
): WebSearchItem {
    return { id, type: "web_search_call", status, action };
}

function messageItem(
    id: string,
    status: "in_progress" | "completed",
    text: string,
    annotations: UrlCitationAnnotation[],
): MessageItem {
    return {
        id,
        type: "message",
        status,
        role: "assistant",
        content: status === "completed" ? [{ type: "output_text", text, annotations }] : [],
    };
}

type StreamOptions = {
    responseId: string;
    messageId: string;
    createdAt: number;
    effort: Effort;
    instructions: string | null;
    tools: unknown[];
    scenario: ResponseScenario;
    answer: string;
    annotations: UrlCitationAnnotation[];
    actions: WebAction[];
    deltas: string[];
    webItemIds: string[];
    completedResponse: JsonObject;
};

/**
 * Parallel's SSE can use a different event name per event, which the shared
 * `sseResponse` (one fixed name) cannot express. Each data line still carries
 * `type` and a monotonically increasing `sequence_number`.
 */
function streamResponses(req: Request, options: StreamOptions): Response {
    const encoder = new TextEncoder();
    let cancelled = false;

    const initialResponse = responseObject({
        id: options.responseId,
        createdAt: options.createdAt,
        status: "in_progress",
        effort: options.effort,
        instructions: options.instructions,
        tools: options.tools,
        output: [],
        error: null,
    });
    const completedMessage = messageItem(
        options.messageId,
        "completed",
        options.answer,
        options.annotations,
    );
    const completedPart: OutputTextContent = {
        type: "output_text",
        text: options.answer,
        annotations: options.annotations,
    };
    const failedResponse = responseObject({
        id: options.responseId,
        createdAt: options.createdAt,
        status: "failed",
        effort: options.effort,
        instructions: options.instructions,
        tools: options.tools,
        output: [],
        error: { code: "server_error", message: "The research run failed. Please retry." },
    });

    const stream = new ReadableStream<Uint8Array>({
        async start(controller) {
            let sequence = 0;
            const isClosed = () => cancelled || req.signal.aborted;
            const send = async (type: string, payload: JsonObject = {}) => {
                if (isClosed()) return;
                const data = { type, sequence_number: sequence, ...payload };
                sequence += 1;
                try {
                    controller.enqueue(encoder.encode(`event: ${type}\ndata: ${JSON.stringify(data)}\n\n`));
                } catch {
                    cancelled = true;
                }
            };

            let gapStep = 0;
            const pause = async (milliseconds: number) => {
                if (isClosed()) return;
                await Bun.sleep(milliseconds);
            };
            const pauseBetweenEvents = async () => {
                const milliseconds = options.scenario === "fixture:slow" ? 300 : 25 + (gapStep % 16);
                gapStep += 1;
                await pause(milliseconds);
            };

            try {
                await send("response.created", { response: initialResponse });
                await send("response.in_progress", { response: initialResponse });
                await pause(
                    options.scenario === "fixture:slow"
                        ? 300
                        : EFFORT_INITIAL_GAP_MS[options.effort],
                );
                if (isClosed()) return;

                for (let index = 0; index < options.actions.length; index += 1) {
                    const itemId = options.webItemIds[index];
                    const action = options.actions[index];
                    await send("response.output_item.added", {
                        output_index: index,
                        item: webSearchItem(itemId, "in_progress", action),
                    });
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                    await send("response.web_search_call.in_progress", {
                        item_id: itemId,
                        output_index: index,
                    });
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                    await send("response.web_search_call.searching", {
                        item_id: itemId,
                        output_index: index,
                    });
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                }

                const messageOutputIndex = options.actions.length;
                await send("response.output_item.added", {
                    output_index: messageOutputIndex,
                    item: messageItem(options.messageId, "in_progress", "", []),
                });
                await pauseBetweenEvents();
                if (isClosed()) return;
                await send("response.content_part.added", {
                    item_id: options.messageId,
                    output_index: messageOutputIndex,
                    content_index: 0,
                    part: { type: "output_text", text: "", annotations: [] },
                });
                await pauseBetweenEvents();
                if (isClosed()) return;

                let emittedDeltas = 0;
                for (const delta of options.deltas) {
                    await send("response.output_text.delta", {
                        item_id: options.messageId,
                        output_index: messageOutputIndex,
                        content_index: 0,
                        delta,
                    });
                    emittedDeltas += 1;
                    if (options.scenario === "fixture:error" && emittedDeltas === 3) {
                        await send("response.failed", { response: failedResponse });
                        return;
                    }
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                }
                if (options.scenario === "fixture:error") {
                    await send("response.failed", { response: failedResponse });
                    return;
                }

                for (let index = 0; index < options.actions.length; index += 1) {
                    const itemId = options.webItemIds[index];
                    const action = options.actions[index];
                    await send("response.web_search_call.completed", {
                        item_id: itemId,
                        output_index: index,
                    });
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                    await send("response.output_item.done", {
                        output_index: index,
                        item: webSearchItem(itemId, "completed", action),
                    });
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                }

                for (
                    let annotationIndex = 0;
                    annotationIndex < options.annotations.length;
                    annotationIndex += 1
                ) {
                    await send("response.output_text.annotation.added", {
                        item_id: options.messageId,
                        output_index: messageOutputIndex,
                        content_index: 0,
                        annotation_index: annotationIndex,
                        annotation: options.annotations[annotationIndex],
                    });
                    await pauseBetweenEvents();
                    if (isClosed()) return;
                }

                await send("response.output_text.done", {
                    item_id: options.messageId,
                    output_index: messageOutputIndex,
                    content_index: 0,
                    text: options.answer,
                });
                await pauseBetweenEvents();
                if (isClosed()) return;
                await send("response.content_part.done", {
                    item_id: options.messageId,
                    output_index: messageOutputIndex,
                    content_index: 0,
                    part: completedPart,
                });
                await pauseBetweenEvents();
                if (isClosed()) return;
                await send("response.output_item.done", {
                    output_index: messageOutputIndex,
                    item: completedMessage,
                });
                await pauseBetweenEvents();
                if (isClosed()) return;
                await send("response.completed", { response: options.completedResponse });
            } catch (error) {
                if (!isClosed()) console.error("[fixture] parallel stream failed:", error);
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
        },
    });
}

async function handleResponses(
    req: Request,
    pathname: string,
    body: JsonObject,
): Promise<Response> {
    const model = body.model;
    if (typeof model !== "string" || model.toLowerCase() !== "parallel") {
        logRequest("POST", pathname, "responses:bad-model");
        return openAiError("The Responses API only supports model 'parallel'.");
    }

    const question = questionFrom(body);
    if (!question) {
        logRequest("POST", pathname, "responses:empty-input");
        return openAiError("input must not be empty.");
    }

    const scenario = responseScenario(question);
    if (scenario === "fixture:429") {
        logRequest("POST", pathname, "responses:429");
        return jsonResponse(
            {
                error: {
                    message: "Rate limit exceeded. Please retry after a short wait.",
                    type: "rate_limit_error",
                    param: null,
                    code: "rate_limit_exceeded",
                },
            },
            429,
        );
    }
    if (scenario === "fixture:402") {
        logRequest("POST", pathname, "responses:402");
        return jsonResponse(
            {
                error: {
                    message: "Insufficient credit to process this request.",
                    type: "insufficient_credits",
                    param: null,
                    code: "insufficient_credits",
                },
            },
            402,
        );
    }

    const effort = effortFrom(body);
    const instructions = typeof body.instructions === "string" ? body.instructions : null;
    const tools = echoedTools(body);
    const createdAt = Math.floor(Date.now() / 1000);
    const responseId = `resp_fx_${randomToken(12)}`;
    const messageId = `msg_${responseId}`;

    if (wantsJsonSchema(body)) {
        const text = JSON.stringify({ questions: FOLLOW_UP_QUESTIONS });
        const response = responseObject({
            id: responseId,
            createdAt,
            status: "completed",
            effort,
            instructions,
            tools,
            output: [messageItem(messageId, "completed", text, [])],
            error: null,
        });
        logRequest("POST", pathname, `responses:questions:${effort}`);
        return jsonResponse(response);
    }

    const short = scenario === "fixture:short";
    const answer = short ? SHORT_ANSWER : FULL_ANSWER;
    const annotations = short ? SHORT_ANNOTATIONS : FULL_ANNOTATIONS;
    const actions = short ? SHORT_ACTIONS : FULL_ACTIONS;
    const deltas = short ? SHORT_DELTAS : FULL_DELTAS;
    const webItemIds = actions.map((_, index) => `ws_${responseId}_${index}`);
    const completedActions = actions.map((action, index) =>
        webSearchItem(webItemIds[index], "completed", action),
    );
    const completedMessage = messageItem(messageId, "completed", answer, annotations);
    const completedResponse = responseObject({
        id: responseId,
        createdAt,
        status: "completed",
        effort,
        instructions,
        tools,
        output: [...completedActions, completedMessage],
        error: null,
    });

    if (body.stream !== true) {
        logRequest("POST", pathname, `responses:json:${scenario}:${effort}`);
        return jsonResponse(completedResponse);
    }

    logRequest("POST", pathname, `responses:stream:${scenario}:${effort}`);
    return streamResponses(req, {
        responseId,
        messageId,
        createdAt,
        effort,
        instructions,
        tools,
        scenario,
        answer,
        annotations,
        actions,
        deltas,
        webItemIds,
        completedResponse,
    });
}

// ---------------------------------------------------------------------------
// Search fixtures
// ---------------------------------------------------------------------------

type SearchProfile = {
    key: string;
    keywords: string[];
    domains: string[];
    blurb: string;
    headlines: string[];
};

const SEARCH_PROFILES: SearchProfile[] = [
    {
        key: "tech",
        keywords: [
            "ai", "artificial", "intelligence", "model", "chip", "semiconductor",
            "gpu", "robot", "software", "cloud", "cyber", "startup", "openai",
            "google", "apple", "nvidia", "tech", "technology", "science",
        ],
        domains: ["techcrunch.com", "theverge.com", "arstechnica.com", "wired.com", "spectrum.ieee.org", "reuters.com"],
        blurb: "The report adds detail on pricing, timelines, and the companies involved. Analysts expect the next product cycle to arrive sooner than buyers were told.",
        headlines: [
            "OpenAI's new reasoning model cuts inference costs by half",
            "Nvidia's next rack-scale system pushes power limits to 180 kW",
            "TSMC raises 2027 advanced packaging capacity as AI demand climbs",
            "EU approves streamlined rules for open-weight model releases",
            "Google ships on-device translation for 40 more languages",
            "Cybersecurity firms warn of a fast-moving supply-chain attack",
            "Apple's private cloud compute expands to third-party apps",
            "Humanoid robot startup books its first thousand-unit order",
            "Cloud providers turn to liquid cooling as racks hit 120 kW",
            "Kubernetes project retires an aging API after a decade",
            "Regulators open a probe into automated hiring tools",
            "A small lab claims a 7B model matches frontier coding benchmarks",
            "Chip equipment orders rebound after a two-year slump",
            "Microsoft folds Copilot into every Office tier",
            "Researchers find a cheap fix for speculative decoding overhead",
            "Developer survey: Rust adoption keeps climbing, JavaScript stays on top",
            "Browser makers agree on a new sandboxing standard",
            "Startup raises $300M to build AI data centers in old mines",
            "Quantum error correction passes a key threshold",
            "Consumer groups push back on always-on AI assistants",
        ],
    },
    {
        key: "energy",
        keywords: [
            "energy", "climate", "battery", "batteries", "storage", "solar", "wind",
            "reactor", "nuclear", "grid", "emission", "oil", "gas", "renewable",
            "hydrogen", "carbon",
        ],
        domains: ["reuters.com", "bloomberg.com", "eia.gov", "theguardian.com", "insideclimatenews.org", "ft.com"],
        blurb: "Developers and utilities describe what the numbers mean for projects already under construction. Analysts expect the trend to continue into next year as costs fall.",
        headlines: [
            "Grid-scale battery installations hit a record third quarter",
            "Europe's offshore wind buildout slows as costs climb",
            "The first commercial small modular reactor clears final review",
            "Solar plus storage undercuts gas peakers in four new markets",
            "Heat pump sales pass gas furnaces in the Nordics",
            "Wildfire smoke pushes air quality alerts across the Midwest",
            "A carbon capture project in Texas begins storing CO2",
            "Utilities rethink transmission after a year of extreme weather",
            "Hydrogen producers cut costs with new electrolyzer designs",
            "Coal retirements accelerate in Southeast Asia",
            "The IEA raises its 2027 renewables forecast again",
            "Lithium prices stabilize after a two-year slide",
            "Cities test curbside charging for residents without driveways",
            "A geothermal startup drills deeper with off-the-shelf bits",
            "Insurers retreat from coastal markets as risk models update",
            "Data centers' power demand reshapes utility planning",
            "New study maps the cheapest path to a clean grid",
            "Nuclear fuel suppliers expand enrichment capacity",
            "Farmers adopt agrivoltaics at a record pace",
            "Shipping's first green methanol corridor opens in the Atlantic",
        ],
    },
    {
        key: "markets",
        keywords: [
            "market", "stock", "bank", "inflation", "economy", "fed", "rate", "business",
            "earnings", "ipo", "finance", "trade", "dollar", "investor", "bond",
        ],
        domains: ["wsj.com", "ft.com", "reuters.com", "bloomberg.com", "cnbc.com", "economist.com"],
        blurb: "Traders and economists weigh how the data changes the outlook for the next quarter. Volatility is likely to stay elevated until the next policy meeting.",
        headlines: [
            "Stocks slip as investors weigh a slower rate-cut path",
            "The Fed holds steady and flags one more move this year",
            "Inflation cools to 2.4% as shelter costs finally ease",
            "Banks brace for tighter capital rules next quarter",
            "A payments startup files for the year's largest fintech IPO",
            "Treasury yields swing after a soft jobs report",
            "Retail earnings show a consumer split by income",
            "Oil traders unwind bullish bets after OPEC signals output rise",
            "Chip stocks lead a broad rally in Asia",
            "Private credit funds face their first real stress test",
            "The dollar eases as central banks diversify reserves",
            "Housing starts fall for a fourth straight month",
            "Insurers post strong profits despite rising catastrophe claims",
            "A logistics giant cuts guidance on weak freight volumes",
            "Small businesses report the first hiring increase since spring",
            "The ECB hints at a pause after two consecutive cuts",
            "Corporate bond issuance hits a record for the year",
            "China's exports beat forecasts on electronics demand",
            "VC funding shifts back toward enterprise software",
            "Gold touches a new high as real yields drift lower",
        ],
    },
    {
        key: "sports",
        keywords: [
            "sport", "football", "soccer", "nba", "nfl", "mlb", "tennis",
            "olympic", "league", "match", "cup", "playoff", "coach", "athlete",
        ],
        domains: ["espn.com", "bbc.com", "theathletic.com", "reuters.com", "sports.yahoo.com", "nytimes.com"],
        blurb: "Coaches and players reacted after the final whistle, with the result already reshaping the table. The next fixture now carries more weight than it did a week ago.",
        headlines: [
            "Late goal sends the derby into extra time",
            "The Lakers retool around a smaller, faster lineup",
            "A rookie quarterback changes the playoff picture",
            "Tennis's next generation splits the season's biggest titles",
            "The World Cup qualifying draw sets up a brutal group",
            "Marathon record falls again in ideal conditions",
            "The Premier League adopts semi-automated offside technology",
            "Baseball's pitch clock cuts another ten minutes off games",
            "An injury crisis forces a coach to rethink the front line",
            "The Olympics add two sports for 2030",
            "A veteran goalkeeper announces retirement after 19 seasons",
            "College realignment reshuffles a third conference",
            "The NBA's new load-management rules draw mixed reviews",
            "A cycling team bets on altitude camps and data",
            "Ticket prices for the finals hit a five-year high",
            "The women's league signs its largest broadcast deal",
            "A last-second three-pointer caps a 20-point comeback",
            "Officials test a new concussion protocol in preseason",
            "The Open moves its dates to dodge the rainy season",
            "A 17-year-old sprinter breaks the national record",
        ],
    },
    {
        key: "culture",
        keywords: [
            "film", "movie", "music", "art", "book", "novel", "culture", "festival",
            "theater", "theatre", "game", "gaming", "museum", "fashion", "celebrity",
            "album", "concert", "tv", "television", "podcast", "award",
        ],
        domains: ["nytimes.com", "theguardian.com", "variety.com", "rollingstone.com", "artnews.com", "bbc.com"],
        blurb: "Critics and audiences disagree about what the work says about the year. The debate has already pushed ticket demand higher in several cities.",
        headlines: [
            "A quiet indie film becomes the year's surprise box-office hit",
            "The Venice Biennale announces its 2027 theme",
            "Streaming services bet on original audio dramas",
            "A lost jazz recording resurfaces after forty years",
            "Museums rethink ticketing as attendance rebounds",
            "The Booker Prize shortlist leans toward debut novels",
            "Video game studios unionize in three more countries",
            "A Broadway revival breaks its theater's weekly record",
            "Festival organizers add accessibility stages",
            "A viral cookbook sends a small press back to print",
            "Archivists digitize a century of local newspaper photography",
            "The fashion calendar shifts to fewer, larger shows",
            "A public art project turns vacant storefronts into galleries",
            "Podcast networks experiment with paid subscriptions",
            "A composer blends field recordings with a full orchestra",
            "The video game adaptation wins its first major award",
            "Independent bookstores report a third year of growth",
            "A dance company tours with a carbon-neutral set",
            "Restorers uncover a fresco hidden under plaster",
            "The late-night talk show returns with a smaller band",
        ],
    },
    {
        key: "general",
        keywords: [],
        domains: ["nytimes.com", "washingtonpost.com", "usatoday.com", "npr.org", "bbc.com", "apnews.com"],
        blurb: "Local officials said more details would be released after the next public meeting. Residents have until the end of the month to comment on the plan.",
        headlines: [
            "City council approves a late-night transit pilot",
            "A storm system pushes across the Great Lakes",
            "Schools test a four-day week amid staffing shortages",
            "The housing market cools in the largest metro areas",
            "A museum returns a disputed artifact after decades",
            "Restaurants add surge pricing to dinner service",
            "A bridge closure reroutes commuters for months",
            "Wildfires force evacuations in three counties",
            "The state budget passes after a marathon session",
            "Airlines add routes ahead of the holiday season",
            "A historic theater reopens after a five-year restoration",
            "Farmers warn of a smaller harvest after a dry summer",
            "The city's bike-share network doubles in size",
            "A court blocks a zoning change near the waterfront",
            "Libraries expand evening hours with new funding",
            "A water main break floods a downtown district",
            "The census shows a shift toward smaller households",
            "Officials unveil a plan to cut wait times at the DMV",
            "A community land trust builds its first homes",
            "The ferry service adds a weekend run to the islands",
        ],
    },
];

function pickSearchProfile(text: string): SearchProfile {
    const tokens = new Set(text.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean));
    // Light plural handling: "emissions" -> "emission", "movies" -> "movie".
    for (const token of [...tokens]) {
        if (token.length > 4 && token.endsWith("s")) tokens.add(token.slice(0, -1));
    }
    for (const profile of SEARCH_PROFILES) {
        if (profile.keywords.some((keyword) => tokens.has(keyword))) return profile;
    }
    return SEARCH_PROFILES[SEARCH_PROFILES.length - 1];
}

function hashText(value: string): number {
    let hash = 0x811c9dc5;
    for (let index = 0; index < value.length; index += 1) {
        hash ^= value.charCodeAt(index);
        hash = Math.imul(hash, 0x01000193);
    }
    return hash >>> 0;
}

/** Deterministic relevance order: the same request always returns the same order. */
function seededShuffle<T>(items: readonly T[], seedText: string): T[] {
    let seed = hashText(seedText) || 1;
    const next = () => {
        seed = (seed + 0x6d2b79f5) | 0;
        let value = seed;
        value = Math.imul(value ^ (value >>> 15), value | 1);
        value ^= value + Math.imul(value ^ (value >>> 7), value | 61);
        return ((value ^ (value >>> 14)) >>> 0) / 4294967296;
    };
    const result = [...items];
    for (let index = result.length - 1; index > 0; index -= 1) {
        const swap = Math.floor(next() * (index + 1));
        const temporary = result[index];
        result[index] = result[swap];
        result[swap] = temporary;
    }
    return result;
}

function searchError(status: number, message: string, detail: unknown = null): Response {
    return jsonResponse(
        {
            type: "error",
            error: {
                ref_id: `ref_${randomToken(9)}`,
                message,
                detail,
            },
        },
        status,
    );
}

function maxResultsFrom(body: JsonObject): number {
    const advanced = body.advanced_settings;
    if (!advanced || typeof advanced !== "object" || Array.isArray(advanced)) return 10;
    const value = (advanced as JsonObject).max_results;
    if (typeof value !== "number" || !Number.isFinite(value) || value <= 0) return 10;
    return Math.min(Math.floor(value), 40);
}

const TOP_LEVEL_SEARCH_FIELDS = ["max_results", "source_policy", "fetch_policy"] as const;

async function handleSearch(req: Request, pathname: string): Promise<Response> {
    const parsed = await readJsonObject(req);
    if (!parsed.ok) {
        logRequest("POST", pathname, "search:bad-request");
        return searchError(422, "Request validation error", {
            body: "A JSON object body is required",
        });
    }
    const body = parsed.value;

    for (const field of TOP_LEVEL_SEARCH_FIELDS) {
        if (Object.prototype.hasOwnProperty.call(body, field)) {
            logRequest("POST", pathname, "search:bad-request");
            return searchError(422, "Request validation error", {
                parameter: field,
                message: `${field} must be inside advanced_settings`,
            });
        }
    }

    const queries = body.search_queries;
    if (
        !Array.isArray(queries) ||
        queries.length === 0 ||
        !queries.every((query) => typeof query === "string" && query.trim().length > 0)
    ) {
        logRequest("POST", pathname, "search:bad-request");
        return searchError(422, "Request validation error", {
            parameter: "search_queries",
            message: "search_queries must be a non-empty array of strings",
        });
    }
    const searchQueries = queries as string[];
    const objective = typeof body.objective === "string" ? body.objective : "";

    if (objective.includes("fixture:429")) {
        logRequest("POST", pathname, "search:429");
        return searchError(429, "Rate limit exceeded. Please retry after a short wait.");
    }
    if (objective.includes("fixture:402")) {
        logRequest("POST", pathname, "search:402");
        return searchError(402, "Insufficient credit to process this request.");
    }

    const profile = pickSearchProfile(`${objective} ${searchQueries.join(" ")}`);
    const maxResults = maxResultsFrom(body);
    const seedText = `${profile.key}|${objective}|${searchQueries.join("|")}`;
    const ordered = seededShuffle(profile.headlines, seedText).slice(
        0,
        Math.min(maxResults, profile.headlines.length),
    );
    const now = Date.now();

    const results = ordered.map((title, index) => {
        const domain = profile.domains[(index + profile.key.length) % profile.domains.length];
        const slugValue = title
            .toLowerCase()
            .replace(/[^a-z0-9]+/g, "-")
            .replace(/^-+|-+$/g, "")
            .slice(0, 64);
        // Two results omit the date; the rest spread over the last three days.
        const publishDate =
            index === 3 || index === 8
                ? null
                : new Date(now - ((index * 19 + 7) % 70) * 60 * 60 * 1000)
                      .toISOString()
                      .slice(0, 10);
        return {
            url: `https://${domain}/news/2026/11/${slugValue}`,
            title,
            publish_date: publishDate,
            excerpts: [
                `Section Title: ${title}\nContent:\n${title}. ${profile.blurb}\n\n... (content truncated)`,
            ],
        };
    });

    logRequest("POST", pathname, `search:${profile.key}:${results.length}`);
    return jsonResponse({
        search_id: `search_${randomHex(16)}`,
        results,
        warnings: null,
        usage: [{ name: "sku_search", count: 1 }],
        session_id: `session_${randomHex(16)}`,
    });
}

// ---------------------------------------------------------------------------
// Route group: /parallel-api (https://api.parallel.ai)
// ---------------------------------------------------------------------------

async function handleApi({ req, url }: RouteContext): Promise<Response> {
    const method = req.method.toUpperCase();
    const pathname = url.pathname;
    const path = pathname.slice(API_PREFIX.length) || "/";

    // Parallel rejects the key before looking at the route.
    const key = apiKeyFrom(req);
    if (!key) {
        logRequest(method, pathname, "parallel:key-missing");
        return jsonResponse({ code: 16, message: "No API key provided (C.0)" }, 401);
    }
    if (!isAcceptedKey(key)) {
        logRequest(method, pathname, "parallel:key-invalid");
        return jsonResponse({ code: 16, message: "Invalid API key (C.1)" }, 401);
    }

    if (method === "GET" && path === "/v1/monitors/stats") {
        logRequest(method, pathname, "monitors:stats");
        return jsonResponse({ total: 0, active: 0, cancelled: 0 });
    }

    if (method === "POST" && path === "/v1/responses") {
        const parsed = await readJsonObject(req);
        if (!parsed.ok) {
            logRequest(method, pathname, "responses:bad-request");
            return openAiError("Request validation error.");
        }
        return handleResponses(req, pathname, parsed.value);
    }

    if (method === "POST" && path === "/v1/search") {
        return handleSearch(req, pathname);
    }

    logRequest(method, pathname, "not-found");
    return searchError(404, "Not Found");
}

// ---------------------------------------------------------------------------
// Route group: /parallel-auth (https://platform.parallel.ai)
// ---------------------------------------------------------------------------

type DeviceStatus = "pending" | "approved" | "denied";

type ParallelDevice = {
    clientId: string;
    userCode: string;
    createdAt: number;
    status: DeviceStatus;
};

type ParallelState = {
    /** device_code -> record; the token endpoint exchanges this key. */
    devices: Map<string, ParallelDevice>;
    /** user_code -> device_code; the approval page receives the user code. */
    deviceCodesByUserCode: Map<string, string>;
};

function noticePage(title: string, message: string): string {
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

function devicePage(userCode: string, approveUrl: string, denyUrl: string): string {
    return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Parallel (fixture)</title>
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
  p { margin: 0 0 16px; color: #a9adb3; line-height: 1.5; font-size: 15px; }
  code {
    display: block; margin: 0 0 20px; padding: 16px; border-radius: 12px;
    background: #22252a; color: #f5f6f7; text-align: center;
    font-size: 28px; font-weight: 600; letter-spacing: .12em;
  }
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
  <h1>Parallel (fixture)</h1>
  <p>Authorize this app to receive a Parallel API key for the key:read scope.</p>
  <code>${escapeHtml(userCode)}</code>
  <p>Confirm this is the code shown in the app, then approve or deny the request.</p>
  <a class="button primary" href="${escapeHtml(approveUrl)}">Approve</a>
  <a class="button secondary" href="${escapeHtml(denyUrl)}">Deny</a>
  <small>Fixture server for the searchapk fixture build. The device code expires in 10 minutes.</small>
</main>
</body>
</html>`;
}

export function createParallelRoutes(publicBase: string): RouteGroup[] {
    const base = publicBase.replace(/\/+$/, "");
    const authBase = `${base}${AUTH_PREFIX}`;
    const fixtureState: ParallelState = {
        devices: new Map(),
        deviceCodesByUserCode: new Map(),
    };

    const endpoint = (path: string) => `${authBase}${path}`;

    function metadata(): Response {
        return jsonResponse(
            {
                issuer: authBase,
                token_endpoint: endpoint("/getKeys/token"),
                registration_endpoint: endpoint("/getKeys/register"),
                device_authorization_endpoint: endpoint("/getKeys/device/code"),
                token_endpoint_auth_methods_supported: ["none", "private_key_jwt"],
                token_endpoint_auth_signing_alg_values_supported: ["RS256", "PS256", "ES256"],
                grant_types_supported: [DEVICE_CODE_GRANT],
                scopes_supported: ["key:read"],
                client_id_metadata_document_supported: true,
            },
            200,
            jsonHeaders(),
        );
    }

    async function register(req: Request, pathname: string): Promise<Response> {
        const parsed = await readJsonObject(req);
        if (!parsed.ok) {
            logRequest("POST", pathname, "parallel-auth:register:bad-body");
            return oauthError("invalid_client_metadata", "A JSON object body is required");
        }
        const input = parsed.value;
        const requestedName =
            typeof input.client_name === "string" ? input.client_name.trim() : "";
        const clientName = requestedName || "client";
        const redirectUris = Array.isArray(input.redirect_uris)
            ? input.redirect_uris.filter((uri): uri is string => typeof uri === "string")
            : [];

        const clientId = `fxpar-${slug(clientName)}-${randomHex(4)}`;
        logRequest("POST", pathname, `parallel-auth:register:${clientId}`);
        return jsonResponse(
            {
                client_id: clientId,
                ...(redirectUris.length > 0 ? { redirect_uris: redirectUris } : {}),
                token_endpoint_auth_method: "none",
                grant_types: [DEVICE_CODE_GRANT],
            },
            201,
            jsonHeaders(),
        );
    }

    /** The pending code the approval page may act on; decided or stale codes are not found. */
    function pendingDevice(userCode: string | null): ParallelDevice | null {
        const deviceCode = userCode ? fixtureState.deviceCodesByUserCode.get(userCode) : undefined;
        const device = deviceCode ? fixtureState.devices.get(deviceCode) : undefined;
        if (!device || device.status !== "pending") return null;
        if (Date.now() - device.createdAt > DEVICE_CODE_TTL_MS) return null;
        return device;
    }

    async function requestDeviceCode(req: Request, pathname: string): Promise<Response> {
        const contentType = (req.headers.get("content-type") ?? "").toLowerCase();
        if (contentType.split(";")[0].trim() !== "application/x-www-form-urlencoded") {
            logRequest("POST", pathname, "device:code:bad-content-type");
            return oauthError(
                "invalid_request",
                "Content-Type must be application/x-www-form-urlencoded",
            );
        }
        const form = new URLSearchParams(await req.text());
        const clientId = form.get("client_id") ?? "";
        if (!clientId) {
            logRequest("POST", pathname, "device:code:missing-client");
            return oauthError("invalid_request", "client_id is required");
        }

        let deviceCode = "";
        do {
            deviceCode = randomHex(24);
        } while (fixtureState.devices.has(deviceCode));
        let userCode = "";
        do {
            userCode = randomUserCode();
        } while (fixtureState.deviceCodesByUserCode.has(userCode));

        fixtureState.devices.set(deviceCode, {
            clientId,
            userCode,
            createdAt: Date.now(),
            status: "pending",
        });
        fixtureState.deviceCodesByUserCode.set(userCode, deviceCode);

        logRequest("POST", pathname, "device:code");
        const verificationUri = endpoint("/getKeys/device");
        return jsonResponse(
            {
                device_code: deviceCode,
                user_code: userCode,
                verification_uri: verificationUri,
                verification_uri_complete: `${verificationUri}?user_code=${encodeURIComponent(userCode)}`,
                expires_in: DEVICE_CODE_TTL_SECONDS,
                interval: 2,
            },
            200,
            jsonHeaders(),
        );
    }

    function showDevicePage(url: URL): Response {
        const device = pendingDevice(url.searchParams.get("user_code"));
        if (!device) {
            logRequest("GET", url.pathname, "device:page:invalid");
            return htmlResponse(
                400,
                noticePage(
                    "Invalid device code",
                    "The code is unknown, expired or already used. Start sign-in again from the app.",
                ),
            );
        }
        const query = `?user_code=${encodeURIComponent(device.userCode)}`;
        logRequest("GET", url.pathname, "device:page");
        return htmlResponse(
            200,
            devicePage(
                device.userCode,
                `${endpoint("/getKeys/device/approve")}${query}`,
                `${endpoint("/getKeys/device/deny")}${query}`,
            ),
        );
    }

    function decideDevice(url: URL, decision: Exclude<DeviceStatus, "pending">): Response {
        const action = decision === "approved" ? "approve" : "deny";
        const device = pendingDevice(url.searchParams.get("user_code"));
        if (!device) {
            logRequest("GET", url.pathname, `device:${action}:invalid`);
            return htmlResponse(
                400,
                noticePage(
                    "Invalid device code",
                    "The code is unknown, expired or already used. Start sign-in again from the app.",
                ),
            );
        }
        device.status = decision;
        logRequest("GET", url.pathname, `device:${action}`);
        const title = decision === "approved" ? "Approved" : "Denied";
        return htmlResponse(200, noticePage(title, `${title}. Return to the app.`));
    }

    async function token(req: Request, pathname: string): Promise<Response> {
        const form = new URLSearchParams(await req.text());
        const grantType = form.get("grant_type");
        if (grantType !== DEVICE_CODE_GRANT) {
            logRequest("POST", pathname, "token:unsupported-grant");
            return oauthError(
                "unsupported_grant_type",
                `Unsupported grant_type: ${grantType ?? "(missing)"}`,
            );
        }

        const clientId = form.get("client_id") ?? "";
        const deviceCode = form.get("device_code") ?? "";
        const device = fixtureState.devices.get(deviceCode);
        if (!device) {
            logRequest("POST", pathname, "token:unknown");
            return oauthError("invalid_grant", "Device code not found");
        }
        if (device.clientId !== clientId) {
            logRequest("POST", pathname, "token:client-mismatch");
            return oauthError("invalid_request", "client_id mismatch");
        }
        if (Date.now() - device.createdAt > DEVICE_CODE_TTL_MS) {
            logRequest("POST", pathname, "token:expired");
            return oauthError("expired_token", "The device code has expired");
        }
        if (device.status === "denied") {
            logRequest("POST", pathname, "token:denied");
            return oauthError("access_denied", "The user denied the request");
        }
        if (device.status === "pending") {
            logRequest("POST", pathname, "token:pending");
            return oauthError(
                "authorization_pending",
                "The user has not yet completed authorization",
            );
        }

        // An approved code is single-use: the key is minted exactly once.
        fixtureState.devices.delete(deviceCode);
        fixtureState.deviceCodesByUserCode.delete(device.userCode);
        logRequest("POST", pathname, "token:issued");
        return jsonResponse(
            {
                access_token: issueParallelKey(),
                token_type: "bearer",
                scope: "key:read",
            },
            200,
            jsonHeaders(),
        );
    }

    async function handleAuth({ req, url }: RouteContext): Promise<Response> {
        const method = req.method.toUpperCase();
        const path = url.pathname.slice(AUTH_PREFIX.length) || "/";

        if (method === "GET" && path === "/.well-known/oauth-authorization-server") {
            logRequest(method, url.pathname, "parallel-auth:metadata");
            return metadata();
        }
        if (method === "POST" && path === "/getKeys/register") {
            return register(req, url.pathname);
        }
        if (method === "POST" && path === "/getKeys/device/code") {
            return requestDeviceCode(req, url.pathname);
        }
        if (method === "GET" && path === "/getKeys/device") {
            return showDevicePage(url);
        }
        if (method === "GET" && path === "/getKeys/device/approve") {
            return decideDevice(url, "approved");
        }
        if (method === "GET" && path === "/getKeys/device/deny") {
            return decideDevice(url, "denied");
        }
        if (method === "POST" && path === "/getKeys/token") {
            return token(req, url.pathname);
        }

        logRequest(method, url.pathname, "parallel-auth:not-found");
        return jsonResponse(
            { error: "not_found", error_description: "No fixture route" },
            404,
            jsonHeaders(),
        );
    }

    return [
        { prefix: API_PREFIX, handle: handleApi },
        { prefix: AUTH_PREFIX, handle: handleAuth },
    ];
}
