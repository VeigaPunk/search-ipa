import Foundation
import XCTest
@testable import SearchCore

final class HistoryCitationsTests: XCTestCase {
    private func strip(_ answer: String, _ count: Int = 3) -> String { HistoryCitations.strip(answer, sourceCount: count) }

    func testCitationMarkersAreRemovedWithTheSpaceBeforeThem() {
        XCTAssertEqual(strip("Exa is a search engine [1]."), "Exa is a search engine.")
        XCTAssertEqual(strip("Costs fell [1, 2] in 2024 [3]"), "Costs fell in 2024")
        XCTAssertEqual(strip("Adjacent [1][2], then more."), "Adjacent, then more.")
        XCTAssertEqual(strip("Glued[2]word"), "Gluedword")
    }

    func testMarkersOutsideTheSourcesAndWithoutSourcesStay() {
        XCTAssertEqual(strip("See [4].", 3), "See [4].")
        XCTAssertEqual(strip("See [0].", 3), "See [0].")
        XCTAssertEqual(strip("See [1].", 0), "See [1].")
        XCTAssertEqual(strip("Array [ 1] and [a]"), "Array [ 1] and [a]")
    }

    func testLinksCodeAndDefinitionsKeepTheirOriginalText() {
        XCTAssertEqual(strip("Read [1](https://example.com/1) now [2]."), "Read [1](https://example.com/1) now.")
        XCTAssertEqual(strip("Image ![1](https://example.com/i.png)"), "Image ![1](https://example.com/i.png)")
        XCTAssertEqual(strip("Use `arr[1]` here [1]."), "Use `arr[1]` here.")
        XCTAssertEqual(strip("```\nlet x = a[1]\n```\nDone [2]."), "```\nlet x = a[1]\n```\nDone.")
        XCTAssertEqual(strip("Defined [1] stays.\n\n[1]: https://example.com"), "Defined [1] stays.\n\n[1]: https://example.com")
        XCTAssertEqual(strip("Ref [x][2] stays.\n\n[2]: https://example.com"), "Ref [x][2] stays.\n\n[2]: https://example.com")
        XCTAssertEqual(strip("Escaped \\[1] stays."), "Escaped \\[1] stays.")
        XCTAssertEqual(strip("Indented code:\n\n    a[1]\n\nText [1]."), "Indented code:\n\n    a[1]\n\nText.")
    }

    func testAnAnswerWithoutMarkersIsReturnedUnchanged() {
        let answer = "Plain text with [a link](https://example.com)."
        XCTAssertEqual(strip(answer), answer)
    }
}
