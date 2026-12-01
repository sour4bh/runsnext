import RunsnextClient
import SwiftUI

/// The row at the top of Projects when a newer runsnext is out. The button opens the App Store, or TestFlight for a
/// TestFlight copy; the close button hides the row until a newer version than this one is out.
struct AppUpdateBanner: View {
    let update: AppUpdate
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 12) {
            Label {
                Text(UpdateCopy.available(update.version))
            } icon: {
                Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
            }
            Spacer(minLength: 0)
            Button(update.installsFromTestFlight ? "Open TestFlight" : "Update") { openURL(update.destination) }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.secondaryText)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hide until the next version")
        }
    }
}

/// The line under the version in About: what the last update check found, and the next step.
struct AppUpdateStatusRow: View {
    let updates: AppUpdates
    @Environment(\.openURL) private var openURL

    var body: some View {
        if updates.distribution == .development {
            Text(UpdateCopy.fromXcode)
                .font(.subheadline).foregroundStyle(Color.secondaryText)
        } else if let update = updates.update {
            Button(update.installsFromTestFlight ? "Update to \(update.version) in TestFlight" : "Update to \(update.version)") {
                openURL(update.destination)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Button("Check for updates") { Task { await updates.check(force: true) } }
                        .disabled(updates.isChecking)
                    Spacer()
                    if updates.isChecking {
                        ProgressView().accessibilityLabel("Checking for updates")
                    } else if updates.errorMessage == nil, updates.lastChecked != nil {
                        Text(UpdateCopy.upToDate).foregroundStyle(Color.secondaryText)
                    }
                }
                if let message = updates.errorMessage {
                    Text(message).font(.subheadline).foregroundStyle(Color.secondaryText)
                }
            }
        }
    }
}
