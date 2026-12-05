import XCTest
@testable import SearchCore

final class ParallelCitationsTests: XCTestCase {
    private func citation(_ url: String, end: Int, start: Int = 0, title: String? = nil) -> ParallelUrlCitation {
        ParallelUrlCitation(url: url, title: title, startIndex: start, endIndex: end)
    }

    func testInsertsMarkerBeforeClosingPeriod() {
        let answer = ParallelCitations.apply(text: "Jensen Huang is CEO.", citations: [citation("https://nvidia.com", end: 19)], readPages: [])
        XCTAssertEqual(answer.text, "Jensen Huang is CEO[1].")
        XCTAssertEqual(answer.sources.map(\.url), ["https://nvidia.com"])
        XCTAssertEqual(answer.sources.map(\.title), ["nvidia.com"])
    }

    func testTwoUrlsOnTheSameSpanGetConsecutiveNumbers() {
        let answer = ParallelCitations.apply(
            text: "Paris is big.",
            citations: [citation("https://a.example", end: 12), citation("https://b.example", end: 12)],
            readPages: []
        )
        XCTAssertEqual(answer.text, "Paris is big[1][2].")
        XCTAssertEqual(answer.sources.map(\.url), ["https://a.example", "https://b.example"])
    }

    func testSameUrlCitedTwiceReusesOneNumber() {
        let answer = ParallelCitations.apply(
            text: "Cats are great. Dogs are too.",
            citations: [citation("https://cats.example", end: 14), citation("https://cats.example", end: 29)],
            readPages: []
        )
        XCTAssertEqual(answer.text, "Cats are great[1]. Dogs are too.[1]")
        XCTAssertEqual(answer.sources.map(\.url), ["https://cats.example"])
    }

    func testNumberingFollowsTextPositionNotListOrder() {
        let answer = ParallelCitations.apply(
            text: "alpha beta gamma delta.",
            citations: [citation("https://delta.example", end: 22), citation("https://gamma.example", end: 16)],
            readPages: []
        )
        XCTAssertEqual(answer.text, "alpha beta gamma[1] delta[2].")
        XCTAssertEqual(answer.sources.map(\.url), ["https://gamma.example", "https://delta.example"])
    }

    func testSpanEndingInNewlineKeepsMarkerBeforeTheNewline() {
        let answer = ParallelCitations.apply(text: "First line\nSecond line.", citations: [citation("https://first.example", end: 11)], readPages: [])
        XCTAssertEqual(answer.text, "First line[1]\nSecond line.")
    }

    func testEndInsideWordSnapsToWordEnd() {
        let answer = ParallelCitations.apply(text: "Hello wonderful world.", citations: [citation("https://wonderful.example", end: 10)], readPages: [])
        XCTAssertEqual(answer.text, "Hello wonderful[1] world.")
    }

    func testEndBeyondTextLengthClampsToEnd() {
        let answer = ParallelCitations.apply(text: "Short.", citations: [citation("https://short.example", end: 999)], readPages: [])
        XCTAssertEqual(answer.text, "Short.[1]")
    }

    func testNegativeAndOversizedIndicesDoNotTrap() {
        let answer = ParallelCitations.apply(
            text: "Safe text.",
            citations: [
                citation("https://start.example", end: -5, start: Int.min),
                citation("https://end.example", end: Int.max, start: 0),
            ],
            readPages: []
        )
        XCTAssertEqual(answer.text, "[1]Safe text.[2]")
        XCTAssertEqual(answer.sources.map(\.url), ["https://start.example", "https://end.example"])
    }

    func testBlankUrlIsIgnored() {
        let answer = ParallelCitations.apply(text: "Hello world.", citations: [citation("   ", end: 5)], readPages: [])
        XCTAssertEqual(answer.text, "Hello world.")
        XCTAssertEqual(answer.sources, [])
    }

    func testCodePointIndicesLandAfterAnEmoji() {
        let answer = ParallelCitations.apply(text: "😀 Paris is big.", citations: [citation("https://paris.example", end: 14)], readPages: [])
        XCTAssertEqual(answer.text, "😀 Paris is big[1].")
    }

    func testUncitedReadPagesAreAppendedWithoutDuplicatingCitedUrls() {
        let other = Source(url: "https://other.example/y", title: "Other")
        let answer = ParallelCitations.apply(
            text: "Read this.",
            citations: [citation("https://nature.com/x", end: 9)],
            readPages: [
                Source(url: "https://nature.com/x/", title: "Nature slash"),
                other,
                Source(url: "https://other.example/y", title: "Other duplicate"),
            ]
        )
        XCTAssertEqual(answer.text, "Read this[1].")
        XCTAssertEqual(answer.sources.map(\.url), ["https://nature.com/x", "https://other.example/y"])
        XCTAssertEqual(answer.sources.map(\.title), ["nature.com", "Other"])
        XCTAssertEqual(answer.sources[1], other)
    }

    func testNoCitationsLeavesTextUnchangedAndKeepsReadPages() {
        let pages = [Source(url: "https://a.example", title: "A")]
        let answer = ParallelCitations.apply(text: "Hello.", citations: [], readPages: pages)
        XCTAssertEqual(answer.text, "Hello.")
        XCTAssertEqual(answer.sources, pages)
    }

    func testEmptyTextWithCitationsKeepsSourcesButWritesNoMarker() {
        let answer = ParallelCitations.apply(
            text: "",
            citations: [citation("https://a.example", end: 5), citation("https://b.example", end: 6)],
            readPages: []
        )
        XCTAssertEqual(answer.text, "")
        XCTAssertEqual(answer.sources.map(\.url), ["https://a.example", "https://b.example"])
    }

    func testCitedTitleIsFirstNonBlankTrimmedTitle() {
        let answer = ParallelCitations.apply(
            text: "Titled answer.",
            citations: [
                citation("https://titled.example", end: 6, title: "  "),
                citation("https://titled.example", end: 13, title: "  Example  "),
            ],
            readPages: []
        )
        XCTAssertEqual(answer.sources.map(\.title), ["Example"])
    }

    func testPageSourceUsesHostWithoutWwwAndFallsBackToUrl() {
        XCTAssertEqual(ParallelCitations.pageSource("https://www.nature.com/x").title, "nature.com")
        XCTAssertEqual(ParallelCitations.pageSource("https://www.nature.com/x").url, "https://www.nature.com/x")
        XCTAssertEqual(ParallelCitations.pageSource("not a url").title, "not a url")
        XCTAssertEqual(ParallelCitations.pageSource("  not a url  ").title, "not a url")
    }
}
