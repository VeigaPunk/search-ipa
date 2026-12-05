import XCTest
@testable import SearchCore

final class MarkdownParserTests: XCTestCase {
    private func text(_ s: String, _ style: InlineStyle = .plain) -> InlineRun { .text(s, style) }
    private let bold = InlineStyle(bold: true)
    private let italic = InlineStyle(italic: true)
    private let code = InlineStyle(code: true)

    // MARK: Blocks

    func testHeadingsAtxSetextAndClosingHashes() {
        let blocks = AnswerMarkdown.parse("# Title #\n\n### Third ###\n\nSub\n---\n\nTop\n===\n\n#NoSpace\n\n# C#")
        XCTAssertEqual(blocks, [
            .heading(level: 1, content: [text("Title")]),
            .heading(level: 3, content: [text("Third")]),
            .heading(level: 2, content: [text("Sub")]),
            .heading(level: 1, content: [text("Top")]),
            .paragraph([text("#NoSpace")]),
            .heading(level: 1, content: [text("C#")]),
        ])
    }

    func testParagraphsJoinSoftBreaksAndKeepHardBreaks() {
        let blocks = AnswerMarkdown.parse("One\ntwo  \nthree\\\nfour\n\nNext")
        XCTAssertEqual(blocks, [
            .paragraph([text("One two\nthree\nfour")]),
            .paragraph([text("Next")]),
        ])
    }

    func testBulletAndNumberedListsWithNesting() {
        let blocks = AnswerMarkdown.parse("- one\n- two\n  - nested\n\n3. three\n4. four\nlazy line")
        XCTAssertEqual(blocks, [
            .list(ordered: false, start: 1, items: [
                MarkdownListItem(blocks: [.paragraph([text("one")])]),
                MarkdownListItem(blocks: [
                    .paragraph([text("two")]),
                    .list(ordered: false, start: 1, items: [MarkdownListItem(blocks: [.paragraph([text("nested")])])]),
                ]),
            ]),
            .list(ordered: true, start: 3, items: [
                MarkdownListItem(blocks: [.paragraph([text("three")])]),
                MarkdownListItem(blocks: [.paragraph([text("four lazy line")])]),
            ]),
        ])
    }

    func testADifferentBulletStartsANewListAndNumbersOnlyInterruptAParagraphFromOne() {
        let blocks = AnswerMarkdown.parse("- a\n* b\n\nIn 2024\n2. not a list\n\nText\n1. list")
        XCTAssertEqual(blocks, [
            .list(ordered: false, start: 1, items: [MarkdownListItem(blocks: [.paragraph([text("a")])])]),
            .list(ordered: false, start: 1, items: [MarkdownListItem(blocks: [.paragraph([text("b")])])]),
            .paragraph([text("In 2024 2. not a list")]),
            .paragraph([text("Text")]),
            .list(ordered: true, start: 1, items: [MarkdownListItem(blocks: [.paragraph([text("list")])])]),
        ])
    }

    func testFencedCodeKeepsContentVerbatimAndRunsToTheEndWhileStreaming() {
        let blocks = AnswerMarkdown.parse("```swift\nlet a = [1]\n  **not bold**\n```\n\n~~~\nopen fence")
        XCTAssertEqual(blocks, [
            .code(language: "swift", text: "let a = [1]\n  **not bold**"),
            .code(language: nil, text: "open fence"),
        ])
    }

    func testIndentedCodeNeedsABlankLineBeforeIt() {
        XCTAssertEqual(AnswerMarkdown.parse("Intro\n\n    code()\n      more\n\nAfter"), [
            .paragraph([text("Intro")]),
            .code(language: nil, text: "code()\n  more"),
            .paragraph([text("After")]),
        ])
        XCTAssertEqual(AnswerMarkdown.parse("Intro\n    continued"), [.paragraph([text("Intro continued")])])
    }

    func testBlockQuotesNestBlocksAndTakeLazyLines() {
        let blocks = AnswerMarkdown.parse("> Quoted **text**\nlazy\n>\n> - item\n\nOut")
        XCTAssertEqual(blocks, [
            .quote([
                .paragraph([text("Quoted "), text("text", bold), text(" lazy")]),
                .list(ordered: false, start: 1, items: [MarkdownListItem(blocks: [.paragraph([text("item")])])]),
            ]),
            .paragraph([text("Out")]),
        ])
    }

