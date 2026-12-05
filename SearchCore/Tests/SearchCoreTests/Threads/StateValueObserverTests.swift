import Foundation
import XCTest
@testable import SearchCore

/// Regression: cancelling a task that observes a `StateValue` while another thread sets it used to
/// deadlock (the setter yielded under the lock `onTermination` needed). Bounded: a deadlock fails the
/// test after a few seconds instead of hanging the suite.
final class StateValueObserverTests: XCTestCase {
    func testCancellingAnObserverWhileValuesAreSetNeverDeadlocks() async throws {
        let finished = StateValue<Int>(0)
        let rounds = 200
        Task.detached {
            for round in 0..<rounds {
                let value = StateValue<Int>(0)
                let observer = Task { for await _ in value.values() {} }
                if round % 2 == 0 { try? await Task.sleep(nanoseconds: 100_000) }
                let writer = Task { for i in 0..<100 { value.set(i) } }
                observer.cancel()
                await writer.value
                await observer.value
                finished.set(round + 1)
            }
        }
        let deadline = Date().addingTimeInterval(5)
        while finished.value < rounds, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(finished.value, rounds, "an observer cancelled while values were set did not end (deadlock)")
    }
}
