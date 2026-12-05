import Foundation
import XCTest
@testable import SearchCore

final class AuthRecordTests: XCTestCase {
    private let exaClient = RegisteredClient(clientId: "mcp_test", registrationEndpoint: "https://auth.exa.ai/oauth/register")
    private let parallelClient = RegisteredClient(clientId: "search-for-android-7", registrationEndpoint: "https://platform.parallel.ai/getKeys/register")
    private let exaKey = StoredSession(apiKey: StoredApiKey(provider: .exa, key: "exa-key"))
    private let parallelKey = StoredSession(apiKey: StoredApiKey(provider: .parallel, key: "parallel-key"))
    private let braveKey = StoredSession(apiKey: StoredApiKey(provider: .brave, key: "brave-key"))

    private func decode(_ stored: String) throws -> AuthRecord {
        try JSONDecoder().decode(AuthRecord.self, from: Data(stored.utf8))
    }

    func testAnAccountRecordFromVersion040LoadsAsItsOnlySessionAndActive() throws {
        // Written by 0.4.0: the session at the top level, a sign-in waiting for its redirect.
        let record = try decode(try fixture("Auth/record-0.4.0-account.json"))

        let tokens = StoredTokens(
            provider: .exa,
            accessToken: "access-0",
            refreshToken: "refresh-0",
            expiresAt: 1_800_003_600_000,
            clientId: "mcp_test",
            tokenEndpoint: "https://auth.exa.ai/oauth/token",
            revocationEndpoint: "https://auth.exa.ai/oauth/revoke",
            lifetimeMs: 3_600_000
        )
        XCTAssertEqual(
            record,
            AuthRecord(
                sessions: [.exa: StoredSession(tokens: tokens, profile: StoredProfile(displayName: "Ada Lovelace", email: "ada@example.com"))],
                active: .exa,
                clients: [.exa: exaClient, .parallel: parallelClient],
                pending: PendingAuthorization(
                    provider: .exa,
                    redirectUri: "com.searchapk.app:/oauth2redirect",
                    state: "state-1",
                    codeVerifier: "verifier-1",
                    clientId: "mcp_test",
                    tokenEndpoint: "https://auth.exa.ai/oauth/token",
                    revocationEndpoint: "https://auth.exa.ai/oauth/revoke",
                    createdAt: 1_800_000_000_000
                )
            )
        )
        XCTAssertEqual(record.activeProvider(), .exa)
    }

    func testAnApiKeyRecordFromVersion040LoadsAsItsOnlySessionAndActive() throws {
        // Written by 0.4.0: a Brave key, and a Parallel device sign-in left waiting.
        let record = try decode(try fixture("Auth/record-0.4.0-apikey.json"))

        XCTAssertEqual(
            record,
            AuthRecord(
                sessions: [.brave: StoredSession(apiKey: StoredApiKey(provider: .brave, key: "BSA-brave-key-0123456789"))],
                active: .brave,
                clients: [.parallel: parallelClient],
                device: PendingDeviceAuthorization(
                    provider: .parallel,
                    deviceCode: "dc-7",
                    userCode: "WDJB-MJHT",
                    pageUrl: "https://platform.parallel.ai/getKeys/device?user_code=WDJB-MJHT",
                    clientId: "search-for-android-7",
                    tokenEndpoint: "https://platform.parallel.ai/getKeys/token",
                    revocationEndpoint: nil,
                    intervalMs: 2_000,
                    expiresAt: 1_800_000_600_000
                )
            )
        )
        XCTAssertEqual(record.activeProvider(), .brave)
    }

    func testASignedOutRecordFromVersion040KeepsItsClients() throws {
        let stored = #"{"clients":{"EXA":{"clientId":"mcp_test","registrationEndpoint":"https://auth.exa.ai/oauth/register"}}}"#
        XCTAssertEqual(try decode(stored), AuthRecord(clients: [.exa: exaClient]))
    }