    func testTablesWithAlignmentEscapedPipesAndRaggedRows() {
        let blocks = AnswerMarkdown.parse("Intro\n| A | B | C |\n|:--|:-:|--:|\n| 1 | a \\| b |\n| x | y | z | extra |\nafter row")
        XCTAssertEqual(blocks, [
            .paragraph([text("Intro")]),
            .table(MarkdownTable(
                header: [[text("A")], [text("B")], [text("C")]],
                alignments: [.leading, .center, .trailing],
                rows: [
                    [[text("1")], [text("a | b")], []],
                    [[text("x")], [text("y")], [text("z")]],
                    [[text("after row")], [], []],
                ]
            )),
        ])
    }

    func testAPipeLineWithoutADelimiterRowIsAParagraph() {
        XCTAssertEqual(AnswerMarkdown.parse("a | b\nc | d"), [.paragraph([text("a | b c | d")])])
    }

    func testThematicBreaksAndDefinitionLinesAreNotText() {
        let blocks = AnswerMarkdown.parse("Above\n\n* * *\n\nSee [docs][d].\n\n[d]: https://docs.example \"Docs\"")
        XCTAssertEqual(blocks, [
            .paragraph([text("Above")]),
            .thematicBreak,
            .paragraph([text("See "), text("docs", InlineStyle(link: "https://docs.example")), text(".")]),
        ])
    }

    // MARK: Inline

    func testEmphasisStrongStrikeAndCode() {
        let runs = AnswerMarkdown.parse("**Bold** and *it* and ***both*** and ~~gone~~ and `x * y` and __b__ _i_")
        XCTAssertEqual(runs, [.paragraph([
            text("Bold", bold), text(" and "), text("it", italic), text(" and "),
            text("both", InlineStyle(bold: true, italic: true)), text(" and "),
            text("gone", InlineStyle(strikethrough: true)), text(" and "), text("x * y", code), text(" and "),
            text("b", bold), text(" "), text("i", italic),
        ])])
    }

    func testDelimitersThatCannotOpenStayLiteral() {
        XCTAssertEqual(AnswerMarkdown.parse("Set max_tokens to 2*3 values, ~5% more, * not, **unclosed"), [
            .paragraph([text("Set max_tokens to 2*3 values, ~5% more, * not, **unclosed")]),
        ])
    }

    func testNestedEmphasisInsideStrong() {
        XCTAssertEqual(AnswerMarkdown.parse("**a *b* c**"), [.paragraph([
            text("a ", bold), text("b", InlineStyle(bold: true, italic: true)), text(" c", bold),
        ])])
    }

    func testLinksAutolinksAndBareURLs() {
        let blocks = AnswerMarkdown.parse(
            "[**Docs**](https://a.example/x_(y) \"t\"), <https://b.example>, see https://c.example/path. And www.d.example!"
        )
        XCTAssertEqual(blocks, [.paragraph([
            text("Docs", InlineStyle(bold: true, link: "https://a.example/x_(y)")), text(", "),
            text("https://b.example", InlineStyle(link: "https://b.example")), text(", see "),
            text("https://c.example/path", InlineStyle(link: "https://c.example/path")), text(". And "),
            text("www.d.example", InlineStyle(link: "http://www.d.example")), text("!"),
        ])])
    }

    func testNonWebLinksKeepTheirDestinationForTheRendererToRefuse() {
        XCTAssertEqual(AnswerMarkdown.parse("[run](javascript:alert(1))"), [
            .paragraph([text("run", InlineStyle(link: "javascript:alert(1)"))]),
        ])
    }

    func testImagesAreDroppedAndEscapesAreLiteral() {
        XCTAssertEqual(AnswerMarkdown.parse("Chart ![alt](https://img.example/c.png) here \\*not\\* \\[1]"), [
            .paragraph([text("Chart  here *not* [1]")]),
        ])
    }

    // MARK: Citations

    func testAnswerCitationsBecomeChipsInParagraphsHeadingsListsAndTables() {
        let answer = "## Why [1]\n\nClaim[2, 3]. Again [3][1].\n\n- item [2]\n\n| A |\n| --- |\n| cell [1] |"
        let blocks = AnswerMarkdown.answer(answer, sourceCount: 3, streaming: false)
        XCTAssertEqual(blocks, [
            .heading(level: 2, content: [text("Why "), .citation(1)]),
            .paragraph([text("Claim"), .citation(2), .citation(3), text(". Again "), .citation(3), .citation(1), text(".")]),
            .list(ordered: false, start: 1, items: [MarkdownListItem(blocks: [.paragraph([text("item "), .citation(2)])])]),
            .table(MarkdownTable(header: [[text("A")]], alignments: [.leading], rows: [[[text("cell "), .citation(1)]]])),
        ])
    }

