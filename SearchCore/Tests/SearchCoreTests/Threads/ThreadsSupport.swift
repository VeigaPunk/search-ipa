import Foundation
import XCTest
@testable import SearchCore

/// A fresh directory under the container's temp dir, removed by the test's teardown.
func makeTempDirectory(_ testCase: XCTestCase) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("threads-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    testCase.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
}

/// Polls `condition` until it holds or `timeout` passes.
func eventually(timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line,
                _ condition: @escaping () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() > deadline {
            XCTFail("condition not met within \(timeout)s", file: file, line: line)
            return
        }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

func makeTurn(_ id: String, provider: Provider? = .exa, status: TurnStatus = .complete, answer: String? = nil,
              createdAt: Int64 = 1) -> Turn {
    Turn(id: id, query: "Question \(id)", mode: .search, focus: .web, createdAt: createdAt,
         answer: answer ?? "Answer \(id)", status: status, provider: provider)
}

func makeThread(_ id: String, updatedAt: Int64, _ turns: Turn...) -> SearchThread {
    SearchThread(id: id, title: "Thread \(id)", turns: turns, createdAt: 0, updatedAt: updatedAt)
}

/// Settings held in memory, for repositories under test.
final class MemorySettings: SettingsRepository, @unchecked Sendable {
    let settings: StateValue<AppSettings>

    init(_ initial: AppSettings = AppSettings()) { settings = StateValue(initial) }

    func update(_ transform: @escaping @Sendable (AppSettings) -> AppSettings) async {
        settings.update { $0 = transform($0) }
    }
}
