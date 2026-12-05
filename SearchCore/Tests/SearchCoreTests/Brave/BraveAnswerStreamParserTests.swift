import Foundation
import XCTest
@testable import SearchCore

final class BraveAnswerStreamParserTests: XCTestCase {
    private typealias Piece = BraveStreamPiece

    func testPlainTextPassesThrough() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("Hello, world"), [.text("Hello, world")])
        XCTAssertEqual(parser.finish(), [])
    }

    func testWholeCitationChunkBecomesACitation() {
        var parser = BraveAnswerStreamParser()
        let chunk = #"<citation>{"start_index":0,"end_index":5,"number":1,"url":"https://a.com","favicon":"https://a.com/favicon.ico","snippet":"<b>Hi</b>  there"}</citation>"#
        XCTAssertEqual(parser.feed(chunk), [.citation(url: "https://a.com", favicon: "https://a.com/favicon.ico", snippet: "Hi there")])
    }

    func testCitationSplitAcrossThreeFeeds() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("<cita"), [])
        XCTAssertEqual(parser.feed(#"tion>{"url":"https://a.com","sni"#), [])
        XCTAssertEqual(parser.feed(#"ppet":"x"}</citation>"#), [.citation(url: "https://a.com", favicon: nil, snippet: "x")])
        XCTAssertEqual(parser.finish(), [])
    }

    func testCitationGluedBetweenTextIsSplitOut() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(
            parser.feed(#"Paris.<citation>{"url":"https://a.com"}</citation> Next"#),
            [.text("Paris."), .citation(url: "https://a.com", favicon: nil, snippet: nil), .text(" Next")]
        )
    }

    func testUsageTagProducesNoPiece() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed(#"<usage>{"X-Request-Requests":1,"X-Request-Total-Cost":0.015}</usage>"#), [])
        XCTAssertEqual(parser.finish(), [])
    }

    func testOrdinaryAngleBracketsPassThroughUnchanged() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("a < b and <b>bold</b>"), [.text("a < b and <b>bold</b>")])
        XCTAssertEqual(parser.finish(), [])
    }

    func testPartialTagPrefixIsHeldUntilDisambiguated() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("x <ci"), [.text("x ")])
        XCTAssertEqual(parser.feed("ty"), [.text("<city")])
    }

    func testAnswerMarkersAreRemovedAroundStreamedContent() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(
            parser.feed(#"<answer>Paris is <citation>{"url":"https://a.com","snippet":"s"}</citation> nice.</answer>"#),
            [.text("Paris is "), .citation(url: "https://a.com", favicon: nil, snippet: "s"), .text(" nice.")]
        )
        XCTAssertEqual(parser.finish(), [])
    }

    func testTextAroundADroppedMarkerIsMerged() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("a</answer>b"), [.text("ab")])
    }

    func testResearchTagsBecomeProgressPieces() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(
            parser.feed("<analyzing>{}</analyzing><thinking>{}</thinking><progress>{}</progress>"),
            [.progress("Reading sources"), .progress("Choosing the best sources"), .progress("Researching")]
        )
    }

    func testQueriesBecomeSearchingLines() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed(#"<queries>["kotlin coroutines"]</queries>"#), [.progress("Searching for “kotlin coroutines”")])
        XCTAssertEqual(parser.feed(#"<queries>["first","second","third"]</queries>"#), [.progress("Searching for “first” and 2 more")])
        XCTAssertEqual(parser.feed(#"<queries>{"plain":"ignored","queries":["alpha","beta"]}</queries>"#),
                       [.progress("Searching for “alpha” and 1 more")])
        XCTAssertEqual(parser.feed("<queries>\n first query \n\n second query\n</queries>"),
                       [.progress("Searching for “first query” and 1 more")])
        XCTAssertEqual(parser.feed("<queries>[]</queries>"), [.progress("Searching the web")])
        XCTAssertEqual(parser.feed("<queries>\n \n</queries>"), [.progress("Searching the web")])
        let long = String(repeating: "q", count: 100)
        XCTAssertEqual(parser.feed("<queries>[\"\(long)\"]</queries>"), [.progress("Searching for “\(String(repeating: "q", count: 80))”")])
    }

    func testBlindspotsKeepTheirTextWhenItHasContent() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("<blindspots>  gap one\ngap two  </blindspots>"), [.blindspots("gap one\ngap two")])
        XCTAssertEqual(parser.feed("<blindspots>   </blindspots>"), [])
    }

    func testInvalidCitationBodiesAreDropped() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("<citation>{oops</citation>"), [])
        XCTAssertEqual(parser.feed(#"<citation>{"favicon":"https://a.com/f.png"}</citation>"#), [])
        XCTAssertEqual(parser.feed(#"<citation>{"url":"   "}</citation>"#), [])
        XCTAssertEqual(parser.feed(#"<citation>{"url":5}</citation>"#), [])
    }

    func testCitationSnippetIsPlainTextCappedAtThreeHundredCharacters() throws {
        var parser = BraveAnswerStreamParser()
        let long = String(repeating: "x", count: 400)
        let pieces = parser.feed("<citation>{\"url\":\"https://a.com\",\"snippet\":\"<p>Hi</p>\\n\\n there \(long)\"}</citation>")
        guard case let .citation(url, favicon, snippet)? = pieces.first, pieces.count == 1 else {
            return XCTFail("expected one citation, got \(pieces)")
        }
        XCTAssertEqual(url, "https://a.com")
        XCTAssertNil(favicon)
        let text = try XCTUnwrap(snippet)
        XCTAssertEqual(text.count, 300)
        XCTAssertTrue(text.hasPrefix("Hi there x"))
        XCTAssertFalse(text.contains("<"))
    }

    func testFinishReleasesHeldTextAndDropsAnUnterminatedTag() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("x <ci"), [.text("x ")])
        XCTAssertEqual(parser.finish(), [.text("<ci")])
        XCTAssertEqual(parser.finish(), [])

        XCTAssertEqual(parser.feed(#"<citation>{"url":"https://a.com"}"#), [])
        XCTAssertEqual(parser.finish(), [])
        XCTAssertEqual(parser.feed("plain"), [.text("plain")])
    }

    func testCombiningMarkAfterATagDoesNotHideIt() {
        var parser = BraveAnswerStreamParser()
        XCTAssertEqual(parser.feed("<answer>\u{301}é</answer>"), [.text("\u{301}é")])
    }
}

final class BraveTextTests: XCTestCase {
    func testNamedAndNumericEntitiesAreDecoded() {
        XCTAssertEqual(BraveText.decodeHtmlEntities("Who Built It, When &amp; Why | 1887&ndash;Today"), "Who Built It, When & Why | 1887–Today")
        XCTAssertEqual(BraveText.decodeHtmlEntities("It&rsquo;s &ldquo;fine&rdquo; &mdash; 5 &times; 3&hellip;"), "It’s “fine” — 5 × 3…")
        XCTAssertEqual(BraveText.decodeHtmlEntities("a&#39;b&#x27;c&#8211;d &#xE9;"), "a'b'c–d é")
        XCTAssertEqual(BraveText.decodeHtmlEntities("non&nbsp;breaking"), "non breaking")
        XCTAssertEqual(BraveText.decodeHtmlEntities("non&#160;breaking"), "non breaking")
        XCTAssertEqual(BraveText.decodeHtmlEntities("&#x1F600;"), "😀")
    }

    func testAnEntityIsDecodedOnceAndAnUnknownOneStaysAsWritten() {
        XCTAssertEqual(BraveText.decodeHtmlEntities("&amp;lt;b&amp;gt;"), "&lt;b&gt;")
        let untouched = "AT&T; R&D &unknownname; &#0; &#xD800; &#99999999; &"
        XCTAssertEqual(BraveText.decodeHtmlEntities(untouched), untouched)
    }

    func testCleanStripsTagsDecodesEntitiesAndCollapsesSpace() {
        XCTAssertEqual(BraveText.clean("Older &amp; <strong>story</strong>"), "Older & story")
        XCTAssertNil(BraveText.clean("  <b> </b> "))
        XCTAssertNil(BraveText.clean(nil))
    }

    func testReadableTitleUsesTheLastPathSegmentAndHost() {
        XCTAssertEqual(BraveText.readableTitle("https://www.example.com/news/lady-gaga-discography.html"), "Lady gaga discography – example.com")
        XCTAssertEqual(BraveText.readableTitle("https://example.com/"), "example.com")
        XCTAssertEqual(BraveText.readableTitle("https://example.com/a/deadbeef"), "example.com")
        XCTAssertEqual(BraveText.readableTitle("https://example.org/caf%C3%A9_menu"), "Café menu – example.org")
    }

    func testBraveDatesAreReadAsUTCAndFormattedWithMilliseconds() {
        XCTAssertEqual(BraveText.isoDate("2026-11-20T08:00:00"), "2026-11-20T08:00:00.000Z")
        XCTAssertEqual(BraveText.isoDate("2026-11-20T08:00:00.25Z"), "2026-11-20T08:00:00.250Z")
        XCTAssertEqual(BraveText.isoDate("2026-11-20T10:00:00+02:00"), "2026-11-20T08:00:00.000Z")
        XCTAssertEqual(BraveText.isoDate("2026-11-20"), "2026-11-20T00:00:00.000Z")
        XCTAssertNil(BraveText.isoDate("2 days ago"))
        XCTAssertNil(BraveText.isoDate("2026-02-30T00:00:00"))
    }
}
