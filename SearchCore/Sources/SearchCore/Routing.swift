import Foundation

/// Language instructions shared by the answer providers.
public enum AnswerLanguage {
    /// "Latest question" matters in a follow-up, where the prompt also carries earlier turns.
    public static let rule =
        "Language: write the entire answer in the language the user's latest question is written in, " +
        "even when the sources, the earlier conversation or these instructions are in another language. " +
        "Use a different language only when the user explicitly asks for it."

    /// For prompts that generate follow-up questions.
    public static let relatedRule = "Write the follow-up questions in the same language as the user's latest question."
}

extension AskRequest {
    /// `history` as `provider` may receive it. Its own turns go whole. Every other turn (another
    /// provider's, or one stored before turns recorded their provider) goes as the user's question
    /// only: one provider's answer, sources and follow-up questions never reach another.
    public func history(for provider: Provider) -> [Turn] {
        history.map { turn in
            guard turn.provider != provider else { return turn }
            var stripped = turn
            stripped.answer = ""
            stripped.sources = []
            stripped.related = []
            stripped.statusMessage = nil
            stripped.error = nil
            return stripped
        }
    }
}

/// Sends each call to its provider's backend: a question to `AskRequest.provider` (fixed when its
/// turn was created), Discover to the active provider. Exa has two routes: `exaApi` for an API key
/// and `exaMcp` for an account token. Parallel's account token is itself an API key, so `parallel`
/// serves both; Brave has API keys only.
public final class RoutingBackend: SearchBackend, @unchecked Sendable {
    private let credentials: CredentialSource
    private let exaApi: SearchBackend
    private let exaMcp: SearchBackend
    private let parallel: SearchBackend
    private let brave: SearchBackend

    public init(credentials: CredentialSource, exaApi: SearchBackend, exaMcp: SearchBackend,
                parallel: SearchBackend, brave: SearchBackend) {
        self.credentials = credentials
        self.exaApi = exaApi
        self.exaMcp = exaMcp
        self.parallel = parallel
        self.brave = brave
    }

    public func ask(_ request: AskRequest) -> AsyncThrowingStream<AnswerEvent, Error> {
        let credentials = self.credentials
        return answerStream { [self] emit in
            guard let provider = request.provider else { throw SearchError.signedOut() }
            let credential = try await credentials.credential(for: provider, forceRefresh: false)
            for try await event in backend(for: credential).ask(request) { emit(event) }
        }
    }

    public func discover(_ topic: DiscoverTopic) async throws -> [DiscoverItem] {
        let credential = try await credentials.credential(forceRefresh: false)
        return try await backend(for: credential).discover(topic)
    }

    private func backend(for credential: Credential) -> SearchBackend {
        switch credential {
        case .apiKey(.exa, _): return exaApi
        case .bearer(.exa, _): return exaMcp
        case .apiKey(.parallel, _), .bearer(.parallel, _): return parallel
        case .apiKey(.brave, _), .bearer(.brave, _): return brave
        }
    }
}
