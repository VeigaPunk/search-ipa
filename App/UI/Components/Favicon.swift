import SearchCore
import SwiftUI

/// Round favicon with a letter fallback built from the domain (Android ui/components/Favicon.kt).
///
/// The letter is always drawn underneath; the image covers it once loaded, so loading and failed
/// states both show the letter. A nil `url` falls back to `https://<domain>/favicon.ico`. Decorative:
/// every caller shows the domain or title beside it.
struct Favicon: View {
    private let domain: String
    private let size: CGFloat
    private let model: URL?

    init(url: String?, domain: String, size: CGFloat = 16) {
        let host = domain.hasPrefix("www.") ? String(domain.dropFirst(4)) : domain
        self.domain = host
        self.size = size
        if let url, let web = WebLink.url(url) {
            model = web
        } else if host.contains("."), !host.contains(" ") {
            model = URL(string: "https://\(host)/favicon.ico")
        } else {
            model = nil
        }
    }

    private var letter: String {
        domain.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "•"
    }

    var body: some View {
        ZStack {
            Circle().fill(Palette.surfaceSunken)
            Text(letter)
                .font(.custom(AppFonts.postScriptName(.semibold), fixedSize: size * 0.56))
                .foregroundStyle(Palette.textMuted)
            if let model {
                AsyncImage(url: model) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Palette.border, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}
