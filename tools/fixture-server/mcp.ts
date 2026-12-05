/**
 * Fixture MCP server behind `/mcp-host` (the fixture build rewrites
 * `mcp.exa.ai/mcp` here). It speaks JSON-RPC over POST and streams replies as
 * SSE `event: message` / `data:` events, like mcp.exa.ai.
 *
 * Search result text follows the live formats parsed by
 * `data/exa/mcp/SearchResults.kt`; `agent_run` follows the source-derived shapes
 * captured in `app/src/test/.../McpFixtures.kt`.
 */

import { logRequest, sseResponse, type JsonObject, type RouteContext, type RouteGroup } from "./shared.ts";
import type { FixtureAuth } from "./oauth.ts";

const MCP_PATH = "/mcp-host/mcp";
const SLOW_RUNNING_MS = 30_000;

// ---------------------------------------------------------------------------
// Search fixtures
// ---------------------------------------------------------------------------

type SearchSource = {
    title: string;
    url: string;
    publishedDate: string | null;
    author: string | null;
    highlights: string[];
    image?: string;
};

function faviconFor(domain: string): string {
    return `https://www.google.com/s2/favicons?domain=${domain}&sz=64`;
}

/** Eight sources for `web_search_exa`; `agent_run` cites the same URLs. */
const SEARCH_SOURCES: SearchSource[] = [
    {
        title: "Grid-scale battery installations hit a record third quarter",
        url: "https://www.reuters.com/business/energy/grid-scale-battery-installations-record-third-quarter-2026-11-19/",
        publishedDate: "2026-11-19T14:32:00.000Z",
        author: "Valerie Volcovici",
        image: "https://picsum.photos/seed/mcp-battery-1/800/450",
        highlights: [
            "Utilities added 14.2 GW of grid-scale storage in the third quarter, the largest quarterly build on record, according to trade group data published on Tuesday.",
            "Developers said four-hour lithium-iron-phosphate systems accounted for most of the added capacity as pack prices fell below $180 per kilowatt-hour.",
        ],
    },
    {
        title: "Four-hour lithium-iron-phosphate systems become the default for peak demand",
        url: "https://spectrum.ieee.org/lithium-iron-phosphate-grid-storage",
        publishedDate: "2026-11-18T09:10:00.000Z",
        author: "Benjamin Sutherland",
        image: "https://picsum.photos/seed/mcp-battery-2/800/450",
        highlights: [
            "The shift to LFP chemistry removed the cobalt supply constraint that limited earlier grid projects and pushed cycle life past 8,000 full cycles.",
            "System integrators now ship a fully assembled four-hour block from the factory, cutting site work from months to weeks.",
        ],
    },
    {
        title: "Battery storage and the evening peak: 2026 data",
        url: "https://www.eia.gov/todayinenergy/detail.php?id=fixture-batteries",
        publishedDate: "2026-11-17T00:00:00.000Z",
        author: "U.S. Energy Information Administration",
        highlights: [
            "Storage discharged a record 22 GW into the evening peak in the largest U.S. market this summer, up from 9 GW two years earlier.",
            "Four-hour systems supplied roughly 12% of demand between 7 p.m. and 9 p.m. on the highest-load days.",
        ],
    },
    {
        title: "The interconnection queue is still the bottleneck for storage",
        url: "https://www.utilitydive.com/news/interconnection-queue-storage-bottleneck/",
        publishedDate: "2026-11-20T11:05:00.000Z",
        author: "Robert Walton",
        highlights: [
            "A battery can be built in about eighteen months, but connecting it to the bulk grid can take a decade in several regions.",
            "Developers are siting projects next to retiring coal plants, where the interconnection already exists and the switchyard can be reused.",
        ],
    },
    {
        title: "Fast frequency response markets pay batteries for speed",
        url: "https://www.ferc.gov/news-events/news/fast-frequency-response-markets-batteries",
        publishedDate: "2026-11-16T16:20:00.000Z",
        author: "Federal Energy Regulatory Commission",
        highlights: [
            "Grid operators paid storage providers more than $1.2 billion for fast frequency response last year, a service batteries provide faster than thermal plants.",
            "The payments give storage a second revenue stream alongside energy arbitrage, improving project economics.",
        ],
    },
    {
        title: "Second-life electric-vehicle batteries find a grid role",
        url: "https://www.nature.com/articles/d41586-026-01234-5",
        publishedDate: "2026-11-15T07:30:00.000Z",
        author: "Sarah Zhang",
        image: "https://picsum.photos/seed/mcp-battery-6/800/450",
        highlights: [
            "Repurposed vehicle packs retain 70% to 80% of their original capacity and can serve stationary storage for another decade.",
            "Researchers said testing and grading remain the main cost, not the cells themselves.",
        ],
    },
    {
        title: "What 15-year capacity contracts mean for storage developers",
        url: "https://www.ft.com/content/8c1f0b3e-storage-contracts",
        publishedDate: "2026-11-14T06:45:00.000Z",
        author: "Leslie Hook",
        highlights: [
            "Utilities are signing longer capacity contracts, giving developers the revenue certainty needed to finance projects at lower cost.",
            "The contracts also shift performance risk to the operator, with penalties for missing availability targets.",
        ],
    },
    {
        title: "Grid storage costs fall below $180 per kilowatt-hour",
        url: "https://www.energy.gov/eere/articles/grid-storage-costs-fall-below-180",
        publishedDate: "2026-11-13T13:10:00.000Z",
        author: "U.S. Department of Energy",
        image: "https://picsum.photos/seed/mcp-battery-8/800/450",
        highlights: [
            "Cell manufacturing scaled up faster than demand, pushing prices down across every chemistry.",
            "Analysts expect four-hour systems to supply roughly 12% of evening demand in the largest markets by 2030.",
        ],
    },
];

