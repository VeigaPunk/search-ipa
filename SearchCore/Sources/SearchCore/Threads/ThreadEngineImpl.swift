import Foundation

/// Runs answers in unstructured tasks so they keep streaming when the screen changes.
///
/// Each running turn has one task per thread. Backend events are applied to a local buffer; a
/// writer persists the buffer at most every `flushInterval`, so a stream of tiny text deltas costs
/// ~12 state updates per second while no text is lost: the final state is always written when the
/// turn ends (complete, failed or stopped).
public final class ThreadEngineImpl: ThreadEngine, @unchecked Sendable {
    static let genericError = "Something went wrong while answering. Try again."
    private static let titleMax = 80

    private let threads: ThreadRepository
    private let backend: SearchBackend
    private let now: @Sendable () -> Date
    private let activeProvider: @Sendable () async -> Provider?
    /// The language the answer to a question should be written in, given the thread's earlier turns.
    private let answerLanguage: @Sendable (String, [Turn]) -> AnswerLanguage
    private let flushInterval: UInt64
    /// How often a running answer checks that its thread still exists.
    private let deletionCheckInterval: UInt64 = 100_000_000

    private struct Job {
        let token: UUID
        let task: Task<Void, Never>
    }

    private let lock = NSLock()
    private var jobs: [String: Job] = [:]

    /// The run allowed to write each turn, by turn id: the run of whoever created or last reset the
    /// turn, taken under `writeGate` with that write. A run whose turn was taken over before it
    /// started does not start; one replaced while running never writes over the turn afterwards.
    private var owners: [String: UUID] = [:]

    /// Serialises read-modify-write of threads so concurrent turns never overwrite each other.
    private let writeGate = AsyncGate()

    public convenience init(threads: ThreadRepository, backend: SearchBackend,
                            now: @escaping @Sendable () -> Date,
                            activeProvider: @escaping @Sendable () async -> Provider?,
                            answerLanguage: @escaping @Sendable (String, [Turn]) -> AnswerLanguage) {
        self.init(threads: threads, backend: backend, now: now, activeProvider: activeProvider,
                  answerLanguage: answerLanguage, flushInterval: 0.08)
    }

    init(threads: ThreadRepository, backend: SearchBackend, now: @escaping @Sendable () -> Date,
         activeProvider: @escaping @Sendable () async -> Provider?,
         answerLanguage: @escaping @Sendable (String, [Turn]) -> AnswerLanguage = { _, _ in .english },
         flushInterval: TimeInterval) {
        self.threads = threads
        self.backend = backend
        self.now = now
        self.activeProvider = activeProvider
        self.answerLanguage = answerLanguage
        self.flushInterval = UInt64(flushInterval * 1_000_000_000)
    }

    // MARK: ThreadEngine

