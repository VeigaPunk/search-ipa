import Foundation

/// A thread-safe current value that can be observed as an `AsyncStream` (the Swift counterpart of a
/// Kotlin `StateFlow`). Every observer first receives the current value, then each later one; a
/// slow observer sees the newest value, not every intermediate one.
///
/// Two locks, always taken in the order `lock` → `observersLock`. Values are yielded while holding
/// `lock` (so observers see them in order) but never while holding `observersLock`: a stream's
/// termination handler takes only `observersLock`, so a consumer cancelled during a `set` cannot
/// deadlock against the stream's own internal lock.
public final class StateValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let observersLock = NSLock()
    private var current: Value
    private var observers: [UUID: AsyncStream<Value>.Continuation] = [:]

    public init(_ initial: Value) { current = initial }

    public var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    public func set(_ newValue: Value) {
        lock.lock()
        defer { lock.unlock() }
        current = newValue
        for observer in targets() { observer.yield(newValue) }
    }

    /// Applies `transform` atomically and returns the new value.
    @discardableResult
    public func update(_ transform: (inout Value) -> Void) -> Value {
        lock.lock()
        defer { lock.unlock() }
        transform(&current)
        for observer in targets() { observer.yield(current) }
        return current
    }

    public func values() -> AsyncStream<Value> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            observersLock.lock()
            observers[id] = continuation
            observersLock.unlock()
            continuation.yield(current)
            lock.unlock()
            // Set after registering: a stream that is already terminated runs the handler at once,
            // which then removes the entry just added.
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.observersLock.lock()
                self.observers[id] = nil
                self.observersLock.unlock()
            }
        }
    }

    private func targets() -> [AsyncStream<Value>.Continuation] {
        observersLock.lock()
        defer { observersLock.unlock() }
        return Array(observers.values)
    }
}
