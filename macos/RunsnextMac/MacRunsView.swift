import AppKit
import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI

/// One run in the workspace window, in the iPhone's order: the run header and its duration, the
/// workflow's jobs, what ran where, auto-approve, then the controls.
struct MacRunDetail: View {
    let store: MacStore
    let backTitle: String
    let confirmAction: (WorkspacePrompt) -> Void
    @State private var updatingAutoApprove = false
    @State private var copiedBranch = false

    var body: some View {
        Group {
            if let detail = store.selectedDetail {
                let summary = detail.summary
                let isArmed = summary.autoApproveArmed == true || store.armedBuildIDs.contains(summary.id)
                Form {
                    if let error = store.detailError {
                        Section { MacLoadError(message: error) { Task { await store.loadDetail() } } }
                    }
                    Section {
                        RunHeader(build: summary, isArmed: isArmed, animated: store.isWorkspaceVisible)
                            .padding(.vertical, 2)
                        RunInfoRow(summary.isActive ? "Elapsed" : "Duration") { duration(summary) }
                    }
                    Section(RunCopy.workflowJobs) {
                        if detail.jobs.isEmpty {
                            Text("No job details").font(RunType.rowMeta).foregroundStyle(AppChrome.textMuted)
                        }
                        ForEach(detail.jobs) { job in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                JobRow(job: job, animated: store.isWorkspaceVisible)
                                if detail.availableActions.contains("approve"), job.status == "approval",
                                   let id = job.approvalRequestId {
                                    action("Approve", workflow: .approve(id), copy: .approve(summary, gate: job.name), detail: detail, job: job.name)
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.small)
                                }
                            }
                        }
                    }
                    Section(RunCopy.runInformation) {
                        RunInfoRow("Provider") { Text(summary.provider.title) }
                        if let workflow = summary.workflowName { RunInfoRow("Workflow") { Text(workflow) } }
                        if let number = summary.buildNumber { RunInfoRow("Pipeline") { Text(verbatim: "#" + String(number)).monospacedDigit() } }
                        if let environment = summary.environment { RunInfoRow("Environment") { Text(environment) } }
                        if let author = summary.author { RunInfoRow("Author") { Text(author) } }
                        if let commit = summary.commit { RunInfoRow("Commit") { Text(commit).monospaced() } }
                        if let date = summary.startedAt {
                            RunInfoRow("Started") { Text(date, format: .dateTime.month().day().hour().minute()).monospacedDigit() }
                        }
                        HStack(spacing: 14) {
                            Button(copiedBranch ? "Branch copied" : "Copy branch name", systemImage: copiedBranch ? "checkmark" : "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(summary.branch, forType: .string)
                                copiedBranch = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedBranch = false
                                }
                            }
                            if let prURL = summary.safePullRequestURL {
                                Link(destination: prURL) {
                                    Label(RunCopy.openPullRequest(summary.pullRequestNumber),
                                          systemImage: "arrow.triangle.pull")
                                }
                            }
                            if let preview = summary.safePreviewURL {
                                Link(destination: preview) { Label("Open branch preview", systemImage: "safari") }
                            }
                            if let url = summary.safeURL {
                                Link(destination: url) { Label("Open in \(summary.provider.title)", systemImage: "arrow.up.right.square") }
                            }
                        }
                        .buttonStyle(.link)
                        .labelStyle(RunColumnLabelStyle())
                        .font(RunType.rowMeta)
                    }
                    if summary.provider == .circleci && summary.isActive
                        && (summary.canArmAutoApprove || isArmed) {
                        Section {
                            Toggle(isOn: Binding(
                                get: { isArmed },
                                set: { next in
                                    updatingAutoApprove = true
                                    Task {
                                        await store.setAutoApprove(buildID: summary.id, armed: next)
                                        updatingAutoApprove = false
                                    }
                                }
                            )) {
                                Text("Approve pending gates automatically").font(RunType.rowBody)
                                Text("Approves pending gates server-side while this workflow runs and disarms automatically once it completes.")
                                    .font(RunType.rowMeta)
                                    .foregroundStyle(AppChrome.textMuted)
                            }
                            .disabled(updatingAutoApprove)
                        } header: {
                            Text("Auto-approve")
                        }
                    }
                    if detail.availableActions.contains("retry") || detail.availableActions.contains("cancel") {
                        Section("Run controls") {
                            HStack(spacing: 8) {
                                if detail.availableActions.contains("retry") {
                                    action(RunCopy.retryRun, workflow: .retry, copy: .retry(summary), detail: detail)
                                }
                                if detail.availableActions.contains("cancel") {
                                    let isReject = summary.normalizedStatus.isPending
                                    action(isReject ? RunCopy.rejectAndCancel : RunCopy.cancelWorkflow, workflow: .cancel,
                                           copy: isReject ? .reject(summary) : .cancel(summary), detail: detail)
                                }
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .textSelection(.enabled)
            } else if let error = store.detailError {
                ContentUnavailableView {
                    Label("Could not load run", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await store.loadDetail() } }
                }
            } else {
                ProgressView("Loading run").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Run Details")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { store.closeBuild() } label: { Label(backTitle, systemImage: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await store.loadDetail() } } label: { Label("Reload Run", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r")
                    .disabled(store.loadingDetail)
            }
        }
    }

    @ViewBuilder private func duration(_ build: BuildSummary) -> some View {
        switch build.duration {
        case .elapsed(let start): Text(start, style: .timer).monospacedDigit()
        case .completed(let duration): Text(duration.formattedDuration).monospacedDigit()
        case .notStarted, .unavailable: Text("—").accessibilityLabel("Duration unavailable")
        }
    }

    private func action(_ title: String, workflow: WorkflowAction, copy: ActionPromptCopy, detail: BuildDetail, job: String? = nil) -> some View {
        Button(title, role: workflow == .cancel ? .destructive : nil) {
            let request = WorkflowActionRequest(buildID: detail.summary.id, action: workflow)
            let target = [detail.summary.projectName, detail.summary.branch, job].compactMap { $0 }.joined(separator: " · ")
            confirmAction(WorkspacePrompt(copy, action: MacAction(request, target: target, jobName: job, build: detail.summary)))
        }
        .disabled(store.loadingDetail || store.detailError != nil || store.performingAction || store.pendingAction != nil)
    }
}