function webSearchText(): string {
    return SEARCH_SOURCES.map((source) => {
        const published = source.publishedDate ?? "N/A";
        const author = source.author ?? "N/A";
        const highlights = source.highlights.join("\n\n...\n\n");
        return `Title: ${source.title}\nURL: ${source.url}\nPublished: ${published}\nAuthor: ${author}\nHighlights:\n${highlights}`;
    }).join("\n\n---\n\n");
}

type NewsSeed = [title: string, domain: string, section: string, author: string];

const NEWS_SEEDS: NewsSeed[] = [
    ["Grid-scale battery installations hit a record third quarter", "reuters.com", "business/energy", "Valerie Volcovici"],
    ["BepiColombo finally reaches Mercury after eight-year odyssey", "nature.com", "articles", "Alexandra Witze"],
    ["OpenAI's new reasoning model cuts inference costs by half", "techcrunch.com", "2026/11", "Sarah Perez"],
    ["The Fed holds steady and flags one more move this year", "wsj.com", "economy", "Nick Timiraos"],
    ["England run up record win over New Zealand at Twickenham", "bbc.com", "sport/rugby-union", "Rugby Union Correspondent"],
    ["A single-dose malaria vaccine clears phase 3", "statnews.com", "2026/11", "Helen Branswell"],
    ["Europe's offshore wind buildout slows as costs climb", "ft.com", "content", "Leslie Hook"],
    ["Apple's private cloud compute expands to third-party apps", "theverge.com", "2026/11", "Tom Warren"],
    ["Marathon record falls again in ideal conditions", "espn.com", "olympics", "Juliet Macur"],
    ["Inflation cools to 2.4% as shelter costs finally ease", "bloomberg.com", "news", "Colby Smith"],
    ["James Webb spots water vapor around a rocky world", "nasa.gov", "news", "NASA Webb Mission Team"],
    ["A museum returns a disputed artifact after decades", "nytimes.com", "2026/11", "Maria Cramer"],
    ["Humanoid robot startup books its first thousand-unit order", "wired.com", "story", "Will Knight"],
    ["The IEA raises its 2027 renewables forecast again", "theguardian.com", "environment", "Fiona Harvey"],
    ["A last-second three-pointer caps a 20-point comeback", "espn.com", "nba", "Shams Charania"],
    ["Physicists observe a long-sought quasiparticle", "science.org", "content", "Dennis Normile"],
    ["Airlines add routes ahead of the holiday season", "usatoday.com", "story", "Associated Press"],
    ["Gene therapy restores hearing in a small trial", "nature.com", "articles", "Sarah Zhang"],
    ["The Premier League adopts semi-automated offside technology", "theathletic.com", "news", "David Ornstein"],
    ["Cities test curbside charging for residents without driveways", "insideclimatenews.org", "news", "Emily Pontecorvo"],
];

