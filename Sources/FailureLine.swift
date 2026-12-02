import SwiftUI

/// The last failure of a VPN profile, shown where the profile is: in its pane of the
/// profiles window and in its row of the popover. It stays until the next connect or
/// until it is dismissed.
struct FailureLine: View {
    @EnvironmentObject var m: Model
    let failure: SessionFailure
    let showLogs: () -> Void
    /// For the popover: smaller, with text buttons.
    var compact = false

    private var canRetry: Bool {
        m.active == nil && m.profiles.contains { $0.id == failure.profile }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
                Text(failure.message)
                    .lineLimit(compact ? 3 : nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(failure.message)
                    .accessibilityLabel("Error: " + failure.message)
            }
            .foregroundStyle(Theme.error)
            HStack(spacing: compact ? 14 : 8) {
                if canRetry {
                    Button("Retry") { m.retryFailure() }
                        .help("Connect this profile again")
                }
                if failure.remedy == .loginItems {
                    Button("Open Login Items…") { LoginItem.openSystemSettings() }
                        .help("Open System Settings where the VPN service of VARCO is allowed")
                }
                Button("Open Logs", action: showLogs)
                Button("Dismiss") { m.dismissFailure() }
                    .help("Hide this message")
                Spacer(minLength: 0)
                Text(failure.date, style: .time).foregroundStyle(Color.secondary)
                    .accessibilityLabel(Text("At ") + Text(failure.date, style: .time))
            }
            .font(compact ? .caption : .callout)
            .controlSize(.small)
            .foregroundStyle(compact ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary))
        }
        .font(compact ? .caption : .callout)
    }
}

/// A reason why a profile cannot be used right now: a hint, not an error.
struct IssueLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.caution).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }
}