    public func ask(threadId: String?, query: String, mode: SearchMode, focus: Focus) async throws -> String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw SearchError(.unknown, "Type a question first.") }
        if let threadId { await cancelAndJoin(threadId) }

        // Decided once: the turn is tagged with the provider its request is routed to.
        guard let provider = await activeProvider() else { throw SearchError.signedOut() }
        let createdAt = epochMillis(now())
        let turn = Turn(id: UUID().uuidString, query: text, mode: mode, focus: focus, createdAt: createdAt,
                        status: .streaming, provider: provider)
        let owner = UUID()
        let thread: SearchThread = try await writeGate.run {
            var updated: SearchThread
            if let threadId {
                guard let existing = find(threadId) else { throw SearchError(.unknown, "This thread no longer exists.") }
                updated = existing
                updated.turns.append(turn)
                updated.updatedAt = createdAt
            } else {
                updated = SearchThread(id: UUID().uuidString, title: Self.titleFor(text), turns: [turn],
                                       createdAt: createdAt, updatedAt: createdAt)
            }
            await threads.upsert(updated)
            locked { owners[turn.id] = owner }
            return updated
        }
        run(threadId: thread.id, turn: turn, history: Array(thread.turns.dropLast()), owner: owner)
        return thread.id
    }

    public func stop(threadId: String) {
        locked { jobs[threadId] }?.task.cancel()
    }

    public func retry(threadId: String, turnId: String, provider picked: Provider?) async {
        await cancelAndJoin(threadId)
        // Unless one was picked, a retry goes to the provider active now, which may not be the one that failed.
        let active = await activeProvider()
        let provider = picked ?? active
        let owner = UUID()
        let reset: (Turn, [Turn])? = await writeGate.run {
            guard var thread = find(threadId), let index = thread.turns.firstIndex(where: { $0.id == turnId }) else { return nil }
            var turn = thread.turns[index]
            turn.answer = ""
            turn.sources = []
            turn.related = []
            turn.status = .streaming
            turn.statusMessage = nil
            turn.error = nil
            turn.provider = provider
            let history = Array(thread.turns[..<index])
            thread.turns[index] = turn
            thread.updatedAt = epochMillis(now())
            await threads.upsert(thread)
            // From this reset on the turn is this retry's, whichever retry gets to start its run first.
            locked { owners[turnId] = owner }
            return (turn, history)
        }
        guard let (turn, history) = reset else { return }
        run(threadId: threadId, turn: turn, history: history, owner: owner)
    }

    public func isRunning(threadId: String) -> Bool {
        locked { jobs[threadId] != nil }
    }

    // MARK: Runs

    private func cancelAndJoin(_ threadId: String) async {
        guard let job = locked({ jobs[threadId] }) else { return }
        job.task.cancel()
        await job.task.value
    }

    private func run(threadId: String, turn: Turn, history: [Turn], owner: UUID) {
        // Two retries of one turn can race past their cancelAndJoin: the one that reset the turn last runs.
        locked {
            guard owners[turn.id] == owner else { return }
            let token = UUID()
            let task = Task.detached { [self] in
                await execute(threadId: threadId, turn: turn, history: history, owner: owner)
                locked {
                    if jobs[threadId]?.token == token { jobs[threadId] = nil }
                    if owners[turn.id] == owner { owners[turn.id] = nil }
                }
            }
            // One running turn per thread: a run that lost a race must not keep streaming where stop() cannot reach it.
            jobs.updateValue(Job(token: token, task: task), forKey: threadId)?.task.cancel()
        }
    }

    private func execute(threadId: String, turn: Turn, history: [Turn], owner: UUID) async {
        let buffer = TurnBuffer(turn)
        let request = AskRequest(query: turn.query, history: history, mode: turn.mode, focus: turn.focus, provider: turn.provider,
                                 language: answerLanguage(turn.query, history))
        let backend = self.backend
        let interval = flushInterval
        let deletionCheck = deletionCheckInterval
        var final: Turn
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                // Also when a child fails: the group would otherwise wait for the others, which never end on their own.
                defer { group.cancelAll() }
                group.addTask {
                    for try await event in backend.ask(request) { buffer.apply(event) }
                }
                // Deleting the thread ends its answer even without stop(): no more network, no more writes.
                group.addTask { [self] in
                    while true {
                        try await Task.sleep(nanoseconds: deletionCheck)
                        if find(threadId) == nil { throw ThreadDeleted() }
                    }
                }
                group.addTask { [self] in
                    while await buffer.changed() {
                        guard await persist(threadId: threadId, turn: buffer.snapshot(), owner: owner) else { throw ThreadDeleted() }
                        try await Task.sleep(nanoseconds: interval)
                    }
                }
                // The first child to finish is the answer (the others only end by failing or cancellation).
                _ = try await group.next()
            }
            try Task.checkCancellation()
            final = buffer.snapshot()
            final.status = .complete
            final.statusMessage = nil
        } catch {
            final = buffer.snapshot()
            final.statusMessage = nil
            if Task.isCancelled || error is CancellationError || error is ThreadDeleted {
                final.status = .stopped
            } else {
                final.status = .failed
                final.error = (error as? SearchError)?.message ?? Self.genericError
            }
        }
        await persist(threadId: threadId, turn: final, owner: owner)
    }

    /// Replaces the turn in its thread. False when the thread was deleted meanwhile or another run owns the turn.
    @discardableResult
    private func persist(threadId: String, turn: Turn, owner: UUID) async -> Bool {
        await writeGate.run {
            guard locked({ owners[turn.id] == owner }), var thread = find(threadId),
                  let index = thread.turns.firstIndex(where: { $0.id == turn.id }) else { return false }
            thread.turns[index] = turn
            thread.updatedAt = epochMillis(now())
            await threads.upsert(thread)
            return true
        }
    }

    private func find(_ threadId: String) -> SearchThread? {
        threads.threads.value.first { $0.id == threadId }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// One line, at most 80 characters, cut at a word boundary when possible.
    static func titleFor(_ query: String) -> String {
        let line = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if line.count <= titleMax { return line }
        let cut = String(line.prefix(titleMax - 1))
        var head = cut
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) >= titleMax / 2 {
            head = String(cut[..<space])
        }
        while let last = head.last, " ,;:-.".contains(last) { head.removeLast() }
        return head + "…"
    }
}

private struct ThreadDeleted: Error {}

/// Accumulates backend events for one turn. Text deltas are appended to a buffer and only folded into
/// the turn when a snapshot is taken, so a long answer is not copied on every delta.
private final class TurnBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var turn: Turn
    private var pending = ""
    /// Set by every applied event until the writer takes it; changes are conflated.
    private var changedSinceTaken = false
    private var writer: CheckedContinuation<Bool, Never>?

    init(_ turn: Turn) { self.turn = turn }

    func apply(_ event: AnswerEvent) {
        lock.lock()
        switch event {
        case let .status(message): turn.statusMessage = message
        case let .sources(sources): turn.sources = sources
        case let .textDelta(text), let .appText(text): pending += text
        case let .related(questions): turn.related = questions
        }
        lock.unlock()
        signal()
    }

    private func signal() {
        lock.lock()
        if let writer {
            self.writer = nil
            lock.unlock()
            writer.resume(returning: true)
        } else {
            changedSinceTaken = true
            lock.unlock()
        }
    }

    /// Waits for an event applied since the last call; false once the waiting task is cancelled.
    func changed() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                wait(continuation)
            }
        } onCancel: {
            lock.lock()
            let writer = self.writer
            self.writer = nil
            lock.unlock()
            writer?.resume(returning: false)
        }
    }

    private func wait(_ continuation: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if changedSinceTaken {
            changedSinceTaken = false
            lock.unlock()
            continuation.resume(returning: true)
        } else if Task.isCancelled {
            lock.unlock()
            continuation.resume(returning: false)
        } else {
            writer = continuation
            lock.unlock()
        }
    }

    func snapshot() -> Turn {
        lock.lock()
        defer { lock.unlock() }
        if !pending.isEmpty {
            turn.answer += pending
            pending = ""
        }
        return turn
    }
}