function buildNewsResults(): JsonObject[] {
    const now = Date.now();
    return NEWS_SEEDS.map(([title, domain, section, author], index) => {
        const slug = title
            .toLowerCase()
            .replace(/[^a-z0-9]+/g, "-")
            .replace(/^-+|-+$/g, "")
            .slice(0, 64);
        const result: JsonObject = {
            id: `fx-news-${index + 1}`,
            url: `https://www.${domain}/${section}/2026/11/${slug}-${index + 1}`,
            publishedDate: new Date(now - index * 2.1 * 60 * 60 * 1000).toISOString(),
            author,
            title,
            favicon: faviconFor(domain),
            summary: `${title}. The report covers the timeline, the people involved, and what happens next.`,
            highlights: [
                title,
                "The report covers the timeline, the people involved, and what happens next.",
            ],
        };
        if (index % 6 !== 0) {
            result.image = `https://picsum.photos/seed/fx-news-${index + 1}/800/450`;
        }
        return result;
    });
}

function advancedSearchText(category: string | undefined): string {
    const results = category === "news"
        ? buildNewsResults()
        : SEARCH_SOURCES.map((source, index) => ({
            id: `fx-search-${index + 1}`,
            url: source.url,
            publishedDate: source.publishedDate,
            author: source.author,
            image: source.image,
            favicon: faviconFor(new URL(source.url).host.replace(/^www\./, "")),
            title: source.title,
            highlights: source.highlights,
        }));
    return JSON.stringify({
        requestId: "fx-mcp",
        resolvedSearchType: "",
        searchTime: 42.5,
        results,
    });
}

// ---------------------------------------------------------------------------
// Agent run fixtures
// ---------------------------------------------------------------------------

const AGENT_ANSWER = `# Grid-scale batteries have become the default answer to peak demand

Four-hour lithium-iron-phosphate systems now cost about $175 per kilowatt-hour, and utilities are signing 15-year capacity contracts instead of one-off procurements [1][2]. The economics changed first, and the engineering followed [3].

## Why storage wins at the peak

- Cell manufacturing scaled up faster than demand, pushing prices down across every chemistry [4].
- Grid operators began paying storage for fast frequency response, a service batteries provide faster than thermal plants [5].
- Developers site projects next to retiring coal plants, where interconnection already exists [6].

## What still limits deployment

Transmission is the bottleneck: a battery can be built in about eighteen months, while a new line can take a decade [7].

| Metric | 2020 | 2026 |
| --- | --- | --- |
| Installed four-hour cost | $420/kWh | $175/kWh |
| Typical build time | 24 months | 14 months |
| Contract length | 5 years | 15 years |

A rough revenue model for a two-hour system looks like this:

\`\`\`python
def daily_revenue(power_mw, spread, cycles=1.0):
    energy_mwh = power_mw * 2
    return energy_mwh * spread * cycles

print(daily_revenue(power_mw=100, spread=85, cycles=1.3))
\`\`\`

The remaining question is how quickly grids can connect storage, not whether storage wins the evening peak [8].`;

const AGENT_PLAIN_TEXT =
    "Grid-scale batteries now supply roughly 12% of evening demand in the largest markets, and four-hour systems cost about $175 per kilowatt-hour.";

const AGENT_RELATED = [
    "How do four-hour and two-hour systems compare on cost per cycle?",
    "Which markets pay the most for fast frequency response?",
    "What happens to battery revenue after solar saturates a grid?",
];

const AGENT_SOURCES = SEARCH_SOURCES.map((source) => ({ url: source.url, title: source.title }));

type AgentScenario = "normal" | "error" | "slow" | "plain";

type AgentRun = {
    id: string;
    scenario: AgentScenario;
    effort: string;
    createdAt: number;
    /** How many resume calls still return `status: "running"`. */
    roundsLeft: number;
    sourceCount: number;
};

function agentScenario(query: string): AgentScenario {
    if (query.includes("fixture:error")) return "error";
    if (query.includes("fixture:slow")) return "slow";
    if (query.includes("fixture:plain")) return "plain";
    return "normal";
}

