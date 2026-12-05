import SwiftUI

/// Inline error with an optional action (Android ui/components/ErrorNotice.kt). The action sits
/// beside the message, or under it when a large text size leaves too little room beside it.
struct ErrorNotice: View {
    var message: String
    var actionLabel: String? = nil
    var onAction: (() -> Void)? = nil

    @Environment(\.dynamicTypeSize) private var typeSize

    init(message: String, actionLabel: String? = nil, onAction: (() -> Void)? = nil) {
        self.message = message
        self.actionLabel = actionLabel
        self.onAction = onAction
    }

    private var stacked: Bool { typeSize > .xLarge }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(Palette.danger)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.mono(13, .regular, relativeTo: .subheadline))
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                if !stacked { action }
            }
            if stacked { action }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .card(radius: 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("error-notice")
    }

    @ViewBuilder private var action: some View {
        if let actionLabel, let onAction {
            Button(action: onAction) {
                Text(actionLabel)
                    .font(.mono(13, .medium, relativeTo: .subheadline))
                    .foregroundStyle(Palette.accent)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
