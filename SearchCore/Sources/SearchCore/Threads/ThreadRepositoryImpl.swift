import Foundation

/// All threads live in memory (`threads`, most recently updated first) and are mirrored to one JSON
/// file, `{"version":1,"threads":[…]}`.
///
/// Writes are coalesced: a mutation updates memory at once and wakes a writer that saves the latest
/// snapshot. While a turn streams, saves are spaced `streamingWriteInterval` apart; the end of a turn
/// or any other change wakes the writer sooner, so the last change is always written. Each save
/// replaces the file atomically.
///
/// Only kept turns (`AppSettings.savesHistory`, read at write time) are written: a thread is stored
/// with its kept turns and left out when it has none, while memory keeps every turn for the session.
/// A settings change wakes the writer, so turning a provider's history off removes its stored turns
/// at the next save.
///
/// Loading turns a turn left streaming into a stopped one, and salvages a damaged file thread by
/// thread (and, in a damaged thread, turn by turn); the next save replaces it. A file that cannot be
/// read at all is never overwritten: changes stay in memory and each save first tries to read it again.
public final class ThreadRepositoryImpl: ThreadRepository, @unchecked Sendable {
    public let threads = StateValue<[SearchThread]>([])

    private let fileURL: URL
    private let settings: SettingsRepository
    private let now: @Sendable () -> Date
    private let writeInterval: UInt64
    private let streamingWriteInterval: UInt64
    private let readFile: @Sendable (URL) throws -> Data?

    /// Serialises loading and saving.
    private let fileGate = AsyncGate()

    private let lock = NSLock()
    /// Ids deleted in this process: a late upsert (a turn finishing as its thread is deleted) never brings one back.
    private var deleted = Set<String>()
    /// True until the file has been read (or cleared): no save may replace it unread.
    private var needsReload = true
    /// What the file holds now, as written or read; nil when unknown (the next save writes).
    private var onDisk: [SearchThread]?
    private var dirty = false
    private var immediateDirty = false
    private var waitingLong = false
    private var writerRunning = false
    private var writerWaiter: CheckedContinuation<Void, Never>?
    /// Counts the writer's waits, so that a late timer never ends the wait after its own.
    private var waitNumber = 0
    private var waitOver = false
    private var settingsObserver: Task<Void, Never>?

    public convenience init(fileURL: URL, settings: SettingsRepository, now: @escaping @Sendable () -> Date) {
        self.init(fileURL: fileURL, settings: settings, now: now, writeInterval: 0.4,
                  readFile: { url in
                      do {
                          return try Data(contentsOf: url)
                      } catch {
                          // A new library, not an existing one we failed to read.
                          if !FileManager.default.fileExists(atPath: url.path) { return nil }
                          throw error
                      }
                  })
    }

    init(fileURL: URL, settings: SettingsRepository, now: @escaping @Sendable () -> Date,
         writeInterval: TimeInterval, streamingWriteInterval: TimeInterval = 2.5,
         readFile: @escaping @Sendable (URL) throws -> Data?) {
        self.fileURL = fileURL
        self.settings = settings
        self.now = now
        self.writeInterval = UInt64(writeInterval * 1_000_000_000)
        self.streamingWriteInterval = UInt64(streamingWriteInterval * 1_000_000_000)
        self.readFile = readFile
        let changes = settings.settings.values()
        settingsObserver = Task { [weak self] in
            // Every published settings value: a policy other than the file's rewrites it.
            for await _ in changes {
                guard let self else { return }
                self.scheduleSave()
            }
        }
    }

    deinit { settingsObserver?.cancel() }

    // MARK: ThreadRepository

    public func load() async {
        await fileGate.run { reload() }
    }

    public func thread(_ id: String) -> SearchThread? {
        threads.value.first { $0.id == id }
    }

    public func upsert(_ thread: SearchThread) async {
        let applied: Bool = locked {
            if deleted.contains(thread.id) { return false }
            threads.update { list in
                list.removeAll { $0.id == thread.id }
                list.append(thread)
                list = Self.sorted(list)
            }
            return true
        }
        let streaming = thread.turns.contains { $0.status == .streaming }
        if applied { scheduleSave(immediate: !streaming) }
    }

