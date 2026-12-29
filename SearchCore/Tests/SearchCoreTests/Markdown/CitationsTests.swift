import XCTest
@testable import SearchCore

/// Ported from the Android CitationsTest and ThreadLinksTest.
final class CitationsTests: XCTestCase {
    private func cite(_ n: Int) -> String { "[\(n)](citation:\(n))" }

    private func linkify(_ text: String, sources: Int = 3) -> String { Citations.linkify(text, sourceCount: sources) }

    func testMarkersInRangeBecomeCitationLinks() {
        XCTAssertEqual(linkify("Exa is a search engine[1]."), "Exa is a search engine\(cite(1)).")
        XCTAssertEqual(linkify("Fast [3] and good [2]"), "Fast \(cite(3)) and good \(cite(2))")
    }

    func testMarkersOutOfRangeStayAsWritten() {
        XCTAssertEqual(linkify("Claim [4]."), "Claim [4].")
        XCTAssertEqual(linkify("Claim [0]."), "Claim [0].")
        XCTAssertEqual(linkify("Claim [1].", sources: 0), "Claim [1].")
    }

    func testGroupedMarkersBecomeOneLinkPerNumber() {
        XCTAssertEqual(linkify("Both[1, 2]."), "Both\(cite(1))\(cite(2)).")
        XCTAssertEqual(linkify("Both [1][3]."), "Both \(cite(1))\(cite(3)).")
        XCTAssertEqual(linkify("Spaced [ 2 ,3 ]"), "Spaced \(cite(2))\(cite(3))")
    }

    func testAGroupWithAnyNumberOutOfRangeStaysAsWritten() {
        XCTAssertEqual(linkify("Mixed [2, 9]."), "Mixed [2, 9].")
        XCTAssertEqual(linkify("Four digits [1234]."), "Four digits [1234].")
    }

    func testFencedCodeBlocksAreLeftAlone() {
        let text = "Use arrays[1]:\n```kotlin\nval x = list[1]\n```\n~~~\ny[2]\n~~~\nDone [2]."
        let expected = "Use arrays\(cite(1)):\n```kotlin\nval x = list[1]\n```\n~~~\ny[2]\n~~~\nDone \(cite(2))."
        XCTAssertEqual(linkify(text), expected)
    }

    func testAnUnclosedFenceWhileStreamingProtectsTheRest() {
        XCTAssertEqual(linkify("See [1]\n```\nxs[1]\n"), "See \(cite(1))\n```\nxs[1]\n")
    }

    func testInlineCodeAndIndentedCodeAreLeftAlone() {
        XCTAssertEqual(linkify("Call `xs[1]` and ``a[2]`` here [3]"), "Call `xs[1]` and ``a[2]`` here \(cite(3))")
        XCTAssertEqual(linkify("Intro [1]\n\n    code[2]\n"), "Intro \(cite(1))\n\n    code[2]\n")
    }

    func testParagraphsInsideAListItemAreCitedAndItsCodeIsLeftAlone() {
        XCTAssertEqual(linkify("1. Item [1]\n\n    More [2]\n"), "1. Item \(cite(1))\n\n    More \(cite(2))\n")
        XCTAssertEqual(linkify("- Item\n\n      code[2]\n"), "- Item\n\n      code[2]\n")
        XCTAssertEqual(linkify("- A\n    - B\n\n      More [3]\n"), "- A\n    - B\n\n      More \(cite(3))\n")
        XCTAssertEqual(linkify("- Item\n\nOutside\n\n    code[2]\n"), "- Item\n\nOutside\n\n    code[2]\n")
        XCTAssertEqual(linkify("-\tItem\n\n\tMore [2]\n\n\t\tcode[2]\n"), "-\tItem\n\n\tMore \(cite(2))\n\n\t\tcode[2]\n")
    }

    func testFencedCodeInsideAListItemIsLeftAlone() {
        func text(_ first: String, _ second: String) -> String {
            "1. Run \(first)\n\n    ```py\n    a[1]\n\n        b[2]\n    ```\n\n    Then \(second)\n"
        }
        XCTAssertEqual(linkify(text("[1]", "[2]")), text(cite(1), cite(2)))
        XCTAssertEqual(linkify("- Run\n\n  ~~~\n  a[1]\n\n      b[2]"), "- Run\n\n  ~~~\n  a[1]\n\n      b[2]")
        // The next item ends a fence that was never closed.
        XCTAssertEqual(linkify("- Run\n\n  ~~~\n  a[1]\n- Next [2]"), "- Run\n\n  ~~~\n  a[1]\n- Next \(cite(2))")
        let finished = "1. Run\n\n    ```py\n    first = xs[7]\n    ```\n"
        XCTAssertEqual(Citations.displayable(finished, sourceCount: 2, streaming: false), finished)
    }

    func testExistingLinksAreLeftAlone() {
        XCTAssertEqual(linkify("[1](https://a.example)"), "[1](https://a.example)")
        XCTAssertEqual(linkify("[see [1]](https://a.example) then [2]"), "[see [1]](https://a.example) then \(cite(2))")
        XCTAssertEqual(linkify("![1](https://img.example/x.png)"), "![1](https://img.example/x.png)")
        XCTAssertEqual(linkify("<https://a.example/[1]>"), "<https://a.example/[1]>")
    }

