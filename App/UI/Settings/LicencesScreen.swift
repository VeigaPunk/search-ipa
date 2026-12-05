import SwiftUI

/// Every licence text the app bundles, as one scrolling list (Android LicensesSheet). Each entry
/// opens its text in place, so later entries stay reachable without scrolling through an earlier one.
struct LicencesScreen: View {
    @State private var expanded: Set<String> = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(LicenceEntry.all) { entry in
                    LicenceRow(entry: entry, open: expanded.contains(entry.id)) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if expanded.contains(entry.id) { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
                        }
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .background(Palette.background.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("licences-view")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("Open-source licences")
                    .font(ShellFont.titleLarge)
                    .foregroundStyle(Palette.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .toolbarBackground(Palette.background, for: .navigationBar)
    }
}

private struct LicenceRow: View {
    let entry: LicenceEntry
    let open: Bool
    let onToggle: () -> Void

    @State private var text: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(ShellFont.titleMedium)
                            .foregroundStyle(Palette.textPrimary)
                        Text(entry.summary)
                            .font(ShellFont.bodySmall)
                            .foregroundStyle(Palette.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Palette.textSubtle)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(ShellPressStyle())
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .accessibilityHint(open ? "Hide licence" : "Show licence")
            .accessibilityIdentifier("licence-\(entry.resource)")

            if open {
                Text(text ?? "")
                    .font(.mono(12, .regular, relativeTo: .footnote))
                    .foregroundStyle(Palette.textMuted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Palette.surfaceSunken, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                    .task {
                        if text == nil {
                            text = entry.text() ?? "This licence text is missing from the app bundle."
                        }
                    }
            }
        }
    }
}
