import Foundation
import XCTest
@testable import SearchCore

final class CoreTests: XCTestCase {
    func testSSEDecoderJoinsDataLinesAndSkipsComments() {
        var decoder = SSEDecoder()
        let lines = [": ping", "event: message", "data: {\"a\":", "data: 1}", "", "data: [DONE]", ""]
        let events = lines.compactMap { decoder.feed($0) }
        XCTAssertEqual(events, [SSEEvent(event: "message", data: "{\"a\":\n1}"), SSEEvent(data: "[DONE]")])
    }

    func testHistoryForOtherProviderKeepsQuestionsOnly() {
        let exa = Turn(id: "1", query: "q1", mode: .search, focus: .web, createdAt: 0, answer: "a1",
                       sources: [Source(url: "https://x.org", title: "X")], related: ["r"], status: .complete, provider: .exa)
        let legacy = Turn(id: "2", query: "q2", mode: .search, focus: .web, createdAt: 0, answer: "a2", status: .complete)
        let request = AskRequest(query: "q3", history: [exa, legacy], provider: .parallel)
        let filtered = request.history(for: .parallel)
        XCTAssertEqual(filtered.map(\.query), ["q1", "q2"])
        XCTAssertTrue(filtered.allSatisfy { $0.answer.isEmpty && $0.sources.isEmpty && $0.related.isEmpty })
        XCTAssertEqual(request.history(for: .exa)[0].answer, "a1")
    }

    func testSettingsDefaultsKeepBraveUnsavedAndLegacyTurnsSaved() throws {
        let defaults = AppSettings()
        XCTAssertFalse(defaults.savesHistory(.brave))
        XCTAssertTrue(defaults.savesHistory(.exa))
        XCTAssertTrue(defaults.savesHistory(nil))
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"theme":"DARK","unsavedProviders":["EXA","FUTURE"]}"#.utf8))
        XCTAssertEqual(decoded.theme, .dark)
        XCTAssertEqual(decoded.unsavedProviders, [.exa])
    }

    func testJSONRoundTripsIntegersWithoutFraction() {
        let body: JSON = ["n": 20, "x": 0.5, "s": "a/b", "ok": true, "none": nil]
        XCTAssertEqual(body.text, #"{"n":20,"none":null,"ok":true,"s":"a/b","x":0.5}"#)
        XCTAssertEqual(JSON.parse(body.text), body)
    }

    func testJSONIntTruncatesAndReturnsNilOutOfRange() {
        XCTAssertEqual(JSON.number(401.9).int, 401)
        XCTAssertEqual(JSON.number(-401.9).int, -401)
        XCTAssertEqual(JSON.number(Double(Int.min)).int, Int.min)
        for bad in [1e20, -1e20, Double(Int.max), Double.infinity, -Double.infinity, Double.nan] {
            XCTAssertNil(JSON.number(bad).int, "\(bad)")
        }
    }

    func testRoutingPicksBackendByCredential() async throws {
        struct Named: SearchBackend {
            let name: String
            func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
                answerStream { emit in emit(.textDelta(name)) }
            }
            func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] { [DiscoverItem(title: name, url: "https://x")] }
        }
        let credentials = FakeCredentials([.bearer(provider: .exa, accessToken: "t"), .apiKey(provider: .brave, key: "k")], active: .brave)
        let routing = RoutingBackend(credentials: credentials, exaApi: Named(name: "exaApi"), exaMcp: Named(name: "exaMcp"),
                                     parallel: Named(name: "parallel"), brave: Named(name: "brave"))
        let events = try await collect(routing.ask(AskRequest(query: "q", provider: .exa)))
        XCTAssertEqual(answerText(events), "exaMcp")
        let discovered = try await routing.discover(.top)
        XCTAssertEqual(discovered.first?.title, "brave")
        do {
            _ = try await collect(routing.ask(AskRequest(query: "q", provider: nil)))
            XCTFail("expected signed out")
        } catch let error as SearchError {
            XCTAssertEqual(error.kind, .unauthorized)
        }
    }
}
