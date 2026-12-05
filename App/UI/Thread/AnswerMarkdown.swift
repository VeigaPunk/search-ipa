import SearchCore
import SwiftUI

/// The answer as native Markdown, themed for reading (Android ui/thread/AnswerMarkdown.kt). Citation
/// markers are small accent pills linking to `citation:n`; every link tap goes through the
/// environment's `openURL`, which the thread page routes (sources, web links only).
struct AnswerMarkdownView: View {
    let blocks: [MarkdownBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                AnswerBlockView(block: block, depth: 0, quoted: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

/// One block; lists and quotes nest further blocks.
private struct AnswerBlockView: View {
    let block: MarkdownBlock
    let depth: Int
    let quoted: Bool

    var body: some View {
        switch block {
        case let .heading(level, content):
            heading(level, content)
        case let .paragraph(content):
            Text(AnswerInline.attributed(content, size: 16, color: quoted ? Palette.textMuted : Palette.textPrimary, italic: quoted))
                .lineSpacing(6)
                .fixedSize(horizontal: false, vertical: true)
        case let .list(ordered, start, items):
            list(ordered: ordered, start: start, items: items)
        case let .code(_, text):
            codeBlock(text)
        case let .quote(blocks):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5).fill(Palette.border).frame(width: 3)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, inner in
                        AnswerBlockView(block: inner, depth: depth, quoted: true)
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        case let .table(table):
            AnswerTableView(table: table)
        case .thematicBreak:
            Rectangle().fill(Palette.border).frame(height: 1).padding(.vertical, 4)
        }
    }

    private func heading(_ level: Int, _ content: [InlineRun]) -> some View {
        let size: CGFloat
        let weight: Font.Weight
        switch level {
        case 1: size = 22; weight = .medium
        case 2: size = 19; weight = .medium
        case 3: size = 17; weight = .semibold
        default: size = 16; weight = .semibold
        }
        let color = level >= 6 ? Palette.textMuted : Palette.textPrimary
        return Text(AnswerInline.attributed(content, size: size, weight: weight, style: .title3, color: color))
            .lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, level <= 2 ? 8 : 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func list(ordered: Bool, start: Int, items: [MarkdownListItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(ordered ? "\(start + index)." : (depth == 0 ? "•" : "◦"))
                        .font(.bodyL)
                        .foregroundStyle(Palette.textMuted)
                        .frame(minWidth: ordered ? 24 : 14, alignment: ordered ? .trailing : .center)
                        .accessibilityHidden(!ordered)
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(item.blocks.enumerated()), id: \.offset) { _, inner in
                            AnswerBlockView(block: inner, depth: depth + 1, quoted: quoted)
                        }
                    }
                }
            }
        }
        .padding(.leading, 2)
    }

    private func codeBlock(_ text: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(text)
                .font(.mono(13, relativeTo: .footnote))
                .foregroundStyle(Palette.textPrimary)
                .lineSpacing(5)
                .fixedSize(horizontal: true, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A GFM table: fixed-width cells (up to three lines each) that scroll sideways when wide.
private struct AnswerTableView: View {
    let table: MarkdownTable

    private static let cellWidth: CGFloat = 148

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                row(table.header, header: true)
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, cells in
                    Rectangle().fill(Palette.border).frame(height: 1)
                    row(cells, header: false)
                }
            }
            .background(Palette.surfaceRaised)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Palette.border, lineWidth: 1))
            .padding(1)
        }
    }

    private func row(_ cells: [[InlineRun]], header: Bool) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                let alignment = index < table.alignments.count ? table.alignments[index] : .leading
                Text(AnswerInline.attributed(cell, size: 14, weight: header ? .semibold : .regular, style: .subheadline,
                                             color: Palette.textPrimary))
                    .lineLimit(3)
                    .multilineTextAlignment(alignment.textAlignment)
                    .frame(width: Self.cellWidth, alignment: alignment.frameAlignment)
                    .padding(12)
            }
        }
        .background(header ? Palette.surfaceSunken : Color.clear)
    }
}

private extension TableAlignment {
    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

/// Inline runs → styled text with links. Bold uses the bundled bold face; code gets a sunken
/// background; a citation is a no-break-space-padded number on the soft accent.
enum AnswerInline {
    /// No-break space: glues a citation pill to the word before it and pads the number inside. U+00A0,
    /// not the narrow U+202F: the bundled JetBrains Mono has no glyph for that one, and the system
    /// fallback font made the pill taller and wider than the text around it.
    private static let nbsp = "\u{00A0}"

    static func citationURL(_ number: Int) -> URL? { URL(string: Citations.scheme + String(number)) }

    static func attributed(_ runs: [InlineRun], size: CGFloat, weight: Font.Weight = .regular,
                           style: Font.TextStyle = .body, color: Color, italic: Bool = false) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            switch run {
            case let .text(text, inline):
                var piece = AttributedString(text)
                let runWeight: Font.Weight = inline.bold ? .bold : (inline.link != nil && weight == .regular ? .medium : weight)
                var font = Font.mono(inline.code ? size * 0.88 : size, runWeight, relativeTo: style)
                if inline.italic || italic { font = font.italic() }
                piece.font = font
                piece.foregroundColor = color
                if inline.code { piece.backgroundColor = Palette.surfaceSunken }
                if inline.strikethrough { piece.strikethroughStyle = Text.LineStyle(pattern: .solid, color: nil) }
                if let link = inline.link, let url = URL(string: link.trimmingCharacters(in: .whitespaces)) {
                    piece.link = url
                    piece.foregroundColor = Palette.accent
                }
                result += piece
            case let .citation(number):
                var glue = AttributedString(nbsp)
                glue.font = Font.mono(size * 0.3, weight, relativeTo: style)
                var chip = AttributedString(nbsp + String(number) + nbsp)
                chip.font = Font.mono(size * 0.72, .semibold, relativeTo: style)
                chip.foregroundColor = Palette.accent
                chip.backgroundColor = Palette.accentSoft
                // Explicit scope: UIKit and SwiftUI both declare a CGFloat baseline offset.
                chip[AttributeScopes.SwiftUIAttributes.BaselineOffsetAttribute.self] = size * 0.12
                chip.link = citationURL(number)
                result += glue
                result += chip
            }
        }
        return result
    }
}
