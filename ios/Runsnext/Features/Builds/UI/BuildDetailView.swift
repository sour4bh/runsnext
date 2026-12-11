import RunsnextClient
import RunsnextDesign
import SwiftUI
import UIKit

/// One run: the run header and its duration, the workflow's jobs, what ran where, and the
/// controls. Rows use the dashboard's type and density.
struct BuildDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    let buildID: String
    @State private var detail: BuildDetail?
    @State private var stale = false
    @State private var reload = AsyncReload<(BuildDetail, Bool)>()
    private var loading: Bool { reload.isLoading }
    @State private var localError: String?
    @State private var prompt: RunPrompt?
    @State private var failedAction: WorkflowActionRequest?
    @State private var performing = false
    @State private var updatingAutoApprove = false
    @State private var copiedBranch = false

    var body: some View {
        Group {
            if let detail {
                List {
                    summary(detail)
                    if let localError { errorSection(localError) }
                    if !detail.jobs.isEmpty {
                        Section {
                            ForEach(detail.jobs) { job in
                                jobRow(job, detail: detail)
                            }
                        } header: {
                            Text(RunCopy.workflowJobs).runSectionInsets()
                        }
                    }
                    metadata(detail)
                    if detail.summary.isActive && !store.configuration.isDemo
                        && (detail.summary.canArmAutoApprove || detail.summary.autoApproveArmed == true
                            || store.armedBuildIDs.contains(detail.summary.id)) {
                        autoApproveSection(detail)
                    }
                    if detail.summary.isActive { liveActivity(detail) }
                    actions(detail)
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(.compact)
                .labelStyle(RunColumnLabelStyle())
                .environment(\.defaultMinListRowHeight, 32)
                .refreshable { await load(force: true) }
            } else if loading {
                ProgressView("Loading run…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Run unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(localError ?? "We couldn’t load this run. Try refreshing it.")
                } actions: {
                    Button("Try again") { Task { await load() } }.buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Run details")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: buildID) { await load(force: true) }
        .task(id: livePollKey) { await pollWhileActive() }
        .onDisappear { reload.invalidate() }
        .onChange(of: store.buildSummary(buildID)) { _, _ in
            Task { if store.isSceneActive { await load(force: true) } }
        }
        .onChange(of: store.isSceneActive) { _, active in
            if !active { reload.invalidate() }
            else if detail == nil { Task { await load() } }
        }
        .confirmationDialog(prompt?.copy.title ?? "", isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }), titleVisibility: .visible, presenting: prompt) { prompt in
            Button(prompt.copy.confirmTitle, role: prompt.copy.isDestructive ? .destructive : nil) {
                self.prompt = nil
                Task { await perform(prompt.request) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.copy.message)
        }
    }

    private var isVisible: Bool { scenePhase == .active }
    private var livePollKey: String {
        let active = detail?.summary.isActive == true && isVisible && !store.configuration.isDemo && store.isSignedIn
        return "\(buildID)#\(active)"
    }

    private func isArmed(_ detail: BuildDetail) -> Bool {
        detail.summary.autoApproveArmed == true || store.armedBuildIDs.contains(detail.summary.id)
    }

    // MARK: - Run information

    private func summary(_ detail: BuildDetail) -> some View {
        Section {
            RunHeader(build: detail.summary, isArmed: isArmed(detail), animated: isVisible)
                .textSelection(.enabled)
                .runRowInsets()
            RunInfoRow(detail.summary.isActive ? "Elapsed" : "Duration") {
                BuildDurationView(build: detail.summary, showsAwaitingStart: false).monospacedDigit()
            }
            .runRowInsets()
        } footer: {
            HStack(spacing: 8) {
                FreshnessView(date: detail.summary.updatedAt, offline: stale)
                if loading { ProgressView().controlSize(.mini).accessibilityLabel("Refreshing run") }
            }
            .runSectionInsets()
        }
    }

    private func jobRow(_ job: BuildJob, detail: BuildDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            JobRow(job: job, animated: isVisible)
            if let approvalID = job.approvalRequestId, job.status == "approval", detail.availableActions.contains("approve") {
                Button("Approve job") {
                    prompt = RunPrompt(request: WorkflowActionRequest(buildID: buildID, action: .approve(approvalID)),
                                       copy: .approve(detail.summary, gate: job.name))
                }
                .font(RunType.rowBody.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.large)
                .padding(.leading, RunMetrics.statusColumn + 8)
                .accessibilityLabel("Approve \(job.name)")
                .disabled(stale || performing)
            }
        }
        .runRowInsets()
    }

    private func metadata(_ detail: BuildDetail) -> some View {
        Section {
            informationRow("Provider") { Text(detail.summary.provider.title) }
            if let workflow = detail.summary.workflowName {
                informationRow("Workflow") { Text(workflow).textSelection(.enabled) }
            }
            if let buildNumber = detail.summary.buildNumber {
                informationRow("Pipeline") { Text(verbatim: "#" + String(buildNumber)).monospacedDigit() }
            }
            if let environment = detail.summary.environment {
                informationRow("Environment") { Text(environment).textSelection(.enabled) }
            }
            if let author = detail.summary.author {
                informationRow("Author") { Text(author).textSelection(.enabled) }
            }
            if let commit = detail.summary.commit {
                informationRow("Commit") {
                    Text(commit).monospaced().textSelection(.enabled)
                }
            }
            if let start = detail.summary.startedAt {
                informationRow("Started") {
                    Text(start, format: .dateTime.month().day().hour().minute()).monospacedDigit()
                }
            }
            Button(copiedBranch ? "Branch copied" : "Copy branch name", systemImage: copiedBranch ? "checkmark" : "doc.on.doc") {
                UIPasteboard.general.string = detail.summary.branch
                copiedBranch = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedBranch = false
                }
            }
            .font(RunType.rowBody)
            .runActionRow()
            if let prURL = detail.summary.safePullRequestURL {
                let title = RunCopy.openPullRequest(detail.summary.pullRequestNumber)
                Link(destination: prURL) { Label(title, systemImage: "arrow.triangle.pull") }
                    .font(RunType.rowBody)
                    .runActionRow()
            }
            if let preview = detail.summary.safePreviewURL {
                Link(destination: preview) { Label("Open branch preview", systemImage: "safari") }
                    .font(RunType.rowBody)
                    .runActionRow()
            }
            if let url = detail.summary.safeURL {
                Link(destination: url) { Label("Open in \(detail.summary.provider.title)", systemImage: "arrow.up.right.square") }
                    .font(RunType.rowBody)
                    .runActionRow()
            }
        } header: { Text(RunCopy.runInformation).runSectionInsets() }
    }

    private func autoApproveSection(_ detail: BuildDetail) -> some View {
        let armed = isArmed(detail)
        return Section {
            Toggle(isOn: Binding(
                get: { armed },
                set: { next in
                    updatingAutoApprove = true
                    Task {
                        defer { updatingAutoApprove = false }
                        do {
                            try await store.setAutoApprove(buildID: detail.summary.id, armed: next)
                            await load(force: true)
                        } catch {
                            localError = error.localizedDescription
                        }
                    }
                }
            )) {
                Text("Approve pending gates automatically")
            }
            .font(RunType.rowBody)
            .runActionRow()
            .disabled(stale || updatingAutoApprove)
        } header: {
            Text("Auto-approve").runSectionInsets()
        } footer: {
            Text("Approves pending gates server-side while this workflow runs and disarms automatically once it completes.")
                .foregroundStyle(Color.secondaryText)
                .runSectionInsets()
        }
    }

    private func informationRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        RunInfoRow(title, content: content).runRowInsets()
    }

    // MARK: - Run controls

    private func liveActivity(_ detail: BuildDetail) -> some View {
        Section {
            Button("Follow on Lock Screen", systemImage: "waveform.path") {
                do {
                    if store.configuration.isDemo {
                        throw APIError(code: "demo", message: "Live Activities require a connected account and a running build.", status: 0)
                    }
                    try store.liveActivities.start(detail.summary)
                    store.notice = "Live Activity started. Updates will appear on your Lock Screen."
                } catch { store.report(error) }
            }
            .font(RunType.rowBody)
            .runActionRow()
            .disabled(stale)
        } header: {
            Text("Live Activity").runSectionInsets()
        } footer: {
            Text("Follow progress from your Lock Screen and Dynamic Island.")
                .foregroundStyle(Color.secondaryText)
                .runSectionInsets()
        }
    }

    @ViewBuilder
    private func actions(_ detail: BuildDetail) -> some View {
        let available = detail.availableActions.filter { $0 == "retry" || $0 == "cancel" }
        if !available.isEmpty {
            Section {
                ForEach(available, id: \.self) { action in
                    let isRetry = action == "retry"
                    let isReject = !isRetry && detail.summary.normalizedStatus.isPending
                    Button(role: isRetry ? nil : .destructive) {
                        let request = WorkflowActionRequest(buildID: buildID, action: isRetry ? .retry : .cancel)
                        let copy: ActionPromptCopy = isRetry ? .retry(detail.summary) : isReject ? .reject(detail.summary) : .cancel(detail.summary)
                        prompt = RunPrompt(request: request, copy: copy)
                    } label: {
                        Label(isRetry ? RunCopy.retryRun : isReject ? RunCopy.rejectAndCancel : RunCopy.cancelWorkflow,
                              systemImage: isRetry ? "arrow.clockwise" : "stop.circle")
                    }
                    .font(RunType.rowBody)
                    .runActionRow()
                    .disabled(stale || performing)
                }
                if performing { ProgressView("Sending request…").font(RunType.rowBody) }
            } header: {
                Text("Run controls").runSectionInsets()
            } footer: {
                Text(stale ? "Refresh this run to use its controls." : "You’ll review the project and branch before confirming.")
                    .foregroundStyle(Color.secondaryText)
                    .runSectionInsets()
            }
        }
        if let failedAction {
            Section {
                Button("Retry \(failedAction.title.lowercased()) request") { Task { await perform(failedAction) } }
                    .font(RunType.rowBody)
                    .runActionRow()
                    .disabled(stale || performing)
            } footer: {
                Text("The original request ID is reused to prevent a duplicate action.")
                    .foregroundStyle(Color.secondaryText)
                    .runSectionInsets()
            }
        }
    }

    private func errorSection(_ message: String) -> some View {
        Section {
            Text(message).font(RunType.rowBody).foregroundStyle(Palette.textSecondary)
            Button("Refresh run", systemImage: "arrow.clockwise") { Task { await load() } }
                .font(RunType.rowBody)
                .runActionRow()
                .disabled(loading)
        } header: {
            Label("Couldn’t complete the request", systemImage: "exclamationmark.circle")
                .foregroundStyle(Color.secondaryText)
                .runSectionInsets()
        }
    }

    // MARK: - Requests

    private func load(force: Bool = false, sync: Bool = false) async {
        if force { reload.invalidate() }
        do {
            let result = try await reload.load { try await store.detail(buildID, sync: sync) }
            guard !Task.isCancelled else { return }
            detail = result.0
            stale = result.1
            localError = nil
            if sync {
                store.reconcileLiveRuns(with: [result.0.summary])
                await store.liveActivities.update(builds: [result.0.summary])
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            stale = detail != nil
            localError = error.localizedDescription
        }
    }

    private func pollWhileActive() async {
        guard !store.configuration.isDemo, store.isSignedIn, isVisible, detail?.summary.isActive == true else { return }
        while !Task.isCancelled, isVisible, store.isSignedIn, detail?.summary.isActive == true {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, isVisible, store.isSignedIn else { return }
            await load(force: true, sync: true)
        }
    }

    private func perform(_ action: WorkflowActionRequest) async {
        guard !performing, !stale else { return }
        performing = true
        defer { performing = false }
        do {
            _ = try await store.perform(action)
            failedAction = nil
            await load(force: true, sync: true)
        } catch {
            localError = error.localizedDescription
            failedAction = action
        }
    }
}

/// A confirmation before an action is sent, in the words both apps use for it.
private struct RunPrompt: Identifiable {
    let id = UUID()
    let request: WorkflowActionRequest
    let copy: ActionPromptCopy
}

#if DEBUG
#Preview("Approval run") {
    NavigationStack { BuildDetailView(buildID: "circleci:demo-approval") }
        .environment(AppStore.preview())
}

#Preview("Running · large text") {
    NavigationStack { BuildDetailView(buildID: "circleci:demo-running") }
        .environment(AppStore.preview())
        .environment(\.dynamicTypeSize, .accessibility2)
}
#endif
