import Foundation
import XCTest
@testable import SearchCore

final class LineSplitterTests: XCTestCase {
    /// Lines of `body` delivered in chunks that end at `cuts` (byte offsets).
    private func lines(_ body: [UInt8], cuts: [Int]) -> [String] {
        var splitter = LineSplitter()
        var out: [String] = []
        var start = 0
        for end in cuts + [body.count] where end >= start {
            splitter.append(Data(body[start..<end])) { out.append($0) }
            start = end
        }
        if let last = splitter.finish() { out.append(last) }
        return out
    }

    func testEveryChunkBoundaryGivesTheSameLines() {
        let body = Array("event: a\r\ndata: é 🙂 ü\r\n\r\n: ping\n\ndata: {\"x\":1}\ndata: tail".utf8)
        let expected = ["event: a", "data: é 🙂 ü", "", ": ping", "", "data: {\"x\":1}", "data: tail"]
        XCTAssertEqual(lines(body, cuts: []), expected)
        // One cut anywhere: inside "\r\n", inside a multi-byte character, right after a line break.
        for cut in 0...body.count {
            XCTAssertEqual(lines(body, cuts: [cut]), expected, "cut at \(cut)")
        }
        // Byte by byte.
        XCTAssertEqual(lines(body, cuts: Array(0...body.count)), expected)
    }

    func testRandomChunksOfALongStreamGiveTheSameEvents() {
        var text = ""
        for i in 0..<300 { text += "event: delta\r\ndata: {\"n\":\(i),\"t\":\"ça va – 🙂\"}\r\n\r\n" }
        let body = Array(text.utf8)
        var generator = SplitMix(seed: 42)
        var cuts: [Int] = []
        var position = 0
        while position < body.count {
            position += Int(generator.next() % 97) + 1
            cuts.append(min(position, body.count))
        }
        var decoder = SSEDecoder()
        let events = lines(body, cuts: cuts).compactMap { decoder.feed($0) }
        XCTAssertEqual(events.count, 300)
        XCTAssertEqual(events[299], SSEEvent(event: "delta", data: "{\"n\":299,\"t\":\"ça va – 🙂\"}"))
    }

    func testEmptyLinesAndAMissingFinalLineBreak() {
        XCTAssertEqual(lines(Array("\n\n".utf8), cuts: [1]), ["", ""])
        XCTAssertEqual(lines(Array("a\r".utf8), cuts: [1]), ["a"])
        XCTAssertEqual(lines(Array("a\r\n\r".utf8), cuts: [2]), ["a", ""])
        XCTAssertEqual(lines([], cuts: []), [])
    }
}

final class RetryPolicyTests: XCTestCase {
    private struct Transient: Error {}
    private struct Fatal: Error {}

    private final class Attempts: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Result<HTTPResponse, Error>]
        private(set) var count = 0
        private(set) var waits: [TimeInterval] = []

        init(_ results: [Result<HTTPResponse, Error>]) { self.results = results }

        func next() throws -> HTTPResponse {
            lock.lock()
            defer { lock.unlock() }
            count += 1
            return try (results.isEmpty ? .success(HTTPResponse(status: 200)) : results.removeFirst()).get()
        }

        func wait(_ seconds: TimeInterval) {
            lock.lock()
            waits.append(seconds)
            lock.unlock()
        }
    }

    private let get = HTTPRequest(url: URL(string: "https://api.example/x")!)
    private let post = HTTPRequest(method: "POST", url: URL(string: "https://api.example/x")!, body: Data("{}".utf8))

    private func run(_ request: HTTPRequest, _ attempts: Attempts, policy: RetryPolicy = RetryPolicy()) async throws -> HTTPResponse {
        try await policy.run(request, isTransient: { $0 is Transient }, sleep: { attempts.wait($0) }) {
            try attempts.next()
        }
    }

    func testAGetIsRetriedOnTransientErrorsAndStatusesWithGrowingWaits() async throws {
        let attempts = Attempts([.failure(Transient()), .success(HTTPResponse(status: 503)), .success(HTTPResponse(status: 200))])
        let response = try await run(get, attempts)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(attempts.count, 3)
        XCTAssertEqual(attempts.waits, [0.5, 1.0])
    }

    func testAttemptsAreBoundedAndTheLastOutcomeIsReturned() async throws {
        let statuses = Attempts([502, 504, 503, 200].map { .success(HTTPResponse(status: $0)) })
        let response = try await run(get, statuses)
        XCTAssertEqual(response.status, 503)
        XCTAssertEqual(statuses.count, 3)

        let errors = Attempts([.failure(Transient()), .failure(Transient()), .failure(Transient())])
        do {
            _ = try await run(get, errors)
            XCTFail("expected the last error")
        } catch {
            XCTAssertTrue(error is Transient)
        }
        XCTAssertEqual(errors.count, 3)
    }

    func testPostsOtherStatusesAndOtherErrorsAreNotRetried() async throws {
        let posted = Attempts([.success(HTTPResponse(status: 503))])
        let response = try await run(post, posted)
        XCTAssertEqual(response.status, 503)
        XCTAssertEqual(posted.count, 1)

        let postFailure = Attempts([.failure(Transient())])
        do { _ = try await run(post, postFailure) } catch { XCTAssertTrue(error is Transient) }
        XCTAssertEqual(postFailure.count, 1)

        for status in [200, 400, 401, 404, 429, 500] {
            let attempts = Attempts([.success(HTTPResponse(status: status))])
            _ = try await run(get, attempts)
            XCTAssertEqual(attempts.count, 1, "status \(status)")
        }

        let fatal = Attempts([.failure(Fatal())])
        do { _ = try await run(get, fatal) } catch { XCTAssertTrue(error is Fatal) }
        XCTAssertEqual(fatal.count, 1)
    }

    func testCancellationDuringTheWaitStopsRetrying() async {
        let attempts = Attempts([.success(HTTPResponse(status: 503)), .success(HTTPResponse(status: 200))])
        let policy = RetryPolicy(maxAttempts: 3, baseDelay: 30)
        let task = Task {
            try await policy.run(get, isTransient: { _ in true }) { try attempts.next() }
        }
        while attempts.count == 0 { await Task.yield() }
        task.cancel()
        let started = Date()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(attempts.count, 1)
    }
}

final class OrderedTaskQueueTests: XCTestCase {
    func testWorkRunsOneAtATimeInSubmissionOrder() async {
        let queue = OrderedTaskQueue()
        let log = StateValue<[Int]>([])
        let running = StateValue(0)
        for i in 0..<200 {
            queue.enqueue {
                let overlapping = running.update { $0 += 1 }
                XCTAssertEqual(overlapping, 1)
                // Later items would overtake an earlier one that waits, if order were not kept.
                if i % 7 == 0 { try? await Task.sleep(nanoseconds: 200_000) } else { await Task.yield() }
                running.update { $0 -= 1 }
                log.update { $0.append(i) }
            }
        }
        await queue.drain()
        XCTAssertEqual(log.value, Array(0..<200))
    }
}
