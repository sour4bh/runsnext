import AppKit
import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI

/// What a row or section can ask the panel to do. The panel owns confirmation, so these only
/// say which run and which action.
struct MenuRowActions {
    let openURL: (URL) -> Void
    let showDetails: (String) -> Void
    let retry: (BuildSummary) -> Void
    let cancel: (BuildSummary) -> Void
    let deploy: (ProjectSummary, String) -> Void
    let toggleAutoApprove: (BuildSummary, Bool) -> Void
    var watchLive: ((BuildSummary) -> Void)? = nil
    /// The workspace window shows a run's details where the menu opens it in its provider.
    var opensDetails = false
}

/// Order controls for a repository header when more than one repository is shown.
struct RepoReorderActions {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let canMoveToTop: Bool
    let moveUp: () -> Void
    let moveDown: () -> Void
    let moveToTop: () -> Void
    let openReorder: () -> Void
}

// MARK: - Repository section

struct RepoCardSection: View {
    let card: MergedRepoCardModel
    let branches: [MergedBranchRow]
    let viewerLogins: Set<String>
    let actions: MenuRowActions
    /// Opens the repository's page. When set, the header opens it instead of collapsing the
    /// section, and a last row offers every branch when only some are shown.
    var openProject: (() -> Void)?
    var branchCount: Int?
    var reorder: RepoReorderActions?

    @State private var isExpanded = true
    @State private var isRepoLinkHovered = false
    @State private var isHeaderHovered = false
    @State private var isDeployHovered = false

