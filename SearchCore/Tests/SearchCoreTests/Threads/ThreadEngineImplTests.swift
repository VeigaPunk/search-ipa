import Foundation
import XCTest
@testable import SearchCore

/// In-memory repository that records every upsert, and any upsert of a deleted thread.
private final class MemoryRepository: ThreadRepository, @unchecked Sendable {
    let threads = StateValue<[SearchThread]>([])
    private let lock = NSLock()
    private var deleted = Set<String>()
    private var _upserts: [SearchThread] = []
    private var _resurrections: [SearchThread] = []

    var upserts: [SearchThread] { lock.lock(); defer { lock.unlock() }; return _upserts }
    var resurrections: [SearchThread] { lock.lock(); defer { lock.unlock() }; return _resurrections }

    func load() async {}
    func thread(_ id: String) -> SearchThread? { threads.value.first { $0.id == id } }

    func upsert(_ thread: SearchThread) async { record(thread) }
    func delete(_ id: String) async { remove(id) }
    func clear() async { for thread in threads.value { remove(thread.id) } }

    private func record(_ thread: SearchThread) {
        lock.lock()
        _upserts.append(thread)
        if deleted.contains(thread.id) { _resurrections.append(thread) }
        lock.unlock()
        threads.update { list in
            list.removeAll { $0.id == thread.id }
            list.append(thread)
            list.sort { $0.updatedAt > $1.updatedAt }
        }
    }

    private func remove(_ id: String) {
        lock.lock()
        deleted.insert(id)
        lock.unlock()
        threads.update { $0.removeAll { $0.id == id } }
    }

    func only(_ id: String) -> Turn? { thread(id)?.turns.first }
}

/// Backend whose answers are scripted per call; records each request and each ended stream.
private final class ScriptedBackend: SearchBackend, @unchecked Sendable {
    typealias Script = @Sendable (_ emit: @escaping @Sendable (AnswerEvent) -> Void) async throws -> Void

    private let lock = NSLock()
    private var scripts: [Script] = []
    private var _requests: [AskRequest] = []
    private var _ended = 0

    var requests: [AskRequest] { lock.lock(); defer { lock.unlock() }; return _requests }
    var ended: Int { lock.lock(); defer { lock.unlock() }; return _ended }

    @discardableResult
    func then(_ script: @escaping Script) -> ScriptedBackend {
        lock.lock()
        scripts.append(script)
        lock.unlock()
        return self
    }

    func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        lock.lock()
        _requests.append(request)
        let script = scripts.removeFirst()
        lock.unlock()
        return answerStream { [self] emit in
            defer { markEnded() }
            try await script(emit)
        }
    }

    private func markEnded() {
        lock.lock()
        _ended += 1
        lock.unlock()
    }

    func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] { [] }
}

/// Suspends until cancelled.
private func awaitCancellation() async throws {
    while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
}

private final class ActiveProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Provider? = .exa
    var value: Provider? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

final class ThreadEngineImplTests: XCTestCase {
    private let a = Source(url: "https://a.example/one", title: "A")
    private let b = Source(url: "https://b.example/two", title: "B")
    private let active = ActiveProvider()

    private func engine(_ repo: ThreadRepository, _ backend: SearchBackend) -> ThreadEngineImpl {
        let active = self.active
        return ThreadEngineImpl(threads: repo, backend: backend, now: { Date() },
                                activeProvider: { active.value }, flushInterval: 0.02)
    }

    private func settled(_ engine: ThreadEngineImpl, _ id: String) async {
        await eventually { !engine.isRunning(threadId: id) }
    }

    func testEventsAreAppliedInOrderAndTheTurnCompletes() async throws {
        let repo = MemoryRepository()
        let (a, b) = (self.a, self.b)
        let backend = ScriptedBackend().then { emit in
            emit(.status("Searching the web"))
            emit(.sources([a]))
            emit(.textDelta("Exa is "))
            emit(.status("Writing"))
            emit(.sources([a, b]))
            emit(.textDelta("a search engine [1][2]."))
            emit(.related(["Who founded Exa?"]))
        }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "  What is Exa?  ", mode: .pro, focus: .news)
        await settled(engine, id)

