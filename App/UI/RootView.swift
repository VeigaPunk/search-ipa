import SearchCore
import SwiftUI

/// Root of the UI (Android ui/nav/AppNavHost.kt): auth gating, then the tab shell with thread,
/// settings, add-provider and licences pushed over it (covering the tab bar).
struct RootView: View {
    @EnvironmentObject private var app: AppModel

    var body: some View {
        // Keyed on the state kind, so a session change inside signed-in keeps the navigation stack.
        let gate = Gate(app.authState)
        ZStack {
            Palette.background.ignoresSafeArea()
            switch gate {
            case .loading:
                Splash().transition(.opacity)
            case .signedOut:
                SignInScreen().transition(.opacity)
            case .signedIn:
                SignedInShell().transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.22), value: gate)
        .onChange(of: gate) { newGate in
            // Signing out of the last provider leaves nothing to come back to.
            if newGate != .signedIn {
                app.path = []
                app.tab = .home
            }
        }
    }
}

private enum Gate: Equatable {
    case loading, signedOut, signedIn

    init(_ state: AuthState) {
        switch state {
        case .loading: self = .loading
        case .signedOut: self = .signedOut
        case .signedIn: self = .signedIn
        }
    }
}

/// The tab shell inside one navigation stack: pushed screens cover the tab bar, as on Android.
private struct SignedInShell: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject private var sharedQuestion = SharedQuestion.shared

    var body: some View {
        NavigationStack(path: $app.path) {
            TabView(selection: $app.tab) {
                HomeScreen()
                    .tint(Palette.accent)
                    .tabItem { Label("Home", systemImage: "magnifyingglass") }
                    .tag(Tab.home)
                DiscoverScreen()
                    .tint(Palette.accent)
                    .tabItem { Label("Discover", systemImage: "safari") }
                    .tag(Tab.discover)
                LibraryScreen()
                    .tint(Palette.accent)
                    .tabItem { Label("Library", systemImage: "rectangle.stack") }
                    .tag(Tab.library)
            }
            // Flat bar on the page colour; the selected tab reads in the text colour, not the accent.
            .tint(Palette.textPrimary)
            .toolbarBackground(Palette.background, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
            // Each tab draws its own header.
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { route in
                destination(route)
                    .tint(Palette.accent)
            }
        }
        // "Ask Search" lands in Home's ask field, whatever was open.
        .onChange(of: sharedQuestion.text) { question in
            guard question != nil else { return }
            app.path = []
            app.tab = .home
        }
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case let .thread(id):
            ThreadScreen(threadId: id)
        case .settings:
            SettingsScreen()
        case let .addProvider(provider):
            AddProviderScreen(provider: provider)
        case .licences:
            LicencesScreen()
        }
    }
}
