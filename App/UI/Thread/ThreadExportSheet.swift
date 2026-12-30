import CoreText
import SearchCore
import SwiftUI
import UIKit

/// Export formats offered for a thread (Android ui/thread/ThreadExportSheet.kt).
enum ThreadExportFormat: String, CaseIterable, Identifiable {
    case markdown, pdf, plainText

    var id: String { rawValue }

    var label: String {
        switch self {
        case .markdown: return "Markdown (.md)"
        case .pdf: return "PDF (.pdf)"
        case .plainText: return "Plain text (.txt)"
        }
    }

    var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .pdf: return "pdf"
        case .plainText: return "txt"
        }
    }
}

/// "Export thread": the formats, and which answers the export leaves out.
struct ThreadExportSheet: View {
    /// E.g. "1 answer from Brave Search is not included."; nil when none is left out.
    let leftOut: String?
    let onSelect: (ThreadExportFormat) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Export thread")
                .font(.titleM)
                .foregroundStyle(Palette.textPrimary)
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, leftOut == nil ? 8 : 4)
                .accessibilityAddTraits(.isHeader)
            if let leftOut {
                Text(leftOut)
                    .font(.caption)
                    .foregroundStyle(Palette.textMuted)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(ThreadExportFormat.allCases.enumerated()), id: \.element) { index, format in
                        if index > 0 { Rectangle().fill(Palette.border).frame(height: 0.5) }
                        Button {
                            onSelect(format)
                        } label: {
                            Text(format.label)
                                .font(.bodyL)
                                .foregroundStyle(Palette.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("export-\(format.rawValue)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surfaceRaised.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export-sheet")
    }
}

/// Writes an export to a temporary file named after the thread, for the share sheet.
enum ThreadExportFile {
    enum Failure: Error { case nothingKept }

    static func write(_ thread: SearchThread, settings: AppSettings, format: ThreadExportFormat) throws -> URL {
        let data: Data
        switch format {
        case .markdown:
            guard let text = ThreadExport.markdown(thread, settings: settings) else { throw Failure.nothingKept }
            data = Data(text.utf8)
        case .plainText:
            guard let text = ThreadExport.plainText(thread, settings: settings) else { throw Failure.nothingKept }
            data = Data(text.utf8)
        case .pdf:
            guard let paragraphs = ThreadExport.paragraphs(thread, settings: settings) else { throw Failure.nothingKept }
            data = ThreadPdf.render(paragraphs)
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Exports", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(ThreadExport.fileName(thread, extension: format.fileExtension))
        try data.write(to: url, options: .atomic)
        return url
    }
}

/// A4, black on white, in the app font with selectable text (Android ui/thread/ThreadPdf.kt).
/// Paragraphs flow across pages line by line; each page carries its number bottom right.
enum ThreadPdf {
    private static let page = CGRect(x: 0, y: 0, width: 595, height: 842)
    private static let margin: CGFloat = 48
    private static let textBottom: CGFloat = 770
    private static let footerBaseline: CGFloat = 811

    private struct Style {
        let weight: Font.Weight
        let size: CGFloat
        let lineHeight: CGFloat
        let spaceAfter: CGFloat
    }

    private static func blockStyle(_ style: ExportStyle) -> Style {
        switch style {
        case .title: return Style(weight: .semibold, size: 22, lineHeight: 29, spaceAfter: 12)
        case .question: return Style(weight: .semibold, size: 15, lineHeight: 21, spaceAfter: 18)
        case .heading: return Style(weight: .semibold, size: 15, lineHeight: 22, spaceAfter: 10)
        case .body, .note, .source: return Style(weight: .regular, size: 11, lineHeight: 17, spaceAfter: 10)
        }
    }

    private static func font(_ weight: Font.Weight, _ size: CGFloat) -> UIFont {
        UIFont(name: AppFonts.postScriptName(weight), size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: weight == .regular ? .regular : .semibold)
    }

    static func render(_ paragraphs: [ExportParagraph]) -> Data {
        let text = NSMutableAttributedString()
        for paragraph in paragraphs {
            for block in paragraph.blocks {
                let style = blockStyle(block.style)
                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.minimumLineHeight = style.lineHeight
                paragraphStyle.maximumLineHeight = style.lineHeight
                paragraphStyle.paragraphSpacing = style.spaceAfter
                paragraphStyle.lineBreakMode = .byWordWrapping
                // One paragraph per block: line breaks inside a block stay line breaks.
                let body = block.text.replacingOccurrences(of: "\n", with: "\u{2028}")
                text.append(NSAttributedString(string: body + "\n", attributes: [
                    .font: font(style.weight, style.size),
                    .foregroundColor: UIColor.black,
                    .paragraphStyle: paragraphStyle,
                ]))
            }
        }

        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let footerFont = font(.regular, 9)
        let textRect = CGRect(x: margin, y: margin, width: page.width - margin * 2, height: textBottom - margin)
        let renderer = UIGraphicsPDFRenderer(bounds: page)
        return renderer.pdfData { context in
            var location = 0
            var pageNumber = 1
            repeat {
                context.beginPage()
                let cg = context.cgContext
                cg.saveGState()
                // Core Text draws bottom-up.
                cg.textMatrix = .identity
                cg.translateBy(x: 0, y: page.height)
                cg.scaleBy(x: 1, y: -1)
                let flipped = CGRect(x: textRect.minX, y: page.height - textRect.maxY, width: textRect.width, height: textRect.height)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: location, length: 0), CGPath(rect: flipped, transform: nil), nil)
                CTFrameDraw(frame, cg)
                cg.restoreGState()
                let visible = CTFrameGetVisibleStringRange(frame)

                let footer = "\(pageNumber)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [.font: footerFont, .foregroundColor: UIColor.black]
                let width = footer.size(withAttributes: attributes).width
                footer.draw(at: CGPoint(x: page.width - margin - width, y: footerBaseline - footerFont.ascender), withAttributes: attributes)

                // A frame that fits nothing would loop forever.
                guard visible.length > 0 else { break }
                location += visible.length
                pageNumber += 1
            } while location < text.length
        }
    }
}
