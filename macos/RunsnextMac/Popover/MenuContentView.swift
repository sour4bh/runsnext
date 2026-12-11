import AppKit
import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI

/// The menu bar panel: deploy holds, approvals waiting on you, then each watched repository with
/// its newest branches. Ported from build-notifier's menu onto runsnext's workspace.
struct MenuContentView: View {
    static let width: CGFloat = 424
    private let branchesPerRepository = 5

    let store: MacStore
    let openWorkspace: () -> Void
    let openSettings: () -> Void
    let showDetails: (String) -> Void
    let closePanel: () -> Void

    @Environment(MenuMetrics.self) private var metrics
    @State private var isSearchExpanded = false
    @State private var searchText = ""
    @State private var isReordering = false
    @State private var dropTargetCardID: String?
    @State private var prompt: MenuPrompt?
    @State private var deployTarget: DeployTarget?
    @State private var preparingApprovalID: String?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                banners
                main
                footer
                MenuResizeHandle()
            }

            if let prompt {
                PromptOverlay(prompt: prompt, onConfirm: { confirm(prompt) }, onCancel: { self.prompt = nil })
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(1)
            }

            if let deployTarget {
                DeployBranchOverlay(target: deployTarget, store: store, onDismiss: { self.deployTarget = nil })
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(2)
            }
        }
        .frame(width: Self.width, height: metrics.height)
        .environment(\.isMenuOpen, metrics.isOpen)
        .background(GlassBackground(cornerRadius: AppChrome.radiusWindow))
        .clipShape(RoundedRectangle(cornerRadius: AppChrome.radiusWindow, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppChrome.radiusWindow, style: .continuous)
                .strokeBorder(AppChrome.glassStroke, lineWidth: 1)
        }
        .background {
            Button(action: openSearch) { EmptyView() }
                .keyboardShortcut("s", modifiers: [])
                .disabled(isSearchExpanded || !store.isSignedIn || prompt != nil || deployTarget != nil)
                .opacity(0)
                .accessibilityHidden(true)
            Button(action: escape) { EmptyView() }
                .keyboardShortcut(.cancelAction)
                .opacity(0)
                .accessibilityHidden(true)
        }
        .animation(Motion.state, value: prompt != nil)
        .animation(Motion.state, value: deployTarget != nil)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 26, height: 26)
                    .accessibilityHidden(true)

                Text("runsnext")
                    .font(Typography.title)
                    .typographyTracking(forSize: 15)
                    .foregroundStyle(AppChrome.text)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 0)

                HStack(spacing: 2) {
                    if store.isSignedIn {
                        if store.repoCards.count > 1 {
                            HeaderIconButton(
                                systemName: "arrow.up.arrow.down",
                                help: isReordering ? RunCopy.done : RunCopy.reorderProjects,
                                isActive: isReordering,
                                action: toggleReorder
                            )
                        }
                        HeaderIconButton(
                            systemName: isSearchExpanded ? "line.3.horizontal.decrease.circle.fill" : "magnifyingglass",
                            help: isSearchExpanded ? "Hide search" : "Search branches (S)",
                            isActive: isSearchExpanded,
                            action: toggleSearch
                        )
                        HeaderIconButton(
                            systemName: "arrow.clockwise",
                            help: "Refresh now",
                            isLoading: store.loadingWorkspace || store.performingAction
                        ) {
                            store.refreshVisible(includeWindowContent: false)
                        }
                    }
                    HeaderIconButton(systemName: "gearshape.fill", help: "Settings", action: openSettings)
                }
            }

            if isSearchExpanded {
                searchField.transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(AppChrome.separator).frame(height: 1) }
        .animation(Motion.spring, value: isSearchExpanded)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSearchFocused ? AppChrome.accent : AppChrome.textMuted)
                .accessibilityHidden(true)

            TextField("Filter repositories and branches", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isSearchFocused)
                .accessibilityLabel("Filter repositories and branches")

            if searchText.isEmpty {
                Text("esc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AppChrome.textMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(AppChrome.hover))
                    .accessibilityHidden(true)
            } else {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(AppChrome.textMuted)
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(AppChrome.rowHover))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isSearchFocused ? AppChrome.accent.opacity(0.7) : AppChrome.glassStroke, lineWidth: 1)
        )
        .animation(Motion.hover, value: isSearchFocused)
    }

    // MARK: Banners

    @ViewBuilder private var banners: some View {
        let needsReconnect = store.workspace?.connections.contains(where: \.needsReconnect) ?? false
        let update = store.updates.bannerUpdate
        let accountNotice = store.isSignedIn
            && (store.workspaceError != nil || store.presentedError != nil || needsReconnect || store.actionMessage != nil)
        if update != nil || accountNotice {
            VStack(spacing: 8) {
                if let update {
                    NoticeBanner(message: UpdateCopy.available(update.version), tint: AppChrome.accent, icon: "arrow.down.circle.fill",
                                 onDismiss: { store.updates.dismissBanner() }) {
                        Button(update.installsFromTestFlight ? "Open TestFlight" : "Update") {
                            MacAppUpdate.open(update)
                            closePanel()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                if store.isSignedIn, let error = store.workspaceError {
                    NoticeBanner(message: error, tint: AppChrome.warning, icon: "exclamationmark.triangle.fill") {
                        Button("Retry") { store.refreshVisible(includeWindowContent: false) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                if store.isSignedIn, needsReconnect {
                    NoticeBanner(message: "A connection needs attention. Reconnect it in Settings to resume updates.",
                                 tint: AppChrome.warning, icon: "exclamationmark.triangle.fill") {
                        Button("Open Settings", action: openSettings)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                if store.isSignedIn, let error = store.presentedError {
                    NoticeBanner(message: error, tint: AppChrome.danger, icon: "exclamationmark.octagon.fill",
                                 onDismiss: { store.presentedError = nil }) { EmptyView() }
                }
                if store.isSignedIn, let message = store.actionMessage {
                    NoticeBanner(message: message, tint: AppChrome.accent, icon: "info.circle.fill",
                                 onDismiss: { store.forgetAction() }) { EmptyView() }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
        }
    }

    // MARK: Content

    @ViewBuilder private var main: some View {
        if store.isStarting {
            VStack(spacing: 14) {
                ProgressView()
                Text("Loading your runs")
                    .font(.caption)
                    .foregroundStyle(AppChrome.textMuted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !store.isSignedIn {
            welcome(
                title: "Sign in to runsnext",
                message: "Follow your CircleCI workflows and Vercel deployments from the menu bar.",
                actionTitle: "Open runsnext to Sign In",
                action: openWorkspace
            )
        } else if store.repoCards.isEmpty && store.deployHolds.isEmpty && approvals.isEmpty && store.liveRuns.isEmpty {
            if store.loadingWorkspace && store.workspace == nil {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("Loading your runs").font(.caption).foregroundStyle(AppChrome.textMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                welcome(
                    title: "Nothing is being watched yet",
                    message: "Choose CircleCI or Vercel projects to keep their newest runs in the menu bar.",
                    actionTitle: "Choose Projects",
                    action: {
                        store.section = .projects
                        openWorkspace()
                    }
                )
            }
        } else if isReordering {
            reorderPanel
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    let holds = filteredHolds
                    let gates = filteredApprovals
                    let cards = filteredCards

                    if !store.liveRuns.isEmpty {
                        MenuLiveSection(
                            runs: store.liveRuns,
                            armedBuildIDs: store.armedBuildIDs,
                            productionBranches: store.workspace?.productionBranches ?? ProductionBranches.defaults,
                            busyID: preparingApprovalID ?? store.submittingBuildID,
                            onToggleExpand: { store.toggleLiveRunExpanded($0) },
                            onDismiss: { store.dismissLiveRun($0) },
                            onApproveJob: { build, job in
                                guard let approvalID = job.approvalRequestId else { return }
                                let request = WorkflowActionRequest(buildID: build.id, action: .approve(approvalID))
                                let target = [build.projectName, build.branch, job.name].joined(separator: " · ")
                                let action = MacAction(request, target: target, titleOverride: "Approve", jobName: job.name, build: build)
                                prompt = MenuPrompt(kind: .approve(build), action: action)
                            },
                            onToggleAutoApprove: { build, armed in
                                Task { await store.setAutoApprove(buildID: build.id, armed: armed) }
                            },
                            onCancel: { build in
                                prompt = MenuPrompt(kind: .cancel(build), action: cancelAction(build))
                            },
                            onRetry: { build in
                                prompt = MenuPrompt(kind: .retry(build),
                                                    action: MacAction(WorkflowActionRequest(buildID: build.id, action: .retry),
                                                                      target: target(build), build: build))
                            },
                            onOpenURL: openURL,
                            onShowDetails: showDetails
                        )
                    }

                    if !holds.isEmpty {
                        DeployHoldStrip(
                            holds: holds,
                            busyID: preparingApprovalID ?? store.submittingBuildID,
                            onDeploy: { hold in prepareApproval(hold.build, kind: .deployHold(hold)) },
                            onReject: { hold in
                                prompt = MenuPrompt(kind: .rejectHold(hold), action: cancelAction(hold.build))
                            },
                            onOpen: open(build:)
                        )
                    }

                    if !gates.isEmpty {
                        PendingApprovalsSection(
                            approvals: gates,
                            armedBuildIDs: store.armedBuildIDs,
                            busyID: preparingApprovalID ?? store.submittingBuildID,
                            onApprove: { build in prepareApproval(build, kind: .approve(build)) },
                            onReject: { build in
                                prompt = MenuPrompt(kind: .reject(build), action: cancelAction(build))
                            },
                            onToggleAutoApprove: { build, armed in
                                Task { await store.setAutoApprove(buildID: build.id, armed: armed) }
                            },
                            onOpen: open(build:),
                            onShowDetails: { showDetails($0.id) }
                        )
                    }

                    if !cards.isEmpty {
                        let canReorder = trimmedSearch.isEmpty && cards.count > 1
                        ForEach(Array(cards.enumerated()), id: \.element.card.id) { index, item in
                            if index > 0 {
                                Rectangle()
                                    .fill(dropTargetCardID == item.card.id ? AppChrome.accent : AppChrome.separator)
                                    .frame(height: dropTargetCardID == item.card.id ? 2 : 1)
                            } else if dropTargetCardID == item.card.id {
                                Rectangle().fill(AppChrome.accent).frame(height: 2)
                            }
                            let reorderActions = canReorder ? RepoReorderActions(
                                canMoveUp: index > 0,
                                canMoveDown: index < cards.count - 1,
                                canMoveToTop: index > 1,
                                moveUp: { Task { await store.moveProject(item.card.id, by: -1) } },
                                moveDown: { Task { await store.moveProject(item.card.id, by: 1) } },
                                moveToTop: { Task { await store.moveProjectToTop(item.card.id) } },
                                openReorder: { toggleReorder() }
                            ) : nil
                            RepoCardSection(
                                card: item.card,
                                branches: item.branches,
                                viewerLogins: store.viewerLogins,
                                actions: rowActions,
                                reorder: reorderActions
                            )
                            .draggable(item.card.id) {
                                Text(item.card.title)
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AppChrome.hover))
                            }
                            .dropDestination(for: String.self) { dropped, _ in
                                dropTargetCardID = nil
                                guard canReorder, let sourceID = dropped.first else { return false }
                                let reordered = WorkspacePresentation.movingCard(sourceID, to: item.card.id, in: store.repoCards)
                                guard reordered.map(\.id) != store.repoCards.map(\.id) else { return false }
                                Task { await store.reorderProjects(reordered) }
                                return true
                            } isTargeted: { targeted in
                                guard canReorder else { return }
                                if targeted {
                                    dropTargetCardID = item.card.id
                                } else if dropTargetCardID == item.card.id {
                                    dropTargetCardID = nil
                                }
                            }
                        }
                    } else if !trimmedSearch.isEmpty {
                        ProviderEmptyStateCard(
                            title: "No matching branches",
                            message: "Nothing matches “\(trimmedSearch)”. Clear the filter to see every run.",
                            icon: "magnifyingglass",
                            tint: AppChrome.textMuted,
                            actionTitle: "Clear filter",
                            action: { searchText = "" }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: .infinity)
        }
    }

    private var reorderPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(RunCopy.reorderProjects)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(AppChrome.text)
                        Text(RunCopy.reorderProjectsHelp)
                            .font(.system(size: 11))
                            .foregroundStyle(AppChrome.textMuted)
                    }
                    Spacer(minLength: 8)
                    Button(RunCopy.done) {
                        withAnimation(Motion.spring) { isReordering = false }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, RunMetrics.rowInset)
                .padding(.top, 6)
                .padding(.bottom, 4)

                ForEach(Array(store.repoCards.enumerated()), id: \.element.id) { index, card in
                    VStack(spacing: 0) {
                        if dropTargetCardID == card.id {
                            Rectangle().fill(AppChrome.accent).frame(height: 2).padding(.bottom, 4)
                        }
                        MenuReorderRow(
                            card: card,
                            canMoveUp: index > 0,
                            canMoveDown: index < store.repoCards.count - 1,
                            moveUp: { Task { await store.moveProject(card.id, by: -1) } },
                            moveDown: { Task { await store.moveProject(card.id, by: 1) } }
                        )
                    }
                    .draggable(card.id) {
                        Text(card.title)
                            .font(.system(size: 13, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(AppChrome.hover))
                    }
                    .dropDestination(for: String.self) { dropped, _ in
                        dropTargetCardID = nil
                        guard let sourceID = dropped.first else { return false }
                        let reordered = WorkspacePresentation.movingCard(sourceID, to: card.id, in: store.repoCards)
                        guard reordered.map(\.id) != store.repoCards.map(\.id) else { return false }
                        Task { await store.reorderProjects(reordered) }
                        return true
                    } isTargeted: { targeted in
                        if targeted {
                            dropTargetCardID = card.id
                        } else if dropTargetCardID == card.id {
                            dropTargetCardID = nil
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .frame(maxHeight: .infinity)
    }

    private func welcome(title: String, message: String, actionTitle: String, action: @escaping () -> Void) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 8)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 62, height: 62)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title)
                    .font(Typography.emptyTitle)
                    .typographyTracking(forSize: 18)
                    .foregroundStyle(AppChrome.text)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(AppChrome.textMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)
            }
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let updated = store.workspace?.repositories.updatedAt {
                Label("Updated \(updated.formatted(.relative(presentation: .named)))", systemImage: "clock")
                    .font(.system(size: 11))
                    .foregroundStyle(AppChrome.textMuted)
                    .lineLimit(1)
            }
            Spacer()
            FooterButton(title: "Open Workspace", action: openWorkspace)
            FooterButton(title: "Quit") { NSApplication.shared.terminate(nil) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .overlay(alignment: .top) { Rectangle().fill(AppChrome.separator).frame(height: 1) }
    }

    // MARK: Data

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Approval gates waiting on someone. Deploy holds are left out: they wait on every merge by
    /// design and have their own quiet strip.
    private var approvals: [BuildSummary] {
        store.presentation.attentionRuns.filter { $0.normalizedStatus.isPending }
    }

    private var filteredHolds: [DeployHoldModel] {
        guard !trimmedSearch.isEmpty else { return store.deployHolds }
        return store.deployHolds.filter { matches($0.build) || $0.environment.label.localizedCaseInsensitiveContains(trimmedSearch) }
    }

    private var filteredApprovals: [BuildSummary] {
        guard !trimmedSearch.isEmpty else { return approvals }
        return approvals.filter(matches)
    }

    private var filteredCards: [(card: MergedRepoCardModel, branches: [MergedBranchRow])] {
        store.repoCards.compactMap { card in
            if trimmedSearch.isEmpty || card.title.localizedCaseInsensitiveContains(trimmedSearch) {
                return (card, Array(card.branches.prefix(branchesPerRepository)))
            }
            let matched = card.matchingBranches(search: trimmedSearch)
            return matched.isEmpty ? nil : (card, Array(matched.prefix(branchesPerRepository)))
        }
    }

    private func matches(_ build: BuildSummary) -> Bool {
        build.projectName.localizedCaseInsensitiveContains(trimmedSearch)
            || build.branch.localizedCaseInsensitiveContains(trimmedSearch)
            || (build.commitMessage?.localizedCaseInsensitiveContains(trimmedSearch) ?? false)
    }

    // MARK: Actions

    private var rowActions: MenuRowActions {
        MenuRowActions(
            openURL: openURL,
            showDetails: showDetails,
            retry: { build in
                prompt = MenuPrompt(kind: .retry(build),
                                    action: MacAction(WorkflowActionRequest(buildID: build.id, action: .retry),
                                                      target: target(build), build: build))
            },
            cancel: { build in prompt = MenuPrompt(kind: .cancel(build), action: cancelAction(build)) },
            deploy: { project, branch in deployTarget = DeployTarget(project: project, branch: branch) },
            toggleAutoApprove: { build, armed in
                Task { await store.setAutoApprove(buildID: build.id, armed: armed) }
            },
            watchLive: { build in store.watchLive(build) }
        )
    }

    private func target(_ build: BuildSummary) -> String { "\(build.projectName) · \(build.branch)" }

    private func cancelAction(_ build: BuildSummary) -> MacAction {
        MacAction(WorkflowActionRequest(buildID: build.id, action: .cancel), target: target(build), build: build)
    }

    private func open(build: BuildSummary) {
        if let url = build.safeURL { openURL(url) } else { showDetails(build.id) }
    }

    private func openURL(_ url: URL) {
        closePanel()
        NSWorkspace.shared.open(url)
    }

    /// Approving needs the gate's request id, which only the run's details carry.
    private func prepareApproval(_ build: BuildSummary, kind: MenuPrompt.Kind) {
        guard preparingApprovalID == nil else { return }
        preparingApprovalID = build.id
        Task {
            defer { preparingApprovalID = nil }
            if let action = await store.prepareApprovalAction(for: build, title: kind.confirmTitle) {
                prompt = MenuPrompt(kind: kind, action: action)
            }
        }
    }

    private func confirm(_ prompt: MenuPrompt) {
        self.prompt = nil
        Task { await store.submitAction(prompt.action) }
    }

    private func toggleReorder() {
        if isSearchExpanded { closeSearch() }
        dropTargetCardID = nil
        withAnimation(Motion.spring) { isReordering.toggle() }
    }

    private func toggleSearch() {
        if isReordering { isReordering = false }
        isSearchExpanded ? closeSearch() : openSearch()
    }

    private func openSearch() {
        withAnimation(Motion.spring) { isSearchExpanded = true }
        DispatchQueue.main.async { isSearchFocused = true }
    }

    private func closeSearch() {
        isSearchFocused = false
        searchText = ""
        withAnimation(Motion.spring) { isSearchExpanded = false }
    }

    /// Escape backs out one layer at a time: an overlay, then the search, then the panel.
    private func escape() {
        if prompt != nil { prompt = nil; return }
        if deployTarget != nil { deployTarget = nil; return }
        if isReordering { withAnimation(Motion.spring) { isReordering = false }; return }
        if isSearchExpanded { closeSearch(); return }
        closePanel()
    }
}

// MARK: - Header and footer controls

private struct MenuReorderRow: View {
    let card: MergedRepoCardModel
    let canMoveUp: Bool
    let canMoveDown: Bool
    let moveUp: () -> Void
    let moveDown: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppChrome.textMuted)
                .frame(width: RunMetrics.statusColumn)
                .accessibilityHidden(true)

            Text(card.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppChrome.text)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(card.providersLabel)
                .font(Typography.sectionSubtitle)
                .foregroundStyle(AppChrome.textMuted)
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 6)

            HStack(spacing: 2) {
                Button(action: moveUp) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(canMoveUp ? AppChrome.textSecondary : AppChrome.textMuted.opacity(0.35))
                .disabled(!canMoveUp)
                .help(RunCopy.moveUp)
                .accessibilityLabel("\(RunCopy.moveUp) \(card.title)")

                Button(action: moveDown) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(canMoveDown ? AppChrome.textSecondary : AppChrome.textMuted.opacity(0.35))
                .disabled(!canMoveDown)
                .help(RunCopy.moveDown)
                .accessibilityLabel("\(RunCopy.moveDown) \(card.title)")
            }
        }
        .padding(.horizontal, RunMetrics.rowInset)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: AppChrome.radiusMedium, style: .continuous).fill(isHovered ? AppChrome.rowHover : Color.clear))
        .contentShape(RoundedRectangle(cornerRadius: AppChrome.radiusMedium, style: .continuous))
        .onHover { isHovered = $0 }
        .animation(Motion.hover, value: isHovered)
    }
}

private struct HeaderIconButton: View {
    let systemName: String
    let help: String
    var isLoading = false
    var isActive = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if isLoading {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                } else {
                    Image(systemName: systemName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isActive || isHovered ? AppChrome.text : AppChrome.textMuted)
                }
            }
            .frame(width: 26, height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isHovered ? AppChrome.hover : Color.clear))
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isLoading)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help(help)
        .accessibilityLabel(isLoading ? "Refreshing" : help)
    }
}

private struct FooterButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(isHovered ? AppChrome.text : AppChrome.textMuted)
            .onHover { isHovered = $0 }
            .pointingHandCursor()
    }
}

/// One line that names a problem or a result, with the action that resolves it.
private struct NoticeBanner<Actions: View>: View {
    let message: String
    let tint: Color
    let icon: String
    var onDismiss: (() -> Void)?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(AppChrome.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            actions()
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AppChrome.textMuted)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("Dismiss")
                .accessibilityLabel("Dismiss message")
            }
        }
        .padding(10)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: AppChrome.radiusMedium, style: .continuous))
        .overlay(alignment: .leading) {
            Rectangle().fill(tint).frame(width: 2).padding(.vertical, 4)
        }
        .accessibilityElement(children: .contain)
    }
}
