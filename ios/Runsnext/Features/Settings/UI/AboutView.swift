import RunsnextClient
import SwiftUI

struct AboutView: View {
    @Environment(AppStore.self) private var store
    var body: some View {
        List {
            Section {
                Label("runsnext", systemImage: "app")
                LabeledContent("Version") {
                    Text(store.updates.installedVersion)
                        .foregroundStyle(Color.secondaryText)
                }
                AppUpdateStatusRow(updates: store.updates)
            }
            Section {
                if let url = store.configuration.privacyURL { Link("Privacy policy", destination: url) }
                if let url = store.configuration.supportURL { Link("Get support", destination: url) }
            }
            Section {
                Text("Builds refresh about once a minute. Widgets refresh independently and show their last sync time. Apple controls background refresh and notification delivery.")
                    .font(.subheadline).foregroundStyle(Color.secondaryText)
            }
        }
        .navigationTitle("About").navigationBarTitleDisplayMode(.inline)
        .task { await store.updates.check() }
    }
}
