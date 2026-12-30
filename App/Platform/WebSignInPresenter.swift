import AuthenticationServices
import SearchCore
import UIKit

/// Account sign-in UI: `ASWebAuthenticationSession` for redirect routes (no entitlement needed; the
/// callback is a custom scheme the session catches itself) and the system browser for device pages.
@MainActor
final class WebSignInPresenter: NSObject, SignInPresenter, ASWebAuthenticationPresentationContextProviding {
    private var current: WebSignInAttempt?

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        let attempt = WebSignInAttempt()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                attempt.setContinuation(continuation)
                Task { @MainActor in self.start(attempt, url: url, callbackScheme: callbackScheme) }
            }
        } onCancel: {
            attempt.cancel()
        }
    }

    nonisolated func open(_ url: URL) async {
        await MainActor.run { UIApplication.shared.open(url) }
    }

    /// Runs on the main actor. `attempt` belongs to this call alone, so a cancelled or finished
    /// attempt never cancels another attempt's session or clears the current reference for it.
    private func start(_ attempt: WebSignInAttempt, url: URL, callbackScheme: String) {
        if attempt.isCancelled || Task.isCancelled {
            clear(attempt)
            attempt.finish(.failure(SearchError(.cancelled, "Sign-in was cancelled.")))
            return
        }
        if let previous = current, previous !== attempt { previous.cancel() }

        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] callback, error in
            Task { @MainActor in self?.clear(attempt) }
            if let callback {
                attempt.finish(.success(callback))
            } else if attempt.isCancelled || (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                attempt.finish(.failure(SearchError(.cancelled, "Sign-in was cancelled.")))
            } else {
                attempt.finish(.failure(SearchError(.unknown, "The sign-in page could not be opened.")))
            }
        }
        session.presentationContextProvider = self
        // Share cookies with Safari so an existing provider login can be reused.
        session.prefersEphemeralWebBrowserSession = false

        guard attempt.startSession(session) else {
            clear(attempt)
            attempt.finish(.failure(SearchError(.cancelled, "Sign-in was cancelled.")))
            return
        }
        current = attempt
    }

    private func clear(_ attempt: WebSignInAttempt) {
        if current === attempt { current = nil }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }
}

/// State of one `authenticate` call. Guarded by its own lock so cancellation from the caller's thread
/// and the session's callbacks on the main actor cannot miss each other or resume twice.
private final class WebSignInAttempt: @unchecked Sendable {
    private let lock = NSLock()
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var cancelled = false
    private var resumed = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func setContinuation(_ continuation: CheckedContinuation<URL, Error>) {
        lock.lock()
        let resumeNow = resumed || cancelled
        if !resumeNow { self.continuation = continuation }
        lock.unlock()
        if resumeNow { continuation.resume(throwing: SearchError(.cancelled, "Sign-in was cancelled.")) }
    }

    /// Stores and starts `session` on the main actor unless cancelled before it could start.
    @MainActor
    func startSession(_ session: ASWebAuthenticationSession) -> Bool {
        lock.lock()
        if cancelled || resumed {
            lock.unlock()
            return false
        }
        self.session = session
        lock.unlock()
        if session.start() { return true }
        finish(.failure(SearchError(.unknown, "The sign-in page could not be opened.")))
        return false
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let session = self.session
        lock.unlock()
        if let session { Task { @MainActor in session.cancel() } }
        finish(.failure(SearchError(.cancelled, "Sign-in was cancelled.")))
    }

    func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !resumed else { lock.unlock(); return }
        resumed = true
        let continuation = self.continuation
        self.continuation = nil
        self.session = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