/// What changed, newest first and grouped by day, in the same rows as the iPhone's Activity.
struct MacActivityView: View {
    let store: MacStore

    var body: some View {
        VStack(spacing: 0) {
            if let error = store.activityError {
                MacLoadError(message: error) { Task { await store.loadActivity() } }
            }
            if store.loadingActivity && store.activity.isEmpty {
                ProgressView("Loading activity").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.activity.isEmpty {
                ContentUnavailableView("No activity yet", systemImage: "waveform.path",
                                       description: Text("Build starts, results, and approvals will appear here after your first sync."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(ActivityDay.group(store.activity)) { day in
                            WorkspaceSectionHeader(title: RunCopy.dayTitle(day.day))
                                .padding(.top, day.id == ActivityDay.group(store.activity).first?.id ? 0 : 10)
                            ForEach(day.events) { event in
                                WorkspaceRowButton(action: { store.openBuild(event.buildId) }) {
                                    ActivityEventRow(event: event)
                                }
                            }
                        }
                        if store.activityCursor != nil {
                            Button(store.loadingActivity ? "Loading earlier activity…" : "Load earlier activity") {
                                Task { await store.loadActivity(more: true) }
                            }
                            .buttonStyle(.link)
                            .font(RunType.rowMeta)
                            .padding(.horizontal, RunMetrics.rowInset)
                            .padding(.vertical, 10)
                            .disabled(store.loadingActivity)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
        }
    }
}

/// Starts a pipeline on a branch after a review, with the iPhone sheet's fields and words.
struct MacDeploySheet: View {
    let project: ProjectSummary
    let connection: String?
    let initialBranch: String
    let prepare: (PipelineRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var branch: String
    @State private var environment = ""

    init(project: ProjectSummary, connection: String?, initialBranch: String = "", prepare: @escaping (PipelineRequest) -> Void) {
        self.project = project
        self.connection = connection
        self.initialBranch = initialBranch
        self.prepare = prepare
        _branch = State(initialValue: initialBranch)
    }

    private var trimmedBranch: String { branch.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(PipelineCopy.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AppChrome.text)
                    .accessibilityAddTraits(.isHeader)
                Text(project.name).font(RunType.rowTitle).foregroundStyle(AppChrome.text)
                if let repository = project.repository, !repository.isEmpty {
                    Text(repository).font(RunType.rowMeta).foregroundStyle(AppChrome.textSecondary)
                }
                if let connection {
                    Text(connection).font(RunType.rowMeta).foregroundStyle(AppChrome.textMuted)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(PipelineCopy.branchField, text: $branch)
                Text(PipelineCopy.pipelineHelp).font(RunType.rowMeta).foregroundStyle(AppChrome.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(PipelineCopy.environmentField, text: $environment)
                Text(PipelineCopy.environmentHelp).font(RunType.rowMeta).foregroundStyle(AppChrome.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(PipelineCopy.reviewHelp).font(RunType.rowMeta).foregroundStyle(AppChrome.textMuted)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(PipelineCopy.review) {
                    prepare(PipelineRequest(projectID: project.id, branch: trimmedBranch, environment: environment))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedBranch.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
