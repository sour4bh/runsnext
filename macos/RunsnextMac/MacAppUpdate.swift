import AppKit
import RunsnextClient
import SwiftUI

enum MacAppUpdate {
    /// Opens runsnext in the Mac App Store, or in TestFlight for a TestFlight copy. When nothing claims
    /// TestFlight's link, opens TestFlight itself.
    static func open(_ update: AppUpdate) {
        if NSWorkspace.shared.open(update.destination) { return }
        guard update.installsFromTestFlight,
              let testFlight = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TestFlight") else { return }
        NSWorkspace.shared.openApplication(at: testFlight, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Check for Updates… in the app menu: checks now, then says what it found.
    @MainActor static func checkAndReport(_ updates: AppUpdates) async {
        await updates.check(force: true)
        let alert = NSAlert()
        var offered: AppUpdate?
        if updates.distribution == .development {
            alert.messageText = "This copy was built with Xcode"
            alert.informativeText = "Run a newer build from Xcode to update it."
        } else if let update = updates.update {
            offered = update
            alert.messageText = UpdateCopy.available(update.version)
            alert.informativeText = "You have \(updates.installedVersion). \(UpdateCopy.installFrom(update))"
            alert.addButton(withTitle: update.installsFromTestFlight ? "Open TestFlight" : "Update")
            alert.addButton(withTitle: "Later")
        } else if updates.errorMessage != nil {
            alert.messageText = "Couldn’t check for updates"
            alert.informativeText = "Check your connection and try again."
        } else {
            alert.messageText = "runsnext is up to date"
            alert.informativeText = "Version \(updates.installedVersion) is the newest."
        }
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn, let offered { open(offered) }
    }
}

/// The version line in Settings, with what the last update check found and the next step.
struct MacAppUpdateRow: View {
    let updates: AppUpdates

    var body: some View {
        LabeledContent("Version") {
            HStack(spacing: 8) {
                Text(updates.installedVersion).foregroundStyle(.secondary)
                status
            }
        }
        .task { await updates.check() }
        if updates.update == nil, let message = updates.errorMessage {
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var status: some View {
        if updates.distribution == .development {
            Text("Built with Xcode").foregroundStyle(.secondary)
        } else if let update = updates.update {
            Button(update.installsFromTestFlight ? "Update to \(update.version) in TestFlight" : "Update to \(update.version)") {
                MacAppUpdate.open(update)
            }
        } else if updates.isChecking {
            ProgressView().controlSize(.small).accessibilityLabel("Checking for updates")
        } else {
            if updates.errorMessage == nil, updates.lastChecked != nil {
                Text(UpdateCopy.upToDate).foregroundStyle(.secondary)
            }
            Button("Check for Updates") { Task { await updates.check(force: true) } }
        }
    }
}
