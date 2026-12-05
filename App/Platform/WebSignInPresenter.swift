import AuthenticationServices
import SearchCore
import UIKit

/// Account sign-in UI: `ASWebAuthenticationSession` for redirect routes (no entitlement needed; the
/// callback is a custom scheme the session catches itself) and the system browser for device pages.
@MainActor
final class WebSignInPresenter: NSObject, SignInPresenter, ASWebAuthenticationPresentationContextProviding {
    private var current: ASWebAuthenticationSession?

    nonisolated func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                Task { @MainActor in
                    self.start(url: url, callbackScheme: callbackScheme, continuation: continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in self.current?.cancel() }
        }
    }

    nonisolated func open(_ url: URL) async {
        await MainActor.run { UIApplication.shared.open(url) }
    }

    private func start(url: URL, callbackScheme: String, continuation: CheckedContinuation<URL, Error>) {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme) { [weak self] callback, error in
            Task { @MainActor in self?.current = nil }
            if let callback {
                continuation.resume(returning: callback)
            } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                continuation.resume(throwing: SearchError(.cancelled, "Sign-in was cancelled."))
            } else {
                continuation.resume(throwing: SearchError(.unknown, "The sign-in page could not be opened."))
            }
        }
        session.presentationContextProvider = self
        // Share cookies with Safari so an existing provider login can be reused.
        session.prefersEphemeralWebBrowserSession = false
        current = session
        if !session.start() {
            current = nil
            continuation.resume(throwing: SearchError(.unknown, "The sign-in page could not be opened."))
        }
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
