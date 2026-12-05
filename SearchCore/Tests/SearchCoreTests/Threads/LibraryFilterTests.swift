import Foundation
import XCTest
@testable import SearchCore

final class LibraryFilterTests: XCTestCase {
    private let thread = SearchThread(
        id: "t", title: "Battery research",
        turns: [
            Turn(id: "1", query: "What changed in Solid-State cells?", mode: .search, focus: .web, createdAt: 0,
                 answer: "## Summary\n\nCosts **fell** [1][2] — see [the study](https://example.com) 【3】.\n\n```\ncode\n```",
                 sources: [Source(url: "https://a.example", title: "A"), Source(url: "https://b.example", title: "B")],
                 status: .complete, provider: .exa),
            Turn(id: "2", query: "And sodium-ion?", mode: .search, focus: .web, createdAt: 1,
                 sources: [Source(url: "https://a.example", title: "A")], status: .streaming,
                 statusMessage: "Reading 8 sources", provider: .brave),
        ],
        createdAt: 0, updatedAt: 1
    )

    func testSearchMatchesTitleOrQuestionCaseInsensitively() {
        XCTAssertTrue(LibraryFilter.matches(thread, query: ""))
        XCTAssertTrue(LibraryFilter.matches(thread, query: "   "))
        XCTAssertTrue(LibraryFilter.matches(thread, query: " battery "))
        XCTAssertTrue(LibraryFilter.matches(thread, query: "solid-state"))
        XCTAssertTrue(LibraryFilter.matches(thread, query: "SODIUM"))
        XCTAssertFalse(LibraryFilter.matches(thread, query: "costs fell"), "answers are not searched")
        XCTAssertFalse(LibraryFilter.matches(thread, query: "lithium"))
    }

    func testAThreadIsSavedWhenAnyOfItsTurnsIsKept() {
        XCTAssertTrue(LibraryFilter.isSaved(thread, settings: AppSettings()))
        XCTAssertFalse(LibraryFilter.isSaved(thread, settings: AppSettings(unsavedProviders: [.exa, .brave])))
        var legacy = thread
        legacy.turns = thread.turns.map { var t = $0; t.provider = nil; return t }
        XCTAssertTrue(LibraryFilter.isSaved(legacy, settings: AppSettings(unsavedProviders: Set(Provider.allCases))))
    }

    func testRowContent() {
        XCTAssertTrue(LibraryFilter.isStreaming(thread))
        XCTAssertEqual(LibraryFilter.sourceCount(thread), 2)
        XCTAssertEqual(LibraryFilter.preview(thread), "Reading 8 sources")
        XCTAssertEqual(LibraryFilter.answerPreview(thread.turns[0].answer), "Summary. Costs fell — see the study.")
        var untitled = thread
        untitled.title = "  "
        XCTAssertEqual(LibraryFilter.title(untitled), "What changed in Solid-State cells?")
        XCTAssertEqual(LibraryFilter.answerPreview(String(repeating: "word ", count: 100), maxLength: 9), "word word…")
    }

    func testRecencyGroupsByCalendarDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = epochMillis(fixedNow) // 2026-12-05T12:00:00Z
        let hour: Int64 = 3_600_000
        XCTAssertEqual(RecencyGroup(epochMillis: now - 11 * hour, nowMillis: now, calendar: calendar), .today)
        XCTAssertEqual(RecencyGroup(epochMillis: now - 13 * hour, nowMillis: now, calendar: calendar), .yesterday)
        XCTAssertEqual(RecencyGroup(epochMillis: now - 7 * 24 * hour, nowMillis: now, calendar: calendar), .previous7Days)
        XCTAssertEqual(RecencyGroup(epochMillis: now - 8 * 24 * hour, nowMillis: now, calendar: calendar), .older)
    }
}