function roundsForEffort(effort: string): number {
    switch (effort) {
        case "high":
        case "xhigh":
        case "ultra":
        case "auto":
            return 2;
        case "minimal":
            return 0;
        default:
            return 1;
    }
}

function agentEnvelope(payload: JsonObject, isError = false): JsonObject {
    const envelope: JsonObject = {
        content: [{ type: "text", text: JSON.stringify(payload) }],
        structuredContent: payload,
    };
    if (isError) envelope.isError = true;
    return envelope;
}

function runningPackage(run: AgentRun): JsonObject {
    return {
        success: true,
        id: run.id,
        status: "running",
        outputReady: false,
        message:
            `The Agent run is still active. Call agent_run again with runId=${run.id} to continue waiting; ` +
            "do not create a replacement run or cancel it unless the user explicitly requests cancellation.",
    };
}

function grounding(citations: { url: string; title: string }[]): JsonObject[] {
    return [{ field: "answer", citations, confidence: "high" }];
}

function completedPackage(run: AgentRun): JsonObject {
    if (run.scenario === "plain") {
        return {
            success: true,
            id: run.id,
            status: "completed",
            outputReady: true,
            output: {
                text: AGENT_PLAIN_TEXT,
                grounding: grounding(AGENT_SOURCES.slice(0, 3)),
            },
            stopReason: "completed",
            usage: { agentComputeUnits: 0.4, searches: 3 },
            costDollars: { total: 0.025, agentCompute: 0.025 },
        };
    }
    return {
        success: true,
        id: run.id,
        status: "completed",
        outputReady: true,
        output: {
            text: "Grid-scale batteries are now the cheapest way to meet evening peak demand.",
            structured: {
                answer: AGENT_ANSWER,
                sources: AGENT_SOURCES,
                relatedQuestions: AGENT_RELATED,
            },
            grounding: grounding(AGENT_SOURCES.slice(0, 3)),
        },
        stopReason: "schema_satisfied",
        usage: { agentComputeUnits: 0.4, searches: 3 },
        costDollars: { total: 0.025, agentCompute: 0.025 },
    };
}

function failedPackage(runId: string): JsonObject {
    return {
        success: false,
        id: runId,
        status: "failed",
        outputReady: false,
        stopReason: "error",
        error: {
            type: "SERVER_ERROR",
            code: "SERVER_ERROR",
            message: "Upstream model failed",
        },
    };
}

// ---------------------------------------------------------------------------
// MCP tool catalog (shaped like mcp.exa.ai; agent_run is source-derived)
// ---------------------------------------------------------------------------

const WEB_SEARCH_TOOL: JsonObject = {
    name: "web_search_exa",
    title: "Web Search",
    description:
        "Search the web for any topic and get clean, ready-to-use content.\n\n" +
        "Best for: Finding current information, news, facts, people, companies, or answering questions about any topic.\n" +
        "Returns: Clean text content from top search results.",
    inputSchema: {
        type: "object",
        properties: {
            query: {
                type: "string",
                minLength: 1,
                description:
                    "Natural language search query. Should be a semantically rich description of the ideal page, not just keywords.",
            },
            numResults: {
                type: "number",
                description: "Number of search results to return (default: 10).",
            },
            objective: {
                type: "string",
                minLength: 1,
                maxLength: 4096,
                description:
                    "Goal for this search turn; say which documents should rank first, which should be excluded, and what specific facts or figures to pull from them.",
            },
        },
        required: ["query", "objective"],
        additionalProperties: false,
        $schema: "http://json-schema.org/draft-07/schema#",
    },
};

const WEB_FETCH_TOOL: JsonObject = {
    name: "web_fetch_exa",
    title: "Web Fetch",
    description:
        "Read a webpage's full content as clean markdown. Use after web_search_exa when highlights are insufficient.",
    inputSchema: {
        type: "object",
        properties: {
            urls: {
                type: "array",
                items: { type: "string" },
                description: "URLs to read. Batch multiple URLs in one call.",
            },
            maxCharacters: {
                type: "number",
                minimum: 1,
                description: "Maximum characters to extract per page (default: 3000)",
            },
        },
        required: ["urls"],
        additionalProperties: false,
        $schema: "http://json-schema.org/draft-07/schema#",
    },
};

