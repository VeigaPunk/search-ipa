import SearchCore
import SwiftUI

/// Round account button for the tab headers (Android ui/home/AccountButton.kt): opens Settings.
/// An account shows its avatar over an initial, or its provider's mark when the provider shared no
/// profile; an API-key session shows a key glyph; anything else a generic person.
struct AccountButton: View {
    var identifier: String

    @EnvironmentObject private var app: AppModel

    init(identifier: String = "open-settings") {
        self.identifier = identifier
    }

    var body: some View {
        let session = activeSession
        Button {
            app.path.append(.settings)
        } label: {
            AccountBadge(session: session, size: 32)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(ShellPressStyle())
        .accessibilityLabel(label(session))
        .accessibilityIdentifier(identifier)
    }

    private var activeSession: Session? {
        if case let .signedIn(active, _) = app.authState { return active }
        return nil
    }

    private func label(_ session: Session?) -> String {
        switch session {
        case let .account(provider, displayName, email, _)?:
            return "Account and settings, \(displayName ?? email ?? "\(provider.label) account")"
        case let .apiKey(provider, _)?:
            return "Settings, signed in with \(provider.withArticle) API key"
        case nil:
            return "Settings"
        }
    }
}

private struct AccountBadge: View {
    let session: Session?
    let size: CGFloat

    var body: some View {
        if case let .account(provider, _, _, _)? = session, initial == nil, avatarURL == nil {
            ProviderMonogram(provider: provider, size: size)
        } else {
            let filled = initial != nil || avatarURL != nil
            ZStack {
                Circle().fill(filled ? Palette.accentSoft : Palette.surfaceRaised)
                Circle().strokeBorder(filled ? Palette.accentSoft : Palette.border, lineWidth: 1)
                glyph
                if let avatarURL {
                    AsyncImage(url: avatarURL) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                }
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var glyph: some View {
        if case .apiKey? = session {
            Image(systemName: "key.horizontal")
                .font(.system(size: size * 0.38, weight: .medium))
                .foregroundStyle(Palette.textMuted)
        } else if let initial {
            Text(initial)
                .font(.mono(15, .semibold))
                .foregroundStyle(Palette.accent)
        } else {
            Image(systemName: "person")
                .font(.system(size: size * 0.45, weight: .regular))
                .foregroundStyle(Palette.textMuted)
        }
    }

    private var initial: String? {
        guard case let .account(_, displayName, email, _)? = session else { return nil }
        let source = displayName ?? email ?? ""
        return source.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() }
    }

    private var avatarURL: URL? {
        guard case let .account(_, _, _, avatar)? = session,
              let avatar = avatar?.trimmingCharacters(in: .whitespaces), !avatar.isEmpty
        else { return nil }
        return URL(string: avatar)
    }
}
