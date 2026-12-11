import AppKit
import RunsnextClient
import RunsnextDesign
import SwiftUI

/// Projects in the workspace window: the menu's deploy holds, pending approvals and repository
/// sections, so the window, the menu and the iPhone dashboard show the same rows in the same
/// order. A repository's header opens its page.
struct MacProjectsView: View {
    private static let branchesPerRepository = 5

    let store: MacStore
    @Binding var projectID: String?
    @Binding var search: String
    @Binding var filter: BuildFilter
    @Binding var projectSearch: String
    @Binding var showProjectHistory: Bool
    let deploy: (ProjectSummary, String) -> Void
    let confirmAction: (WorkspacePrompt) -> Void

    @State private var preparingApprovalID: String?
    @State private var showingReorder = false
    @State private var dropTargetCardID: String?

    var body: some View {
        if let card = store.repoCards.first(where: { $0.id == projectID || $0.projects.contains { $0.id == projectID } }) {
            MacRepoDetailView(
                store: store,
                card: card,
                back: { projectID = nil },
                deploy: deploy,
                rowActions: rowActions,
                showHistory: $showProjectHistory,
                search: $projectSearch
            )
            .id(card.id)
        } else {
            overview
                .navigationTitle("Projects")
                .searchable(text: $search, prompt: "Repository, branch, or commit")
                .toolbar {
                    ToolbarItem {
                        Picker("Run status", selection: $filter) {
                            ForEach(BuildFilter.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    if store.repoCards.count > 1 {
                        ToolbarItem {
                            Button { showingReorder = true } label: {
                                Label(RunCopy.reorderProjects, systemImage: "arrow.up.arrow.down")
                            }
                            .help(RunCopy.reorderProjects)
                        }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { store.refreshVisible() } label: {
                            Label("Reload workspace", systemImage: "arrow.clockwise")
                        }
                        .keyboardShortcut("r")
                        .disabled(store.loadingWorkspace)
                    }
                }
                .sheet(isPresented: $showingReorder) {
                    MacReorderProjectsSheet(store: store)
                }
        }
    }

    private var isFiltering: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || filter != .all
    }

    /// Approval gates waiting on someone. Deploy holds have their own quiet strip.
    private var approvals: [BuildSummary] {
        store.presentation.attentionRuns.filter { $0.normalizedStatus.isPending }
    }

    @ViewBuilder private var overview: some View {
        let matches = isFiltering ? store.repoCards.filter { $0.matches(search: search, filter: filter) } : store.repoCards
        if store.workspace == nil {
            if let error = store.workspaceError {
                ContentUnavailableView {
                    Label("Couldn’t load projects", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { store.refreshVisible() }
                }
            } else {
                ProgressView("Loading projects").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if store.repoCards.isEmpty {
            ContentUnavailableView {
                Label("No watched projects", systemImage: "square.grid.2x2")
            } description: {
                Text("Choose which CircleCI and Vercel projects to watch.")
            } actions: {
                Button("Choose Projects") { store.section = .settings }
            }
        } else if matches.isEmpty {
            ContentUnavailableView {
                Label("No matching projects", systemImage: "magnifyingglass")
            } actions: {
                Button("Clear Filters") { search = ""; filter = .all }
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if let error = store.workspaceError {
                        MacLoadError(message: error) { store.refreshVisible() }
                    }
                    if !isFiltering && !store.deployHolds.isEmpty {
                        DeployHoldStrip(
                            holds: store.deployHolds,
                            busyID: preparingApprovalID ?? store.submittingBuildID,
                            onDeploy: { hold in prepareApproval(hold.build, kind: .deployHold(hold)) },
                            onReject: { hold in
                                confirmAction(WorkspacePrompt(MenuPrompt(kind: .rejectHold(hold), action: cancelAction(hold.build))))
                            },
                            onOpen: { store.openBuild($0.id) }
                        )
                    }
                    if !isFiltering && !approvals.isEmpty {
                        PendingApprovalsSection(
                            approvals: approvals,
                            armedBuildIDs: store.armedBuildIDs,
                            busyID: preparingApprovalID ?? store.submittingBuildID,
                            onApprove: { build in prepareApproval(build, kind: .approve(build)) },
                            onReject: { build in
                                confirmAction(WorkspacePrompt(MenuPrompt(kind: .reject(build), action: cancelAction(build))))
                            },
                            onToggleAutoApprove: { build, armed in
                                Task { await store.setAutoApprove(buildID: build.id, armed: armed) }
                            },
                            onOpen: { build in
                                if let url = build.safeURL { NSWorkspace.shared.open(url) } else { store.openBuild(build.id) }
                            },
                            onShowDetails: { store.openBuild($0.id) }
                        )
                    }
                    let canReorder = !isFiltering && matches.count > 1
                    ForEach(Array(matches.enumerated()), id: \.element.id) { index, card in
                        if index > 0 {
                            Rectangle()
                                .fill(dropTargetCardID == card.id ? AppChrome.accent : AppChrome.separator)
                                .frame(height: dropTargetCardID == card.id ? 2 : 1)
                        } else if dropTargetCardID == card.id {
                            Rectangle().fill(AppChrome.accent).frame(height: 2)
                        }
                        let rows = isFiltering ? card.matchingBranches(search: search, filter: filter) : card.branches
                        let reorderActions = canReorder ? RepoReorderActions(
                            canMoveUp: index > 0,
                            canMoveDown: index < matches.count - 1,
                            canMoveToTop: index > 1,
                            moveUp: { Task { await store.moveProject(card.id, by: -1) } },
                            moveDown: { Task { await store.moveProject(card.id, by: 1) } },
                            moveToTop: { Task { await store.moveProjectToTop(card.id) } },
                            openReorder: { showingReorder = true }
                        ) : nil
                        RepoCardSection(
                            card: card,
                            branches: Array(rows.prefix(Self.branchesPerRepository)),
                            viewerLogins: store.viewerLogins,
                            actions: rowActions,
                            openProject: {
                                projectSearch = ""
                                showProjectHistory = false
                                projectID = card.id
                            },
                            branchCount: rows.count,
                            reorder: reorderActions
                        )
                        .draggable(card.id) {
                            Text(card.title)
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AppChrome.hover))
                        }
                        .dropDestination(for: String.self) { dropped, _ in
                            dropTargetCardID = nil
                            guard canReorder, let sourceID = dropped.first else { return false }
                            let reordered = WorkspacePresentation.movingCard(sourceID, to: card.id, in: store.repoCards)
                            guard reordered.map(\.id) != store.repoCards.map(\.id) else { return false }
                            Task { await store.reorderProjects(reordered) }
                            return true
                        } isTargeted: { targeted in
                            guard canReorder else { return }
                            if targeted {
                                dropTargetCardID = card.id
                            } else if dropTargetCardID == card.id {
                                dropTargetCardID = nil
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    // MARK: Actions

    private var rowActions: MenuRowActions {
        MenuRowActions(
            openURL: { NSWorkspace.shared.open($0) },
            showDetails: { store.openBuild($0) },
            retry: { build in
                let action = MacAction(WorkflowActionRequest(buildID: build.id, action: .retry), target: target(build), build: build)
                confirmAction(WorkspacePrompt(MenuPrompt(kind: .retry(build), action: action)))
            },
            cancel: { build in
                confirmAction(WorkspacePrompt(MenuPrompt(kind: .cancel(build), action: cancelAction(build))))
            },
            deploy: deploy,
            toggleAutoApprove: { build, armed in
                Task { await store.setAutoApprove(buildID: build.id, armed: armed) }
            },
            opensDetails: true
        )
    }

    private func target(_ build: BuildSummary) -> String { "\(build.projectName) · \(build.branch)" }

    private func cancelAction(_ build: BuildSummary) -> MacAction {
        MacAction(WorkflowActionRequest(buildID: build.id, action: .cancel), target: target(build), build: build)
    }

    /// Approving needs the gate's request id, which only the run's details carry.
    private func prepareApproval(_ build: BuildSummary, kind: MenuPrompt.Kind) {
        guard preparingApprovalID == nil else { return }
        preparingApprovalID = build.id
        Task {
            defer { preparingApprovalID = nil }
            if let action = await store.prepareApprovalAction(for: build, title: kind.confirmTitle) {
                confirmAction(WorkspacePrompt(MenuPrompt(kind: kind, action: action)))
            }
        }
    }
}

/// One repository: its summary, then the newest run on every branch in the menu's rows, or every
/// recent run.
private struct MacRepoDetailView: View {
    let store: MacStore
    let card: MergedRepoCardModel
    let back: () -> Void
    let deploy: (ProjectSummary, String) -> Void
    let rowActions: MenuRowActions
    @Binding var showHistory: Bool
    @Binding var search: String
    @State private var refreshing = false

    private var filteredBranches: [MergedBranchRow] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? card.branches : card.matchingBranches(search: query)
    }

    private var filteredHistory: [BuildSummary] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? card.builds : card.builds.filter {
            $0.branch.localizedStandardContains(query) || ($0.commitMessage?.localizedStandardContains(query) ?? false)
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                RepositorySummary(title: card.title, providers: card.providersLabel, repository: card.repository,
                                  status: card.branches.isEmpty ? nil : card.aggregateStatus)
                    .padding(.horizontal, RunMetrics.rowInset)
                    .padding(.top, 4)
                    .padding(.bottom, 10)

                if showHistory {
                    WorkspaceSectionHeader(title: RunCopy.recentRuns)
                    if filteredHistory.isEmpty {
                        emptyRow(search.isEmpty ? RunCopy.noRunsYet : "No matching runs")
                    }
                    ForEach(filteredHistory) { build in
                        WorkspaceRowButton(action: { store.openBuild(build.id) }) {
                            BuildHistoryRow(build: build,
                                            isArmed: store.armedBuildIDs.contains(build.id) || build.autoApproveArmed == true,
                                            viewerLogins: store.viewerLogins, animated: store.isWorkspaceVisible)
                        }
                    }
                } else {
                    WorkspaceSectionHeader(title: RunCopy.branches)
                    if filteredBranches.isEmpty {
                        emptyRow(search.isEmpty ? RunCopy.noRunsYet : "No matching branches")
                    }
                    ForEach(filteredBranches) { row in
                        BranchRowView(row: row, circleProject: card.circleCIProject, viewerLogins: store.viewerLogins, actions: rowActions)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .navigationTitle(card.title)
        .searchable(text: $search, prompt: "Branch or commit")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: back) { Label("Back to Projects", systemImage: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
            }
            ToolbarItem {
                Picker("Show", selection: $showHistory) {
                    Text(RunCopy.branches).tag(false)
                    Text(RunCopy.recentRuns).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Refresh Project", systemImage: "arrow.clockwise") {
                        refreshing = true
                        Task {
                            for project in card.projects {
                                await store.refreshProject(project)
                            }
                            refreshing = false
                        }
                    }
                    .disabled(refreshing)
                    if let circle = card.circleCIProject {
                        Button(PipelineCopy.title + "…", systemImage: "play") { deploy(circle, "") }
                            .disabled(store.pendingAction != nil || store.performingAction)
                    }
                } label: {
                    Label("Repository actions", systemImage: "ellipsis.circle")
                }
            }
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(RunType.rowMeta)
            .foregroundStyle(AppChrome.textMuted)
            .padding(.horizontal, RunMetrics.rowInset)
            .padding(.vertical, 6)
    }
}

/// Drag-and-drop and keyboard-accessible sheet for ordering watched repositories across devices.
struct MacReorderProjectsSheet: View {
    let store: MacStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(RunCopy.reorderProjects).font(.headline)
                    Text(RunCopy.reorderProjectsHelp).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Button(RunCopy.done) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)

            Divider()

            List {
                ForEach(Array(store.repoCards.enumerated()), id: \.element.id) { index, card in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.title).font(RunType.rowTitle)
                            Text(card.providersLabel).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 4) {
                            Button {
                                Task { await store.moveProject(card.id, by: -1) }
                            } label: {
                                Image(systemName: "chevron.up")
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == 0)
                            .help(RunCopy.moveUp)
                            .accessibilityLabel("\(RunCopy.moveUp) \(card.title)")

                            Button {
                                Task { await store.moveProject(card.id, by: 1) }
                            } label: {
                                Image(systemName: "chevron.down")
                            }
                            .buttonStyle(.borderless)
                            .disabled(index == store.repoCards.count - 1)
                            .help(RunCopy.moveDown)
                            .accessibilityLabel("\(RunCopy.moveDown) \(card.title)")
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onMove { source, destination in
                    var updated = store.repoCards
                    updated.move(fromOffsets: source, toOffset: destination)
                    Task { await store.reorderProjects(updated) }
                }
            }
            .listStyle(.inset)
        }
        .frame(width: 380, height: 360)
    }
}
