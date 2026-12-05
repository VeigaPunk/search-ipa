import Foundation
import XCTest
@testable import SearchCore

final class ExaMcpParsingTests: XCTestCase {
    func testWebSearchRecordsOnlyStartAtARecordHead() {
        let text = """
        Note: results may be cached

        Title: First | Site
        URL: https://www.example.org/a?utm_source=x
        Published: N/A
        Author: N/A
        Text: Body that quotes
        Title: Fake
        URL: https://evil.example/

        ---

        Title:
        URL: https://example.org/a
        Highlights:
        dup of the first after normalisation

        ---

        Title: No URL line here
        Published: 2024-01-01
        """
        let sources = McpSearchResults.parseWebSearch(text)
        XCTAssertEqual(sources.map(\.url), ["https://www.example.org/a?utm_source=x"])
        XCTAssertEqual(sources[0].title, "First | Site")
        XCTAssertNil(sources[0].publishedDate)
        XCTAssertNil(sources[0].author)
        XCTAssertEqual(sources[0].snippet, "Body that quotes Title: Fake URL: https://evil.example/")
    }

    func testRenumberLeavesCodeLinksAndDefinitionsAlone() {
        let answer = "A [1], B [2, 3] and [1](https://x.example) `[2]`\n\n```\n[3]\n```\n\n[see [2]](https://y.example) ![2] fact [2].\n\n[9]: https://z.example"
        let renumbered = McpCitations.renumber(answer) { [1: 5, 2: nil, 3: 7][$0] ?? nil }
        XCTAssertEqual(renumbered, "A [5], B [7] and [1](https://x.example) `[2]`\n\n```\n[3]\n```\n\n[see [2]](https://y.example) ![2] fact.\n\n[9]: https://z.example")
    }

    func testAnswerBlocksSplitAtBlankLinesAndJoinBack() {
        let answer = "One\n\nTwo\n \nThree"
        let blocks = mcpAnswerBlocks(answer)
        XCTAssertEqual(blocks, ["One\n\n", "Two\n \n", "Three"])
        XCTAssertEqual(blocks.joined(), answer)
    }

    func testHeadlineDropsSiteNames() {
        XCTAssertEqual(McpSearchResults.headline("BepiColombo finally reaches Mercury after eight-year odyssey | Nature"),
                       "BepiColombo finally reaches Mercury after eight-year odyssey")
        XCTAssertEqual(McpSearchResults.headline("Short | Site"), "Short | Site")
        XCTAssertEqual(McpSearchResults.headline("This Week in Tech: AI Gets More Access, Anthropic Gets Its IPO - TechRepublic"),
                       "This Week in Tech: AI Gets More Access, Anthropic Gets Its IPO")
    }

    func testResearchProgressLines() {
        let clock = Elapsed()
        let progress = McpResearchProgress(opening: "Reading 4 sources") { clock.seconds }
        XCTAssertNil(progress.next())
        XCTAssertEqual(progress.update("working · 0 tool calls · 1 source · latest: 1 sources found"), "Reading 1 source")
        XCTAssertNil(progress.update("1 source"))
        clock.seconds = 10
        XCTAssertEqual(progress.next(), "Researching · 1 source found")
        clock.seconds = 85
        XCTAssertEqual(progress.update("3 sources"), "Still working — 1 min 25 s · 3 sources")
    }

    func testAgentOutcomeFallsBackToTextAndGrounding() throws {
        let result = McpToolResult(text: #"{"status":"completed","id":"r","output":{"text":" Plain [1] ","grounding":[{"citations":[{"url":"https://a.example/","title":""},{"url":"https://a.example"}]}]}}"#,
                                   structured: nil, isError: false, meta: nil)
        guard case let .completed(answer) = try McpAgentOutcome.parse(result) else { return XCTFail() }
        XCTAssertEqual(answer.answer, "Plain [1]")
        XCTAssertEqual(answer.sources, [Source(url: "https://a.example/", title: "a.example")])
        XCTAssertEqual(answer.related, [])
    }
}

private final class Elapsed: @unchecked Sendable {
    var seconds: TimeInterval = 0
}