    func testSeveralSessionsSurviveTheStoredJSON() throws {
        let neverExpires = StoredTokens(
            provider: .parallel,
            accessToken: "parallel-key-1",
            refreshToken: nil,
            expiresAt: .max,
            clientId: "search-for-android-7",
            tokenEndpoint: "https://platform.parallel.ai/getKeys/token",
            revocationEndpoint: nil,
            lifetimeMs: .max
        )
        let record = AuthRecord(
            sessions: [.exa: exaKey, .parallel: StoredSession(tokens: neverExpires, profile: StoredProfile()), .brave: braveKey],
            active: .brave,
            clients: [.exa: exaClient]
        )

        let data = try record.encoded()

        XCTAssertEqual(AuthRecord.decode(data), record)
        // The Android record format: sessions and clients keyed by provider name, absent values left out.
        let json = try JSON(data: data)
        XCTAssertEqual(json["active"], "BRAVE")
        XCTAssertEqual(json["sessions"]?["EXA"], ["apiKey": ["provider": "EXA", "key": "exa-key"]])
        XCTAssertEqual(json["sessions"]?["PARALLEL"]?["tokens"]?["provider"], "PARALLEL")
        XCTAssertNil(json["sessions"]?["PARALLEL"]?["tokens"]?["refreshToken"])
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains(#""expiresAt":9223372036854775807"#))
        XCTAssertEqual(json["clients"]?["EXA"]?["clientId"], "mcp_test")
        XCTAssertNil(json["pending"])
    }

    // MARK: Records this version only partly understands

    func testAnActiveProviderThisVersionDoesNotKnowGivesWayToTheFirstSignedIn() throws {
        let record = try decode("""
            {"sessions":{"BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}},"EXA":{"apiKey":{"provider":"EXA","key":"exa-key"}}},
            "active":"FUTURE"}
            """)

        XCTAssertEqual(record, AuthRecord(sessions: [.exa: exaKey, .brave: braveKey]))
        XCTAssertEqual(record.activeProvider(), .exa)
    }

    func testASessionOrClientOfAProviderThisVersionDoesNotKnowIsLeftOut() throws {
        let record = try decode("""
            {"sessions":{"FUTURE":{"apiKey":{"provider":"FUTURE","key":"future-key"}},
            "PARALLEL":{"apiKey":{"provider":"PARALLEL","key":"parallel-key"}}},"active":"PARALLEL",
            "clients":{"FUTURE":{"clientId":"future-client","registrationEndpoint":"https://future.example/register"},
            "EXA":{"clientId":"mcp_test","registrationEndpoint":"https://auth.exa.ai/oauth/register"}}}
            """)

        XCTAssertEqual(record, AuthRecord(sessions: [.parallel: parallelKey], active: .parallel, clients: [.exa: exaClient]))
    }

    func testASignInAttemptWithAProviderThisVersionDoesNotKnowIsLeftOut() throws {
        let redirect = """
            {"sessions":{"BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}}},"active":"BRAVE",
            "pending":{"provider":"FUTURE","redirectUri":"com.searchapk.app:/oauth2redirect","state":"state-1","codeVerifier":"verifier-1",
            "clientId":"future-client","tokenEndpoint":"https://future.example/token","createdAt":1800000000000}}
            """
        let device = """
            {"sessions":{"BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}}},"active":"BRAVE",
            "device":{"provider":"FUTURE","deviceCode":"dc-7","userCode":"WDJB-MJHT","pageUrl":"https://future.example/device",
            "clientId":"future-client","tokenEndpoint":"https://future.example/token","intervalMs":2000,"expiresAt":1800000600000}}
            """

        let expected = AuthRecord(sessions: [.brave: braveKey], active: .brave)
        XCTAssertEqual(try decode(redirect), expected)
        XCTAssertEqual(try decode(device), expected)
    }

    func testASessionNotOfTheProviderItIsFiledUnderIsLeftOut() throws {
        let anotherProvidersKey = """
            {"sessions":{"EXA":{"apiKey":{"provider":"BRAVE","key":"brave-key"}},"BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}}},
            "active":"EXA"}
            """
        let unknownProvidersTokens = """
            {"sessions":{"PARALLEL":{"tokens":{"provider":"FUTURE","accessToken":"future-access","refreshToken":null,"expiresAt":1800003600000,
            "clientId":"future-client","tokenEndpoint":"https://future.example/token"}},
            "BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}}},"active":"PARALLEL"}
            """
        let neitherKeyNorTokens = """
            {"sessions":{"EXA":{"profile":{"displayName":"Ada Lovelace"}},"BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}}},
            "active":"EXA"}
            """

        for stored in [anotherProvidersKey, unknownProvidersTokens, neitherKeyNorTokens] {
            let record = try decode(stored)
            XCTAssertEqual(record.sessions, [.brave: braveKey], stored)
            XCTAssertEqual(record.activeProvider(), .brave, stored)
        }
    }

    func testSessionsWinOverATopLevelSessionBesideThem() throws {
        let record = try decode("""
            {"sessions":{"EXA":{"apiKey":{"provider":"EXA","key":"exa-key"}},"PARALLEL":{"apiKey":{"provider":"PARALLEL","key":"parallel-key"}}},
            "active":"PARALLEL","apiKey":{"provider":"BRAVE","key":"brave-key"}}
            """)

        XCTAssertEqual(record, AuthRecord(sessions: [.exa: exaKey, .parallel: parallelKey], active: .parallel))
    }

    func testEmptySessionsWinOverATopLevelSessionBesideThem() throws {
        let staleKey = #"{"sessions":{},"apiKey":{"provider":"EXA","key":"obsolete"}}"#
        let staleTokens = """
            {"sessions":{},"tokens":{"provider":"EXA","accessToken":"access-0","refreshToken":"refresh-0","expiresAt":1800003600000,
            "clientId":"mcp_test","tokenEndpoint":"https://auth.exa.ai/oauth/token"},"profile":{"displayName":"Ada Lovelace"},
            "clients":{"EXA":{"clientId":"mcp_test","registrationEndpoint":"https://auth.exa.ai/oauth/register"}}}
            """

        XCTAssertEqual(try decode(staleKey), AuthRecord(), "signed out stays signed out")
        XCTAssertEqual(try decode(staleTokens), AuthRecord(clients: [.exa: exaClient]))
    }

    func testASessionWithBothAKeyAndTokensIsLeftOut() throws {
        let record = try decode("""
            {"sessions":{"EXA":{"apiKey":{"provider":"EXA","key":"exa-key"},
            "tokens":{"provider":"EXA","accessToken":"access-0","refreshToken":"refresh-0","expiresAt":1800003600000,
            "clientId":"mcp_test","tokenEndpoint":"https://auth.exa.ai/oauth/token","revocationEndpoint":"https://auth.exa.ai/oauth/revoke"}},
            "BRAVE":{"apiKey":{"provider":"BRAVE","key":"brave-key"}}},"active":"EXA"}
            """)

        XCTAssertEqual(record.sessions, [.brave: braveKey], "only the session holding exactly one credential loads")
        XCTAssertEqual(record.activeProvider(), .brave)
    }

    func testACredentialStoredAsNullDoesNotCountAsASecondOne() throws {
        let record = try decode(#"{"sessions":{"EXA":{"apiKey":{"provider":"EXA","key":"exa-key"},"tokens":null,"profile":null}},"active":"EXA"}"#)
        XCTAssertEqual(record, AuthRecord(sessions: [.exa: exaKey], active: .exa))
    }

    func testSigningInAndOutKeepsOneSessionPerProviderAndPicksTheNextActiveInProviderOrder() {
        var record = AuthRecord()
        record = record.signedIn(braveKey)
        record = record.signedIn(exaKey)
        record = record.signedIn(parallelKey)
        XCTAssertEqual(record.activeProvider(), .parallel)

        let replacement = StoredSession(apiKey: StoredApiKey(provider: .exa, key: "exa-key-2"))
        record = record.signedIn(replacement)
        XCTAssertEqual(record.sessions[.exa], replacement)
        XCTAssertEqual(record.sessions.count, 3)

        record = record.signedOut(.exa)
        XCTAssertEqual(record.activeProvider(), .parallel, "Exa was active, so Parallel (first left) is next")
        record = record.signedOut(.brave)
        XCTAssertEqual(record.active, .parallel)
        record = record.signedOut(.parallel)
        XCTAssertNil(record.active)
        XCTAssertNil(record.activeProvider())
    }
}