        let thread = try XCTUnwrap(repo.thread(id))
        let turn = try XCTUnwrap(thread.turns.first)
        XCTAssertEqual(thread.title, "What is Exa?")
        XCTAssertEqual(turn.query, "What is Exa?")
        XCTAssertEqual(turn.status, .complete)
        XCTAssertEqual(turn.answer, "Exa is a search engine [1][2].")
        XCTAssertEqual(turn.sources, [a, b])
        XCTAssertEqual(turn.related, ["Who founded Exa?"])
        XCTAssertNil(turn.statusMessage)
        XCTAssertNil(turn.error)
        XCTAssertEqual(turn.provider, .exa)
        let request = try XCTUnwrap(backend.requests.first)
        XCTAssertEqual(request.mode, .pro)
        XCTAssertEqual(request.focus, .news)
        XCTAssertEqual(request.provider, .exa)
        XCTAssertTrue(request.history.isEmpty)
    }

    func testAskReturnsWithTheStreamingTurnAlreadySaved() async throws {
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { _ in try await awaitCancellation() })
        let id = try await engine.ask(threadId: nil, query: "Pending question", mode: .search, focus: .web)

        XCTAssertEqual(repo.only(id)?.status, .streaming)
        XCTAssertEqual(repo.only(id)?.answer, "")
        XCTAssertTrue(engine.isRunning(threadId: id))
        engine.stop(threadId: id)
        await settled(engine, id)
    }

    func testAskWithNobodySignedInThrowsSignedOutAndStoresNothing() async throws {
        let repo = MemoryRepository()
        active.value = nil
        do {
            _ = try await engine(repo, ScriptedBackend()).ask(threadId: nil, query: "q", mode: .search, focus: .web)
            XCTFail("expected signed out")
        } catch let error as SearchError {
            XCTAssertEqual(error, SearchError.signedOut())
        }
        XCTAssertTrue(repo.threads.value.isEmpty)
    }

    func testALongQuestionBecomesASingleLineTitleOfAbout80Characters() async throws {
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { _ in })
        let query = "Compare the\nenergy density, cost per kWh, cycle life and safety of " +
            "solid-state, LFP and NMC batteries for electric cars in 2025"
        let id = try await engine.ask(threadId: nil, query: query, mode: .search, focus: .web)
        await settled(engine, id)

        let title = try XCTUnwrap(repo.thread(id)?.title)
        XCTAssertLessThanOrEqual(title.count, 80)
        XCTAssertFalse(title.contains("\n"))
        XCTAssertTrue(title.hasSuffix("…"))
        XCTAssertTrue(title.hasPrefix("Compare the energy density"))
        XCTAssertEqual(ThreadEngineImpl.titleFor("  Short\tquestion  "), "Short question")
    }

    func testAProviderFailureMarksTheTurnFailedWithItsMessageAndKeepsPartialText() async throws {
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { emit in
            emit(.status("Searching"))
            emit(.textDelta("Partial"))
            throw SearchError(.outOfCredits, "You're out of Exa credits.")
        })
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        await settled(engine, id)

        let turn = try XCTUnwrap(repo.only(id))
        XCTAssertEqual(turn.status, .failed)
        XCTAssertEqual(turn.error, "You're out of Exa credits.")
        XCTAssertEqual(turn.answer, "Partial")
        XCTAssertNil(turn.statusMessage)
    }

    func testAnUnexpectedFailureMarksTheTurnFailedWithAGenericMessage() async throws {
        struct Boom: Error {}
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { _ in throw Boom() })
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        await settled(engine, id)

        XCTAssertEqual(repo.only(id)?.status, .failed)
        XCTAssertEqual(repo.only(id)?.error, ThreadEngineImpl.genericError)
    }

    func testStopKeepsThePartialAnswerAndSourcesAndCancelsTheBackend() async throws {
        let repo = MemoryRepository()
        let a = self.a
        let backend = ScriptedBackend().then { emit in
            emit(.status("Writing"))
            emit(.sources([a]))
            emit(.textDelta("Half an ans"))
            try await awaitCancellation()
        }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        await eventually { repo.only(id)?.answer == "Half an ans" }
        engine.stop(threadId: id)
        await settled(engine, id)

        let turn = try XCTUnwrap(repo.only(id))
        XCTAssertEqual(turn.status, .stopped)
        XCTAssertEqual(turn.answer, "Half an ans")
        XCTAssertEqual(turn.sources, [a])
        XCTAssertNil(turn.statusMessage)
        await eventually { backend.ended == 1 }
    }

    func testStopRightAfterAskStillEndsTheTurnAsStopped() async throws {
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { _ in try await awaitCancellation() })
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        engine.stop(threadId: id)
        await settled(engine, id)

        XCTAssertEqual(repo.only(id)?.status, .stopped)
    }

    func testAFollowUpSendsTheEarlierTurnsAsHistory() async throws {
        let repo = MemoryRepository()
        let backend = ScriptedBackend()
            .then { emit in emit(.textDelta("First answer")) }
            .then { emit in emit(.textDelta("Second answer")) }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "First", mode: .search, focus: .web)
        await settled(engine, id)
        let again = try await engine.ask(threadId: id, query: "Second", mode: .fast, focus: .code)
        await settled(engine, id)

        XCTAssertEqual(again, id)
        let thread = try XCTUnwrap(repo.thread(id))
        XCTAssertEqual(thread.title, "First")
        XCTAssertEqual(thread.turns.map(\.answer), ["First answer", "Second answer"])
        let history = backend.requests[1].history
        XCTAssertEqual(history.map(\.query), ["First"])
        XCTAssertEqual(history.first?.answer, "First answer")
        XCTAssertEqual(backend.requests[1].mode, .fast)
    }

    func testAskingWhileATurnRunsStopsThatTurnFirst() async throws {
        let repo = MemoryRepository()
        let backend = ScriptedBackend()
            .then { emit in emit(.textDelta("Partial")); try await awaitCancellation() }
            .then { emit in emit(.textDelta("Done")) }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "First", mode: .search, focus: .web)
        await eventually { repo.only(id)?.answer == "Partial" }
        _ = try await engine.ask(threadId: id, query: "Second", mode: .search, focus: .web)
        await settled(engine, id)

        let turns = try XCTUnwrap(repo.thread(id)?.turns)
        XCTAssertEqual(turns.map(\.status), [.stopped, .complete])
        XCTAssertEqual(turns.map(\.answer), ["Partial", "Done"])
    }

    func testAskingOnADeletedThreadFails() async throws {
        let repo = MemoryRepository()
        do {
            _ = try await engine(repo, ScriptedBackend()).ask(threadId: "gone", query: "q", mode: .search, focus: .web)
            XCTFail("expected an error")
        } catch let error as SearchError {
            XCTAssertEqual(error.message, "This thread no longer exists.")
        }
    }

    func testRetryWithAPickedProviderAsksItAndLeavesTheActiveOneAlone() async throws {
        let repo = MemoryRepository()
        let backend = ScriptedBackend().then { emit in emit(.textDelta("One")) }.then { emit in emit(.textDelta("Two")) }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "First", mode: .search, focus: .web)
        await settled(engine, id)
        let first = try XCTUnwrap(repo.only(id))
        await engine.retry(threadId: id, turnId: first.id, provider: .brave)
        await settled(engine, id)
        XCTAssertEqual(repo.only(id)?.provider, .brave)
        XCTAssertEqual(repo.only(id)?.answer, "Two")
        XCTAssertEqual(backend.requests.map(\.provider), [.exa, .brave])
        XCTAssertEqual(active.value, .exa)
    }

    func testRetryClearsTheTurnAndReRunsItWithTheTurnsBeforeItAsHistoryAndTheProviderActiveNow() async throws {
        let repo = MemoryRepository()
        let a = self.a
        let backend = ScriptedBackend()
            .then { emit in emit(.textDelta("One")) }
            .then { emit in
                emit(.sources([a]))
                emit(.related(["stale"]))
                emit(.textDelta("Half"))
                throw SearchError(.network, "No connection.")
            }
            .then { emit in emit(.textDelta("Two")) }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "First", mode: .search, focus: .web)
        await settled(engine, id)
        _ = try await engine.ask(threadId: id, query: "Second", mode: .research, focus: .academic)
        await settled(engine, id)
        let failed = try XCTUnwrap(repo.thread(id)?.turns[1])
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(failed.error, "No connection.")

        active.value = .parallel
        await engine.retry(threadId: id, turnId: failed.id, provider: nil)
        await settled(engine, id)

        let turn = try XCTUnwrap(repo.thread(id)?.turns[1])
        XCTAssertEqual(turn.id, failed.id)
        XCTAssertEqual(turn.status, .complete)
        XCTAssertEqual(turn.answer, "Two")
        XCTAssertEqual(turn.sources, [])
        XCTAssertEqual(turn.related, [])
        XCTAssertNil(turn.error)
        XCTAssertEqual(turn.provider, .parallel)
        XCTAssertEqual(repo.thread(id)?.turns.count, 2)
        let request = backend.requests[2]
        XCTAssertEqual(request.provider, .parallel)
        XCTAssertEqual(request.mode, .research)
        XCTAssertEqual(request.focus, .academic)
        XCTAssertEqual(request.history.map(\.query), ["First"])
    }

    func testFastDeltasAreBatchedWithoutLosingText() async throws {
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { emit in
            for i in 0..<500 { emit(.textDelta("\(i % 10)")) }
        })
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        await settled(engine, id)

        let expected = (0..<500).map { "\($0 % 10)" }.joined()
        XCTAssertEqual(repo.only(id)?.answer, expected)
        XCTAssertEqual(repo.only(id)?.status, .complete)
        XCTAssertLessThan(repo.upserts.count, 100, "deltas are written in batches, not one by one")
    }

    func testDeletingARunningThreadWithoutStopEndsItAndNeverWritesItAgain() async throws {
        let repo = MemoryRepository()
        let backend = ScriptedBackend().then { emit in
            emit(.textDelta("Partial"))
            try await awaitCancellation()
        }
        let engine = engine(repo, backend)
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        await eventually { repo.only(id)?.answer == "Partial" }
        await repo.delete(id)
        await settled(engine, id)

        await eventually { backend.ended == 1 }
        XCTAssertNil(repo.thread(id))
        XCTAssertEqual(repo.resurrections, [])
    }

    func testStopThenDeleteNeverBringsTheThreadBack() async throws {
        let repo = MemoryRepository()
        let engine = engine(repo, ScriptedBackend().then { _ in try await awaitCancellation() })
        let id = try await engine.ask(threadId: nil, query: "q", mode: .search, focus: .web)
        engine.stop(threadId: id)
        await repo.delete(id)
        await settled(engine, id)

        XCTAssertNil(repo.thread(id))
        XCTAssertEqual(repo.resurrections, [])
    }
}
