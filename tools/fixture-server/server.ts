#!/usr/bin/env bun
/**
 * searchapk fixture server.
 *
 * Replays spec-shaped provider responses for the `fixture` Android build type.
 * No dependencies: `bun tools/fixture-server/server.ts [--port 8787]`, binds
 * 0.0.0.0 so the Android emulator can reach it at http://10.0.2.2:8787.
 *
 * Route groups (the fixture build rewrites hosts to these prefixes):
 *   https://api.exa.ai            -> /api
 *   https://mcp.exa.ai            -> /mcp-host
 *   https://auth.exa.ai           -> /auth
 *   https://api.parallel.ai       -> /parallel-api
 *   https://platform.parallel.ai  -> /parallel-auth
 *   https://api.search.brave.com  -> /brave-api
 *
 * Every API group requires the key `fixture-key` in the provider's own header.
 */

import {
    API_KEY,
    DEFAULT_PORT,
    REQUEST_ID,
    apiKeyFrom,
    errorResponse,
    jsonResponse,
    logRequest,
    readJsonObject,
    sseResponse,
    type JsonObject,
    type RouteContext,
    type RouteGroup,
} from "./shared.ts";
import { FixtureAuth, createAuthRoutes } from "./oauth.ts";
import { createMcpRoutes } from "./mcp.ts";
import { createParallelRoutes } from "./parallel.ts";
import { createBraveRoutes } from "./brave.ts";

const DEFAULT_PUBLIC_BASE = "http://10.0.2.2:8787";
const DEFAULT_ACCESS_TTL_SECONDS = 3600;

// ---------------------------------------------------------------------------
// Answer fixtures
// ---------------------------------------------------------------------------

const FULL_ANSWER = `# Grid-scale batteries are becoming the default answer to peak demand

Utilities used to treat battery storage as a pilot project. In 2026 the picture is different: storage is now the fastest technology to deploy when a grid needs more capacity at the evening peak, and the order books at the largest suppliers are sold out into 2028 [1]. The economics changed first, and the engineering followed [2][3].

## Why the economics flipped

The cost of a four-hour lithium-iron-phosphate system fell below $180 per kilowatt-hour at the pack level this year, while gas peakers stayed exposed to volatile fuel prices [4]. At the same time, grid operators began paying storage for fast frequency response, a service that batteries provide faster than any thermal plant [5].

Three forces are doing most of the work:

- Cell manufacturing scaled up faster than demand, pushing prices down across every chemistry [6].
- Interconnection queues now treat storage as a modular resource, which shortens the review path [7].
- Utilities are signing 15-year capacity contracts instead of one-off procurements [8].

The [Energy Information Administration](https://www.eia.gov/todayinenergy/) publishes the monthly build numbers, and the trend line is hard to argue with [2].

## What still limits deployment

Transmission is the bottleneck. A battery can be built in eighteen months, but the line that connects it to the bulk grid can take a decade. Developers have responded by siting projects next to retiring coal plants, where the interconnection already exists.

| Metric | 2020 | 2026 |
| --- | --- | --- |
| Installed four-hour cost | $420/kWh | $175/kWh |
| Typical build time | 24 months | 14 months |
| Contract length | 5 years | 15 years |

A rough model of the arbitrage revenue for a two-hour system looks like this:

\`\`\`python
def daily_revenue(power_mw, spread, cycles=1.0):
    energy_mwh = power_mw * 2
    return energy_mwh * spread * cycles

print(daily_revenue(power_mw=100, spread=85, cycles=1.3))
\`\`\`

The remaining question is not whether storage wins at the peak, but how quickly the grid can connect it. Analysts now expect four-hour systems to supply roughly 12% of evening demand in the largest markets by 2030 [5][1].`;

const SHORT_ANSWER =
    "Battery storage has become the cheapest way to meet evening peak demand, with installed costs near $175 per kilowatt-hour and typical projects built in about fourteen months.";

