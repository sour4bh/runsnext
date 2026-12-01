import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI
import UIKit

/// Projects: deploy holds, approvals waiting on someone, then each watched repository with its
/// newest branches, in the same order of importance as the Mac menu.
struct DashboardView: View {
    private static let branchesPerRepository = 5

    @Environment(AppStore.self) private var store
    @Environment(\.openURL) private var openURL
    @State private var search = ""
    @State private var filter = BuildFilter.all
    @State private var prompt: DashboardPrompt?
    @State private var preparingID: String?
    @State private var redeploy: RedeployTarget?

    private var presentation: WorkspacePresentation {
        WorkspacePresentation.build(
            projects: store.projects,
            builds: store.repositories.flatMap(\.builds),
            armedBuildIDs: store.armedBuildIDs,
            productionBranches: store.preferences.effectiveProductionBranches
        )
    }

    private var isFiltering: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all
    }

    var body: some View {
        let presentation = presentation
        let cards = presentation.repoCards
        let visible = isFiltering ? cards.filter { $0.matches(search: search, filter: filter) } : cards
        let approvals = presentation.attentionRuns.filter { $0.normalizedStatus.isPending }
        List {
            if let update = store.updates.bannerUpdate {
                Section {
                    AppUpdateBanner(update: update) { store.updates.dismissBanner() }
                }
            }
            if store.connections.contains(where: \.needsReconnect) {
                Section {
                    Button { store.selectedTab = 2 } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Connection needs attention")
                                Text("Reconnect in Settings to resume updates.")
                                    .font(.subheadline).foregroundStyle(Color.secondaryText)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }
            if store.isLoadingSettings && cards.isEmpty {
                Section {
                    ForEach(0..<3, id: \.self) { _ in ProjectPlaceholder() }
                }
            } else if let error = store.settingsError, cards.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("Projects unavailable", systemImage: "wifi.exclamationmark")
                    } description: { Text(error) } actions: {
                        Button("Try again") { Task { await store.loadSettings(); await store.refresh() } }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else if cards.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No watched projects", systemImage: "square.stack.3d.up")
                    } description: {
                        Text("Choose projects to see their branches and latest runs.")
                    } actions: {
                        NavigationLink("Choose projects", value: AppRoute.manageProjects)
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else if visible.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No matching projects", systemImage: "magnifyingglass")
                    } description: {
                        Text("Try another project, branch, or run status.")
                    } actions: {
                        Button("Clear search and filters") {
                            search = ""
                            filter = .all
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                if !isFiltering && !presentation.deployHolds.isEmpty {
                    holdsSection(presentation.deployHolds)
                }
                if !isFiltering && !approvals.isEmpty {
                    approvalsSection(approvals)
                }
                ForEach(Array(visible.enumerated()), id: \.element.id) { index, card in
                    repositorySection(card, isFirst: index == 0, isLast: index == visible.count - 1)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 32)
        .navigationTitle("Projects")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Build status", selection: $filter) {
                        ForEach(BuildFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label("Filter projects", systemImage: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityValue(filter.rawValue)
            }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: AppRoute.manageProjects) { Label("Manage projects", systemImage: "plus") }
            }
        }
        .searchable(text: $search, prompt: "Project or branch")
        .refreshable { await store.refresh() }
        .sheet(item: $redeploy) { target in
            DeployView(projectID: target.projectID, branch: target.branch)
        }
    }

    // MARK: Sections

    private func holdsSection(_ holds: [DeployHoldModel]) -> some View {
        Section {
            ForEach(holds) { hold in
                let anchor = "hold:" + hold.id
                NavigationLink(value: AppRoute.build(hold.build.id)) {
                    DashboardHoldRow(hold: hold, isPreparing: preparingID == hold.build.id) {
                        prepareApproval(hold.build) { gate in
                            DashboardPrompt(
                                anchor: anchor,
                                copy: .deployHold(hold, gate: gate.name),
                                request: WorkflowActionRequest(buildID: hold.build.id, action: .approve(gate.approvalRequestId ?? ""))
                            )
                        }
                    }
                }
                .runRowInsets()
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Reject", role: .destructive) { promptRejectHold(hold, anchor: anchor) }
                }
                .contextMenu {
                    if let url = hold.build.safeURL {
                        Button("Open in CircleCI", systemImage: "safari") { openURL(url) }
                    }
                    Button("Reject…", systemImage: "hand.raised", role: .destructive) { promptRejectHold(hold, anchor: anchor) }
                }
                .accessibilityActions {
                    Button("Reject") { promptRejectHold(hold, anchor: anchor) }
                }
                .modifier(promptAnchor(anchor))
            }
        }
    }

    private func approvalsSection(_ approvals: [BuildSummary]) -> some View {
        Section {
            ForEach(approvals) { build in
                let armed = store.armedBuildIDs.contains(build.id) || build.autoApproveArmed == true
                let anchor = "approval:" + build.id
                NavigationLink(value: AppRoute.build(build.id)) {
                    DashboardApprovalRow(build: build, isArmed: armed, isPreparing: preparingID == build.id) {
                        prepareApproval(build) { gate in
                            DashboardPrompt(
                                anchor: anchor,
                                copy: .approve(build, gate: gate.name),
                                request: WorkflowActionRequest(buildID: build.id, action: .approve(gate.approvalRequestId ?? ""))
                            )
                        }
                    }
                }
                .runRowInsets()
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Reject", role: .destructive) { promptReject(build, anchor: anchor) }
                }
                .swipeActions(edge: .leading) {
                    autoApproveButton(build, armed: armed).tint(.accentColor)
                }
                .contextMenu {
                    autoApproveButton(build, armed: armed)
                    if let url = build.safeURL {
                        Button("Open in CircleCI", systemImage: "safari") { openURL(url) }
                    }
                    Button("Reject…", systemImage: "hand.raised", role: .destructive) { promptReject(build, anchor: anchor) }
                }
                .accessibilityActions {
                    Button("Reject") { promptReject(build, anchor: anchor) }
                    autoApproveButton(build, armed: armed)
                }
                .modifier(promptAnchor(anchor))
            }
        } header: {
            HStack {
                Text(RunCopy.pendingApprovals)
                Spacer()
                CountBadge(approvals.count)
            }
            .runSectionInsets()
        }
    }

    private func repositorySection(_ card: MergedRepoCardModel, isFirst: Bool, isLast: Bool) -> some View {
        let rows = isFiltering ? card.matchingBranches(search: search, filter: filter) : card.branches
        let shown = Array(rows.prefix(Self.branchesPerRepository))
        return Section {
            if shown.isEmpty {
                Text("No runs yet")
                    .font(.footnote)
                    .foregroundStyle(Color.secondaryText)
                    .runRowInsets()
            }
            ForEach(shown) { row in
                if let primary = row.primaryBuild {
                    NavigationLink(value: AppRoute.build(primary.id)) {
                        DashboardBranchRow(row: row, viewerLogins: store.viewerLogins)
                    }
                    .runRowInsets()
                    .armedRowBackground(row.isAutoApproveArmed)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) { trailingActions(row) }
                    .swipeActions(edge: .leading) { leadingActions(row, card: card) }
                    .contextMenu { branchMenu(row, card: card) }
                    .accessibilityActions { branchMenu(row, card: card) }
                    .modifier(promptAnchor(Self.branchAnchor(row)))
                }
            }
            if rows.count > shown.count {
                NavigationLink(value: AppRoute.project(card.primaryProject.id)) {
                    Text("Show all \(rows.count.formatted()) branches")
                        .font(.footnote)
                        .foregroundStyle(Color.accentColor)
                }
                .runRowInsets()
            }
        } header: {
            NavigationLink(value: AppRoute.project(card.primaryProject.id)) {
                RepositoryHeaderRow(card: card)
            }
            .buttonStyle(.plain)
            .runSectionInsets()
        } footer: {
            if isLast && !isFiltering { FreshnessView(date: store.updatedAt, offline: store.isOffline) }
        }
    }

    // MARK: Branch actions

    @ViewBuilder private func trailingActions(_ row: MergedBranchRow) -> some View {
        if let build = row.circleCIBuild {
            if build.normalizedStatus.isRunning {
                Button("Cancel", role: .destructive) { promptCancel(build, anchor: Self.branchAnchor(row)) }
            } else if build.normalizedStatus.isFailure {
                Button("Retry") { promptRetry(build, anchor: Self.branchAnchor(row)) }.tint(.blue)
            }
        }
    }

    @ViewBuilder private func leadingActions(_ row: MergedBranchRow, card: MergedRepoCardModel) -> some View {
        if let build = row.circleCIBuild, build.canArmAutoApprove || row.isAutoApproveArmed {
            autoApproveButton(build, armed: row.isAutoApproveArmed).tint(.accentColor)
        }
        if let project = card.circleCIProject, let build = row.circleCIBuild, !build.isActive {
            Button("Redeploy", systemImage: "paperplane") {
                redeploy = RedeployTarget(projectID: project.id, branch: row.branch)
            }
            .tint(.purple)
        }
    }

    @ViewBuilder private func branchMenu(_ row: MergedBranchRow, card: MergedRepoCardModel) -> some View {
        if let url = row.circleCIBuild?.safeURL {
            Button("Open in CircleCI", systemImage: "safari") { openURL(url) }
        }
        if let url = row.previewURL {
            Button("Open Vercel Preview", systemImage: "triangle") { openURL(url) }
        }
        if let url = row.pullRequestURL {
            Button("Open Pull Request", systemImage: "arrow.triangle.pull") { openURL(url) }
        }
        Button("Copy Branch Name", systemImage: "doc.on.doc") { UIPasteboard.general.string = row.branch }
        if let build = row.circleCIBuild {
            if build.canArmAutoApprove || row.isAutoApproveArmed {
                autoApproveButton(build, armed: row.isAutoApproveArmed)
            }
            if build.normalizedStatus.isFailure {
                Button("Retry…", systemImage: "arrow.clockwise") { promptRetry(build, anchor: Self.branchAnchor(row)) }
            }
            if let project = card.circleCIProject, !build.isActive {
                Button("Redeploy…", systemImage: "paperplane") {
                    redeploy = RedeployTarget(projectID: project.id, branch: row.branch)
                }
            }
            if build.normalizedStatus.isRunning {
                Button("Cancel Workflow…", systemImage: "xmark.octagon", role: .destructive) { promptCancel(build, anchor: Self.branchAnchor(row)) }
            }
        }
    }

    private func autoApproveButton(_ build: BuildSummary, armed: Bool) -> some View {
        Button(armed ? "Cancel Auto-Approve" : "Auto-Approve", systemImage: armed ? "checkmark.circle.fill" : "checkmark.circle") {
            Task {
                do { try await store.setAutoApprove(buildID: build.id, armed: !armed) } catch { store.report(error) }
            }
        }
    }

    // MARK: Prompts

    private static func branchAnchor(_ row: MergedBranchRow) -> String { "branch:" + row.id }

    /// Each confirmation opens from the row that asked for it. On iPhone a confirmation dialog is a
    /// popover pointing at its source, so one dialog on the whole list would point at the wrong run.
    private func promptAnchor(_ anchor: String) -> PromptAnchor {
        PromptAnchor(prompt: $prompt, anchor: anchor) { request in
            Task { await perform(request) }
        }
    }

    private func promptReject(_ build: BuildSummary, anchor: String) {
        prompt = DashboardPrompt(anchor: anchor, copy: .reject(build),
                                 request: WorkflowActionRequest(buildID: build.id, action: .cancel))
    }

    private func promptRejectHold(_ hold: DeployHoldModel, anchor: String) {
        prompt = DashboardPrompt(anchor: anchor, copy: .rejectHold(hold),
                                 request: WorkflowActionRequest(buildID: hold.build.id, action: .cancel))
    }

    private func promptRetry(_ build: BuildSummary, anchor: String) {
        prompt = DashboardPrompt(anchor: anchor, copy: .retry(build),
                                 request: WorkflowActionRequest(buildID: build.id, action: .retry))
    }

    private func promptCancel(_ build: BuildSummary, anchor: String) {
        prompt = DashboardPrompt(anchor: anchor, copy: .cancel(build),
                                 request: WorkflowActionRequest(buildID: build.id, action: .cancel))
    }

    /// Approving needs the gate's request id from a fresh read of the run, never a saved copy.
    private func prepareApproval(_ build: BuildSummary, prompt makePrompt: @escaping (BuildJob) -> DashboardPrompt) {
        guard preparingID == nil else { return }
        preparingID = build.id
        Task {
            defer { preparingID = nil }
            do {
                let (detail, isSaved) = try await store.detail(build.id)
                guard !isSaved else {
                    store.notice = "Connect to the internet to approve \(build.projectName) · \(build.branch)."
                    return
                }
                guard let gate = detail.jobs.first(where: { $0.isApprovalGate && BuildStatus(from: $0.status).isPending }) else {
                    store.notice = "No pending approval gate was found for \(build.projectName) · \(build.branch)."
                    return
                }
                prompt = makePrompt(gate)
            } catch {
                store.report(error)
            }
        }
    }

    private func perform(_ request: WorkflowActionRequest) async {
        prompt = nil
        do { _ = try await store.perform(request) } catch { store.report(error) }
    }
}

private struct PromptAnchor: ViewModifier {
    @Binding var prompt: DashboardPrompt?
    let anchor: String
    let perform: (WorkflowActionRequest) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            prompt?.title ?? "",
            isPresented: Binding(
                get: { prompt?.anchor == anchor },
                set: { if !$0, prompt?.anchor == anchor { prompt = nil } }
            ),
            titleVisibility: .visible,
            presenting: prompt
        ) { prompt in
            Button(prompt.actionTitle, role: prompt.isDestructive ? .destructive : nil) { perform(prompt.request) }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.message)
        }
    }
}

private struct RedeployTarget: Identifiable {
    let projectID: String
    let branch: String
    var id: String { projectID + "#" + branch }
}

private struct ProjectPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Project name").font(.headline)
            Text("Loading branch status").font(.subheadline).foregroundStyle(Color.secondaryText)
        }
        .padding(.vertical, 4)
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading project")
    }
}

#if DEBUG
#Preview("Projects · Dark") {
    NavigationStack { DashboardView() }.environment(AppStore.preview()).preferredColorScheme(.dark)
}
#Preview("Projects · Light") {
    NavigationStack { DashboardView() }.environment(AppStore.preview()).preferredColorScheme(.light)
}
#endif
