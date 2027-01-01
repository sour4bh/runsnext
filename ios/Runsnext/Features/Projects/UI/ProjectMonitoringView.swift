import RunsnextClient
import RunsnextDesign
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ProjectMonitoringView: View {
    @Environment(AppStore.self) private var store
    let project: ProjectSummary
    @State private var status: ProjectMonitoring?
    /// The provider's refusal from the last "Use webhooks", in the server's words.
    @State private var setupMessage: String?
    @State private var issued: HookConfiguration?
    @State private var secret = ""
    @State private var busy = false
    @State private var rotating: HookKind?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                if let status {
                    let state = MonitoringState.resolve(status, setupMessage: setupMessage)
                    LabeledContent(RunCopy.monitoringMode, value: status.mode.title)
                    if let detail = state.detail {
                        Text(detail).font(RunType.rowMeta).foregroundStyle(Palette.textSecondary)
                    }
                    if let note = DeviceChecks.note(for: status, devicePolling: store.devicePolling) {
                        Text(note).font(RunType.rowMeta).foregroundStyle(Palette.textSecondary)
                    }
                    if let hook = status.providerHook {
                        if let method = hook.setupMethod { LabeledContent(RunCopy.webhookSetup, value: method) }
                        if hook.isShared {
                            Label(RunCopy.sharedWithOthers, systemImage: "person.2")
                                .font(RunType.rowMeta).foregroundStyle(Palette.textSecondary)
                        }
                    }
                    if status.mode != .webhook && !status.isPending {
                        Button(RunCopy.useWebhooks) { Task { await useWebhooks() } }
                            .disabled(!status.canRequestWebhooks)
                    }
                    if status.mode != .manual {
                        Button(RunCopy.useManualRefresh) { Task { await choose(.manual) } }
                    }
                } else if busy {
                    ProgressView("Reading monitoring status…")
                }
            } footer: {
                if status?.supportsAutomaticSetup == false {
                    Text("Use webhooks after a delivery is verified. Manual mode checks the provider when you refresh the project.")
                } else {
                    Text(RunCopy.monitoringHelp)
                }
            }
            if let status, status.showsManualSetup(.resolve(status, setupMessage: setupMessage)) {
                hookSection(.provider)
            }
            if project.provider == .circleci { hookSection(.circleciSignal) }
            if let error {
                Section {
                    Text(error)
                    Button("Check status") { Task { await run(load) } }
                }
            }
        }
        .font(RunType.rowBody)
        .disabled(busy)
        .navigationTitle("Monitoring")
        .task { await run(load) }
        .refreshable { await run(load) }
        .confirmationDialog("Replace the signing secret?", isPresented: Binding(
            get: { rotating != nil },
            set: { if !$0 { rotating = nil } }
        ), titleVisibility: .visible) {
            Button("Replace secret", role: .destructive) {
                guard let kind = rotating else { return }
                rotating = nil
                Task { await configure(kind) }
            }
        } message: {
            Text("Update the provider configuration with the new secret to resume delivery.")
        }
    }

    private func hookSection(_ kind: HookKind) -> some View {
        let hook = status?.hooks.first { $0.kind == kind }
        return Section {
            if let hook {
                LabeledContent("Delivery", value: hook.verified ? "Verified" : "Waiting for an event")
                if let delivered = hook.lastDeliveryAt {
                    LabeledContent("Last delivery") { Text(delivered, format: .dateTime.month().day().hour().minute()) }
                }
                if let origin = store.configuration.baseURL {
                    let endpoint = origin.appendingPathComponent("v1/webhooks/\(hook.id)").absoluteString
                    Text(endpoint).font(.caption).textSelection(.enabled)
                    Button("Copy endpoint", systemImage: "doc.on.doc") { UIPasteboard.general.string = endpoint }
                }
            }
            if let issued, issued.kind == kind {
                if let value = issued.secret {
                    Button("Copy new signing secret", systemImage: "doc.on.doc") {
                        UIPasteboard.general.setItems([[UTType.plainText.identifier: value]], options: [
                            .localOnly: true, .expirationDate: Date().addingTimeInterval(120)
                        ])
                    }
                } else if issued.secretWithheld {
                    Text(RunCopy.secretWithheld).font(RunType.rowMeta).foregroundStyle(Palette.textSecondary)
                }
            }
            if project.provider == .vercel, hook != nil {
                SecureField("Vercel signing secret", text: $secret)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button(hook?.configured == true ? "Update secret" : "Save secret") {
                    if hook?.configured == true { rotating = kind }
                    else { Task { await configure(kind) } }
                }
                .disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else if hook == nil {
                Button("Create endpoint") { Task { await configure(kind) } }
                    .disabled(status == nil)
            } else if hook?.configured == false {
                Button(RunCopy.createSigningKey) { Task { await configure(kind) } }
            } else if hook?.canReplaceSecret == true {
                Button("Replace secret") { rotating = kind }
            }
        } header: {
            Text(kind == .provider ? "\(project.provider.title) webhook" : "Optional pipeline signals")
        } footer: {
            if project.provider == .vercel {
                Text("Add the endpoint to the project’s Vercel webhook. Select deployment created, succeeded, error, and canceled, then save the secret Vercel gives you.")
            } else if kind == .provider {
                Text("Add the endpoint and secret in CircleCI Project Settings → Webhooks. Select workflow and job completion.")
            } else {
                Text("Use the endpoint and secret in the optional runsnext pipeline step for build starts and approval checks.")
            }
        }
    }

    private func load() async throws { status = try await store.monitoring(project) }

    private func useWebhooks() async {
        await run {
            switch try await store.requestWebhooks(project) {
            case .updated(let next):
                status = next
                setupMessage = nil
            case .setupRequired(let message):
                setupMessage = message
                try await load()
            }
        }
    }

    private func choose(_ mode: MonitoringMode) async {
        await run {
            status = try await store.setMonitoringMode(project, mode: mode)
            setupMessage = nil
        }
    }

    private func configure(_ kind: HookKind) async {
        await run {
            issued = try await store.configureHook(project, kind: kind, secret: secret.isEmpty ? nil : secret)
            secret = ""
            try await load()
        }
    }

    private func run(_ work: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await work() }
        catch is CancellationError {}
        catch { self.error = error.localizedDescription }
    }
}
