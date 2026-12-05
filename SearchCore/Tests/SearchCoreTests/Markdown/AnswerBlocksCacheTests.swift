import XCTest
@testable import SearchCore

/// The incremental parser must give exactly what a whole parse gives, at every point of a stream.
final class AnswerBlocksCacheTests: XCTestCase {
    /// Every construct whose extent could cross a paragraph break, with markers in and around them.
    static let tricky = """
    # Title [1]

    Intro with a citation [1] and [2][3], code `xs[1]` and a [link [2]](https://a.example).

    - item one [1]
    - item two

      continued paragraph in item [2]

    - loose item after a blank line [3]

    1. one

    2. two, a loose ordered list

    Look [see [1]
    # Head
    more](https://a.example) end

    1. first
    2. second
    3

    > quote line [3]
    > more

    ```swift
    let a = b[1]

    let c = d[2]
    ```

    Para after fence [4].

        indented code [1]

    Text after indented.

    | A | B |
    | - | - |
    | x [1] | y |

    Setext
    ======

    ***

    ~~~
    tilde fence

    ~~~

    Ünïcode 🙂 line [2]

    ]bracket line [1]

    Final [1, 2] words. [12]

    10.  a wide list marker

        code after it [1]

    Back to text [2].

    Unclosed `tick here

    next para [2] with tick `
    - a
      ```
      inner

    Text [1] after a fence opened inside a list item
    ```

    After the odd fence [3] (the parser keeps a fence open from here on, so nothing below settles).

    Last [2
    """

    /// A marker written across a blank line joins two paragraphs when rewritten whole.
    static let markerAcrossLines = """
    Claim [2,

    3] closes a marker across a blank line.

    Next [1] paragraph.

    More [3] text.

    End [1
    """

    private func assertMatchesWholeParse(_ text: String, sourceCount: Int, step: (Int) -> Int,
                                         file: StaticString = #filePath, line: UInt = #line) {
        let cache = AnswerBlocksCache()
        let characters = Array(text)
        var end = 0
        while true {
            let prefix = String(characters[..<end])
            let expected = AnswerMarkdown.answer(prefix, sourceCount: sourceCount, streaming: true)
            XCTAssertEqual(cache.blocks(prefix, sourceCount: sourceCount, streaming: true), expected,
                           "streaming prefix of \(end) characters, \(sourceCount) sources", file: file, line: line)
            if end == characters.count { break }
            end = min(characters.count, end + step(end))
        }
        XCTAssertEqual(cache.blocks(text, sourceCount: sourceCount, streaming: false),
                       AnswerMarkdown.answer(text, sourceCount: sourceCount, streaming: false), file: file, line: line)
    }

    func testEveryPrefixOfATrickyAnswerParsesAsAWholeParseWould() {
        for sources in [0, 3] {
            assertMatchesWholeParse(Self.tricky, sourceCount: sources, step: { _ in 1 })
            assertMatchesWholeParse(Self.markerAcrossLines, sourceCount: sources, step: { _ in 1 })
        }
    }

    func testUnevenDeltasOfTheParallelFixtureParseAsAWholeParseWould() throws {
        let answer = try fixture("Markdown/parallel-full-answer.md")
        var generator = SplitMix(seed: 7)
        for sources in [0, 8] {
            assertMatchesWholeParse(answer, sourceCount: sources, step: { _ in Int(generator.next() % 40) + 1 })
            assertMatchesWholeParse(Self.tricky + "\n\n" + answer, sourceCount: sources, step: { _ in Int(generator.next() % 90) + 1 })
        }
    }

    func testARestartedAnswerAndArrivingSourcesReparse() {
        let cache = AnswerBlocksCache()
        let first = "Para one [1].\n\nPara two [2].\n\nThree"
        _ = cache.blocks(first, sourceCount: 0, streaming: true)
        // Sources arrive mid-stream: the same text now carries citations.
        XCTAssertEqual(cache.blocks(first, sourceCount: 2, streaming: true),
                       AnswerMarkdown.answer(first, sourceCount: 2, streaming: true))
        // A retry starts the answer again with other text.
        let second = "Other start [1].\n\nMore"
        XCTAssertEqual(cache.blocks(second, sourceCount: 2, streaming: true),
                       AnswerMarkdown.answer(second, sourceCount: 2, streaming: true))
    }

    func testAReferenceDefinitionArrivingLaterAppliesToEarlierParagraphs() {
        let cache = AnswerBlocksCache()
        let start = "See [1] here.\n\nAnd [docs][d].\n\nMore text\n\n"
        _ = cache.blocks(start, sourceCount: 2, streaming: true)
        let full = start + "[1]: https://a.example\n[d]: https://d.example\n"
        XCTAssertEqual(cache.blocks(full, sourceCount: 2, streaming: true),
                       AnswerMarkdown.answer(full, sourceCount: 2, streaming: true))
    }
}
