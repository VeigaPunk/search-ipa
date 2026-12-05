import Foundation
import XCTest
@testable import SearchCore

/// Settings changes made in quick succession (two toggles) apply and are stored in the order made.
final class SettingsOrderingTests: XCTestCase {
    func testSettingsUpdatesApplyInSubmissionOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsRepositoryImpl(fileURL: directory.appendingPathComponent("settings.json"))
        let queue = OrderedTaskQueue()
        let themes: [ThemeMode] = (0..<60).map { [.dark, .light, .system][$0 % 3] }
        let seen = StateValue<[ThemeMode]>([])
        for theme in themes {
            queue.enqueue {
                await settings.update { current in
                    var next = current
                    next.theme = theme
                    return next
                }
                seen.update { $0.append(settings.settings.value.theme) }
            }
        }
        await queue.drain()
        XCTAssertEqual(seen.value, themes)
        let stored = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: directory.appendingPathComponent("settings.json")))
        XCTAssertEqual(stored.theme, themes.last)
    }
}