const ADVANCED_SEARCH_TOOL: JsonObject = {
    name: "web_search_advanced_exa",
    title: "Advanced Web Search",
    description:
        "Advanced web search with full control over filters, domains, dates, and content options.\n\n" +
        "Best for: category-scoped news feeds and date-bounded searches.",
    inputSchema: {
        type: "object",
        properties: {
            query: { type: "string", minLength: 1, description: "Search query." },
            numResults: { type: "number", description: "Number of results (1-100, default: 10)." },
            type: {
                type: "string",
                enum: ["auto", "lite", "fast", "instant"],
                description: "Search type. 'auto' is the default and supports every parameter.",
            },
            category: {
                type: "string",
                description: "A data category to focus on, such as 'news', 'company' or 'people'.",
            },
            includeDomains: { type: "array", items: { type: "string" } },
            excludeDomains: { type: "array", items: { type: "string" } },
            startPublishedDate: { type: "string", description: "ISO 8601 lower bound on published date." },
            endPublishedDate: { type: "string", description: "ISO 8601 upper bound on published date." },
            enableHighlights: { type: "boolean" },
            highlightsMaxCharacters: { type: "number" },
            textMaxCharacters: { type: "number" },
            userLocation: { type: "string" },
        },
        required: ["query"],
        additionalProperties: true,
        $schema: "http://json-schema.org/draft-07/schema#",
    },
};

const AGENT_RUN_TOOL: JsonObject = {
    name: "agent_run",
    title: "Run Exa Agent",
    description:
        "Start or resume an Exa Agent run for multi-step research, list-building, or enrichment. " +
        "Long-running: returns a run ID; resume with runId when the tool reports the run is still running. " +
        "An interrupted tool call is not an explicit cancellation request.",
    inputSchema: {
        type: "object",
        properties: {
            query: {
                type: "string",
                minLength: 1,
                description: "Natural-language research or enrichment objective. Provide query or runId, not both.",
            },
            runId: {
                type: "string",
                pattern: "^agent_run_",
                description: "ID returned by an earlier call. Use it to check or continue waiting for the same run.",
            },
            systemPrompt: { type: "string", description: "System-level guidance for the Agent." },
            outputSchema: {
                type: "object",
                additionalProperties: {},
                description: "JSON Schema describing the desired research output.",
            },
            input: {
                type: "object",
                properties: {
                    data: { type: "array", items: { type: "object", additionalProperties: {} } },
                    exclusion: { type: "array", items: { type: "object", additionalProperties: {} } },
                },
                additionalProperties: false,
            },
            dataSources: {
                type: "array",
                items: {
                    type: "object",
                    properties: { provider: { type: "string", minLength: 1 } },
                    required: ["provider"],
                    additionalProperties: false,
                },
                maxItems: 5,
            },
            previousRunId: { type: "string", pattern: "^agent_run_" },
            effort: {
                type: "string",
                enum: ["minimal", "low", "medium", "high", "xhigh", "ultra", "auto"],
                description: "Agent effort level. Defaults to low.",
            },
            budget: {
                type: "object",
                properties: {
                    maxCostDollars: { type: "number" },
                    maxDurationSeconds: { type: "integer" },
                },
                additionalProperties: false,
            },
        },
        additionalProperties: false,
        $schema: "http://json-schema.org/draft-07/schema#",
    },
    annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: true,
    },
    execution: { taskSupport: "forbidden" },
    outputSchema: {
        type: "object",
        properties: {
            success: { type: "boolean" },
            id: { type: "string" },
            status: { type: "string", enum: ["completed", "running", "failed", "cancelled"] },
            outputReady: { type: "boolean" },
            message: { type: "string" },
            output: {
                type: "object",
                properties: {
                    text: { type: "string" },
                    structured: { type: "object", additionalProperties: {} },
                    grounding: { type: "array", items: { type: "object", additionalProperties: {} } },
                },
                additionalProperties: false,
            },
            error: { type: "object", additionalProperties: {} },
            stopReason: { type: "string" },
            usage: { type: "object", additionalProperties: {} },
            costDollars: { type: "object", additionalProperties: {} },
        },
        required: ["success", "id", "status", "outputReady"],
        additionalProperties: false,
    },
};

