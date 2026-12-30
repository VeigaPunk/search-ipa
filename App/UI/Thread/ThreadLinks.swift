import SafariServices
import SearchCore
import SwiftUI
import UIKit

/// Opening links and the share sheet (Android ui/thread/ThreadLinks.kt). Links come from provider
/// and model text, so only `http`/`https` ones open, in an in-app Safari view themed like the app
/// (the Custom Tab of the Android app). Both present over whatever is on screen, sheets included.
@MainActor
enum ThreadLinks {
    /// Opens a web link; false for any other link (the caller explains why nothing happened).
    @discardableResult
    static func open(_ link: String) -> Bool {
        guard let url = WebLink.url(link), let top = topViewController() else { return false }
        let safari = SFSafariViewController(url: url)
        safari.preferredControlTintColor = UIColor(Palette.accent)
        safari.dismissButtonStyle = .close
        top.present(safari, animated: true)
        return true
    }

    /// The system share sheet for `text`, with `subject` for mail-like targets.
    static func share(text: String, subject: String) {
        share([ShareText(text: text, subject: subject)])
    }

    /// The system share sheet for files or other activity items. `onFinish` runs once the sheet
    /// closes, with true when the user completed an activity (saved, sent, copied) and false when
    /// they cancelled.
    static func share(_ items: [Any], onFinish: ((Bool) -> Void)? = nil) {
        guard let top = topViewController() else {
            onFinish?(false)
            return
        }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, _ in onFinish?(completed) }
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(controller, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// Plain text with a subject line for the share sheet.
private final class ShareText: NSObject, UIActivityItemSource {
    let text: String
    let subject: String

    init(text: String, subject: String) {
        self.text = text
        self.subject = subject
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { text }

    func activityViewController(_ activityViewController: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? { text }

    func activityViewController(_ activityViewController: UIActivityViewController,
                                subjectForActivityType activityType: UIActivity.ActivityType?) -> String { subject }
}

/// "Mar 4, 2025" for an ISO date or date-time such as `2025-03-04T10:00:00.000Z`; nil when unparseable.
func sourcePublishedDate(_ value: String?) -> String? {
    guard let value, value.count >= 10 else { return nil }
    let parser = DateFormatter()
    parser.locale = Locale(identifier: "en_US_POSIX")
    parser.timeZone = TimeZone(identifier: "UTC")
    parser.dateFormat = "yyyy-MM-dd"
    guard let date = parser.date(from: String(value.prefix(10))) else { return nil }
    let formatter = DateFormatter()
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    return formatter.string(from: date)
}

/// A short message over the bottom of a screen, with an optional action (the Android snackbar).
struct ThreadToast: Equatable {
    let id = UUID()
    let message: String
    var actionLabel: String?
    var action: (() -> Void)?

    static func == (lhs: ThreadToast, rhs: ThreadToast) -> Bool { lhs.id == rhs.id }
}

struct ThreadToastView: View {
    let toast: ThreadToast
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(toast.message)
                .font(.bodyM)
                .foregroundStyle(Palette.background)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            if let label = toast.actionLabel, let action = toast.action {
                Button {
                    action()
                    onDismiss()
                } label: {
                    Text(label)
                        .font(.label)
                        .foregroundStyle(Palette.accentSoft)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Palette.textPrimary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("toast")
    }
}

extension View {
    /// Shows `toast` at the bottom for `seconds` (or until its action runs), then clears it.
    func threadToast(_ toast: Binding<ThreadToast?>, seconds: Double = 3) -> some View {
        overlay(alignment: .bottom) {
            if let current = toast.wrappedValue {
                ThreadToastView(toast: current) { toast.wrappedValue = nil }
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: current.id) {
                        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                        if toast.wrappedValue?.id == current.id { toast.wrappedValue = nil }
                    }
                    .onAppear { UIAccessibility.post(notification: .announcement, argument: current.message) }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast.wrappedValue)
    }
}
