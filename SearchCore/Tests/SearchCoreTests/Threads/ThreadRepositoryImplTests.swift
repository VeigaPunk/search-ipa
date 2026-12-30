import Foundation
import XCTest
@testable import SearchCore

final class ThreadRepositoryImplTests: XCTestCase {
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent("threads.json") }

    override func setUpWithError() throws {
        dir = try makeTempDirectory(self)
    }

    private func repository(_ settings: SettingsRepository = MemorySettings(),
                            readFile: (@Sendable (URL) throws -> Data?)? = nil) -> ThreadRepositoryImpl {
        ThreadRepositoryImpl(fileURL: file, settings: settings, now: { fixedNow }, writeInterval: 0.01,
                             readFile: readFile ?? { try? Data(contentsOf: $0) })
    }

    private func loaded(_ settings: SettingsRepository = MemorySettings()) async -> ThreadRepositoryImpl {
        let repo = repository(settings)
        await repo.load()
        return repo
    }

    /// Thread id → turn ids, as stored in the file; empty when no file was ever written.
    private func storedTurnIds() throws -> [String: [String]] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let store = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        XCTAssertEqual(store["version"] as? Int, 1)
        var out: [String: [String]] = [:]
        for thread in store["threads"] as! [[String: Any]] {
            out[thread["id"] as! String] = (thread["turns"] as! [[String: Any]]).map { $0["id"] as! String }
        }
        return out
    }

    func testThreadsSurviveARestart() async throws {
        let a = makeThread("a", updatedAt: 1, makeTurn("a1"))
        let repo = await loaded()
        await repo.upsert(a)
        await repo.flush()

        let reopened = await loaded()
        XCTAssertEqual(reopened.threads.value, [a])
        XCTAssertEqual(reopened.thread("a"), a)
    }

    func testATurnThatWasStreamingWhenTheAppDiedComesBackStopped() async throws {
        try Data(try fixture("Threads/threads-v1.json").utf8).write(to: file)
        let repo = await loaded()

        XCTAssertEqual(repo.threads.value.map(\.id), ["s", "legacy"])
        let turn = repo.threads.value[0].turns[0]
        XCTAssertEqual(turn.status, .stopped)
        XCTAssertNil(turn.statusMessage)
        XCTAssertEqual(turn.answer, "Half an ans")
        XCTAssertNil(repo.threads.value[1].turns[0].provider)

        // The repaired turn replaces the stored streaming one.
        await repo.flush()
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(stored.contains("STREAMING"))
        XCTAssertEqual(try storedTurnIds(), ["s": ["s1"], "legacy": ["l1"]])
    }

    func testAStoreThatIsNotJSONStartsEmptyAndIsReplacedByTheNextSave() async throws {
        try Data("{\"version\":1,\"threads\":[{\"id\":\"a\",\"title\":".utf8).write(to: file)
        let repo = await loaded()
        XCTAssertTrue(repo.threads.value.isEmpty)

        await repo.upsert(makeThread("b", updatedAt: 1, makeTurn("b1")))
        await repo.flush()
        let reopened = await loaded()
        XCTAssertEqual(reopened.threads.value.map(\.id), ["b"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["threads.json"])
    }

    func testADamagedStoreKeepsTheThreadsAndTurnsThatStillDecode() async throws {
        try Data(try fixture("Threads/threads-damaged.json").utf8).write(to: file)
        let repo = await loaded()

        XCTAssertEqual(repo.threads.value.map(\.id), ["a", "m", "s"])
        XCTAssertEqual(repo.threads.value[0].turns[0].sources, [Source(url: "https://example.com/1", title: "First")])
        XCTAssertEqual(repo.threads.value[1].turns.map(\.id), ["m1"])
        XCTAssertEqual(repo.threads.value[1].turns[0].mode, .pro)
        XCTAssertEqual(repo.threads.value[1].turns[0].provider, .parallel)
        XCTAssertEqual(repo.threads.value[2].turns[0].status, .stopped)

        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), ["a": ["a1"], "m": ["m1"], "s": ["s1"]])
    }

    func testAnUnreadableStoreIsNeverOverwrittenAndChangesStayInMemoryUntilItCanBeRead() async throws {
        let original = Data("{\"version\":1,\"threads\":[]}".utf8)
        try original.write(to: file)
        let failing = FailingReader()
        let repo = repository(readFile: { url in try failing.read(url) })
        await repo.load()
        XCTAssertTrue(repo.threads.value.isEmpty)

        let b = makeThread("b", updatedAt: 1, makeTurn("b1"))
        await repo.upsert(b)
        let saved = await repo.flush()
        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: file), original, "the store is not overwritten unread")
        XCTAssertEqual(repo.threads.value, [b])

        failing.failing = false
        let recovered = await repo.flush()
        XCTAssertTrue(recovered)
        XCTAssertEqual(try storedTurnIds(), ["b": ["b1"]])
    }

    func testThreadsAreOrderedByMostRecentUpdate() async throws {
        let repo = await loaded()
        await repo.upsert(makeThread("old", updatedAt: 1, makeTurn("o")))
        await repo.upsert(makeThread("new", updatedAt: 5, makeTurn("n")))
        await repo.upsert(makeThread("mid", updatedAt: 3, makeTurn("m")))
        XCTAssertEqual(repo.threads.value.map(\.id), ["new", "mid", "old"])
        await repo.upsert(makeThread("old", updatedAt: 9, makeTurn("o")))
        XCTAssertEqual(repo.threads.value.map(\.id), ["old", "new", "mid"])
    }

    func testRapidUpsertsEndWithTheLatestStateOnDiskWithoutAnExplicitFlush() async throws {
        let repo = await loaded()
        for i in 1...30 {
            await repo.upsert(makeThread("a", updatedAt: Int64(i), makeTurn("a1", answer: "Answer \(i)")))
        }
        await eventually {
            (try? JSONDecoder().decode(StoredStore.self, from: Data(contentsOf: self.file)))?.threads.first?.turns.first?.answer == "Answer 30"
        }
    }

    func testStreamingUpsertsAreCoalescedWhileTurnEndWritesAtOnce() async throws {
        let repo = ThreadRepositoryImpl(
            fileURL: file,
            settings: MemorySettings(),
            now: { fixedNow },
            writeInterval: 0.01,
            streamingWriteInterval: 5
        )
        await repo.load()

        await repo.upsert(makeThread("a", updatedAt: 1, makeTurn("a1", status: .streaming, answer: "start")))
        await eventually {
            (try? JSONDecoder().decode(StoredStore.self, from: Data(contentsOf: self.file)))?.threads.first?.turns.first?.answer == "start"
        }

        // Streaming chunks keep flowing without rewriting the store on every tick.
        for i in 2...10 {
            await repo.upsert(makeThread("a", updatedAt: Int64(i), makeTurn("a1", status: .streaming, answer: "chunk \(i)")))
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual((try? JSONDecoder().decode(StoredStore.self, from: Data(contentsOf: file)))?.threads.first?.turns.first?.answer, "start")

        // The finished turn lands promptly even though the streaming cadence is five seconds.
        await repo.upsert(makeThread("a", updatedAt: 11, makeTurn("a1", status: .complete, answer: "final")))
        await eventually(timeout: 1) {
            (try? JSONDecoder().decode(StoredStore.self, from: Data(contentsOf: self.file)))?.threads.first?.turns.first?.answer == "final"
        }
    }

    func testADeletedThreadStaysDeletedEvenIfALateWriteArrives() async throws {
        let repo = await loaded()
        let a = makeThread("a", updatedAt: 1, makeTurn("a1"))
        await repo.upsert(a)
        await repo.delete("a")
        await repo.upsert(a)
        XCTAssertTrue(repo.threads.value.isEmpty)
        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), [:])
    }

    func testRestoreAfterDeleteSurvivesSaveAndLoad() async throws {
        let repo = await loaded()
        let a = makeThread("a", updatedAt: 1, makeTurn("a1"))
        await repo.upsert(a)
        await repo.flush()
        await repo.delete("a")
        await repo.flush()
        XCTAssertTrue(repo.threads.value.isEmpty)
        XCTAssertEqual(try storedTurnIds(), [:])

        await repo.restore(a)
        XCTAssertEqual(repo.threads.value, [a])
        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), ["a": ["a1"]])

        let reopened = await loaded()
        XCTAssertEqual(reopened.threads.value, [a])
        XCTAssertEqual(reopened.thread("a"), a)

        // Restoring cleared the deleted mark: a later write of the thread applies again.
        let updated = makeThread("a", updatedAt: 2, makeTurn("a2"))
        await repo.upsert(updated)
        XCTAssertEqual(repo.thread("a"), updated)
    }

    func testClearRemovesEverythingFromMemoryAndDisk() async throws {
        let repo = await loaded()
        await repo.upsert(makeThread("a", updatedAt: 1, makeTurn("a1")))
        await repo.flush()
        await repo.clear()
        XCTAssertTrue(repo.threads.value.isEmpty)
        XCTAssertEqual(try storedTurnIds(), [:])
        let reopened = await loaded()
        XCTAssertTrue(reopened.threads.value.isEmpty)
    }

    // MARK: Retention by provider

    func testABraveAnswerIsShownButNeverWritten() async throws {
        let repo = await loaded()
        let brave = makeThread("b", updatedAt: 1, makeTurn("b1", provider: .brave))
        await repo.upsert(brave)
        await repo.flush()
        XCTAssertEqual(repo.threads.value, [brave])
        XCTAssertEqual(try storedTurnIds(), [:])
        XCTAssertFalse(((try? String(contentsOf: file, encoding: .utf8)) ?? "").contains("Answer b1"))
    }

    func testAThreadWithExaAndBraveTurnsIsStoredWithTheExaTurnOnly() async throws {
        let repo = await loaded()
        let mixed = makeThread("m", updatedAt: 1, makeTurn("e1", provider: .exa), makeTurn("b1", provider: .brave))
        await repo.upsert(mixed)
        await repo.flush()
        XCTAssertEqual(repo.threads.value, [mixed], "memory keeps every turn for the session")
        XCTAssertEqual(try storedTurnIds(), ["m": ["e1"]])
    }

    func testATurnWithNoRecordedProviderIsStored() async throws {
        let repo = await loaded(MemorySettings(AppSettings(unsavedProviders: Set(Provider.allCases))))
        await repo.upsert(makeThread("l", updatedAt: 1, makeTurn("l1", provider: nil)))
        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), ["l": ["l1"]])
    }

    func testTurningBraveSavingOnStoresTheBraveAnswersAlreadyInMemory() async throws {
        let settings = MemorySettings()
        let repo = await loaded(settings)
        await repo.upsert(makeThread("b", updatedAt: 1, makeTurn("b1", provider: .brave)))
        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), [:])

        await settings.update { var s = $0; s.unsavedProviders = []; return s }
        await eventually { (try? self.storedTurnIds()) == ["b": ["b1"]] }
    }

    func testTurningExaSavingOffRemovesItsStoredTurnsAndKeepsThemInMemory() async throws {
        let settings = MemorySettings()
        let repo = await loaded(settings)
        let thread = makeThread("m", updatedAt: 1, makeTurn("e1", provider: .exa), makeTurn("p1", provider: .parallel))
        await repo.upsert(thread)
        await repo.upsert(makeThread("e", updatedAt: 2, makeTurn("e2", provider: .exa)))
        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), ["m": ["e1", "p1"], "e": ["e2"]])

        // No mutation follows: the settings change alone rewrites the file.
        await settings.update { var s = $0; s.unsavedProviders.insert(.exa); return s }
        await eventually { (try? self.storedTurnIds()) == ["m": ["p1"]] }
        XCTAssertEqual(repo.threads.value.map(\.id), ["e", "m"])
        XCTAssertEqual(repo.thread("m"), thread)
    }

    func testAStoredBraveTurnLeavesTheFileOnLoadWhenBraveIsNotKept() async throws {
        let keepAll = MemorySettings(AppSettings(unsavedProviders: []))
        let first = await loaded(keepAll)
        await first.upsert(makeThread("b", updatedAt: 1, makeTurn("b1", provider: .brave)))
        await first.flush()
        XCTAssertEqual(try storedTurnIds(), ["b": ["b1"]])

        let repo = await loaded()
        XCTAssertEqual(repo.threads.value.map(\.id), ["b"], "still shown this session")
        await repo.flush()
        XCTAssertEqual(try storedTurnIds(), [:])
    }

    func testRepositoryWorksWithTheRealSettingsRepository() async throws {
        let settings = SettingsRepositoryImpl(fileURL: dir.appendingPathComponent("settings.json"))
        let repo = ThreadRepositoryImpl(fileURL: file, settings: settings, now: { fixedNow })
        await repo.load()
        await repo.upsert(makeThread("m", updatedAt: 1, makeTurn("e1", provider: .exa), makeTurn("b1", provider: .brave)))
        await eventually { (try? self.storedTurnIds()) == ["m": ["e1"]] }
        await settings.update { var s = $0; s.unsavedProviders = []; return s }
        await eventually { (try? self.storedTurnIds()) == ["m": ["e1", "b1"]] }
    }
}

private struct StoredStore: Decodable {
    var threads: [SearchThread]
}

private final class FailingReader: @unchecked Sendable {
    private let lock = NSLock()
    private var _failing = true
    var failing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _failing }
        set { lock.lock(); _failing = newValue; lock.unlock() }
    }

    func read(_ url: URL) throws -> Data? {
        if failing { throw CocoaError(.fileReadNoPermission) }
        return try Data(contentsOf: url)
    }
}
