/**
 * Fixture Brave Search API behind `/brave-api` (the fixture build rewrites
 * `https://api.search.brave.com` here). No dependencies.
 *
 * The subscription token is checked before routing on every path: missing or
 * unknown tokens get Brave's live 422 bodies, and a valid key with an unknown
 * path or method gets the live 404. `fixture-key` has the Answers plan;
 * `fixture-key-search` has the Search plan and is refused on chat.
 */

import {
    API_KEY,
    REQUEST_ID,
    jsonResponse,
    logRequest,
    readJsonObject,
    type JsonObject,
    type RouteContext,
    type RouteGroup,
} from "./shared.ts";

const PREFIX = "/brave-api";
const SEARCH_PLAN_KEY = "fixture-key-search";

const RATE_LIMIT_HEADERS: Record<string, string> = {
    "x-ratelimit-limit": "2, 0",
    "x-ratelimit-policy": "2;w=1, 0;w=2592000",
    "x-ratelimit-remaining": "1, 0",
    "x-ratelimit-reset": "1, 1419704",
};

// ---------------------------------------------------------------------------
// Errors
// ---------------------------------------------------------------------------

function braveErrorBody(status: number, code: string, detail: string, meta: JsonObject): JsonObject {
    return {
        type: "ErrorResponse",
        error: {
            id: crypto.randomUUID(),
            status,
            code,
            detail,
            meta,
        },
    };
}

function braveError(
    status: number,
    code: string,
    detail: string,
    meta: JsonObject = {},
    headers: Record<string, string> = {},
): Response {
    return jsonResponse(braveErrorBody(status, code, detail, meta), status, headers);
}

/** Live body for a missing `X-Subscription-Token`; Brave omits the error id. */
function missingTokenResponse(): Response {
    return jsonResponse(
        {
            error: {
                code: "VALIDATION",
                detail: "Unable to validate request parameter(s)",
                meta: {
                    errors: [
                        {
                            input: null,
                            loc: ["header", "x-subscription-token"],
                            msg: "Field required",
                            type: "missing",
                        },
                    ],
                },
                status: 422,
            },
            type: "ErrorResponse",
        },
        422,
    );
}

/** Live body for an unknown token; key order matches the wire capture exactly. */
function invalidTokenResponse(): Response {
    return jsonResponse(
        {
            error: {
                code: "SUBSCRIPTION_TOKEN_INVALID",
                detail: "The provided subscription token is invalid.",
                meta: { component: "authentication" },
                status: 422,
            },
            type: "ErrorResponse",
        },
        422,
    );
}

function validationResponse(
    errors: JsonObject[],
    detail = "Unable to validate request parameter(s)",
): Response {
    return braveError(422, "VALIDATION", detail, { errors });
}

function optionConflict(detail: string, option: string): Response {
    return validationResponse(
        [{ input: true, loc: ["body", option], msg: `Value error, ${detail}`, type: "value_error" }],
        detail,
    );
}

function rateLimitedResponse(plan: string): Response {
    return braveError(
        429,
        "RATE_LIMITED",
        "Request rate limit exceeded for plan",
        { plan, rate_limit: 2, rate_current: 3, quota_limit: 0, quota_current: 17 },
        RATE_LIMIT_HEADERS,
    );
}

function quotaLimitedResponse(plan: string): Response {
    return braveError(
        402,
        "QUOTA_LIMITED",
        "The monthly usage limit for this plan has been reached.",
        { plan },
    );
}

// ---------------------------------------------------------------------------
// Streaming
// ---------------------------------------------------------------------------

type RawSseWriter = (payload: string) => Promise<void>;

/**
 * Cancellable `text/event-stream` response that writes raw payloads, so the
 * stream can end with a bare `data: [DONE]`. Same headers as `sseResponse`.
 */