    private var repoURL: URL? { SafeLink.web(card.repository) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded {
                VStack(spacing: 2) {
                    if branches.isEmpty {
                        Text("No runs yet")
                            .font(Typography.rowMeta)
                            .foregroundStyle(AppChrome.textMuted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, RunMetrics.rowInset)
                            .padding(.vertical, 6)
                    }
                    ForEach(branches) { row in
                        BranchRowView(row: row, circleProject: card.circleCIProject, viewerLogins: viewerLogins, actions: actions)
                    }
                    if let openProject, let branchCount, branchCount > branches.count {
                        ShowAllBranchesRow(count: branchCount, action: openProject)
                    }
                }
                .padding(.bottom, 4)
            }
        }
    }

    private var header: some View {
        Button {
            if let openProject {
                openProject()
            } else {
                withAnimation(Motion.spring) { isExpanded.toggle() }
            }
        } label: {
            HStack(alignment: .center, spacing: 6) {
                Group {
                    if let repoURL {
                        repositoryLink(repoURL)
                    } else {
                        repositoryTitle(highlighted: false)
                    }
                }
                .layoutPriority(1)

                Text(card.providersLabel)
                    .font(Typography.sectionSubtitle)
                    .foregroundStyle(AppChrome.textMuted)
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: 6)

                if let project = card.circleCIProject {
                    deployButton(project)
                        .fixedSize()
                        .opacity(isHeaderHovered ? 1 : 0)
                        .allowsHitTesting(isHeaderHovered)
                }

                Image(systemName: isExpanded && openProject == nil ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AppChrome.textMuted)
                    // The glyph is narrower than its frame; its ink ends on the times' trailing line.
                    .frame(width: 12, height: 12, alignment: .trailing)
            }
            .padding(.horizontal, RunMetrics.rowInset)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHeaderHovered = $0 }
        .animation(Motion.hover, value: isHeaderHovered)
        .accessibilityLabel(openProject == nil ? "\(card.title), \(isExpanded ? "expanded" : "collapsed")" : card.title)
        .accessibilityHint(openProject == nil ? (isExpanded ? "Hide branches" : "Show branches") : "View project")
        .accessibilityActions {
            if let project = card.circleCIProject {
                Button("Deploy a branch") { actions.deploy(project, "") }
            }
            if let repoURL {
                Button("Open repository on the web") { actions.openURL(repoURL) }
            }
            if let reorder {
                if reorder.canMoveToTop { Button(RunCopy.moveToTop, action: reorder.moveToTop) }
                if reorder.canMoveUp { Button(RunCopy.moveUp, action: reorder.moveUp) }
                if reorder.canMoveDown { Button(RunCopy.moveDown, action: reorder.moveDown) }
                Button(RunCopy.reorderProjects, action: reorder.openReorder)
            }
        }
        .contextMenu {
            if let project = card.circleCIProject {
                Button("Deploy a Branch…") { actions.deploy(project, "") }
            }
            if let repoURL {
                Button("Open Repository on the Web") { actions.openURL(repoURL) }
            }
            if let reorder {
                Divider()
                if reorder.canMoveToTop {
                    Button(RunCopy.moveToTop, systemImage: "arrow.up.to.line", action: reorder.moveToTop)
                }
                if reorder.canMoveUp {
                    Button(RunCopy.moveUp, systemImage: "arrow.up", action: reorder.moveUp)
                }
                if reorder.canMoveDown {
                    Button(RunCopy.moveDown, systemImage: "arrow.down", action: reorder.moveDown)
                }
                Button("\(RunCopy.reorderProjects)…", systemImage: "arrow.up.arrow.down", action: reorder.openReorder)
            }
        }
    }

    private func repositoryTitle(highlighted: Bool) -> some View {
        Text(card.title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(highlighted ? AppChrome.accent : AppChrome.text)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private func repositoryLink(_ url: URL) -> some View {
        Button {
            actions.openURL(url)
        } label: {
            HStack(alignment: .center, spacing: 5) {
                repositoryTitle(highlighted: isRepoLinkHovered)
                    .help(card.title)
                if isRepoLinkHovered {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AppChrome.accent)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isRepoLinkHovered = $0 }
        .pointingHandCursor()
        .help("Open repository on the web")
        .animation(Motion.hover, value: isRepoLinkHovered)
    }

    private func deployButton(_ project: ProjectSummary) -> some View {
        Button {
            actions.deploy(project, "")
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "paperplane.fill").font(.system(size: 9, weight: .semibold))
                Text("Deploy").font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(isDeployHovered ? AppChrome.accent : AppChrome.textMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(isDeployHovered ? AppChrome.accentSoft : Color.clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isDeployHovered = $0 }
        .pointingHandCursor()
        .help("Deploy a branch")
        .accessibilityLabel("Deploy a branch of \(card.title)")
        .animation(Motion.hover, value: isDeployHovered)
    }
}

/// The last row of a repository section that shows only its newest branches.
private struct ShowAllBranchesRow: View {
    let count: Int
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(RunCopy.showAllBranches(count))
                .font(Typography.rowMeta)
                .foregroundStyle(AppChrome.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, RunMetrics.rowInset + RunMetrics.statusColumn + RunMetrics.glyphGap)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: AppChrome.radiusMedium, style: .continuous)
                        .fill(isHovered ? AppChrome.rowHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
    }
}

// MARK: - Branch row

/// One branch: its CircleCI run with any Vercel deployments beside it. Clicking the row opens the
/// run in CircleCI; the run's details in runsnext are in the context menu.
struct BranchRowView: View {
    private let trailingActionRowHeight: CGFloat = 14

    let row: MergedBranchRow
    let circleProject: ProjectSummary?
    let viewerLogins: Set<String>
    let actions: MenuRowActions

    @State private var isHovered = false
    @Environment(\.isMenuOpen) private var isMenuOpen

    private var build: BuildSummary? { row.circleCIBuild }
    /// Your own name is left out: the row is about everyone else's work.
    private var author: String? { row.author(excluding: viewerLogins) }
    private var newestDeployment: BuildSummary? { row.vercelDeployments.first }

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: RunMetrics.glyphGap) {
                StatusGlyph(status: status, animated: isMenuOpen)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(row.branch)
                            .font(Typography.rowTitle)
                            .foregroundStyle(AppChrome.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .shimmering(active: status.isInProgress, paused: !isMenuOpen)
                            .help(row.branch)

                        if let url = row.pullRequestURL {
                            PullRequestBadge(number: row.pullRequestNumber, title: row.pullRequestTitle) {
                                actions.openURL(url)
                            }
                        }

                        if build != nil, !row.vercelDeployments.isEmpty {
                            vercelChips
                        }

                        if row.isAutoApproveArmed {
                            AutoTag().help("Auto-approve is armed for this run")
                        }

                        if !row.branch.isEmpty {
                            CopyBranchButton(branch: row.branch, isRowHovered: isHovered)
                        }

                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 5) {
                        if let author {
                            Text(author)
                                .font(Typography.rowAuthor)
                                .foregroundStyle(AppChrome.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            Text("·")
                                .font(Typography.rowMeta)
                                .foregroundStyle(AppChrome.textMuted)
                        }
                        Text(row.commitSubject ?? RunCopy.noCommitMessage)
                            .font(Typography.rowMeta)
                            .foregroundStyle(AppChrome.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(row.commitSubject ?? "")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 6) {
                    Text(RunSpan.label(for: row.primaryBuild, fallback: row.lastRunAt))
                        .font(Typography.rowMeta)
                        .foregroundStyle(AppChrome.textMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize()

                    // One slot: the deploy badge sits here and the hover actions swap into the
                    // same place, so the row never grows past its two lines.
                    if !row.deployBadges.isEmpty || hasActions {
                        ZStack(alignment: .trailing) {
                            if !row.deployBadges.isEmpty {
                                deployIndicator.opacity(showActions ? 0 : 1)
                            }
                            if hasActions {
                                trailingActions
                                    .frame(height: trailingActionRowHeight)
                                    .opacity(showActions ? 1 : 0)
                                    .allowsHitTesting(showActions)
                            }
                        }
                        .animation(Motion.hover, value: showActions)
                    }
                }
                .frame(minWidth: RowLayout.trailingColumnWidth, alignment: .trailing)
            }
            .padding(.horizontal, RunMetrics.rowInset)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: AppChrome.radiusMedium, style: .continuous).fill(rowFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help(openHelp)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint(openHelp)
        .accessibilityActions { accessibilityActionList }
        .contextMenu { contextMenuItems }
    }

    // MARK: State

    /// The CircleCI run's status when there is one, otherwise the newest deployment's.
    private var status: RowStatus {
        if let build { return RowStatus(build.normalizedStatus) }
        return newestDeployment.map { RowStatus($0.normalizedStatus) } ?? .neutral
    }

    private var rowFill: Color {
        if row.isAutoApproveArmed { return AppChrome.accentSoft }
        return isHovered ? AppChrome.rowHover : Color.clear
    }

    private var canRetry: Bool { build?.normalizedStatus.isFailure ?? false }
    private var canCancel: Bool { build?.normalizedStatus.isRunning ?? false }
    /// Offered only for runs with an approval gate still ahead, or to disarm one already armed.
    private var canAutoApprove: Bool { (build?.canArmAutoApprove ?? false) || row.isAutoApproveArmed }

    /// Redeploy waits until the run has stopped, so it never sits beside Cancel.
    private var canRedeploy: Bool {
        guard let build, circleProject != nil, !row.branch.isEmpty else { return false }
        return !build.isActive && !status.isInProgress && status != .onHold
    }

    /// The deployment of one commit. The row itself opens the run, which moves on with every push.
    private var commitURL: URL? { newestDeployment?.safeURL }

    private var hasActions: Bool {
        canRetry || canCancel || canAutoApprove || canRedeploy || commitURL != nil
    }

    private var showActions: Bool {
        hasActions && (isHovered || row.isAutoApproveArmed)
    }

    private var openTarget: URL? {
        if let build { return build.safeURL }
        return newestDeployment?.safePreviewURL ?? newestDeployment?.safeURL
    }

    private var providerHelp: String { build != nil ? "Open in CircleCI" : "Open in Vercel" }

    private var openHelp: String {
        if actions.opensDetails || openTarget == nil { return "Show run details" }
        return providerHelp
    }

    private var accessibilitySummary: String {
        var parts = [row.branch, status.label]
        if let number = row.pullRequestNumber { parts.append("pull request \(number)") }
        for badge in row.deployBadges {
            parts.append(badge.isDeploying ? "deploying to \(badge.environment.label)" : "on \(badge.environment.label)")
        }
        if row.isAutoApproveArmed { parts.append("auto-approve armed") }
        if let author { parts.append(author) }
        if let subject = row.commitSubject { parts.append(subject) }
        parts.append(RunSpan.label(for: row.primaryBuild, fallback: row.lastRunAt))
        return parts.joined(separator: ", ")
    }

    private func open() {
        if actions.opensDetails, let id = row.primaryBuild?.id {
            actions.showDetails(id)
        } else if let url = openTarget {
            actions.openURL(url)
        } else if let id = row.primaryBuild?.id {
            actions.showDetails(id)
        }
    }

    // MARK: Pieces

    private var vercelChips: some View {
        let shown = row.vercelDeployments.prefix(2)
        let overflow = row.vercelDeployments.count - shown.count
        return HStack(spacing: 4) {
            ForEach(Array(shown)) { deployment in
                VercelChip(deployment: deployment, open: actions.openURL)
            }
            if overflow > 0 {
                Text("+\(overflow)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AppChrome.textMuted)
                    .monospacedDigit()
                    .help("\(overflow) more Vercel deployments")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var deployIndicator: some View {
        HStack(spacing: 7) {
            ForEach(row.deployBadges) { badge in
                EnvironmentBadge(badge.environment, isDeploying: badge.isDeploying, animated: isMenuOpen)
                .help(badge.isDeploying ? "Deploying to \(badge.environment.label)…" : "Deployed to \(badge.environment.label)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var trailingActions: some View {
        HStack(spacing: 8) {
            if let build {
                if canRetry {
                    RowActionButton(systemName: "arrow.clockwise", title: "Retry") { actions.retry(build) }
                }
                if canAutoApprove {
                    RowActionButton(
                        systemName: row.isAutoApproveArmed ? "checkmark.circle.fill" : "checkmark.circle",
                        title: row.isAutoApproveArmed ? "Cancel Auto-Approve" : "Auto-Approve",
                        tint: row.isAutoApproveArmed ? AppChrome.accent : AppChrome.textMuted
                    ) { actions.toggleAutoApprove(build, !row.isAutoApproveArmed) }
                }
                if canRedeploy, let circleProject {
                    RowActionButton(systemName: "paperplane", title: "Redeploy \(row.branch)") {
                        actions.deploy(circleProject, row.branch)
                    }
                }
                if canCancel {
                    RowActionButton(systemName: "xmark.circle", title: "Cancel", hoverTint: AppChrome.danger) {
                        actions.cancel(build)
                    }
                }
            }
            if let commitURL {
                RowActionButton(systemName: "shippingbox", title: "Open this commit's deployment") {
                    actions.openURL(commitURL)
                }
            }
        }
    }

    @ViewBuilder private var contextMenuItems: some View {
        if let url = openTarget {
            Button(providerHelp) { actions.openURL(url) }
        }
        if let id = row.primaryBuild?.id {
            Button("Show Run Details") { actions.showDetails(id) }
        }
        if let url = row.pullRequestURL {
            Button("Open Pull Request") { actions.openURL(url) }
        }
        Divider()
        Button("Copy Branch Name") { copyToPasteboard(row.branch) }
        if let build {
            if build.isActive, let watchLive = actions.watchLive {
                Divider()
                Button(RunCopy.watchLive) { watchLive(build) }
            }
            if canRetry || canCancel || canAutoApprove || canRedeploy { Divider() }
            if canRetry { Button("Retry…") { actions.retry(build) } }
            if canAutoApprove {
                Button(row.isAutoApproveArmed ? "Cancel Auto-Approve" : "Auto-Approve") {
                    actions.toggleAutoApprove(build, !row.isAutoApproveArmed)
                }
            }
            if canRedeploy, let circleProject { Button("Redeploy…") { actions.deploy(circleProject, row.branch) } }
            if canCancel { Button("Cancel Workflow…") { actions.cancel(build) } }
        }
    }

    @ViewBuilder private var accessibilityActionList: some View {
        if let id = row.primaryBuild?.id {
            Button("Show run details") { actions.showDetails(id) }
        }
        if let url = row.pullRequestURL {
            Button("Open pull request") { actions.openURL(url) }
        }
        Button("Copy branch name") { copyToPasteboard(row.branch) }
        if let build {
            if build.isActive, let watchLive = actions.watchLive {
                Button(RunCopy.watchLive) { watchLive(build) }
            }
            if canRetry { Button("Retry") { actions.retry(build) } }
            if canAutoApprove {
                Button(row.isAutoApproveArmed ? "Cancel auto-approve" : "Auto-approve") {
                    actions.toggleAutoApprove(build, !row.isAutoApproveArmed)
                }
            }
            if canRedeploy, let circleProject { Button("Redeploy") { actions.deploy(circleProject, row.branch) } }
            if canCancel { Button("Cancel workflow") { actions.cancel(build) } }
        }
    }
}

private func copyToPasteboard(_ value: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value, forType: .string)
}

/// One Vercel project's newest deployment on the branch: a colored triangle, so a row carrying
/// both providers stays scannable.
private struct VercelChip: View {
    let deployment: BuildSummary
    let open: (URL) -> Void

    @State private var isHovered = false
    @Environment(\.isMenuOpen) private var isMenuOpen

    private var status: RowStatus { RowStatus(deployment.normalizedStatus) }

    private var target: URL? { deployment.safePreviewURL ?? deployment.safeURL }

    var body: some View {
        Button {
            if let target { open(target) }
        } label: {
            VercelMark(status: status, animated: isMenuOpen)
                .frame(width: 16, height: 16)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(isHovered ? AppChrome.hover : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help(tooltip)
        .accessibilityLabel(tooltip)
        .animation(Motion.hover, value: isHovered)
    }

    private var tooltip: String {
        let target = deployment.environment == "production" ? "production" : "preview"
        return "\(deployment.projectName) \(target) · \(deployment.normalizedStatus.displayName) · "
            + RunSpan.label(for: deployment, fallback: deployment.updatedAt)
    }
}

/// Lights up under the pointer and dips on press. The hover chip sits in the background with
/// negative padding, so it can be larger than the glyph without changing the row's height.
struct RowActionButton: View {
    let systemName: String
    let title: String
    var tint: Color = AppChrome.textMuted
    var hoverTint: Color = AppChrome.accent
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHovered ? hoverTint : tint)
                .frame(width: 14, height: 14)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? hoverTint.opacity(0.14) : .clear)
                        .padding(-3)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(RowActionButtonStyle())
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help(title)
        .accessibilityLabel(title)
        .animation(Motion.hover, value: isHovered)
    }
}

private struct RowActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(Motion.hover, value: configuration.isPressed)
    }
}

private struct CopyBranchButton: View {
    let branch: String
    let isRowHovered: Bool

    @State private var isHovered = false
    @State private var copied = false

    var body: some View {
        Button {
            copyToPasteboard(branch)
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.1))
                copied = false
            }
        } label: {
            ZStack {
                Image(systemName: "doc.on.doc")
                    .foregroundStyle(AppChrome.textMuted)
                    .opacity(copied ? 0 : 1)
                Image(systemName: "checkmark")
                    .foregroundStyle(AppChrome.accent)
                    .opacity(copied ? 1 : 0)
            }
            .font(.system(size: 10, weight: .semibold))
            .frame(width: 18, height: 18)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous).fill(isHovered ? AppChrome.hover : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .frame(width: 18, height: 18)
        .opacity(isRowHovered || copied ? 1 : 0)
        .allowsHitTesting(isRowHovered || copied)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help(copied ? "Copied" : "Copy branch name")
        .accessibilityHidden(true)
        .animation(.easeInOut(duration: 0.12), value: copied)
    }
}

private struct PullRequestBadge: View {
    let number: Int?
    let title: String?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            PullRequestTag(number: number)
                .overlay(Capsule().strokeBorder(Palette.accent.opacity(isHovered ? 0.8 : 0), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help(tooltip)
        .accessibilityLabel(tooltip)
    }

    /// Carries the full title, because the row's second line truncates it.
    private var tooltip: String {
        let target = number.map { "#" + String($0) } ?? "pull request"
        guard let title else { return "Open \(target)" }
        return "\(target) \(title)"
    }
}