// Only the https link may open; the app must refuse the file: and intent: links.
const LINKS_ANSWER =
    "Read the [grid operator's summary](https://www.eia.gov/todayinenergy/), then the [full report](file:///sdcard/Download/report.pdf) or the [companion app](intent://report#Intent;scheme=https;package=com.example.reports;end).";

const FOLLOW_UP_QUESTIONS = [
    "How do four-hour and two-hour systems compare on cost per cycle?",
    "Which markets pay the most for fast frequency response?",
    "What happens to battery revenue after solar saturates a grid?",
];

type Citation = {
    title: string;
    url: string;
    publishedDate: string;
    author: string;
    id: string;
    favicon: string;
    image?: string;
};

function faviconFor(domain: string): string {
    return `https://www.google.com/s2/favicons?domain=${domain}&sz=64`;
}

const CITATIONS: Citation[] = [
    {
        title: "Small modular reactors: the state of the market",
        url: "https://world-nuclear.org/information-library/nuclear-fuel-cycle/nuclear-power-reactors/small-modular-reactors",
        publishedDate: "2026-11-18T08:00:00.000Z",
        author: "World Nuclear Association",
        id: "doc-smr-market",
        favicon: faviconFor("world-nuclear.org"),
        image: "https://picsum.photos/seed/smr-1/800/450",
    },
    {
        title: "Utilities sign first fleet orders for small modular reactors",
        url: "https://www.reuters.com/business/energy/utilities-sign-first-fleet-orders-smrs-2026-11-19/",
        publishedDate: "2026-11-19T14:32:00.000Z",
        author: "Valerie Volcovici",
        id: "doc-utilities-fleet",
        favicon: faviconFor("reuters.com"),
        image: "https://picsum.photos/seed/smr-2/800/450",
    },
    {
        title: "Design approvals accelerate as regulators standardise reviews",
        url: "https://www.neimagazine.com/news/design-approvals-accelerate-smr-2026/",
        publishedDate: "2026-11-17T09:05:00.000Z",
        author: "Nuclear Engineering International",
        id: "doc-design-approvals",
        favicon: faviconFor("neimagazine.com"),
        image: "https://picsum.photos/seed/smr-3/800/450",
    },
    {
        title: "Advanced reactors: pre-application and licensing",
        url: "https://www.nrc.gov/reactors/new-reactors/advanced.html",
        publishedDate: "2026-11-12T00:00:00.000Z",
        author: "U.S. Nuclear Regulatory Commission",
        id: "doc-nrc-advanced",
        favicon: faviconFor("nrc.gov"),
    },
    {
        title: "The SMR cost curve is finally bending",
        url: "https://spectrum.ieee.org/small-modular-reactor-costs",
        publishedDate: "2026-11-16T16:20:00.000Z",
        author: "Benjamin Sutherland",
        id: "doc-smr-cost",
        favicon: faviconFor("spectrum.ieee.org"),
        image: "https://picsum.photos/seed/smr-5/800/450",
    },
    {
        title: "Factory-built reactors move closer to bankability",
        url: "https://www.ft.com/content/8c1f0b3e-smr-bankability",
        publishedDate: "2026-11-15T06:45:00.000Z",
        author: "Leslie Hook",
        id: "doc-bankability",
        favicon: faviconFor("ft.com"),
    },
    {
        title: "Advanced nuclear projects receive new loan guarantees",
        url: "https://www.energy.gov/ne/articles/advanced-nuclear-projects-loan-guarantees",
        publishedDate: "2026-11-14T13:10:00.000Z",
        author: "U.S. Department of Energy",
        id: "doc-loan-guarantees",
        favicon: faviconFor("energy.gov"),
    },
    {
        title: "The nuclear order book is filling up",
        url: "https://www.economist.com/science-and-technology/2026/11/20/the-nuclear-order-book-is-filling-up",
        publishedDate: "2026-11-20T10:00:00.000Z",
        author: "The Economist",
        id: "doc-order-book",
        favicon: faviconFor("economist.com"),
        image: "https://picsum.photos/seed/smr-8/800/450",
    },
];