const TOOL_CATALOG: Record<string, JsonObject> = {
    web_search_exa: WEB_SEARCH_TOOL,
    web_fetch_exa: WEB_FETCH_TOOL,
    web_search_advanced_exa: ADVANCED_SEARCH_TOOL,
    agent_run: AGENT_RUN_TOOL,
};

const DEFAULT_TOOL_ORDER = ["web_search_exa", "web_fetch_exa", "agent_run"];

function toolsForRequest(url: URL): JsonObject[] {
    const requested = url.searchParams.get("tools");
    if (!requested) {
        return DEFAULT_TOOL_ORDER.map((name) => TOOL_CATALOG[name]);
    }
    const tools: JsonObject[] = [];
    for (const rawName of requested.split(",")) {
        const name = rawName.trim();
        const tool = TOOL_CATALOG[name];
        if (name && tool) tools.push(tool);
    }
    return tools;
}

function initializeResult(): JsonObject {
    return {
        protocolVersion: "2025-06-18",
        capabilities: {
            tools: { listChanged: true },
            prompts: { listChanged: true },
            resources: { listChanged: true },
        },
        serverInfo: {
            name: "exa-search-server",
            title: "Exa",
            version: "3.5.1-fixture",
            description: "Official Exa MCP fixture for searchapk: web search, content fetching, and multi-step research.",
            websiteUrl: "https://exa.ai",
        },
        instructions:
            "Only use tools returned by tools/list. Use web_search_exa to find relevant pages, " +
            "web_fetch_exa for full page content, and agent_run for multi-step research.",
    };
}

// ---------------------------------------------------------------------------
// JSON-RPC / SSE helpers
// ---------------------------------------------------------------------------

function rpcResult(id: unknown, result: JsonObject): JsonObject {
    return { jsonrpc: "2.0", id, result };
}

function rpcError(id: unknown, code: number, message: string, data?: JsonObject): JsonObject {
    const error: JsonObject = { code, message };
    if (data) error.data = data;
    return { jsonrpc: "2.0", id, error };
}

function progressNotification(token: string | undefined, progress: number, message: string): JsonObject | null {
    if (!token) return null;
    return {
        jsonrpc: "2.0",
        method: "notifications/progress",
        params: { progressToken: token, progress, message },
    };
}

function mcpSseOptions(sessionId: string | null): {
    eventName: string;
    headers: Record<string, string>;
} {
    return {
        eventName: "message",
        headers: sessionId ? { "Mcp-Session-Id": sessionId } : {},
    };
}

function unauthorizedResponse(): Response {
    return new Response(
        JSON.stringify({
            jsonrpc: "2.0",
            error: {
                code: -32000,
                message: "The access token is invalid or expired. Refresh or re-authenticate.",
            },
            id: null,
        }),
        {
            status: 401,
            headers: {
                "content-type": "application/json; charset=utf-8",
                "www-authenticate":
                    'Bearer error="invalid_token", error_description="The access token is invalid or expired."',
            },
        },
    );
}

// ---------------------------------------------------------------------------
// Route group: /mcp-host
// ---------------------------------------------------------------------------

