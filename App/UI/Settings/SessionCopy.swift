import Foundation
import SearchCore

// Settings copy (Android ui/settings/SessionCopy.kt and the answer routes of SettingsScreen.kt).

/// Body of the sign-out confirmation: what leaves the device, and what stays.
func signOutText(_ session: Session?) -> String {
    switch session {
    case let .apiKey(provider, _)?:
        return "Your \(provider.label) API key will be removed from this device. Your history stays here."
    // Parallel has no revocation endpoint: the key its sign-in issued outlives the sign-out.
    case .account(.parallel, _, _, _)?:
        return "The API key your Parallel account gave this app will be removed from this device. It stays active at "
            + "platform.parallel.ai until you delete it there. Your history stays here."
    case let .account(provider, _, _, _)?:
        return "You'll need to sign in with your \(provider.label) account again to ask questions. "
            + "Your history stays on this device."
    case nil:
        return "Your history stays on this device."
    }
}

/// Where questions go for the active provider and credential type.
struct ProviderAnswerRoute: Equatable {
    /// SF Symbol name.
    let symbol: String
    let title: String
    let explanation: String

    /// Parallel's account sign-in yields an API key, so both of its routes match.
    init(session: Session) {
        switch (session.provider, session) {
        case (.exa, .account):
            symbol = "point.3.connected.trianglepath.dotted"
            title = "Exa Agent over MCP"
            explanation = "Questions go to Exa's agent at mcp.exa.ai, which searches, reads sources and writes the answer on your account's plan."
        case (.exa, _):
            symbol = "bolt"
            title = "Streamed /answer"
            explanation = "Answers stream from api.exa.ai/answer with citations as they arrive. Each question uses this key's credits."
        case (.parallel, _):
            let credits: String
            if case .account = session {
                credits = "the credits of the key your account issued."
            } else {
                credits = "this key's credits."
            }
            symbol = "bolt"
            title = "Parallel Responses API"
            explanation = "Questions go to Parallel's Responses API at api.parallel.ai, which searches the web and streams an answer "
                + "with citations. Each question uses " + credits
        case (.brave, _):
            symbol = "globe"
            title = "Brave Search API"
            explanation = "Questions go to api.search.brave.com. When this key's plan includes Answers, Brave writes a cited answer; "
                + "otherwise you get the top search results. Each question counts toward the plan's usage."
        }
    }
}

/// One bundled licence: its heading, what it covers and its text file in the app bundle.
struct LicenceEntry: Identifiable, Equatable {
    let title: String
    let summary: String
    /// Resource name without the `.txt` extension.
    let resource: String

    var id: String { resource }

    /// Every licence text the app bundles, in the order the screen lists them.
    static let all: [LicenceEntry] = [
        LicenceEntry(title: "Search", summary: "This app · MIT License", resource: "search-apk-MIT"),
        LicenceEntry(title: "JetBrains Mono", summary: "Patched by Nerd Fonts · SIL Open Font License 1.1", resource: "JetBrainsMono-OFL"),
    ]

    /// The bundled text, reflowed for the screen; nil when the file is missing from the bundle.
    func text(in bundle: Bundle = .main) -> String? {
        let url = bundle.url(forResource: resource, withExtension: "txt")
            ?? bundle.url(forResource: resource, withExtension: "txt", subdirectory: "Licenses")
        guard let url, let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return reflowLicenceText(raw)
    }
}

/// Licence files are hard-wrapped at about 72 columns. Joins each paragraph into one line so the
/// screen can wrap it; drops `-` and `=` rules and keeps an all-caps heading on its own line.
func reflowLicenceText(_ text: String) -> String {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    var paragraphs: [[String]] = [[]]
    for line in normalized.components(separatedBy: "\n") {
        if line.allSatisfy({ $0 == " " || $0 == "\t" }) {
            paragraphs.append([])
        } else {
            paragraphs[paragraphs.count - 1].append(line)
        }
    }
    return paragraphs.compactMap { paragraph -> String? in
        let lines = paragraph
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isRule($0) }
        guard !lines.isEmpty else { return nil }
        var joined = ""
        for (index, line) in lines.enumerated() {
            if index > 0 { joined += lines[index - 1].contains(where: \.isLowercase) ? " " : "\n" }
            joined += line
        }
        return joined
    }
    .joined(separator: "\n\n")
}

private func isRule(_ line: String) -> Bool {
    line.allSatisfy { $0 == "-" } || line.allSatisfy { $0 == "=" }
}