// ---------------------------------------------------------------------------
// Search fixtures
// ---------------------------------------------------------------------------

type SearchProfile = {
    key: string;
    keywords: string[];
    domains: string[];
    authors: string[];
    headlines: string[];
    blurb: string;
};

const SEARCH_PROFILES: SearchProfile[] = [
    {
        key: "tech",
        keywords: [
            "ai", "artificial", "intelligence", "model", "chip", "semiconductor",
            "gpu", "robot", "software", "cloud", "cyber", "startup", "openai",
            "google", "apple", "nvidia", "tech",
        ],
        domains: ["techcrunch.com", "theverge.com", "arstechnica.com", "wired.com", "spectrum.ieee.org", "reuters.com"],
        authors: ["Sarah Perez", "Tom Warren", "Ashley Belanger", "Will Knight", "Dina Bass", "Priya Anand"],
        blurb: "The report adds detail on pricing, timelines, and the companies involved.",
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
            "energy", "climate", "battery", "solar", "wind", "reactor", "nuclear",
            "grid", "emission", "oil", "gas", "renewable", "hydrogen", "carbon",
        ],
        domains: ["reuters.com", "bloomberg.com", "eia.gov", "theguardian.com", "insideclimatenews.org", "ft.com"],
        authors: ["Valerie Volcovici", "Akshat Rathi", "Fiona Harvey", "Emily Pontecorvo", "Leslie Hook", "Jennifer Dlouhy"],
        blurb: "Developers and utilities describe what the numbers mean for projects already under construction.",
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
            "market", "stock", "bank", "inflation", "economy", "fed", "rate",
            "earnings", "ipo", "finance", "trade", "dollar", "investor", "bond",
        ],
        domains: ["wsj.com", "ft.com", "reuters.com", "bloomberg.com", "cnbc.com", "economist.com"],
        authors: ["Nick Timiraos", "Colby Smith", "Sam Goldfarb", "Liz Hoffman", "Matt Phillips", "Enda Curran"],
        blurb: "Traders and economists weigh how the data changes the outlook for the next quarter.",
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
        authors: ["Jeff Passan", "David Ornstein", "Shams Charania", "Juliet Macur", "Ken Belson", "Rory Smith"],
        blurb: "Coaches and players reacted after the final whistle, with the result already reshaping the table.",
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
        key: "science",
        keywords: [
            "health", "study", "research", "science", "vaccine", "cancer",
            "brain", "space", "nasa", "mars", "gene", "medicine", "disease",
            "climate", "physics",
        ],
        domains: ["nature.com", "science.org", "statnews.com", "nytimes.com", "bbc.com", "arstechnica.com"],
        authors: ["Helen Branswell", "Carl Zimmer", "Alexandra Witze", "Sarah Zhang", "Kenneth Chang", "Dennis Normile"],
        blurb: "The findings are preliminary, but independent researchers called the design unusually careful.",
        headlines: [
            "A large trial links sleep quality to heart risk",
            "Researchers map a key circuit behind memory formation",
            "A single-dose malaria vaccine clears phase 3",
            "James Webb spots water vapor around a rocky world",
            "Gene therapy restores hearing in a small trial",
            "A cheap blood test detects pancreatic cancer earlier",
            "Scientists sequence the genome of a 30,000-year-old wolf",
            "NASA delays the next lunar landing to 2028",
            "Gut bacteria may explain why some diets fail",
            "A new antibiotic shows promise against resistant strains",
            "Physicists observe a long-sought quasiparticle",
            "Climate change is shifting the timing of bird migration",
            "A wearable sensor tracks blood pressure continuously",
            "Regulators clear the first CRISPR treatment for a second disease",
            "Deep-sea mapping reveals a massive coral reef",
            "A common painkiller shows an unexpected immune effect",
            "Researchers build a battery that runs on seawater",
            "The flu vaccine's effectiveness holds up in a difficult season",
            "Astronomers find a planet that may keep its atmosphere",
            "A sleep study upends advice about weekend catch-up",
        ],
    },
    {
        key: "general",
        keywords: [],
        domains: ["nytimes.com", "washingtonpost.com", "usatoday.com", "npr.org", "bbc.com", "apnews.com"],
        authors: ["Associated Press", "Maria Cramer", "Jan Hoffman", "Bill Chappell", "Sarah Mervosh", "Emily Cochrane"],
        blurb: "Local officials said more details would be released after the next public meeting.",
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

function pickProfile(query: string): SearchProfile {
    const tokens = new Set(query.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean));
    // Light plural handling: "emissions" -> "emission", "chips" -> "chip".
    for (const token of [...tokens]) {
        if (token.length > 4 && token.endsWith("s")) tokens.add(token.slice(0, -1));
    }
    for (const profile of SEARCH_PROFILES) {
        if (profile.keywords.some((keyword) => tokens.has(keyword))) {
            return profile;
        }
    }
    return SEARCH_PROFILES[SEARCH_PROFILES.length - 1];
}

