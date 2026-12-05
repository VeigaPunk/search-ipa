import Foundation
import XCTest
@testable import SearchCore

final class SettingsRepositoryImplTests: XCTestCase {
    func testMissingFileReadsAsDefaults() throws {
        let dir = try makeTempDirectory(self)
        let repo = SettingsRepositoryImpl(fileURL: dir.appendingPathComponent("settings.json"))
        XCTAssertEqual(repo.settings.value, AppSettings())
        XCTAssertEqual(repo.settings.value.unsavedProviders, [.brave])
    }

    func testDamagedFileReadsAsDefaults() throws {
        let dir = try makeTempDirectory(self)
        let url = dir.appendingPathComponent("settings.json")
        try Data("{\"theme\":".utf8).write(to: url)
        XCTAssertEqual(SettingsRepositoryImpl(fileURL: url).settings.value, AppSettings())
    }

    func testUpdatePersistsBeforeReturningAndSurvivesARestart() async throws {
        let dir = try makeTempDirectory(self)
        let url = dir.appendingPathComponent("nested/settings.json")
        let repo = SettingsRepositoryImpl(fileURL: url)
        await repo.update { _ in AppSettings(theme: .dark, defaultMode: .pro, unsavedProviders: [.exa, .brave]) }

        XCTAssertEqual(repo.settings.value.theme, .dark)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(stored?["theme"] as? String, "DARK")
        XCTAssertEqual(stored?["defaultMode"] as? String, "PRO")
        XCTAssertEqual(stored?["unsavedProviders"] as? [String], ["EXA", "BRAVE"])

        let reopened = SettingsRepositoryImpl(fileURL: url)
        XCTAssertEqual(reopened.settings.value, AppSettings(theme: .dark, defaultMode: .pro, unsavedProviders: [.exa, .brave]))
    }

    func testAnEmptyUnsavedSetKeepsEveryProviderWhileAnAbsentOneIsTheDefault() async throws {
        let dir = try makeTempDirectory(self)
        let url = dir.appendingPathComponent("settings.json")
        let repo = SettingsRepositoryImpl(fileURL: url)
        await repo.update { var s = $0; s.unsavedProviders = []; return s }
        XCTAssertEqual(SettingsRepositoryImpl(fileURL: url).settings.value.unsavedProviders, [])

        try Data("{\"theme\":\"LIGHT\"}".utf8).write(to: url)
        let legacy = SettingsRepositoryImpl(fileURL: url).settings.value
        XCTAssertEqual(legacy.theme, .light)
        XCTAssertEqual(legacy.unsavedProviders, [.brave])
    }

    func testConcurrentUpdatesAreAppliedOneAtATime() async throws {
        let dir = try makeTempDirectory(self)
        let url = dir.appendingPathComponent("settings.json")
        let repo = SettingsRepositoryImpl(fileURL: url)
        await withTaskGroup(of: Void.self) { group in
            for provider in Provider.allCases {
                group.addTask { await repo.update { var s = $0; s.unsavedProviders.insert(provider); return s } }
            }
        }
        XCTAssertEqual(repo.settings.value.unsavedProviders, Set(Provider.allCases))
        XCTAssertEqual(SettingsRepositoryImpl(fileURL: url).settings.value.unsavedProviders, Set(Provider.allCases))
    }
}
