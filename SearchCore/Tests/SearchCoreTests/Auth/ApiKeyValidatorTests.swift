import Foundation
import XCTest
@testable import SearchCore

final class ApiKeyValidatorTests: XCTestCase {
    private let providers = AuthFakeProviders()
    private lazy var validator = ApiKeyValidator(transport: providers.transport)

    private func failure(_ provider: Provider, _ key: String) async -> SearchError? {
        do {
            try await validator.validate(provider, key: key)
            return nil
        } catch {
            return error as? SearchError
        }
    }

    private func kind(forExaStatus status: Int) async -> SearchError.Kind? {
        providers.exaApiKeyStatus = status
        return await failure(.exa, "exa-key-0123456789")?.kind
    }

    func testExaUnauthorizedStatusesRejectTheKey() async {
        providers.exaApiKeyStatus = 401
        let unauthorized = await failure(.exa, "exa-key-0123456789")
        XCTAssertEqual(unauthorized?.kind, .unauthorized)
        XCTAssertEqual(unauthorized?.message, "Exa didn't accept that API key. Check it at dashboard.exa.ai/api-keys.")
        providers.exaApiKeyStatus = 403
        let forbidden = await failure(.exa, "exa-key-0123456789")
        XCTAssertEqual(forbidden?.kind, .unauthorized)
        XCTAssertEqual(forbidden?.message, "This API key isn't allowed to use Exa's API. Check its team at dashboard.exa.ai.")
    }

    func testOtherNonRedirectAnswersAcceptTheKey() async throws {
        for status in [200, 400, 402, 500] {
            let kind = await kind(forExaStatus: status)
            XCTAssertNil(kind, "status \(status)")
        }
        // The check is a free read with the key in x-api-key.
        let request = try XCTUnwrap(providers.requests("api.exa.ai", "/websets/v0/teams/me").first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "https://api.exa.ai/websets/v0/teams/me")
        XCTAssertEqual(request.header("x-api-key"), "exa-key-0123456789")
        XCTAssertEqual(request.header("Accept"), "application/json")
        XCTAssertNil(request.body)
    }

    func testARedirectCannotValidateAKey() async {
        providers.exaApiKeyStatus = 302
        let error = await failure(.exa, "exa-key-0123456789")
        XCTAssertEqual(error?.kind, .network)
        XCTAssertEqual(error?.message, "Exa redirected the key check. Try again later.")

        providers.parallelAnswer = HTTPResponse(status: 307, headers: ["Location": "https://elsewhere.example/"])
        let redirected = await failure(.parallel, "parallel-key-0123456789")
        XCTAssertEqual(redirected?.kind, .network)
    }

    func testParallelKeyIsCheckedWithAFreeReadAndRejectedOnlyOn401() async throws {
        let accepted = await failure(.parallel, "parallel-key-0123456789")
        XCTAssertNil(accepted)
        let request = try XCTUnwrap(providers.requests("api.parallel.ai", "/v1/monitors/stats").first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.url.absoluteString, "https://api.parallel.ai/v1/monitors/stats")
        XCTAssertEqual(request.header("x-api-key"), "parallel-key-0123456789")

        let rejected = await failure(.parallel, "not-a-parallel-key-00000")
        XCTAssertEqual(rejected?.kind, .unauthorized)
        XCTAssertEqual(rejected?.message, "Parallel didn't accept that API key. Check it at platform.parallel.ai.")

        // Anything but the invalid-key answer means the check could not judge the key.
        for status in [402, 403, 404, 429, 500] {
            providers.parallelAnswer = authJSON(status, #"{"type":"error","error":{"ref_id":"r","message":"x"}}"#)
            let failure = await failure(.parallel, "parallel-key-0123456789")
            XCTAssertNil(failure, "status \(status)")
        }
    }

    func testBraveKeyIsRejectedOnlyOnTheInvalidTokenCode() async throws {
        let accepted = await failure(.brave, "BSA-brave-key-0123456789")
        XCTAssertNil(accepted)
        let request = try XCTUnwrap(providers.requests("api.search.brave.com", "/res/v1/web/search").first)
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.query, ["q": "brave", "count": "1"])
        XCTAssertEqual(request.header("X-Subscription-Token"), "BSA-brave-key-0123456789")
        XCTAssertNil(request.header("x-api-key"))

        let rejected = await failure(.brave, "BSA-unknown-key-000000")
        XCTAssertEqual(rejected?.kind, .unauthorized)
        XCTAssertEqual(rejected?.message, "Brave Search didn't accept that API key. Check it at api-dashboard.search.brave.com.")

        // Keys are plan-scoped: a valid key refused by an endpoint outside its plan is still accepted,
        // whatever status carries the refusal.
        let notJudged = [
            authBraveError(403, "OPTION_NOT_IN_PLAN", "The option is not subscribed in the plan."),
            authBraveError(401, "OPTION_NOT_IN_PLAN", "The option is not subscribed in the plan."),
            authBraveError(422, "VALIDATION", "Unable to validate request parameter(s)"),
            authBraveError(429, "RATE_LIMITED", "Request rate limit exceeded for plan."),
            HTTPResponse(status: 502, text: "<html>Bad gateway</html>"),
        ]
        for answer in notJudged {
            providers.braveAnswer = answer
            let failure = await failure(.brave, "BSA-brave-key-0123456789")
            XCTAssertNil(failure, answer.text)
        }
    }

    func testANetworkFailureIsANetworkErrorNamingTheProvider() async {
        providers.offline = ["api.exa.ai", "api.parallel.ai", "api.search.brave.com"]
        for provider in Provider.allCases {
            let error = await failure(provider, "some-key-0123456789")
            XCTAssertEqual(error?.kind, .network)
            XCTAssertEqual(error?.message, "Couldn't reach \(provider.label). Check your connection and try again.")
        }
    }

    func testAKeyWithCharactersHeadersCannotCarryIsRejectedWithoutARequest() async {
        for provider in Provider.allCases {
            for key in ["a key", "kéy-0123456789", "key\t0123456789"] {
                let error = await failure(provider, key)
                XCTAssertEqual(error?.kind, .unauthorized)
                XCTAssertEqual(error?.message, "That doesn't look like a valid \(provider.label) API key.")
            }
        }
        XCTAssertTrue(providers.transport.requests.isEmpty)
    }

    func testThePreviewNeverShowsMoreThanTheLastFourCharacters() {
        XCTAssertEqual(ApiKeyValidator.keyPreview("3f9c2b7e-1d4a-4c8e-9b2f-7a6d5e4c2a3b"), "••••2a3b")
        XCTAssertEqual(ApiKeyValidator.keyPreview("exa-key-0123456789abcdef"), "••••cdef")
        for length in 0...40 {
            let key = String((0..<length).map { Character(UnicodeScalar(UInt8(97 + ($0 + 1) % 26))) })
            let preview = ApiKeyValidator.keyPreview(key)
            XCTAssertTrue(preview.hasPrefix("••••"))
            let revealed = String(preview.dropFirst(4))
            XCTAssertLessThanOrEqual(revealed.count, 4, "length \(length): \(preview)")
            XCTAssertTrue(key.hasSuffix(revealed))
            if length > 0 { XCTAssertNotEqual(revealed, key) }
        }
    }
}