    func testFinishedAnswerDropsMarkersWithoutSourcesWhileStreamingKeepsThemAsText() {
        XCTAssertEqual(AnswerMarkdown.answer("Fact [1]. Other [4].", sourceCount: 2, streaming: false), [
            .paragraph([text("Fact "), .citation(1), text(". Other.")]),
        ])
        XCTAssertEqual(AnswerMarkdown.answer("Fact [1]. Other [4].", sourceCount: 2, streaming: true), [
            .paragraph([text("Fact "), .citation(1), text(". Other [4].")]),
        ])
    }

    func testMarkersInCodeAndLinksStayText() {
        let blocks = AnswerMarkdown.answer("Use `xs[1]` or [see [2]](https://a.example).\n\n```\nys[1]\n```", sourceCount: 2, streaming: false)
        XCTAssertEqual(blocks, [
            .paragraph([text("Use "), text("xs[1]", code), text(" or "), text("see [2]", InlineStyle(link: "https://a.example")), text(".")]),
            .code(language: nil, text: "ys[1]"),
        ])
    }

    func testAHandWrittenCitationLinkOutOfRangeIsPlainText() {
        XCTAssertEqual(AnswerMarkdown.parse("x [9](citation:9)", sourceCount: 2), [.paragraph([text("x 9")])])
    }

    func testACitationRightAfterABareURLStaysACitation() {
        XCTAssertEqual(AnswerMarkdown.answer("Source https://a.example[1]", sourceCount: 1, streaming: false), [
            .paragraph([text("Source "), text("https://a.example", InlineStyle(link: "https://a.example")), .citation(1)]),
        ])
    }

    func testListItemsHoldCodeAndParagraphsAndCRLFInputParses() {
        let blocks = AnswerMarkdown.parse("1) Step one\r\n\r\n   ```sh\r\n   make\r\n   ```\r\n2) Step two\r\n")
        XCTAssertEqual(blocks, [
            .list(ordered: true, start: 1, items: [
                MarkdownListItem(blocks: [.paragraph([text("Step one")]), .code(language: "sh", text: "make")]),
                MarkdownListItem(blocks: [.paragraph([text("Step two")])]),
            ]),
        ])
    }

    func testEmptyAndPartialStreamingInput() {
        XCTAssertEqual(AnswerMarkdown.parse(""), [])
        XCTAssertEqual(AnswerMarkdown.parse("   \n\n"), [])
        // A half-written table header is still a paragraph; a half-written link is text, its URL a bare link.
        XCTAssertEqual(AnswerMarkdown.answer("| A | B |\n| --", sourceCount: 0, streaming: true), [.paragraph([text("| A | B | | --")])])
        XCTAssertEqual(AnswerMarkdown.answer("See [the docs](https://a.exa", sourceCount: 0, streaming: true), [
            .paragraph([text("See [the docs]("), text("https://a.exa", InlineStyle(link: "https://a.exa"))]),
        ])
    }

    func testParallelFixtureAnswerParsesIntoItsSections() throws {
        let blocks = AnswerMarkdown.answer(try fixture("Markdown/parallel-full-answer.md"), sourceCount: 8, streaming: false)
        let kinds = blocks.map { block -> String in
            switch block {
            case let .heading(level, _): return "h\(level)"
            case .paragraph: return "p"
            case let .list(ordered, _, items): return "\(ordered ? "ol" : "ul")\(items.count)"
            case let .code(language, _): return "code:\(language ?? "")"
            case .quote: return "quote"
            case let .table(table): return "table\(table.header.count)x\(table.rows.count)"
            case .thematicBreak: return "hr"
            }
        }
        XCTAssertEqual(kinds, ["h1", "p", "h2", "p", "p", "ul3", "p", "h2", "p", "table3x3", "p", "code:python", "p"])
        guard case let .paragraph(first) = blocks[1], case let .paragraph(last) = blocks[12] else { return XCTFail("paragraphs") }
        XCTAssertEqual(first.filter { if case .citation = $0 { return true } else { return false } }, [.citation(1), .citation(2), .citation(3)])
        XCTAssertTrue(last.contains(.citation(4)) && last.contains(.citation(7)))
        guard case let .code(_, source) = blocks[11] else { return XCTFail("code") }
        XCTAssertTrue(source.hasPrefix("def daily_revenue(power_mw, spread, cycles=1.0):\n    energy_mwh"))
        XCTAssertEqual([InlineRun]([text("a"), .citation(2)]).plainText, "a[2]")
    }
}
