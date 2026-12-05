import SearchCore
import SwiftUI

/// Every source of a turn, numbered as the answer cites them (Android ui/thread/SourcesSheet.kt).
/// Tapping a row opens the page.
struct SourcesSheet: View {
    let sources: [Source]
    let onOpen: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Sources")
                    .font(.titleL)
                    .foregroundStyle(Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("\(sources.count)")
                    .font(.label)
                    .foregroundStyle(Palette.textSubtle)
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(sources.enumerated()), id: \.offset) { index, source in
                        if index > 0 {
                            Rectangle().fill(Palette.border).frame(height: 0.5)
                                .padding(.leading, 64)
                                .padding(.trailing, 24)
                        }
                        SourcesSheetRow(number: index + 1, source: source) { onOpen(source.url) }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .background(Palette.surfaceRaised.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sources-sheet")
    }
}

private struct SourcesSheetRow: View {
    let number: Int
    let source: Source
    let onTap: () -> Void

    var body: some View {
        let title = source.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? source.url : source.title
        let meta = [source.domain, sourcePublishedDate(source.publishedDate)].compactMap { $0 }.joined(separator: " · ")
        let snippet = source.snippet?
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 16) {
                Text("\(number)")
                    .font(.caption)
                    .foregroundStyle(Palette.textMuted)
                    .frame(width: 24, height: 24)
                    .background(Palette.surfaceSunken, in: Circle())
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Favicon(url: source.favicon, domain: source.domain, size: 16)
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(Palette.textMuted)
                            .lineLimit(1)
                    }
                    Text(title)
                        .font(.titleM)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let snippet, !snippet.isEmpty {
                        Text(snippet)
                            .font(.bodyM)
                            .foregroundStyle(Palette.textMuted)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                            .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 24)
            .padding(.trailing, 24)
            .padding(.top, 14)
            .padding(.bottom, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("source-\(number)")
    }
}
