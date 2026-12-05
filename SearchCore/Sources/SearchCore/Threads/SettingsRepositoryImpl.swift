import Foundation

/// `AppSettings` in one JSON file. The file is read synchronously at init, so the stored theme is in
/// place before the first frame; a missing or damaged file reads as the defaults. Updates are
/// applied one at a time and written atomically before `update` returns.
public final class SettingsRepositoryImpl: SettingsRepository, @unchecked Sendable {
    public let settings: StateValue<AppSettings>
    private let fileURL: URL
    private let gate = AsyncGate()

    public init(fileURL: URL) {
        self.fileURL = fileURL
        let stored = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        settings = StateValue(stored ?? AppSettings())
    }

    public func update(_ transform: @escaping @Sendable (AppSettings) -> AppSettings) async {
        await gate.run {
            let next = transform(settings.value)
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(next).write(to: fileURL, options: .atomic)
            } catch {
                // Not persisted; the change still applies for this session and the next update rewrites the file.
            }
            settings.set(next)
        }
    }
}

/// An async mutual exclusion: `run` bodies execute one at a time, in arrival order. Waiting ignores
/// cancellation, so a cancelled caller still finishes the write it started (like `NonCancellable`).
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            enter(continuation)
        }
    }

    private func enter(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if busy {
            waiters.append(continuation)
            lock.unlock()
        } else {
            busy = true
            lock.unlock()
            continuation.resume()
        }
    }

    private func release() {
        lock.lock()
        if waiters.isEmpty {
            busy = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}
