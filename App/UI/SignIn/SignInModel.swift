import SearchCore
import SwiftUI

/// Which sign-in is running; drives the spinner placement and disables the other routes.
enum SignInMethod: Equatable {
    case google, email, account, apiKey

    /// Account buttons for `provider`, the first one filled. Exa's page offers Google and e-mail,
    /// so it gets a button for each (both open the same page); any other provider with account
    /// sign-in gets one "Continue with …" button.
    static func accountMethods(_ provider: Provider) -> [SignInMethod] {
        if !provider.supportsAccountSignIn { return [] }
        return provider == .exa ? [.google, .email] : [.account]
    }
}

/// State of the sign-in and add-provider screens (Android SignInViewModel).
@MainActor
final class SignInModel: ObservableObject {
    /// The provider whose routes are shown.
    @Published private(set) var provider: Provider
    @Published private(set) var busy: SignInMethod?
    /// Message about a failed account sign-in.
    @Published private(set) var error: String?
    /// Message under the key field.
    @Published private(set) var keyError: String?
    @Published var keySheetOpen = false
    /// The key typed in the sheet; never persisted.
    @Published private(set) var key = ""

    private var accountSignIn: Task<Void, Never>?

    init(provider: Provider = Provider.allCases[0]) {
        self.provider = provider
    }

    /// Switches the shown provider; a message about the previous one no longer applies. Ignored while a sign-in runs.
    func chooseProvider(_ choice: Provider) {
        guard busy == nil, choice != provider else { return }
        provider = choice
        error = nil
    }

    /// Runs the account sign-in of the shown provider. `onSignedIn` runs once it succeeds.
    func signInWithAccount(_ method: SignInMethod, auth: AuthRepository, presenter: SignInPresenter,
                           onSignedIn: @escaping (Provider) -> Void) {
        guard busy == nil, SignInMethod.accountMethods(provider).contains(method) else { return }
        let provider = provider
        busy = method
        error = nil
        accountSignIn = Task { [weak self] in
            do {
                _ = try await auth.signInWithAccount(provider, presenter: presenter)
                self?.busy = nil
                onSignedIn(provider)
            } catch let failure as SearchError {
                self?.busy = nil
                if failure.kind != .cancelled { self?.error = failure.message }
            } catch is CancellationError {
                self?.busy = nil
            } catch {
                self?.busy = nil
                self?.error = error.localizedDescription
            }
        }
    }

    /// Stops the running account sign-in without a message, like backing out of the provider's page.
    func cancelAccountSignIn() {
        accountSignIn?.cancel()
        accountSignIn = nil
    }

    func openKeySheet() {
        guard busy == nil else { return }
        keyError = nil
        keySheetOpen = true
    }

    /// The sheet went away (dismissed or after a sign-in); the typed key goes with it.
    func keySheetClosed() {
        keySheetOpen = false
        key = ""
        keyError = nil
    }

    func onKeyChange(_ value: String) {
        key = value
        keyError = nil
    }

    /// Validates and stores the typed key for the shown provider. `onSignedIn` runs once it succeeds.
    func signInWithKey(auth: AuthRepository, onSignedIn: @escaping (Provider) -> Void) {
        guard busy == nil else { return }
        let provider = provider
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            keyError = "Enter your \(provider.label) API key."
            return
        }
        busy = .apiKey
        keyError = nil
        // A failed account sign-in's message no longer applies once a key is being used.
        error = nil
        Task { [weak self] in
            do {
                _ = try await auth.signInWithApiKey(provider, key: key)
                self?.busy = nil
                self?.keySheetOpen = false
                self?.key = ""
                onSignedIn(provider)
            } catch let failure as SearchError {
                self?.busy = nil
                self?.keyError = failure.message
            } catch {
                self?.busy = nil
                self?.keyError = error.localizedDescription
            }
        }
    }

    func dismissError() {
        error = nil
    }
}