export function createMcpRoutes(auth: FixtureAuth): RouteGroup {
    const runs = new Map<string, AgentRun>();

    function agentRunResponse(
        req: Request,
        url: URL,
        id: unknown,
        args: JsonObject,
        progressToken: string | undefined,
        sessionId: string | null,
    ): Response {
        const runId = typeof args.runId === "string" ? args.runId : "";
        if (runId) {
            const run = runs.get(runId);
            logRequest(
                "POST",
                url.pathname,
                `mcp:tools/call:agent_run:resume:${runId}:${run?.scenario ?? "unknown"}`,
            );
            return sseResponse(
                req,
                async (write, isClosed) => {
                    await Bun.sleep(200);
                    if (isClosed()) return;
                    if (!run) {
                        await write(rpcResult(id, agentEnvelope(failedPackage(runId), true)));
                        return;
                    }
                    run.sourceCount += 2;
                    const notification = progressNotification(
                        progressToken,
                        run.sourceCount,
                        `working · ${run.sourceCount + 1} tool calls · ${run.sourceCount + 2} sources · latest: ${run.sourceCount + 2} sources found`,
                    );
                    if (notification) await write(notification);
                    await Bun.sleep(300);
                    if (isClosed()) return;

                    if (run.scenario === "slow" && Date.now() - run.createdAt < SLOW_RUNNING_MS) {
                        await write(rpcResult(id, agentEnvelope(runningPackage(run))));
                        return;
                    }
                    if (run.scenario !== "slow" && run.roundsLeft > 0) {
                        run.roundsLeft -= 1;
                        await write(rpcResult(id, agentEnvelope(runningPackage(run))));
                        return;
                    }
                    runs.delete(run.id);
                    await write(rpcResult(id, agentEnvelope(completedPackage(run))));
                },
                mcpSseOptions(sessionId),
            );
        }

        const query = typeof args.query === "string" ? args.query : "";
        const scenario = agentScenario(query);
        const effort = typeof args.effort === "string" ? args.effort : "low";
        const run: AgentRun = {
            id: `agent_run_fx${base36Id()}`,
            scenario,
            effort,
            createdAt: Date.now(),
            roundsLeft: roundsForEffort(effort),
            sourceCount: 0,
        };
        logRequest(
            "POST",
            url.pathname,
            `mcp:tools/call:agent_run:create:${scenario}:effort=${effort}`,
        );

        return sseResponse(
            req,
            async (write, isClosed) => {
                const messages = [
                    `run ${run.id} queued`,
                    `run ${run.id} started`,
                    "working · 0 tool calls · 1 source · latest: 1 sources found",
                    "working · 0 tool calls · 2 sources · latest: 2 sources found",
                    "working · 0 tool calls · 3 sources · latest: 3 sources found",
                ];
                for (let index = 0; index < messages.length; index += 1) {
                    await Bun.sleep(400);
                    if (isClosed()) return;
                    const notification = progressNotification(progressToken, index + 1, messages[index]);
                    if (notification) await write(notification);
                }
                if (isClosed()) return;
                if (scenario === "error") {
                    await write(rpcResult(id, agentEnvelope(failedPackage(run.id), true)));
                    return;
                }
                runs.set(run.id, run);
                await write(rpcResult(id, agentEnvelope(runningPackage(run))));
            },
            mcpSseOptions(sessionId),
        );
    }

    function toolResult(
        req: Request,
        url: URL,
        id: unknown,
        name: string,
        args: JsonObject,
        progressToken: string | undefined,
        sessionId: string | null,
    ): Response {
        if (name === "agent_run") {
            return agentRunResponse(req, url, id, args, progressToken, sessionId);
        }

        let text: string | null = null;
        if (name === "web_search_exa") {
            text = webSearchText();
        } else if (name === "web_search_advanced_exa") {
            const category = typeof args.category === "string" ? args.category : undefined;
            text = advancedSearchText(category);
        } else if (name === "web_fetch_exa") {
            text = "# Fixture page\n\nThis page is served by the searchapk fixture MCP server.";
        }

        if (text === null) {
            logRequest("POST", url.pathname, `mcp:tools/call:unknown:${name}`);
            return sseResponse(
                req,
                async (write) => {
                    await write(
                        rpcError(id, -32602, `Unknown tool: ${name}`, {
                            availableTools: toolsForRequest(url).map((tool) => tool.name),
                        }),
                    );
                },
                mcpSseOptions(sessionId),
            );
        }

        const label = name === "web_search_advanced_exa"
            ? `${name}:${typeof args.category === "string" ? args.category : "web"}`
            : name;
        logRequest("POST", url.pathname, `mcp:tools/call:${label}`);
        return sseResponse(
            req,
            async (write) => {
                await write(rpcResult(id, { content: [{ type: "text", text }] }));
            },
            mcpSseOptions(sessionId),
        );
    }

    async function handle({ req, url }: RouteContext): Promise<Response> {
        const method = req.method.toUpperCase();
        if (url.pathname !== MCP_PATH) {
            logRequest(method, url.pathname, "mcp:not-found");
            return new Response(
                JSON.stringify({ jsonrpc: "2.0", error: { code: -32601, message: "Not found" }, id: null }),
                { status: 404, headers: { "content-type": "application/json; charset=utf-8" } },
            );
        }
        if (method !== "POST") {
            logRequest(method, url.pathname, "mcp:method-not-allowed");
            return new Response(
                JSON.stringify({ jsonrpc: "2.0", error: { code: -32600, message: "POST required" }, id: null }),
                { status: 405, headers: { "content-type": "application/json; charset=utf-8" } },
            );
        }

        const authorization = req.headers.get("authorization") ?? "";
        const token = authorization.toLowerCase().startsWith("bearer ")
            ? authorization.slice("bearer ".length).trim()
            : "";
        if (!token || !auth.isValidAccessToken(token)) {
            logRequest("POST", url.pathname, "mcp:unauthorized");
            return unauthorizedResponse();
        }

        const raw = await req.text();
        let message: JsonObject;
        try {
            const parsed = JSON.parse(raw);
            if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) throw new Error("not an object");
            message = parsed as JsonObject;
        } catch {
            logRequest("POST", url.pathname, "mcp:parse-error");
            return new Response(
                JSON.stringify({ jsonrpc: "2.0", error: { code: -32700, message: "Parse error" }, id: null }),
                { status: 400, headers: { "content-type": "application/json; charset=utf-8" } },
            );
        }

        const id = message.id;
        const rpcMethod = typeof message.method === "string" ? message.method : "";
        const params = typeof message.params === "object" && message.params !== null
            ? (message.params as JsonObject)
            : {};
        const incomingSession = req.headers.get("mcp-session-id");

        if (rpcMethod === "initialize") {
            const sessionId = `mcp_fx_${base36Id()}`;
            logRequest("POST", url.pathname, "mcp:initialize");
            return sseResponse(
                req,
                async (write) => {
                    await write(rpcResult(id, initializeResult()));
                },
                mcpSseOptions(sessionId),
            );
        }

        if (rpcMethod === "notifications/initialized") {
            logRequest("POST", url.pathname, "mcp:initialized");
            return new Response(null, {
                status: 202,
                headers: incomingSession ? { "Mcp-Session-Id": incomingSession } : {},
            });
        }

        if (rpcMethod === "tools/list") {
            const tools = toolsForRequest(url);
            logRequest(
                "POST",
                url.pathname,
                `mcp:tools/list:${url.searchParams.get("tools") ?? "default"}`,
            );
            return sseResponse(
                req,
                async (write) => {
                    await write(rpcResult(id, { tools }));
                },
                mcpSseOptions(incomingSession),
            );
        }

        if (rpcMethod === "tools/call") {
            const name = typeof params.name === "string" ? params.name : "";
            const args = typeof params.arguments === "object" && params.arguments !== null
                ? (params.arguments as JsonObject)
                : {};
            const meta = typeof params._meta === "object" && params._meta !== null
                ? (params._meta as JsonObject)
                : {};
            const progressToken = typeof meta.progressToken === "string" ? meta.progressToken : undefined;
            return toolResult(req, url, id, name, args, progressToken, incomingSession);
        }

        if (rpcMethod === "notifications/cancelled") {
            // Logged only, like exa-mcp-server: a cancelled agent_run call stops waiting, the run goes on.
            const requestId = typeof params.requestId === "string" || typeof params.requestId === "number"
                ? String(params.requestId)
                : "(missing)";
            const reason = typeof params.reason === "string" ? params.reason : "";
            logRequest("POST", url.pathname, `mcp:cancelled:request=${requestId}:reason=${JSON.stringify(reason)}`);
            return new Response(null, {
                status: 202,
                headers: incomingSession ? { "Mcp-Session-Id": incomingSession } : {},
            });
        }

        if (rpcMethod.startsWith("notifications/")) {
            logRequest("POST", url.pathname, `mcp:notification:${rpcMethod}`);
            return new Response(null, {
                status: 202,
                headers: incomingSession ? { "Mcp-Session-Id": incomingSession } : {},
            });
        }

        logRequest("POST", url.pathname, `mcp:unknown-method:${rpcMethod || "(missing)"}`);
        return sseResponse(
            req,
            async (write) => {
                await write(rpcError(id, -32601, `Method not found: ${rpcMethod || "(missing)"}`));
            },
            mcpSseOptions(incomingSession),
        );
    }

    return { prefix: "/mcp-host", handle };
}

/** Stable-ish random suffix for run and session ids. */
function base36Id(): string {
    return crypto.randomUUID().replaceAll("-", "").slice(0, 20);
}