function braveSseResponse(
    req: Request,
    produce: (write: RawSseWriter, isClosed: () => boolean) => Promise<void>,
): Response {
    const encoder = new TextEncoder();
    let cancelled = false;

    const stream = new ReadableStream<Uint8Array>({
        async start(controller) {
            const isClosed = () => cancelled || req.signal.aborted;
            const write: RawSseWriter = async (payload) => {
                if (isClosed()) return;
                try {
                    controller.enqueue(encoder.encode(`data: ${payload}\n\n`));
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
            ...RATE_LIMIT_HEADERS,
        },
    });
}

// ---------------------------------------------------------------------------
// Answer fixtures
// ---------------------------------------------------------------------------

type CitationSource = {
    url: string;
    favicon: string;
    snippet: string;
};

function braveFavicon(seed: string, domain: string, index: number): string {
    return `https://imgs.search.brave.com/${seed}-${index + 1}/${domain}`;
}

const CITATION_SOURCES: CitationSource[] = [
    {
        url: "https://brave.com/blog/independent-search-index/",
        favicon: braveFavicon("cite", "brave.com", 0),
        snippet: "Brave says its index comes from its own crawler, so results are not resold from another provider.",
    },
    {
        url: "https://www.wired.com/story/search-engines-bet-on-independent-indexes/",
        favicon: braveFavicon("cite", "wired.com", 1),
        snippet:
            "A small group of engines argues that owning the <strong>crawl</strong> is the only way to control freshness and coverage.",
    },
    {
        url: "https://www.searchenginejournal.com/cost-of-building-a-web-index/",
        favicon: braveFavicon("cite", "searchenginejournal.com", 2),
        snippet:
            "Operators put crawling, storage, and ranking infrastructure among the largest recurring costs of a general index.",
    },
    {
        url: "https://www.mojeek.com/about/",
        favicon: braveFavicon("cite", "mojeek.com", 3),
        snippet: "Mojeek describes itself as an independent crawler-based engine that keeps its own index of the web.",
    },
    {
        url: "https://commoncrawl.org/blog/",
        favicon: braveFavicon("cite", "commoncrawl.org", 4),
        snippet:
            "Open crawl archives make it cheaper to prototype an index, but they are snapshots rather than a live crawl.",
    },
    {
        url: "https://www.nytimes.com/2026/11/18/technology/search-engines-ai-answers.html",
        favicon: braveFavicon("cite", "nytimes.com", 5),
        snippet:
            "Analysts say answer engines still depend on a retrieval layer, even when a language model writes the final response.",
    },
];

const LONG_ANSWER = `# Independent search indexes are back on the map

For years the web search market looked like a solved problem: one index answered almost every query, and everyone else either licensed results or scraped them.{{1}} A small group of engines is now betting that a separate crawl and ranking stack can compete again.{{2}}

## Why running a crawler is expensive

A general-purpose index has to fetch billions of pages, keep them fresh, and deduplicate near-identical copies before a single query is served. The costs are concentrated in crawling, storage, and the ranking models that decide which page answers a question.{{3}}

The teams that run their own index argue that the spending buys something a licensed feed cannot:

- Freshness: a crawler sees a page change before an aggregator notices the traffic.
- Coverage: long-tail pages stay indexed even when nobody has clicked them for months.
- Control: ranking signals can be tuned for a community instead of an ad auction.{{4}}

## How a query reaches an answer

A search request is still mostly a retrieval problem. The engine turns the query into candidate terms, pulls matching documents from an inverted index, and scores them with a mix of lexical and semantic signals. A simplified sketch of the scoring step looks like this:

\`\`\`python
def score(doc, query, weights):
    lexical = bm25(doc.terms, query.terms)
    semantic = cosine(doc.embedding, query.embedding)
    return weights["lexical"] * lexical + weights["semantic"] * semantic
\`\`\`

| Layer | What it does | Typical cost driver |
| --- | --- | --- |
| Crawl | fetches and refreshes pages | bandwidth and politeness limits |
| Index | stores terms and embeddings | disk and memory |
| Rank | orders candidates for the query | model inference |

The table hides the hardest part: keeping the three layers consistent while pages change underneath them.{{5}}

## What the new engines still lack

An independent index rarely matches the incumbent on query volume, so it cannot learn from the same click stream. Instead, the newer engines lean on licensed data, hand-tuned signals, and increasingly on language models that expand a short query into a fuller information need.{{6}}

The interesting question is not whether a second index can exist, but whether people will pay for one that answers fewer queries better. Early usage suggests some will.`;

const SHORT_ANSWER = `# A shorter look at independent indexes

An independent web index is a crawl and ranking stack that a search engine owns end to end, rather than a feed licensed from a larger provider.{{1}} That ownership is expensive, but it lets the engine tune freshness, coverage, and ranking signals for its own users.{{2}}`;

type AnswerSegment =
    | { kind: "text"; text: string }
    | { kind: "citation"; number: number; start: number; end: number };

type ParsedAnswer = {
    plain: string;
    segments: AnswerSegment[];
};

function skipWhitespaceForward(text: string, start: number, end: number): number {
    let index = start;
    while (index < end && /\s/.test(text[index])) index += 1;
    return index;
}

/** Char offset where the sentence ending at `end` begins. */
function sentenceStart(text: string, end: number): number {
    let index = end - 1;
    while (index >= 0 && /\s/.test(text[index])) index -= 1;
    // Step over the sentence-final punctuation so it is not mistaken for a boundary.
    if (index >= 0 && (text[index] === "." || text[index] === "!" || text[index] === "?")) index -= 1;
    for (; index >= 0; index -= 1) {
        const char = text[index];
        if (char === "\n") return skipWhitespaceForward(text, index + 1, end);
        if (char === "." || char === "!" || char === "?") {
            return skipWhitespaceForward(text, index + 1, end);
        }
    }
    return skipWhitespaceForward(text, 0, end);
}

/**
 * Splits an answer template into text and citation segments. Each `{{n}}`
 * marker is dropped from the plain text and replaced by a citation for the
 * sentence that precedes it.
 */
function parseAnswer(template: string, includeCitations: boolean): ParsedAnswer {
    const segments: AnswerSegment[] = [];
    const marker = /\{\{(\d+)\}\}/g;
    let plain = "";
    let cursor = 0;
    let match: RegExpExecArray | null;
    while ((match = marker.exec(template)) !== null) {
        const text = template.slice(cursor, match.index);
        if (text) {
            segments.push({ kind: "text", text });
            plain += text;
        }
        if (includeCitations) {
            let end = plain.length;
            while (end > 0 && /\s/.test(plain[end - 1])) end -= 1;
            let start = sentenceStart(plain, end);
            // A cited bullet points at its text, not at the Markdown list marker.
            if ((plain[start] === "-" || plain[start] === "*" || plain[start] === "+") && plain[start + 1] === " ") {
                start += 2;
            }
            segments.push({ kind: "citation", number: Number(match[1]), start, end });
        }
        cursor = match.index + match[0].length;
    }
    const tail = template.slice(cursor);
    if (tail) {
        segments.push({ kind: "text", text: tail });
        plain += tail;
    }
    return { plain, segments };
}

function citationTag(segment: Extract<AnswerSegment, { kind: "citation" }>): string {
    const source = CITATION_SOURCES[(segment.number - 1) % CITATION_SOURCES.length];
    return `<citation>${JSON.stringify({
        start_index: segment.start,
        end_index: segment.end,
        number: segment.number,
        url: source.url,
        favicon: source.favicon,
        snippet: source.snippet,
    })}</citation>`;
}

/** Word chunks that preserve every character, so text deltas rebuild the plain answer. */
function chunkWords(text: string, wordsPerChunk: number): string[] {
    const tokens = text.match(/\s+|\S+/g) ?? [];
    const chunks: string[] = [];
    let buffer = "";
    let words = 0;
    for (const token of tokens) {
        buffer += token;
        if (/^\s+$/.test(token)) continue;
        words += 1;
        if (words >= wordsPerChunk) {
            chunks.push(buffer);
            buffer = "";
            words = 0;
        }
    }
    if (buffer) chunks.push(buffer);
    return chunks;
}

type StreamEvent =
    | { kind: "text"; content: string }
    | { kind: "citation"; content: string };

function answerEvents(parsed: ParsedAnswer, wordsPerChunk: number): StreamEvent[] {
    const events: StreamEvent[] = [];
    for (const segment of parsed.segments) {
        if (segment.kind === "citation") {
            events.push({ kind: "citation", content: citationTag(segment) });
            continue;
        }
        for (const chunk of chunkWords(segment.text, wordsPerChunk)) {
            events.push({ kind: "text", content: chunk });
        }
    }
    return events;
}

const RESEARCH_STAGES: string[] = [
    `<queries>${JSON.stringify([
        "independent search index cost",
        "brave search crawl infrastructure",
        "search engine ranking signals",
    ])}</queries>`,
    `<analyzing>${JSON.stringify({ urls_found: 42, urls_selected: 12 })}</analyzing>`,
    "<thinking>Selecting the most authoritative sources…</thinking>",
    `<progress>${JSON.stringify({ elapsed_seconds: 1, iterations: 1, queries: 3, urls_analyzed: 42, tokens: 1180 })}</progress>`,
    `<queries>${JSON.stringify([
        "how search engines rank pages",
        "index freshness tradeoffs",
        "long tail web coverage",
    ])}</queries>`,
    `<progress>${JSON.stringify({ elapsed_seconds: 2, iterations: 2, queries: 6, urls_analyzed: 58, tokens: 2140 })}</progress>`,
];

const BLINDSPOTS =
    "Most public data on index freshness comes from vendors, so independent measurements are scarce. " +
    "The comparison also ignores regional engines that license their crawls.";

const ANSWER_SCENARIOS = ["fixture:error", "fixture:429", "fixture:402", "fixture:slow", "fixture:short"] as const;
type AnswerScenario = (typeof ANSWER_SCENARIOS)[number] | "normal";

function answerScenario(query: string): AnswerScenario {
    for (const scenario of ANSWER_SCENARIOS) {
        if (query.includes(scenario)) return scenario;
    }
    return "normal";
}

function chunkGap(scenario: AnswerScenario, index: number): number {
    if (scenario === "fixture:slow") return 300;
    // 25-40 ms of jitter so the stream looks like a real token stream.
    return 25 + (index % 16);
}

function estimateTokens(text: string): number {
    return Math.max(1, Math.ceil(text.length / 4));
}

function roundCost(value: number): number {
    return Math.round(value * 1_000_000) / 1_000_000;
}

function usageTag(prompt: string, plain: string, research: boolean): string {
    const queryCount = research ? 6 : 1;
    const promptTokens = estimateTokens(prompt);
    const completionTokens = estimateTokens(plain) + (research ? 80 : 0);
    const queriesCost = roundCost(queryCount * 0.004);
    const inCost = roundCost(promptTokens * 0.000005);
    const outCost = roundCost(completionTokens * 0.000005);
    return `<usage>${JSON.stringify({
        "X-Request-Requests": 1,
        "X-Request-Queries": queryCount,
        "X-Request-Tokens-In": promptTokens,
        "X-Request-Tokens-Out": completionTokens,
        "X-Request-Requests-Cost": 0,
        "X-Request-Queries-Cost": queriesCost,
        "X-Request-Tokens-In-Cost": inCost,
        "X-Request-Tokens-Out-Cost": outCost,
        "X-Request-Total-Cost": roundCost(queriesCost + inCost + outCost),
    })}</usage>`;
}

// ---------------------------------------------------------------------------
// Search fixtures
// ---------------------------------------------------------------------------

const MONTHS = [
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
];

function slugify(value: string): string {
    const slug = value
        .toLowerCase()
        .replace(/[^a-z0-9]+/g, "-")
        .replace(/^-+|-+$/g, "")
        .slice(0, 64);
    return slug || "story";
}

/** Brave renders page_age without a zone suffix; the value is UTC. */
function isoNoZone(date: Date): string {
    return date.toISOString().slice(0, 19);
}

function humanDate(date: Date): string {
    return `${MONTHS[date.getUTCMonth()]} ${date.getUTCDate()}, ${date.getUTCFullYear()}`;
}

function humanAge(minutes: number): string {
    if (minutes < 60) return `${minutes} minutes ago`;
    const hours = Math.floor(minutes / 60);
    if (hours < 24) return `${hours} hour${hours === 1 ? "" : "s"} ago`;
    const days = Math.floor(hours / 24);
    return `${days} day${days === 1 ? "" : "s"} ago`;
}

function queryTokens(query: string): Set<string> {
    const tokens = new Set(query.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean));
    // Light plural handling: "indexes" -> "indexe" is harmless, "chips" -> "chip".
    for (const token of [...tokens]) {
        if (token.length > 4 && token.endsWith("s")) tokens.add(token.slice(0, -1));
    }
    return tokens;
}

type WebProfile = {
    key: string;
    keywords: string[];
    domains: string[];
    publishers: string[];
    headlines: string[];
};

const WEB_PROFILES: WebProfile[] = [
    {
        key: "search",
        keywords: [
            "search", "engine", "engines", "index", "indexes", "indices", "crawler",
            "crawl", "crawling", "retrieval", "query", "queries", "serp", "seo",
            "brave", "google", "bing", "ranking", "rag",
        ],
        domains: ["brave.com", "searchenginejournal.com", "wired.com", "theverge.com", "arstechnica.com", "techcrunch.com"],
        publishers: ["Brave Search", "Search Engine Journal", "WIRED", "The Verge", "Ars Technica", "TechCrunch"],
        headlines: [
            "Why independent search indexes are growing again",
            "Brave explains how its own crawler decides what to refresh",
            "A field guide to web crawlers and politeness budgets",
            "Search ranking is still mostly a retrieval problem",
            "The hidden cost of keeping a web index fresh",
            "How small engines handle the long tail of the web",
            "Retrieval-augmented answers need citations, not just links",
            "Inside a two-person search engine that indexes a niche",
            "Search result pages are getting shorter and more direct",
            "A new benchmark tests index coverage instead of speed",
            "Why licensed results can lag behind the open web",
            "Crawler operators push back on anti-bot walls",
            "Open datasets make it easier to study ranking bias",
            "Search engines experiment with community-curated ranking",
            "The query is no longer the only input to search",
            "How caching layers cut the cost of a search request",
            "Independent engines publish their ranking principles",
            "A look at the economics of a general web crawl",
            "Search APIs shift from links to grounded answers",
            "What happens when an index goes stale for a week",
        ],
    },
    {
        key: "technology",
        keywords: [
            "technology", "tech", "ai", "artificial", "intelligence", "model", "models",
            "chip", "chips", "semiconductor", "gpu", "software", "cloud", "cyber",
            "startup", "app", "apple", "nvidia", "microsoft", "android", "robot",
            "quantum", "compiler", "browser", "vpn",
        ],
        domains: ["techcrunch.com", "theverge.com", "arstechnica.com", "wired.com", "reuters.com", "cnbc.com"],
        publishers: ["TechCrunch", "The Verge", "Ars Technica", "WIRED", "Reuters", "CNBC"],
        headlines: [
            "Chipmakers race to meet demand for inference accelerators",
            "A new smartphone modem cuts standby power in half",
            "Cloud providers test cooling systems that use seawater",
            "Open-source license change splits a database community",
            "Researchers demonstrate a faster path to encrypted search",
            "The next Android release puts on-device models first",
            "Ransomware crew pivots to extorting small clinics",
            "Robotaxi pilot expands to a second city",
            "Developers push back on a popular package registry policy",
            "A browser update blocks a long-standing tracking trick",
            "Quantum team reports a lower error rate on 100 qubits",
            "Startup turns old phone chips into edge servers",
            "The EU sets a deadline for interoperable messaging",
            "A compiler rewrite cuts build times for large monorepos",
            "Satellite internet adds a cheaper roaming tier",
            "Open-weight model beats closed rivals on a coding test",
            "A data center campus faces a water permit fight",
            "Security researchers find a flaw in a widely used VPN",
            "The keyboard app market consolidates around two buyers",
            "A tiny FPGA board brings machine learning to hobbyists",
        ],
    },
    {
        key: "energy",
        keywords: [
            "energy", "climate", "battery", "batteries", "solar", "wind", "reactor",
            "nuclear", "grid", "emission", "emissions", "oil", "gas", "renewable",
            "hydrogen", "carbon", "geothermal", "hydro", "storage",
        ],
        domains: ["reuters.com", "bloomberg.com", "theguardian.com", "eia.gov", "ft.com", "canarymedia.com"],
        publishers: ["Reuters", "Bloomberg", "The Guardian", "EIA", "Financial Times", "Canary Media"],
        headlines: [
            "Battery storage tops coal in evening capacity on one grid",
            "Offshore wind auction draws fewer bidders than expected",
            "A utility signs its first long-duration storage contract",
            "Solar builders turn to trackers to lift output per acre",
            "The grid operator approves a faster interconnection path",
            "Hydrogen project tests underground salt cavern storage",
            "Heat pumps gain ground in older apartment blocks",
            "Wildfire risk models force insurers to reprice",
            "A carbon removal plant starts injecting CO2 offshore",
            "Coal plant retirement is delayed for reliability reasons",
            "Geothermal drilling costs fall with new bit designs",
            "Transmission line dispute heads to a state court",
            "Data centers now buy power directly from developers",
            "A dry year pushes hydro output to a decade low",
            "Farmers combine solar panels with sheep grazing",
            "The price of lithium carbonate stabilizes after a slump",
            "Cities pilot curbside charging for apartment dwellers",
            "A new study maps the cheapest route to a clean grid",
            "Nuclear fuel supplier expands enrichment capacity",
            "Shipping firms order methanol-ready engines",
        ],
    },
    {
        key: "markets",
        keywords: [
            "market", "markets", "stock", "stocks", "bank", "banks", "inflation",
            "economy", "fed", "rate", "rates", "earnings", "ipo", "finance", "trade",
            "dollar", "investor", "bond", "bonds", "housing",
        ],
        domains: ["wsj.com", "ft.com", "reuters.com", "bloomberg.com", "cnbc.com", "economist.com"],
        publishers: ["The Wall Street Journal", "Financial Times", "Reuters", "Bloomberg", "CNBC", "The Economist"],
        headlines: [
            "Stocks end mixed as investors parse the latest jobs data",
            "The central bank holds rates and signals patience",
            "Inflation slows as housing costs finally cool",
            "Banks prepare for a stricter capital regime",
            "A logistics company cuts guidance on weak volumes",
            "Treasury yields fall after a soft manufacturing report",
            "Retail earnings reveal a widening income split",
            "Private credit funds face their first stress test",
            "The dollar slips as reserves shift toward gold",
            "Housing starts drop for a third month",
            "A fintech startup prices the year's biggest IPO",
            "Oil prices swing on reports of higher output",
            "Small businesses report a modest hiring rebound",
            "The ECB hints at a pause after consecutive cuts",
            "Corporate bond sales set a record for the year",
            "Chip stocks lead a rally across Asian markets",
            "Gold touches a record as real yields drift lower",
            "A pension fund shifts allocation toward infrastructure",
            "Freight rates climb as a key canal reopens slowly",
            "Analysts rethink the outlook for next year's growth",
        ],
    },
    {
        key: "general",
        keywords: [],
        domains: ["nytimes.com", "washingtonpost.com", "bbc.com", "npr.org", "apnews.com", "usatoday.com"],
        publishers: ["The New York Times", "The Washington Post", "BBC News", "NPR", "Associated Press", "USA Today"],
        headlines: [
            "City council approves a late-night bus pilot",
            "A storm system brings snow to the northern plains",
            "Schools try a four-day week to stretch staffing",
            "The housing market cools in the largest metros",
            "A museum returns a disputed artifact after decades",
            "Restaurants test variable pricing at dinner",
            "A bridge closure reroutes commuters for months",
            "Wildfires prompt evacuations in three counties",
            "The state budget passes after a long session",
            "Airlines add routes ahead of the holidays",
            "A historic theater reopens after restoration",
            "Farmers expect a smaller harvest after a dry summer",
            "The city's bike-share network doubles in size",
            "A court blocks a zoning change near the river",
            "Libraries extend hours with new funding",
            "A water main break floods downtown streets",
            "The census shows more people living alone",
            "Officials unveil a plan to shorten DMV waits",
            "A community land trust builds its first homes",
            "The ferry adds a weekend run to the islands",
        ],
    },
];

function pickWebProfile(query: string): WebProfile {
    const tokens = queryTokens(query);
    for (const profile of WEB_PROFILES) {
        if (profile.keywords.some((keyword) => tokens.has(keyword))) return profile;
    }
    return WEB_PROFILES[WEB_PROFILES.length - 1];
}

function decorateFirstQueryWord(description: string, query: string, decorate: boolean): string {
    if (!decorate) return description;
    const words = query.split(/[^A-Za-z0-9]+/).filter((word) => word.length > 1);
    const haystack = description.toLowerCase();
    for (const word of words) {
        const index = haystack.indexOf(word.toLowerCase());
        if (index === -1) continue;
        const end = index + word.length;
        return `${description.slice(0, index)}<strong>${description.slice(index, end)}</strong>${description.slice(end)}`;
    }
    return description;
}

function buildWebResult(
    profile: WebProfile,
    query: string,
    index: number,
    now: number,
    decorate: boolean,
): JsonObject {
    const headline = profile.headlines[index % profile.headlines.length];
    const domain = profile.domains[index % profile.domains.length];
    const publisher = profile.publishers[index % profile.publishers.length];
    const published = new Date(now - (index * 3.4 + 1) * 60 * 60 * 1000);
    const description = decorateFirstQueryWord(
        `${headline}. Analysts tracking ${query} point to timelines, costs, and the people involved.`,
        query,
        decorate,
    );
    return {
        type: "search_result",
        title: headline,
        url: `https://${domain}/2026/11/${slugify(headline)}`,
        description,
        page_age: isoNoZone(published),
        age: humanDate(published),
        language: "en",
        family_friendly: true,
        meta_url: {
            scheme: "https",
            netloc: domain,
            hostname: domain,
            favicon: braveFavicon("web", domain, index),
            path: `› ${profile.key}`,
        },
        profile: {
            name: publisher,
            url: `https://${domain}`,
            long_name: domain,
            img: braveFavicon("profile", domain, index),
        },
        thumbnail: {
            src: `https://picsum.photos/seed/brave-${profile.key}-${index + 1}/800/450`,
            original: `https://${domain}/images/${slugify(headline)}.jpg`,
            logo: false,
        },
    };
}

type NewsProfile = {
    key: string;
    keywords: string[];
    domains: string[];
    publishers: string[];
    headlines: string[];
};

const NEWS_PROFILES: NewsProfile[] = [
    {
        key: "technology",
        keywords: [
            "technology", "tech", "science", "scientific", "research", "study", "space",
            "nasa", "chip", "ai", "robot", "robotics", "quantum", "gene", "vaccine",
            "health", "medicine", "climate", "physics", "satellite",
        ],
        domains: [
            "theverge.com",
            "arstechnica.com",
            "wired.com",
            "nature.com",
            "science.org",
            "technologyreview.com",
        ],
        publishers: ["The Verge", "Ars Technica", "WIRED", "Nature", "Science", "MIT Technology Review"],
        headlines: [
            "A space telescope finds water in a distant atmosphere",
            "Researchers report a step toward room-temperature quantum sensing",
            "A chip startup unveils a design for edge inference",
            "The first commercial fusion pilot gets a site permit",
            "A gene therapy trial restores vision in two patients",
            "Scientists map a deep-sea ecosystem in detail",
            "A new battery chemistry promises faster charging",
            "Software makers race to add local model support",
            "A satellite constellation adds global wildfire alerts",
            "Study links sleep timing to heart health",
            "A malicious package slips into a popular registry",
            "Astronomers spot a planet with a stable atmosphere",
            "Robotics lab demonstrates a softer robotic hand",
            "An AI model predicts protein structures faster",
            "The quantum error rate falls below a key threshold",
            "A wearable sensor tracks blood pressure all day",
            "Researchers sequence DNA from an ancient wolf",
            "A telescope array captures a fast radio burst",
            "Open data project maps urban heat islands",
            "A vaccine for a common virus clears late-stage trial",
        ],
    },
    {
        key: "business",
        keywords: [
            "business", "market", "markets", "stock", "stocks", "finance", "financial",
            "economy", "economic", "earnings", "bank", "banks", "inflation", "trade",
            "ipo", "fed", "investor", "bond", "bonds", "dollar", "startup",
        ],
        domains: ["wsj.com", "ft.com", "bloomberg.com", "cnbc.com", "reuters.com", "economist.com"],
        publishers: ["The Wall Street Journal", "Financial Times", "Bloomberg", "CNBC", "Reuters", "The Economist"],
        headlines: [
            "Markets steady as earnings season begins",
            "A retail giant raises wages and cuts hours",
            "The central bank signals one more rate move",
            "Bond investors reposition for a slower economy",
            "A bank merger creates a regional heavyweight",
            "Inflation expectations ease in a monthly survey",
            "An airline orders 100 fuel-efficient jets",
            "Private equity returns capital to investors slowly",
            "A payments firm expands into small-business lending",
            "The housing market shows signs of stabilizing",
            "Oil majors cut spending on new exploration",
            "A chipmaker raises prices amid tight supply",
            "The trade deficit narrows on stronger exports",
            "A pension fund bets on data center infrastructure",
            "Startup funding shifts toward climate software",
            "The dollar strengthens against a basket of peers",
            "A logistics startup files for bankruptcy",
            "Insurers raise premiums after a costly storm season",
            "Gold holds near a record as demand rises",
            "Analysts lower forecasts for holiday spending",
        ],
    },
    {
        key: "culture",
        keywords: [
            "arts", "art", "culture", "cultural", "film", "movie", "movies", "music",
            "book", "books", "museum", "theater", "theatre", "entertainment",
            "festival", "album", "actor", "actress", "streaming", "gallery", "opera",
            "ballet", "comic",
        ],
        domains: ["nytimes.com", "theguardian.com", "variety.com", "rollingstone.com", "artnews.com", "bbc.com"],
        publishers: ["The New York Times", "The Guardian", "Variety", "Rolling Stone", "ARTnews", "BBC Culture"],
        headlines: [
            "A director's first feature wins the festival prize",
            "The museum opens a long-delayed sculpture wing",
            "A streaming series renews interest in an old novel",
            "A pop star announces a stadium tour",
            "Theater companies experiment with shorter runs",
            "A lost film is restored and screened again",
            "An author's estate settles a copyright dispute",
            "The ballet company names a new artistic director",
            "A gaming studio adapts a classic folk tale",
            "Galleries report strong sales at the autumn fair",
            "A conductor steps down after a decade",
            "The album charts see an unexpected comeback",
            "A film festival adds a documentary competition",
            "Museums offer late-night openings to younger crowds",
            "A playwright's archive goes to a university",
            "Streaming platforms cut spending on original films",
            "A photography prize spotlights climate stories",
            "The opera house reopens after acoustic repairs",
            "A comic book convention draws record attendance",
            "Public radio's cultural desk launches a podcast",
        ],
    },
    {
        key: "sports",
        keywords: [
            "sport", "sports", "football", "soccer", "nba", "nfl", "mlb", "tennis",
            "olympic", "olympics", "league", "match", "cup", "playoff", "playoffs",
            "coach", "athlete", "racing", "f1", "cricket", "marathon", "golf", "hockey",
        ],
        domains: ["espn.com", "bbc.com", "theathletic.com", "reuters.com", "sports.yahoo.com", "nytimes.com"],
        publishers: ["ESPN", "BBC Sport", "The Athletic", "Reuters", "Yahoo Sports", "The New York Times"],
        headlines: [
            "A late goal sends the derby into extra time",
            "The champions retool around a faster lineup",
            "A rookie quarterback changes the playoff race",
            "Tennis's next generation splits the biggest titles",
            "The qualifying draw sets up a difficult group",
            "A marathon record falls in cool conditions",
            "The league adopts semi-automated offside calls",
            "Baseball's pitch clock trims another ten minutes",
            "An injury crisis forces a change up front",
            "The games add two sports for the next cycle",
            "A veteran goalkeeper announces retirement",
            "College realignment reshuffles a third conference",
            "New load-management rules draw mixed reviews",
            "A cycling team bets on altitude camps",
            "Finals tickets reach a five-year high",
            "The women's league signs a record broadcast deal",
            "A last-second three caps a 20-point comeback",
            "Officials test a new concussion protocol",
            "The open moves its dates to avoid the rains",
            "A teenager breaks the national sprint record",
        ],
    },
    {
        key: "world",
        keywords: [],
        domains: ["reuters.com", "apnews.com", "bbc.com", "npr.org", "aljazeera.com", "theguardian.com"],
        publishers: ["Reuters", "Associated Press", "BBC News", "NPR", "Al Jazeera", "The Guardian"],
        headlines: [
            "Leaders meet for a second day of talks on trade",
            "Aid convoys reach a region cut off by flooding",
            "A coalition government takes shape after the vote",
            "Border crossing reopens after a two-week closure",
            "Peace talks resume with a narrower agenda",
            "A heat wave strains power systems across the region",
            "Rescue teams search for survivors after the quake",
            "The foreign minister begins a three-nation tour",
            "A court orders a review of the election results",
            "Farmers protest new water restrictions",
            "A cyclone warning is issued for the coast",
            "The central bank governor resigns unexpectedly",
            "A new transit line opens after years of delays",
            "Schools close as a measles outbreak widens",
            "Officials announce a plan to rebuild the port",
            "A summit ends without a joint statement",
            "Refugees return home as security improves",
            "The capital tests a congestion charge",
            "A drought forces limits on irrigation",
            "The opposition wins a key provincial race",
        ],
    },
];

function pickNewsProfile(query: string): NewsProfile {
    const tokens = queryTokens(query);
    for (const profile of NEWS_PROFILES) {
        if (profile.keywords.some((keyword) => tokens.has(keyword))) return profile;
    }
    return NEWS_PROFILES[NEWS_PROFILES.length - 1];
}

function buildNewsResult(
    profile: NewsProfile,
    query: string,
    displayIndex: number,
    sourceIndex: number,
    now: number,
): JsonObject {
    const headline = profile.headlines[sourceIndex % profile.headlines.length];
    const domain = profile.domains[sourceIndex % profile.domains.length];
    const publisher = profile.publishers[sourceIndex % profile.publishers.length];
    const minutesAgo = 10 + ((sourceIndex * 337 + 53) % 4300);
    const published = new Date(now - minutesAgo * 60 * 1000);
    const fetched = new Date(now - Math.max(0, minutesAgo - 3) * 60 * 1000);
    const result: JsonObject = {
        type: "news_result",
        title: headline,
        url: `https://${domain}/news/2026/11/${slugify(headline)}`,
        description: `${headline}. ${publisher} reports on ${query}, with details on what happens next.`,
        age: humanAge(minutesAgo),
        page_age: isoNoZone(published),
        page_fetched: fetched.toISOString().replace(/\.\d{3}Z$/, "Z"),
        breaking: false,
        meta_url: {
            scheme: "https",
            netloc: domain,
            hostname: domain,
            favicon: braveFavicon("news", domain, sourceIndex),
            path: "› news",
        },
        profile: {
            name: publisher,
            url: `https://${domain}`,
            img: `https://picsum.photos/seed/brave-${profile.key}-${sourceIndex + 1}/128/128`,
        },
    };
    // Every sixth result ships without an image so the UI exercises its fallback.
    if ((displayIndex + 1) % 6 !== 0) {
        result.thumbnail = {
            src: `https://picsum.photos/seed/brave-${profile.key}-${sourceIndex + 1}/800/450`,
            original: `https://picsum.photos/seed/brave-${profile.key}-${sourceIndex + 1}/1200/675`,
        };
    }
    return result;
}

// ---------------------------------------------------------------------------
// Query parsing
// ---------------------------------------------------------------------------

type CountResult = { ok: true; value: number } | { ok: false; input: string | null };

function parseCount(
    url: URL,
    min: number,
    max: number,
    fallback: number,
): CountResult {
    const raw = url.searchParams.get("count");
    if (raw === null) return { ok: true, value: fallback };
    const value = Number(raw);
    if (!Number.isInteger(value) || value < min || value > max) return { ok: false, input: raw };
    return { ok: true, value };
}

function qParam(url: URL): string | null {
    const q = url.searchParams.get("q");
    return q !== null && q.trim() ? q : null;
}

// ---------------------------------------------------------------------------
// Route group: /brave-api (https://api.search.brave.com)
// ---------------------------------------------------------------------------

function handleWebSearch(url: URL, plan: string): Response {
    const pathname = url.pathname;
    const q = qParam(url);
    if (q === null) {
        logRequest("GET", pathname, "brave-web:bad-request");
        return validationResponse(
            [{ input: null, loc: ["query", "q"], msg: "Field required", type: "missing" }],
        );
    }
    const count = parseCount(url, 1, 20, 20);
    if (!count.ok) {
        logRequest("GET", pathname, "brave-web:bad-request");
        return validationResponse(
            [
                {
                    input: count.input,
                    loc: ["query", "count"],
                    msg: "Input should be between 1 and 20",
                    type: "value_error",
                },
            ],
        );
    }

    const scenario = answerScenario(q);
    if (scenario === "fixture:429") {
        logRequest("GET", pathname, "brave-web:429");
        return rateLimitedResponse(plan);
    }
    if (scenario === "fixture:402") {
        logRequest("GET", pathname, "brave-web:402");
        return quotaLimitedResponse(plan);
    }

    const profile = pickWebProfile(q);
    logRequest("GET", pathname, `brave-web:${profile.key}`);
    const decorationsParam = url.searchParams.get("text_decorations");
    const decorate = decorationsParam !== "false" && decorationsParam !== "0";
    const now = Date.now();
    const results = Array.from({ length: count.value }, (_, index) =>
        buildWebResult(profile, q, index, now, decorate),
    );
    return jsonResponse(
        {
            type: "search",
            query: { original: q, more_results_available: true },
            web: {
                type: "search",
                family_friendly: true,
                results,
            },
        },
        200,
        RATE_LIMIT_HEADERS,
    );
}

const FRESHNESS_PATTERN = /^(pd|pw|pm|py|\d{4}-\d{2}-\d{2}to\d{4}-\d{2}-\d{2})$/;

function handleNewsSearch(url: URL, plan: string): Response {
    const pathname = url.pathname;
    const q = qParam(url);
    if (q === null) {
        logRequest("GET", pathname, "brave-news:bad-request");
        return validationResponse(
            [{ input: null, loc: ["query", "q"], msg: "Field required", type: "missing" }],
        );
    }
    const count = parseCount(url, 1, 50, 20);
    if (!count.ok) {
        logRequest("GET", pathname, "brave-news:bad-request");
        return validationResponse(
            [
                {
                    input: count.input,
                    loc: ["query", "count"],
                    msg: "Input should be between 1 and 50",
                    type: "value_error",
                },
            ],
        );
    }
    const freshness = url.searchParams.get("freshness");
    if (freshness !== null && !FRESHNESS_PATTERN.test(freshness)) {
        logRequest("GET", pathname, "brave-news:bad-request");
        return validationResponse(
            [
                {
                    input: freshness,
                    loc: ["query", "freshness"],
                    msg: "Input should be pd, pw, pm, py, or a YYYY-MM-DDtoYYYY-MM-DD range",
                    type: "value_error",
                },
            ],
        );
    }

    const scenario = answerScenario(q);
    if (scenario === "fixture:429") {
        logRequest("GET", pathname, "brave-news:429");
        return rateLimitedResponse(plan);
    }
    if (scenario === "fixture:402") {
        logRequest("GET", pathname, "brave-news:402");
        return quotaLimitedResponse(plan);
    }

    const profile = pickNewsProfile(q);
    logRequest("GET", pathname, `brave-news:${profile.key}`);
    const now = Date.now();
    const available = Math.min(count.value, profile.headlines.length);
    // Deterministic shuffle: 7 is coprime with 20, so sources are not date-ordered.
    const results = Array.from({ length: available }, (_, displayIndex) => {
        const sourceIndex = (displayIndex * 7) % profile.headlines.length;
        return buildNewsResult(profile, q, displayIndex, sourceIndex, now);
    });
    return jsonResponse(
        {
            type: "news",
            query: { original: q },
            results,
        },
        200,
        RATE_LIMIT_HEADERS,
    );
}

async function handleChat(req: Request, pathname: string, plan: string): Promise<Response> {
    const parsedBody = await readJsonObject(req);
    if (!parsedBody.ok) {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return validationResponse(
            [{ input: null, loc: ["body"], msg: "Request body must be a JSON object", type: "value_error" }],
        );
    }
    const body = parsedBody.value;

    const messages = body.messages;
    if (!Array.isArray(messages) || messages.length !== 1) {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return validationResponse([
            {
                input: Array.isArray(messages) ? messages.length : null,
                loc: ["body", "messages"],
                msg: "Exactly one message is required",
                type: Array.isArray(messages) ? (messages.length > 1 ? "too_long" : "too_short") : "missing",
            },
        ]);
    }

    const message = messages[0];
    if (typeof message !== "object" || message === null || Array.isArray(message)) {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return validationResponse([
            {
                input: null,
                loc: ["body", "messages", 0],
                msg: "Input should be a valid object",
                type: "dict_type",
            },
        ]);
    }
    const role = (message as JsonObject).role;
    if (role !== undefined && role !== "user") {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return validationResponse([
            {
                input: role,
                loc: ["body", "messages", 0, "role"],
                msg: "Input should be 'user'",
                type: "literal_error",
            },
        ]);
    }
    const content = (message as JsonObject).content;
    if (typeof content !== "string") {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return validationResponse([
            {
                input: content,
                loc: ["body", "messages", 0, "content"],
                msg: "Input should be a valid string",
                type: "string_type",
            },
        ]);
    }

    const citations = body.enable_citations === true;
    const research = body.enable_research === true;
    const blocking = body.stream === false;

    if (research && citations) {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return optionConflict("Research mode doesn't support 'enable_citations' option", "enable_citations");
    }
    if (blocking && citations) {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return optionConflict("Blocking response doesn't support 'enable_citations' option", "enable_citations");
    }
    if (blocking && research) {
        logRequest("POST", pathname, "brave-answer:bad-request");
        return optionConflict("Blocking response doesn't support 'enable_research' option", "enable_research");
    }

    const scenario = answerScenario(content);
    const mode = research ? "research" : blocking ? "blocking" : "streaming";

    if (scenario === "fixture:429") {
        logRequest("POST", pathname, `brave-answer:${scenario}:${mode}`);
        return rateLimitedResponse(plan);
    }
    if (scenario === "fixture:402") {
        logRequest("POST", pathname, `brave-answer:${scenario}:${mode}`);
        return quotaLimitedResponse(plan);
    }

    logRequest("POST", pathname, `brave-answer:${scenario}:${mode}`);

    const short = scenario === "fixture:short";
    const template = short ? SHORT_ANSWER : LONG_ANSWER;

    if (blocking) {
        const plain = parseAnswer(template, false).plain;
        const promptTokens = estimateTokens(content);
        const completionTokens = estimateTokens(plain);
        return jsonResponse(
            {
                id: `chatcmpl-${crypto.randomUUID()}`,
                object: "chat.completion",
                created: Math.floor(Date.now() / 1000),
                model: "brave",
                choices: [
                    {
                        index: 0,
                        message: { role: "assistant", content: plain },
                        finish_reason: "stop",
                    },
                ],
                usage: {
                    prompt_tokens: promptTokens,
                    completion_tokens: completionTokens,
                    total_tokens: promptTokens + completionTokens,
                },
            },
            200,
            RATE_LIMIT_HEADERS,
        );
    }

    // Research answers carry their citations inside <answer> without enable_citations (Brave docs).
    const parsed = parseAnswer(template, citations || research);
    const events = answerEvents(parsed, short ? 3 : 4);

    return braveSseResponse(req, async (write, isClosed) => {
        const created = Math.floor(Date.now() / 1000);
        const id = `chatcmpl-${crypto.randomUUID()}`;
        let emitted = 0;
        let first = true;

        const writeChunk = async (delta: JsonObject, finishReason: string | null): Promise<void> => {
            if (isClosed()) return;
            await write(
                JSON.stringify({
                    id,
                    object: "chat.completion.chunk",
                    created,
                    model: "brave",
                    choices: [{ index: 0, delta, finish_reason: finishReason }],
                }),
            );
            await Bun.sleep(chunkGap(scenario, emitted));
            emitted += 1;
        };

        const emitContent = async (content: string): Promise<void> => {
            if (isClosed()) return;
            const delta: JsonObject = first ? { role: "assistant", content } : { content };
            first = false;
            await writeChunk(delta, null);
        };

        if (scenario === "fixture:error") {
            let textDeltas = 0;
            for (const event of events) {
                if (event.kind !== "text") continue;
                if (isClosed()) return;
                await emitContent(event.content);
                textDeltas += 1;
                if (textDeltas === 3) break;
            }
            if (isClosed()) return;
            await write(
                JSON.stringify(
                    braveErrorBody(500, "INTERNAL_ERROR", "The answer engine failed. Try again.", {}),
                ),
            );
            return;
        }

        if (research) {
            for (const stage of RESEARCH_STAGES) {
                if (isClosed()) return;
                await emitContent(stage);
                await Bun.sleep(420);
            }
            await emitContent("<answer>");
            await Bun.sleep(120);
        }

        for (const event of events) {
            if (isClosed()) return;
            await emitContent(event.content);
        }

        if (research) {
            if (isClosed()) return;
            await emitContent("</answer>");
            await Bun.sleep(160);
            if (isClosed()) return;
            await emitContent(`<blindspots>${BLINDSPOTS}</blindspots>`);
            await Bun.sleep(120);
        }

        if (isClosed()) return;
        await emitContent(usageTag(content, parsed.plain, research));

        if (isClosed()) return;
        await write(
            JSON.stringify({
                id,
                object: "chat.completion.chunk",
                created,
                model: "brave",
                choices: [{ index: 0, delta: {}, finish_reason: "stop" }],
            }),
        );
        await write("[DONE]");
    });
}

async function handleBrave({ req, url }: RouteContext): Promise<Response> {
    const method = req.method.toUpperCase();
    const pathname = url.pathname;
    const token = req.headers.get("x-subscription-token");

    if (token === null) {
        logRequest(method, pathname, "brave:missing-token");
        return missingTokenResponse();
    }
    const plan = token === API_KEY ? "Answers" : token === SEARCH_PLAN_KEY ? "Search" : null;
    if (plan === null) {
        logRequest(method, pathname, "brave:invalid-token");
        return invalidTokenResponse();
    }

    const apiPath = pathname.slice(PREFIX.length) || "/";

    if (method === "POST" && apiPath === "/res/v1/chat/completions") {
        if (plan === "Search") {
            // The Search plan cannot use the answer endpoint; this wins over scenarios.
            logRequest(method, pathname, "brave-answer:plan-refusal");
            return braveError(400, "OPTION_NOT_IN_PLAN", "The option is not included in the plan.", {
                component: "authentication",
            });
        }
        return handleChat(req, pathname, plan);
    }
    if (method === "GET" && apiPath === "/res/v1/web/search") {
        return handleWebSearch(url, plan);
    }
    if (method === "GET" && apiPath === "/res/v1/news/search") {
        return handleNewsSearch(url, plan);
    }

    logRequest(method, pathname, "brave:not-found");
    return braveError(404, "RESOURCE_NOT_FOUND", "The requested resource was not found.", {});
}

export function createBraveRoutes(): RouteGroup {
    return { prefix: PREFIX, handle: handleBrave };
}
