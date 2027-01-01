import AppKit
import RunsnextClient
import RunsnextDesign
import ServiceManagement
import SwiftUI

struct MacSettingsView: View {
    let store: MacStore
    let notifications: MacNotifications

    @State private var connectionSheet: ConnectionSheet?
    @State private var pendingDisconnect: Connection?
    @State private var monitoringProject: ProjectSummary?
    @State private var watchChanges = Set<String>()
    @State private var refreshingCatalog: String?
    @State private var savingPreferences = false
    @State private var preferenceDraft: NotificationPreferences?
    @State private var deletingAccount = false
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var confirmingSwitchAll = false
    @State private var showingReorder = false

    var body: some View {
        Form {
            if let error = store.workspaceError {
                Section { MacLoadError(message: error) { store.refreshVisible() } }
            }
            if let workspace = store.workspace {
                connections(workspace.connections)
                watchlist(workspace.projects, limit: workspace.watchLimit)
                if workspace.projects.contains(where: \.isWatched) {
                    projectMonitoring(workspace.projects)
                }
                preferences(preferenceDraft ?? workspace.preferences)
                MacProductionBranchesSection(store: store, saved: workspace.productionBranches,
                                             isSupported: workspace.supportsProductionBranches)
            } else if store.loadingWorkspace {
                Section { ProgressView("Loading account settings").controlSize(.small) }
            }
            Section("This Mac") {
                Picker("Menu bar icon", selection: Binding(get: { store.menuBarIconStyle },
                                                           set: { store.menuBarIconStyle = $0 })) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(style.title)
                            Text(style.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .tag(style)
                    }
                }
                .pickerStyle(.radioGroup)
                LabeledContent("Build alerts") {
                    Text(notifications.status).foregroundStyle(.secondary)
                }
                if notifications.canRequest {
                    Button("Enable Notifications") { Task { await notifications.request(store: store) } }
                } else if notifications.permissionDenied {
                    Button("Open Notification Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                } else if notifications.canRetry {
                    Button("Register for Notifications") { Task { await notifications.retry(store: store) } }
                }
                Toggle("Launch at login", isOn: Binding(get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                                                        set: setLoginItem))
                if loginStatus == .requiresApproval {
                    Button("Allow in Login Items") { SMAppService.openSystemSettingsLoginItems() }
                }
                MacAppUpdateRow(updates: store.updates)
            }
            Section("Account") {
                Button("Sign Out") { Task { await notifications.signOut(store: store) } }
                    .disabled(store.isStarting || store.performingAction)
                Button("Delete Account…", role: .destructive) { deletingAccount = true }
                    .disabled(store.isStarting || store.performingAction)
            }
            if let privacy = SafeLink.web(Bundle.main.object(forInfoDictionaryKey: "RunsnextPrivacyURL") as? String) {
                Section { Link("Privacy Policy", destination: privacy) }
            }
        }
        .formStyle(.grouped)
        .sheet(item: $connectionSheet) { selection in
            MacConnectionSheet(store: store, selection: selection)
        }
        .sheet(item: $monitoringProject) { project in
            MacMonitoringSheet(store: store, project: project)
        }
        .sheet(isPresented: $showingReorder) {
            MacReorderProjectsSheet(store: store)
        }
        .confirmationDialog("Disconnect Provider?", isPresented: Binding(
            get: { pendingDisconnect != nil },
            set: { if !$0 { pendingDisconnect = nil } }
        ), titleVisibility: .visible, presenting: pendingDisconnect) { connection in
            Button("Disconnect", role: .destructive) { Task { await store.disconnect(connection) } }
        } message: { connection in
            Text("This removes \(connection.label) and its saved runs from both apps.")
        }
        .confirmationDialog(RunCopy.switchAllConfirmTitle, isPresented: $confirmingSwitchAll, titleVisibility: .visible) {
            Button(RunCopy.switchAll) { Task { await store.switchAllToWebhooks() } }
        } message: {
            Text(RunCopy.switchAllConfirmMessage)
        }
        .confirmationDialog("Delete runsnext Account?", isPresented: $deletingAccount, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) { Task { await store.deleteAccount() } }
        } message: {
            Text("This removes your watchlist, connections, and history from both apps.")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
            Task { await notifications.inspect(store: store) }
        }
    }

    private func connections(_ connections: [Connection]) -> some View {
        Section("Connections") {
            ForEach(connections) { connection in
                HStack {
                    // The provider sits under the name, on the name's line rather than the icon's.
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(connection.label)
                            Text(connection.needsReconnect ? "Reconnect to resume monitoring" : connection.provider.title)
                                .foregroundStyle(.secondary)
                                .font(.caption)
                        }
                    } icon: {
                        Image(systemName: connection.provider.symbol)
                    }
                    Spacer()
                    if refreshingCatalog == connection.id {
                        ProgressView().controlSize(.small).accessibilityLabel("Finding projects")
                    }
                    Menu {
                        Button("Refresh Projects") {
                            refreshingCatalog = connection.id
                            Task {
                                await store.refreshCatalog(connection)
                                refreshingCatalog = nil
                            }
                        }
                        .disabled(refreshingCatalog != nil || connection.needsReconnect)
                        Button("Replace Token…") {
                            connectionSheet = .init(provider: connection.provider, replacing: connection)
                        }
                        Button("Disconnect…", role: .destructive) { pendingDisconnect = connection }
                    } label: {
                        Label("Actions for \(connection.label)", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    }
                    .fixedSize()
                }
            }
            Menu("Connect Provider") {
                ForEach(Provider.allCases) { provider in
                    Button(provider.title) { connectionSheet = .init(provider: provider) }
                }
            }
            .fixedSize()
        }
    }

    private func watchlist(_ projects: [ProjectSummary], limit: Int) -> some View {
        let sorted = projects.sorted { left, right in
            if left.isWatched != right.isWatched { return left.isWatched }
            switch (left.sortOrder, right.sortOrder) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let comparison = left.name.localizedCaseInsensitiveCompare(right.name)
                return comparison == .orderedSame ? left.id < right.id : comparison == .orderedAscending
            }
        }
        return Section {
            if sorted.isEmpty {
                Text("Connect a provider to find projects.").foregroundStyle(.secondary)
            }
            ForEach(sorted) { project in
                HStack {
                    Toggle(isOn: Binding(get: { project.isWatched }, set: { enabled in
                        watchChanges.insert(project.id)
                        Task {
                            do { try await store.watch(project, enabled: enabled) }
                            catch { store.report(error) }
                            watchChanges.remove(project.id)
                        }
                    })) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.name)
                            Text(project.repository ?? project.provider.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(watchChanges.contains(project.id))
                    Spacer()
                    if project.isWatched {
                        Picker("Follow", selection: Binding(
                            get: { project.effectiveFollowMode },
                            set: { mode in
                                watchChanges.insert(project.id)
                                Task {
                                    do { try await store.setFollowMode(project, followMode: mode) }
                                    catch { store.report(error) }
                                    watchChanges.remove(project.id)
                                }
                            }
                        )) {
                            ForEach(ProjectFollowMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .disabled(watchChanges.contains(project.id))
                        Button("Monitoring…") { monitoringProject = project }
                            .accessibilityLabel("Monitoring for \(project.name)")
                    }
                }
            }
        } header: {
            HStack {
                Text("Watched Projects")
                Spacer()
                if store.repoCards.count > 1 {
                    Button("\(RunCopy.reorderProjects)…") { showingReorder = true }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        } footer: {
            Text("\(projects.filter(\.isWatched).count) of \(limit) projects watched")
        }
    }

    /// Switches every watched project to webhooks at once and lists what happened to each.
    private func projectMonitoring(_ projects: [ProjectSummary]) -> some View {
        Section {
            HStack {
                Button(RunCopy.switchAllProjects) { confirmingSwitchAll = true }
                    .disabled(store.switchingAllToWebhooks)
                if store.switchingAllToWebhooks {
                    ProgressView().controlSize(.small).accessibilityLabel(RunCopy.switchingAll)
                }
            }
            if let results = store.webhookSwitchResults {
                ForEach(results) { result in
                    MacWebhookSwitchRow(result: result, name: projects.first { $0.id == result.projectId }?.name ?? result.projectId)
                }
                Button(RunCopy.done) { store.dismissWebhookSwitchResults() }
            }
        } header: {
            Text(RunCopy.projectMonitoring)
        } footer: {
            Text(RunCopy.monitoringHelp)
        }
    }

    private func preferences(_ notifications: NotificationPreferences) -> some View {
        Section("Build Alerts on All Devices") {
            Toggle("Successful runs", isOn: preference(\.success, current: notifications))
            Toggle("Failed runs", isOn: preference(\.failure, current: notifications))
            Toggle("Approval needed", isOn: preference(\.approval, current: notifications))
            Toggle("Run started", isOn: preference(\.started, current: notifications))
            if savingPreferences { ProgressView("Saving alerts").controlSize(.small) }
        }
        .disabled(savingPreferences)
    }

    private func preference(_ key: WritableKeyPath<NotificationPreferences, Bool>,
                            current: NotificationPreferences) -> Binding<Bool> {
        Binding(get: { current[keyPath: key] }, set: { value in
            var edited = current
            edited[keyPath: key] = value
            preferenceDraft = edited
            savingPreferences = true
            Task {
                await store.savePreferences(edited)
                preferenceDraft = nil
                savingPreferences = false
            }
        })
    }

    private func setLoginItem(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { store.report(error) }
        loginStatus = SMAppService.mainApp.status
    }
}

/// One project's result from switching every project to webhooks, in the monitoring screen's words.
private struct MacWebhookSwitchRow: View {
    let result: WebhookSwitchResult
    let name: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(RunType.rowTitle).foregroundStyle(Palette.text)
                Text(result.detail).font(RunType.rowMeta).foregroundStyle(Palette.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var symbol: String {
        switch result.outcome {
        case .switched: "checkmark.circle.fill"
        case .pending: "clock"
        case .setupRequired: "wrench.and.screwdriver"
        case .error: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch result.outcome {
        case .switched: Palette.success
        case .pending: Palette.textMuted
        case .setupRequired: Palette.warning
        case .error: Palette.danger
        }
    }
}

/// The branches whose build-and-deploy runs are production. Same words and checks as the iPhone's section.
private struct MacProductionBranchesSection: View {
    let store: MacStore
    let saved: [String]
    let isSupported: Bool

    @State private var text = ""
    @State private var serverError: String?
    @State private var saving = false

    private var patterns: [String] { ProductionBranches.parse(text) }
    private var hasChanges: Bool { patterns != saved }
    private var problem: String? {
        hasChanges ? ProductionBranches.problem(in: patterns).map(RunCopy.productionBranchProblem) : nil
    }
    private var canSave: Bool { isSupported && hasChanges && problem == nil && !saving }

    var body: some View {
        Section {
            HStack {
                TextField(RunCopy.productionBranches, text: $text, prompt: Text(RunCopy.productionBranchesPlaceholder))
                    .onSubmit(save)
                Button(RunCopy.saveProductionBranches, action: save).disabled(!canSave)
            }
            if let message = problem ?? serverError { FieldProblem(message) }
            if saving { ProgressView(RunCopy.savingProductionBranches).controlSize(.small) }
        } header: {
            Text(RunCopy.deploysSection)
        } footer: {
            Text(isSupported ? RunCopy.productionBranchesHelp : RunCopy.productionBranchesUnsupported)
        }
        .disabled(!isSupported || saving)
        .onAppear { text = ProductionBranches.text(saved) }
        .onChange(of: text) { serverError = nil }
        .onChange(of: saved) { previous, current in
            if ProductionBranches.parse(text) == previous { text = ProductionBranches.text(current) }
        }
    }

    private func save() {
        guard canSave else { return }
        let patterns = patterns
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.saveProductionBranches(patterns)
                text = ProductionBranches.text(patterns)
            } catch { serverError = error.localizedDescription }
        }
    }
}

private struct ConnectionSheet: Identifiable {
    let provider: Provider
    var replacing: Connection?
    var id: String { replacing?.id ?? provider.rawValue }
}

private struct MacConnectionSheet: View {
    let store: MacStore
    let selection: ConnectionSheet
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var connecting = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(selection.replacing == nil ? "Connect \(selection.provider.title)" : "Replace \(selection.provider.title) Token")
                .font(.title2.weight(.semibold))
            SecureField("Personal API token", text: $token)
            if let error { Text(error).foregroundStyle(.secondary) }
            HStack {
                if connecting { ProgressView().controlSize(.small).accessibilityLabel("Connecting") }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(selection.replacing == nil ? "Connect" : "Save") {
                    connecting = true
                    error = nil
                    Task {
                        defer { connecting = false }
                        do {
                            try await store.connect(selection.provider, token: token, replacing: selection.replacing)
                            token = ""
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(connecting || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 430)
        .interactiveDismissDisabled(connecting)
    }
}

private struct MacMonitoringSheet: View {
    let store: MacStore
    let project: ProjectSummary

    @Environment(\.dismiss) private var dismiss
    @State private var configuration: ProjectMonitoring?
    /// The provider's refusal from the last "Use webhooks", in the server's words.
    @State private var setupMessage: String?
    @State private var freshHook: HookConfiguration?
    @State private var vercelSecret = ""
    @State private var busy = false
    @State private var error: String?
    @State private var replaceHook: HookKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(project.name).font(.title2.weight(.semibold))
            Text(project.repository.map { "Monitoring · \($0)" } ?? "Monitoring").foregroundStyle(.secondary)
            if let configuration {
                let state = MonitoringState.resolve(configuration, setupMessage: setupMessage)
                Form {
                    Section("Update source") {
                        LabeledContent(RunCopy.monitoringMode, value: configuration.mode.title)
                        if let detail = state.detail {
                            Text(detail).foregroundStyle(.secondary)
                        }
                        if let note = DeviceChecks.note(for: configuration, devicePolling: store.workspace?.devicePolling) {
                            Text(note).foregroundStyle(.secondary)
                        }
                        if let hook = configuration.providerHook {
                            if let method = hook.setupMethod { LabeledContent(RunCopy.webhookSetup, value: method) }
                            if hook.isShared { Text(RunCopy.sharedWithOthers).foregroundStyle(.secondary) }
                        }
                        HStack {
                            if configuration.mode != .webhook && !configuration.isPending {
                                Button(RunCopy.useWebhooks) { useWebhooks() }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!configuration.canRequestWebhooks)
                            }
                            if configuration.mode != .manual {
                                Button(RunCopy.useManualRefresh) { updateMode(.manual) }
                            }
                        }
                        if !configuration.supportsAutomaticSetup, configuration.providerHook?.verified != true {
                            Text("Send a real provider event to verify the webhook before switching.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if configuration.showsManualSetup(state) {
                        Section("Provider webhook") {
                            hookFields(.provider, hook: configuration.providerHook)
                            Text(RunCopy.manualSetupHelp).foregroundStyle(.secondary)
                            if project.provider == .circleci {
                                Text("In CircleCI project settings, enable Workflow Completed and Job Completed.")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("In Vercel, scope the webhook to this project and enable deployment created, succeeded, error, and canceled events.")
                                    .foregroundStyle(.secondary)
                            }
                            if project.provider == .vercel, let hook = configuration.providerHook {
                                SecureField(hook.configured ? "Replacement signing secret" : "Vercel signing secret", text: $vercelSecret)
                                Button("Save Signing Secret") { setup(.provider, secret: vercelSecret) }
                                    .disabled(vercelSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    }
                    if project.provider == .circleci {
                        Section("Optional pipeline signal") {
                            hookFields(.circleciSignal, hook: configuration.hooks.first { $0.kind == .circleciSignal })
                            Text("Use this endpoint in a pipeline you maintain to signal a started run or an upcoming manual approval.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
            } else if store.loadingMonitoring {
                ProgressView("Loading monitoring settings").controlSize(.small)
            }
            if let error { Text(error).foregroundStyle(.secondary) }
            HStack {
                if busy { ProgressView().controlSize(.small).accessibilityLabel("Updating monitoring") }
                Button("Check Delivery") { Task { await load() } }.disabled(busy)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).disabled(busy)
            }
        }
        .padding(20)
        .frame(width: 515, height: 520, alignment: .topLeading)
        .task(id: project.id) { await load() }
        .onDisappear { store.dismissMonitoring() }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Replace Signing Key?", isPresented: Binding(
            get: { replaceHook != nil }, set: { if !$0 { replaceHook = nil } }
        ), presenting: replaceHook) { kind in
            Button("Replace Key", role: .destructive) { setup(kind) }
        } message: { _ in
            Text("Update the key in CircleCI to continue receiving events.")
        }
    }

    @ViewBuilder private func hookFields(_ kind: HookKind, hook: ProjectHook?) -> some View {
        if let hook, let endpoint = store.baseURL?.appendingPathComponent("v1/webhooks/\(hook.id)") {
            LabeledContent("Delivery URL") {
                copyable(endpoint.absoluteString, label: "Copy delivery URL").textSelection(.enabled)
            }
            LabeledContent("Last delivery", value: hook.lastDeliveryAt.map { $0.formatted() } ?? "Waiting")
            if project.provider == .circleci, !hook.configured {
                Button(RunCopy.createSigningKey) { setup(kind) }
            } else if project.provider == .circleci, hook.canReplaceSecret {
                Button("Replace Signing Key…") { replaceHook = kind }
            }
        } else {
            Button("Create Delivery URL") { setup(kind) }
        }
        if let freshHook, freshHook.kind == kind {
            if let secret = freshHook.secret {
                Button("Copy New Signing Key") { copy(secret) }
            } else if freshHook.secretWithheld {
                Text(RunCopy.secretWithheld).foregroundStyle(.secondary)
            }
        }
    }

    private func copyable(_ value: String, label: String) -> some View {
        HStack {
            Text(value).lineLimit(2)
            Button { copy(value) } label: { Label(label, systemImage: "document.on.document").labelStyle(.iconOnly) }
                .buttonStyle(.borderless)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func load() async {
        do {
            configuration = try await store.monitor(project)
            error = nil
        } catch is CancellationError {
            return
        } catch { self.error = error.localizedDescription }
    }

    private func useWebhooks() {
        apply {
            switch try await store.requestWebhooks(project) {
            case .updated(let status):
                configuration = status
                setupMessage = nil
            case .setupRequired(let message):
                setupMessage = message
                await load()
            }
        }
    }

    private func updateMode(_ mode: MonitoringMode) {
        apply {
            configuration = try await store.setMonitoringMode(project, mode: mode)
            setupMessage = nil
        }
    }

    private func setup(_ kind: HookKind, secret: String? = nil) {
        apply {
            freshHook = try await store.configureHook(project, kind: kind, secret: secret)
            vercelSecret = ""
            await load()
        }
    }

    private func apply(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }
}