    public func delete(_ id: String) async {
        locked {
            deleted.insert(id)
            threads.update { $0.removeAll { $0.id == id } }
        }
        scheduleSave()
    }

    public func restore(_ thread: SearchThread) async {
        locked {
            deleted.remove(thread.id)
            threads.update { list in
                list.removeAll { $0.id == thread.id }
                list.append(thread)
                list = Self.sorted(list)
            }
        }
        scheduleSave()
    }

    public func clear() async {
        await fileGate.run {
            locked {
                deleted.formUnion(threads.value.map(\.id))
                threads.set([])
                needsReload = false
            }
            do {
                try writeStore([])
                locked { onDisk = [] }
            } catch {
                // Memory is already empty; the writer retries the empty snapshot.
                locked { onDisk = nil }
                scheduleSave()
            }
        }
    }

    /// Writes the current snapshot now, bypassing the coalescing delay. Returns whether the file is
    /// in line with memory and the current settings.
    @discardableResult
    public func flush() async -> Bool {
        await fileGate.run { save() }
    }

    // MARK: Writer

    /// `immediate` changes (anything but a streaming chunk) cut short a streaming-cadence wait and the
    /// wait after a failed save; all changes still coalesce over `writeInterval` between saves.
    private func scheduleSave(immediate: Bool = true) {
        let (start, wake): (Bool, CheckedContinuation<Void, Never>?) = locked {
            dirty = true
            if immediate { immediateDirty = true }
            if writerRunning {
                guard immediate, waitingLong, let waiter = writerWaiter else { return (false, nil) }
                writerWaiter = nil
                return (false, waiter)
            }
            writerRunning = true
            return (true, nil)
        }
        wake?.resume()
        guard start else { return }
        Task.detached { [weak self] in await self?.writerLoop() }
    }

    private func writerLoop() async {
        var failures = 0
        while takeDirty() {
            let saved = await fileGate.run { save() }
            let delay: UInt64
            let long: Bool
            if saved {
                failures = 0
                long = hasStreamingTurns()
                delay = long ? streamingWriteInterval : writeInterval
            } else {
                // Retried without waiting for another change, with a delay that doubles up to 30 s.
                failures += 1
                locked { dirty = true }
                long = true
                delay = min(writeInterval << UInt64(min(failures, 6)), 30_000_000_000)
            }
            await waitBeforeNextWrite(max(delay, 1_000_000), long: long)
        }
    }