function buildSearchResults(query: string): unknown[] {
    const profile = pickProfile(query);
    const now = Date.now();
    return profile.headlines.map((title, index) => {
        const domain = profile.domains[index % profile.domains.length];
        const publishedDate = new Date(
            now - (index * 3.2 + (index % 5) * 0.35) * 60 * 60 * 1000,
        ).toISOString();
        const slug = title
            .toLowerCase()
            .replace(/[^a-z0-9]+/g, "-")
            .replace(/^-+|-+$/g, "")
            .slice(0, 64);
        const result: Record<string, unknown> = {
            id: `fx-${profile.key}-${index + 1}`,
            title,
            url: `https://${domain}/news/2026/11/${slug}`,
            publishedDate,
            author: profile.authors[index % profile.authors.length],
            favicon: faviconFor(domain),
            summary: `${title}. ${profile.blurb}`,
            text: `${title}.\n\n${profile.blurb} The full report covers the timeline, the people involved, and what happens next. Analysts said the story is likely to develop over the coming weeks as more data becomes available.`,
            highlights: [
                `${title}.`,
                profile.blurb,
            ],
        };
        // A few results deliberately have no image so the UI exercises its fallback.
        if (index % 6 !== 0) {
            result.image = `https://picsum.photos/seed/${profile.key}-${index + 1}/800/450`;
        }
        return result;
    });
}

