import Foundation

/// Runs submitted work one item at a time, in submission order, without the submitter waiting:
/// e.g. settings changes from taps, so two quick toggles apply in the order they were made (one
/// unstructured `Task` per change gives no such order).
public final class OrderedTaskQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    public init() {}

    public func enqueue(_ work: @escaping @Sendable () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let previous = last
        last = Task {
            await previous?.value
            await work()
        }
    }

    /// Returns once everything enqueued so far has run.
    public func drain() async {
        await tail()?.value
    }

    private func tail() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return last
    }
}
