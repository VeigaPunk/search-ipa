import XCTest
@testable import SearchCore

final class SharedTextTests: XCTestCase {
    func testQuestion() {
        XCTAssertEqual(SharedText.question("  Why is the sky blue?\n"), "Why is the sky blue?")
        XCTAssertNil(SharedText.question(" \n"))
        XCTAssertEqual(SharedText.question(String(repeating: "x", count: 5_000))?.count, 4_000)
    }

    func testAddingKeepsADraft() {
        XCTAssertEqual(SharedText.adding("New", to: "  "), "New")
        XCTAssertEqual(SharedText.adding("New", to: "New "), "New")
        XCTAssertEqual(SharedText.adding("New", to: "Draft\n"), "Draft\n\nNew")
    }
}