function chunkMarkdown(text: string, wordsPerChunk: number): string[] {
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

const ANSWER_SCENARIOS = ["fixture:error", "fixture:429", "fixture:402", "fixture:slow", "fixture:short", "fixture:links"] as const;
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

// ---------------------------------------------------------------------------
// Route group: /api (https://api.exa.ai)
// ---------------------------------------------------------------------------

async function handleApi({ req, url }: RouteContext): Promise<Response> {
    const method = req.method.toUpperCase();
    const pathname = url.pathname;

    if (apiKeyFrom(req) !== API_KEY) {
        logRequest(method, pathname, "unauthorized");
        return errorResponse(401, "INVALID_API_KEY", "Invalid API key");
    }

    const apiPath = pathname.slice("/api".length) || "/";

    // ApiKeyValidator checks a key with a credit-free team read.
    if (method === "GET" && apiPath === "/websets/v0/teams/me") {
        logRequest(method, pathname, "key-check");
        return jsonResponse({
            id: "team_fixture",
            object: "team",
            name: "Fixture Team",
            slug: "fixture-team",
            plan: "fixture",
            credits: { used: 0, remaining: 100000 },
            createdAt: "2026-11-01T00:00:00.000Z",
        });
    }

    // Every /api POST must carry a JSON object; a valid key with a bad body is 400.
    let body: JsonObject = {};
    if (method === "POST") {
        const parsed = await readJsonObject(req);
        if (!parsed.ok) {
            logRequest(method, pathname, "bad-request");
            return errorResponse(400, "INVALID_REQUEST_BODY", "Request body must be a JSON object");
        }
        body = parsed.value;
    }

    if (method === "POST" && apiPath === "/answer") {
        return handleAnswer(req, pathname, body);
    }
    if (method === "POST" && apiPath === "/search") {
        return handleSearch(pathname, body);
    }

    logRequest(method, pathname, "not-found");
    return errorResponse(404, "NOT_FOUND", `No fixture route for ${method} ${pathname}`);
}

async function handleAnswer(req: Request, pathname: string, body: JsonObject): Promise<Response> {
    const query = typeof body.query === "string" ? body.query : "";
    if (!query.trim()) {
        logRequest("POST", pathname, "bad-request");
        return errorResponse(400, "INVALID_REQUEST_BODY", "query is required");
    }

    const scenario = answerScenario(query);
    const model = typeof body.model === "string" ? body.model : "exa";
    const wantsStream = body.stream === true;

    if (scenario === "fixture:429") {
        logRequest("POST", pathname, "answer-429");
        return errorResponse(429, "RATE_LIMITED", "Rate limit exceeded for this API key");
    }
    if (scenario === "fixture:402") {
        logRequest("POST", pathname, "answer-402");
        return errorResponse(402, "OUT_OF_CREDITS", "The team is out of credits");
    }

    if (!wantsStream) {
        logRequest("POST", pathname, `answer-json:${scenario}:model=${model}`);
        if (body.outputSchema !== undefined) {
            return jsonResponse({
                requestId: REQUEST_ID,
                answer: { questions: FOLLOW_UP_QUESTIONS },
                citations: [],
                costDollars: { total: 0.005 },
            });
        }
        const short = scenario === "fixture:short" || scenario === "fixture:links";
        return jsonResponse({
            requestId: REQUEST_ID,
            answer: scenario === "fixture:links" ? LINKS_ANSWER : short ? SHORT_ANSWER : FULL_ANSWER,
            citations: short ? CITATIONS.slice(0, 2) : CITATIONS,
            costDollars: { total: short ? 0.004 : 0.0123 },
        });
    }

    logRequest("POST", pathname, `answer-stream:${scenario}:model=${model}`);

    const short = scenario === "fixture:short" || scenario === "fixture:links";
    const answerText = scenario === "fixture:links" ? LINKS_ANSWER : short ? SHORT_ANSWER : FULL_ANSWER;
    const citations = short ? CITATIONS.slice(0, 2) : CITATIONS;
    const deltas = chunkMarkdown(answerText, short ? 3 : 4);

    return sseResponse(req, async (write, isClosed) => {
        if (model === "exa-research") {
            // Research mode is slow to start; the UI must keep its progress state alive.
            await Bun.sleep(4000);
            if (isClosed()) return;
        }

        const emitted = scenario === "fixture:error" ? Math.min(3, deltas.length) : deltas.length;
        for (let index = 0; index < emitted; index += 1) {
            if (isClosed()) return;
            const delta = index === 0
                ? { role: "assistant", content: deltas[index] }
                : { content: deltas[index] };
            await write({
                choices: [{ index: 0, delta, finish_reason: null }],
            });
            await Bun.sleep(chunkGap(scenario, index));
        }

        if (scenario === "fixture:error") {
            await write({
                tag: "ERROR",
                payload: {
                    error: { code: 500, message: "Upstream model failed" },
                    requestId: REQUEST_ID,
                },
            });
            return;
        }

        if (isClosed()) return;
        await write({ citations });
        await Bun.sleep(scenario === "fixture:slow" ? 300 : 40);
        if (isClosed()) return;
        await write({
            costDollars: {
                total: short ? 0.004 : 0.0123,
                search: { neural: 0.007, keyword: 0.002 },
                contents: { text: 0.002, highlights: 0.001 },
            },
            requestId: REQUEST_ID,
        });
    });
}

function handleSearch(pathname: string, body: JsonObject): Response {
    const query = typeof body.query === "string" ? body.query : "";
    if (!query.trim()) {
        logRequest("POST", pathname, "bad-request");
        return errorResponse(400, "INVALID_REQUEST_BODY", "query is required");
    }

    const profile = pickProfile(query);
    logRequest("POST", pathname, `search:${profile.key}`);
    return jsonResponse({
        requestId: REQUEST_ID,
        results: buildSearchResults(query),
    });
}

function matchRouteGroup(groups: RouteGroup[], pathname: string): RouteGroup | undefined {
    return groups.find(
        (group) => pathname === group.prefix || pathname.startsWith(`${group.prefix}/`),
    );
}

// ---------------------------------------------------------------------------
// Server
// ---------------------------------------------------------------------------

function optionValue(argv: string[], name: string): string | undefined {
    for (let index = 0; index < argv.length; index += 1) {
        const arg = argv[index];
        if (arg === name) return argv[index + 1];
        if (arg.startsWith(`${name}=`)) return arg.slice(name.length + 1);
    }
    return undefined;
}

function parsePort(argv: string[]): number {
    const value = optionValue(argv, "--port");
    return value === undefined ? DEFAULT_PORT : Number(value);
}

const argv = process.argv.slice(2);
if (argv.includes("--help") || argv.includes("-h")) {
    console.log(
        "Usage: bun tools/fixture-server/server.ts " +
            "[--port 8787] [--public-base http://10.0.2.2:8787] [--access-ttl 3600]",
    );
    process.exit(0);
}

const port = parsePort(argv);
if (!Number.isInteger(port) || port < 0 || port > 65535) {
    console.error(`[fixture] invalid port: ${port}`);
    process.exit(1);
}

const publicBaseArg = optionValue(argv, "--public-base") ?? DEFAULT_PUBLIC_BASE;
const publicBase = publicBaseArg.replace(/\/+$/, "");
let publicUrl: URL;
try {
    publicUrl = new URL(publicBase);
    if (publicUrl.protocol !== "http:" && publicUrl.protocol !== "https:") {
        throw new Error("public base must be http(s)");
    }
} catch {
    console.error(`[fixture] invalid --public-base: ${publicBaseArg}`);
    process.exit(1);
}

const ttlValue = optionValue(argv, "--access-ttl");
const accessTtlSeconds = ttlValue === undefined ? DEFAULT_ACCESS_TTL_SECONDS : Number(ttlValue);
if (!Number.isInteger(accessTtlSeconds) || accessTtlSeconds <= 0) {
    console.error(`[fixture] invalid --access-ttl: ${ttlValue}`);
    process.exit(1);
}

const fixtureAuth = new FixtureAuth(accessTtlSeconds, `${publicBase}/auth`);
const ROUTE_GROUPS: RouteGroup[] = [
    { prefix: "/api", handle: handleApi },
    createMcpRoutes(fixtureAuth),
    createAuthRoutes(fixtureAuth, publicBase),
    ...createParallelRoutes(publicBase),
    createBraveRoutes(),
];

const server = Bun.serve({
    hostname: "0.0.0.0",
    port,
    async fetch(req) {
        const url = new URL(req.url);
        const group = matchRouteGroup(ROUTE_GROUPS, url.pathname);
        if (!group) {
            logRequest(req.method.toUpperCase(), url.pathname, "not-found");
            return errorResponse(404, "NOT_FOUND", `No fixture route for ${req.method} ${url.pathname}`);
        }
        return group.handle({ req, url });
    },
});

console.log(`[fixture] listening on http://${server.hostname}:${server.port}`);
console.log(`[fixture] public base: ${publicBase}`);
console.log(
    `[fixture] emulator host alias: http://10.0.2.2:${publicUrl.port || (publicUrl.protocol === "https:" ? "443" : "80")}`,
);
console.log(`[fixture] API key: ${API_KEY}`);
console.log(`[fixture] Exa OAuth login: ${publicBase}/auth/login`);
console.log(`[fixture] Parallel OAuth metadata: ${publicBase}/parallel-auth/.well-known/oauth-authorization-server`);
console.log(`[fixture] access token TTL: ${accessTtlSeconds}s`);