    /// Sleeps until the delay passes or, in a long wait, a change that must not wait arrives.
    private func waitBeforeNextWrite(_ nanoseconds: UInt64, long: Bool) async {
        let number: Int = locked {
            waitNumber += 1
            waitOver = false
            waitingLong = long
            return waitNumber
        }
        let timer = Task.detached { [weak self] in
            do { try await Task.sleep(nanoseconds: nanoseconds) } catch { return }
            self?.endWait(number)
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = locked {
                if waitOver || (long && immediateDirty) { return true }
                writerWaiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        timer.cancel()
    }

    /// The time of wait `number` is over, perhaps before the writer began to wait.
    private func endWait(_ number: Int) {
        let waiter: CheckedContinuation<Void, Never>? = locked {
            guard number == waitNumber else { return nil }
            waitOver = true
            let waiter = writerWaiter
            writerWaiter = nil
            return waiter
        }
        waiter?.resume()
    }

    /// Clears the dirty flags and returns true when a save is due; otherwise ends the writer.
    private func takeDirty() -> Bool {
        locked {
            immediateDirty = false
            waitingLong = false
            if dirty {
                dirty = false
                return true
            }
            writerRunning = false
            return false
        }
    }

    private func hasStreamingTurns() -> Bool {
        threads.value.contains { thread in thread.turns.contains { $0.status == .streaming } }
    }

    /// Brings the file in line with memory under the settings now. Called inside `fileGate`.
    private func save() -> Bool {
        if locked({ needsReload }) {
            reload()
            if locked({ needsReload }) { return false } // Still unreadable: never overwrite it unread.
        }
        let current = settings.settings.value
        let snapshot = threads.value.compactMap { Self.kept($0, by: current) }
        if locked({ onDisk }) == snapshot { return true }
        do {
            try writeStore(snapshot)
            locked { onDisk = snapshot }
            return true
        } catch {
            return false
        }
    }

    // MARK: File

    /// Reads the file and merges it under memory. Called inside `fileGate`. On a read failure memory
    /// is left as it is and `needsReload` stays set.
    private func reload() {
        let data: Data?
        do {
            data = try readFile(fileURL)
        } catch {
            return
        }
        let intact: [SearchThread]?
        let stored: [SearchThread]
        if let data {
            intact = try? JSONDecoder().decode(Store.self, from: data).threads
            stored = intact ?? ((try? JSONDecoder().decode(SalvagedStore.self, from: data))?.threads ?? [])
        } else {
            intact = []
            stored = []
        }
        let repaired = stored.map(Self.withoutStreamingTurns)
        locked {
            // Threads changed while the file was unreadable are newer than their stored copies.
            let memory = threads.value
            let memoryIds = Set(memory.map(\.id))
            let added = repaired.filter { !deleted.contains($0.id) && !memoryIds.contains($0.id) }
            let merged = Self.sorted(memory + added)
            threads.set(merged)
            needsReload = false
            // The file holds what was read only when it was intact and nothing needed repair.
            onDisk = (intact != nil && intact == merged) ? intact : nil
        }
        scheduleSave()
    }

    private func writeStore(_ threads: [SearchThread]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Store(version: 1, threads: threads)).write(to: fileURL, options: .atomic)
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Helpers

    static func sorted(_ threads: [SearchThread]) -> [SearchThread] {
        // Stable: equal timestamps keep their order.
        threads.enumerated().sorted { a, b in
            a.element.updatedAt != b.element.updatedAt ? a.element.updatedAt > b.element.updatedAt : a.offset < b.offset
        }.map(\.element)
    }

    /// The thread as stored: only its kept turns, or nil when it has none.
    static func kept(_ thread: SearchThread, by settings: AppSettings) -> SearchThread? {
        let kept = thread.turns.filter { settings.savesHistory($0.provider) }
        if kept.isEmpty { return nil }
        if kept.count == thread.turns.count { return thread }
        var copy = thread
        copy.turns = kept
        return copy
    }

    /// A turn still streaming when the app died can never finish: show it as stopped.
    static func withoutStreamingTurns(_ thread: SearchThread) -> SearchThread {
        guard thread.turns.contains(where: { $0.status == .streaming }) else { return thread }
        var copy = thread
        copy.turns = thread.turns.map { turn in
            guard turn.status == .streaming else { return turn }
            var stopped = turn
            stopped.status = .stopped
            stopped.statusMessage = nil
            return stopped
        }
        return copy
    }
}

private struct Store: Codable {
    var version: Int = 1
    var threads: [SearchThread]
}

/// What a damaged store still holds: each thread that decodes and, of a thread that does not, the
/// turns that do (a thread left with none is dropped). Anything else is skipped.
private struct SalvagedStore: Decodable {
    var threads: [SearchThread] = []

    private enum CodingKeys: String, CodingKey { case threads }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var entries = try c.nestedUnkeyedContainer(forKey: .threads)
        while !entries.isAtEnd {
            if let thread = try? entries.decode(SearchThread.self) {
                threads.append(thread)
            } else if let partial = try? entries.decode(PartialThread.self) {
                if !partial.thread.turns.isEmpty { threads.append(partial.thread) }
            } else {
                _ = try entries.decode(Skipped.self)
            }
        }
    }
}

/// A thread whose own fields decode, keeping the turns that do.
private struct PartialThread: Decodable {
    var thread: SearchThread

    private enum CodingKeys: String, CodingKey { case id, title, turns, createdAt, updatedAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var turns: [Turn] = []
        var entries = try c.nestedUnkeyedContainer(forKey: .turns)
        while !entries.isAtEnd {
            if let turn = try? entries.decode(Turn.self) {
                turns.append(turn)
            } else {
                _ = try entries.decode(Skipped.self)
            }
        }
        thread = SearchThread(
            id: try c.decode(String.self, forKey: .id),
            title: try c.decode(String.self, forKey: .title),
            turns: turns,
            createdAt: try c.decode(Int64.self, forKey: .createdAt),
            updatedAt: try c.decode(Int64.self, forKey: .updatedAt)
        )
    }
}

/// Consumes any JSON value.
private struct Skipped: Decodable {
    init(from decoder: Decoder) throws {}
}