    func testReferenceLinksAndTheirDefinitionsAreLeftAlone() {
        let text = "Read [the docs][1] and [2].\n\n[1]: https://docs.example\n[2]: https://two.example\n"
        XCTAssertEqual(linkify(text), text)
    }

    func testEscapedAndPartialMarkersAreLeftAlone() {
        XCTAssertEqual(linkify(#"Literal \[1] here"#), #"Literal \[1] here"#)
        XCTAssertEqual(linkify("Streaming [1"), "Streaming [1")
        XCTAssertEqual(linkify("Footnote [^1]"), "Footnote [^1]")
    }

    func testCRLFAnswersKeepTheirLineEnds() {
        XCTAssertEqual(linkify("One [1].\r\n\r\nTwo [2].\r\n"), "One \(cite(1)).\r\n\r\nTwo \(cite(2)).\r\n")
    }

    func testFinishedAnswerWithoutSourcesRemovesMarkersWithoutDuplicateSpaces() {
        XCTAssertEqual(
            Citations.displayable("Sales rose [1]. Costs fell[2][3].\n\nA third claim [4].", sourceCount: 0, streaming: false),
            "Sales rose. Costs fell.\n\nA third claim."
        )
    }

    func testFinishedAnswerRemovesOnlyUnmatchedMarkers() {
        XCTAssertEqual(
            Citations.displayable("First [1], second [2], grouped [1, 3], absent [3]. Zero [0].", sourceCount: 2, streaming: false),
            "First [1], second [2], grouped [1], absent. Zero [0]."
        )
    }

    func testStreamingAnswerWithoutSourcesHidesMarkersIncludingOneStillBeingWritten() {
        XCTAssertEqual(Citations.displayable("Partial [1], then [2][3].", sourceCount: 0, streaming: true), "Partial, then.")
        XCTAssertEqual(Citations.displayable("Claim [1]. Next [2", sourceCount: 0, streaming: true), "Claim. Next")
        XCTAssertEqual(Citations.displayable("Claim [1, 2", sourceCount: 0, streaming: true), "Claim")
        XCTAssertEqual(Citations.displayable("Claim [12, ", sourceCount: 0, streaming: true), "Claim")
        // Not markers: code, escaped brackets, links, numbers without a bracket, a bracket alone.
        let kept = "Code `xs[1]` and \\[2] and [3](https://a.example) in 2024 ["
        XCTAssertEqual(Citations.displayable(kept, sourceCount: 0, streaming: true), kept)
        XCTAssertEqual(Citations.displayable("Escaped \\[2", sourceCount: 0, streaming: true), "Escaped \\[2")
    }

    func testStreamingAnswerWithSourcesKeepsMarkersForCitations() {
        let text = "Partial [1], then [2][3]. Next [4"
        XCTAssertEqual(Citations.displayable(text, sourceCount: 2, streaming: true), text)
        XCTAssertEqual(
            AnswerMarkdown.answer("Fact [1][2].", sourceCount: 2, streaming: true),
            [.paragraph([.text("Fact ", .plain), .citation(1), .citation(2), .text(".", .plain)])]
        )
        XCTAssertEqual(
            AnswerMarkdown.answer("Fact [1][2].", sourceCount: 0, streaming: true),
            [.paragraph([.text("Fact.", .plain)])]
        )
    }

    func testACodeSpanEndsWithItsParagraph() {
        XCTAssertEqual(linkify("Open ` tick\n\nNext [1] `"), "Open ` tick\n\nNext \(cite(1)) `")
        XCTAssertEqual(linkify("Wrapped `a\nb[1]` [2]"), "Wrapped `a\nb[1]` \(cite(2))")
    }

    func testFinishedAnswerDoesNotRemoveBracketedNumbersFromCodeOrLinks() {
        let text = "Inline `[1]`, a [1](https://a.example), and a [reference][1].\n\n" +
            "```text\nvalues[2]\n```\n\n[1]: https://a.example\n"
        XCTAssertEqual(Citations.displayable(text, sourceCount: 0, streaming: false), text)
    }

    func testCitationNumbersAreReadBackOnlyFromCitationLinks() {
        XCTAssertEqual(Citations.numberOf("citation:12"), 12)
        XCTAssertNil(Citations.numberOf("https://example.com"))
        XCTAssertNil(Citations.numberOf("citation:x"))
        XCTAssertNil(Citations.numberOf("citation:"))
    }

    func testWebLinksOpen() {
        for url in ["http://example.com/a", "https://example.com/a?b=c#d", "HTTPS://Example.com/", "  https://example.com/  "] {
            XCTAssertTrue(WebLink.isWeb(url), url)
        }
        XCTAssertEqual(WebLink.url("  https://example.com/a  "), URL(string: "https://example.com/a"))
    }

    func testEveryOtherLinkIsRefused() {
        let refused = [
            "file:///sdcard/Download/report.pdf",
            "intent://report#Intent;scheme=https;package=com.example.reports;end",
            "content://com.example.provider/item/1",
            "javascript:alert('https://example.com')",
            "someapp://action?x=1",
            "sms:+15550100?body=hi",
            "/relative/path",
            "example.com/no-scheme",
            "",
            "   ",
        ]
        for url in refused {
            XCTAssertFalse(WebLink.isWeb(url), url)
            XCTAssertNil(WebLink.url(url), url)
        }
    }
}
