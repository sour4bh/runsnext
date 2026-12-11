import AppKit
import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI

/// Pinned live runs at the top of the menu bar popover. Active runs stay visible and update
/// job-by-job while the popover is open; closing the popover stops all polling and timers.
struct MenuLiveSection: View {
    let runs: [LiveRun]
    let armedBuildIDs: Set<String>
    let productionBranches: [String]
    let busyID: String?
    let onToggleExpand: (String) -> Void
    let onDismiss: (String) -> Void
    let onApproveJob: (BuildSummary, BuildJob) -> Void
    let onToggleAutoApprove: (BuildSummary, Bool) -> Void
    let onCancel: (BuildSummary) -> Void
    let onRetry: (BuildSummary) -> Void
    let onOpenURL: (URL) -> Void
    let onShowDetails: (String) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(runs) { run in
                MenuLiveCard(
                    run: run,
                    isArmed: run.buildID.map { armedBuildIDs.contains($0) } == true
                        || run.summary?.autoApproveArmed == true,
                    deployEnvironment: run.deployEnvironment(productionBranches: productionBranches),
                    isBusy: run.buildID != nil && busyID == run.buildID,
                    onToggleExpand: { onToggleExpand(run.id) },
                    onDismiss: { onDismiss(run.id) },
                    onApproveJob: onApproveJob,
                    onToggleAutoApprove: onToggleAutoApprove,
                    onCancel: onCancel,
                    onRetry: onRetry,
                    onOpenURL: onOpenURL,
                    onShowDetails: onShowDetails
                )
            }
        }
    }
}

private struct MenuLiveCard: View {
    let run: LiveRun
    let isArmed: Bool
    let deployEnvironment: DeployEnvironment?
    let isBusy: Bool
    let onToggleExpand: () -> Void
    let onDismiss: () -> Void
    let onApproveJob: (BuildSummary, BuildJob) -> Void
    let onToggleAutoApprove: (BuildSummary, Bool) -> Void
    let onCancel: (BuildSummary) -> Void
    let onRetry: (BuildSummary) -> Void
    let onOpenURL: (URL) -> Void
    let onShowDetails: (String) -> Void

    @Environment(\.isMenuOpen) private var isMenuOpen

    private var accent: Color { run.phase.tint }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppChrome.radiusCard, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            header
            progressLine
            if run.isExpanded {
                expandedBody
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(shape.fill(AppChrome.glassPanel))
        .overlay(shape.strokeBorder(accent.opacity(run.isActive ? 0.34 : 0.22), lineWidth: 1))
        .clipShape(shape)
        .animation(Motion.spring, value: run.isExpanded)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 7) {
            StatusGlyph(status: run.phase.rowStatus, animated: isMenuOpen && run.isActive)
                .accessibilityHidden(true)

            Button(action: onToggleExpand) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .center, spacing: 5) {
                        LivePill(phase: run.phase, animated: isMenuOpen && run.isActive)
                        Text(run.effectiveBranch)
                            .font(Typography.rowTitle)
                            .foregroundStyle(AppChrome.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .shimmering(active: run.phase == .starting || run.phase == .running, paused: !isMenuOpen)
                        if let deployEnvironment {
                            EnvironmentBadge(deployEnvironment, isDeploying: run.isActive, animated: isMenuOpen)
                        }
                    }
                    HStack(spacing: 5) {
                        Text(run.projectName)
                            .font(Typography.rowMeta)
                            .foregroundStyle(AppChrome.textMuted)
                            .lineLimit(1)
                        if let number = run.pipelineNumber {
                            Text("· #\(number)")
                                .font(Typography.rowMeta)
                                .foregroundStyle(AppChrome.textMuted)
                                .monospacedDigit()
                                .fixedSize()
                        }
                        if isArmed && run.isActive {
                            AutoTag()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help(run.isExpanded ? "Collapse live details" : "Expand live details")

            elapsedLabel

            HStack(spacing: 2) {
                if let url = run.safeURL {
                    liveIconButton("arrow.up.right.square", help: "Open in CircleCI") {
                        onOpenURL(url)
                    }
                }
                liveIconButton(run.isExpanded ? "chevron.up" : "chevron.down",
                               help: run.isExpanded ? "Collapse" : "Expand",
                               action: onToggleExpand)
                liveIconButton("xmark", help: "Dismiss live view", action: onDismiss)
            }
        }
    }

    @ViewBuilder private var elapsedLabel: some View {
        if run.isActive {
            if isMenuOpen {
                Text(run.elapsedStart, style: .timer)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppChrome.textMuted)
                    .monospacedDigit()
                    .fixedSize()
            } else {
                Text(RunSpan.short(Date().timeIntervalSince(run.elapsedStart)))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppChrome.textMuted)
                    .monospacedDigit()
                    .fixedSize()
            }
        } else if case .completed(let duration) = run.summary?.duration {
            Text(duration.formattedDuration)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppChrome.textMuted)
                .monospacedDigit()
                .fixedSize()
        }
    }

    private var progressLine: some View {
        VStack(alignment: .leading, spacing: 5) {
            LiveProgressBar(fraction: run.progressFraction, phase: run.phase, animated: isMenuOpen)
            HStack(spacing: 6) {
                Text(run.statusHeadline)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(run.phase == .failed ? AppChrome.danger : AppChrome.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let syncError = run.syncError, run.isActive {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 10))
                        .foregroundStyle(AppChrome.warning)
                        .help("Retrying live update: \(syncError)")
                }
            }
        }
    }

    @ViewBuilder private var expandedBody: some View {
        if !run.jobs.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(run.jobs) { job in
                    let isPendingGate = job.isApprovalGate && BuildStatus(from: job.status).isPending
                    if isPendingGate, let summary = run.summary, job.approvalRequestId != nil {
                        LiveJobCompactRow(job: job, animated: isMenuOpen) {
                            if isBusy {
                                ProgressView().controlSize(.mini).frame(width: 48)
                            } else {
                                Button("Approve") { onApproveJob(summary, job) }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                    .accessibilityLabel("Approve \(job.name)")
                            }
                        }
                    } else {
                        LiveJobCompactRow(job: job, animated: isMenuOpen)
                    }
                }
            }
            .padding(.top, 2)
        }

        if let summary = run.summary {
            HStack(spacing: 8) {
                if summary.canArmAutoApprove || isArmed {
                    Button {
                        onToggleAutoApprove(summary, !isArmed)
                    } label: {
                        Label(isArmed ? "Auto-Approve On" : "Auto-Approve",
                              systemImage: isArmed ? "checkmark.circle.fill" : "checkmark.circle")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(isArmed ? AppChrome.accent : AppChrome.textMuted)
                    .pointingHandCursor()
                }
                if run.phase == .running || run.phase == .awaitingApproval {
                    Button("Cancel") { onCancel(summary) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(AppChrome.danger)
                        .pointingHandCursor()
                } else if run.phase == .failed {
                    Button("Retry") { onRetry(summary) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                Spacer(minLength: 4)
                Button("Details") { onShowDetails(summary.id) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(AppChrome.accent)
                    .pointingHandCursor()
            }
            .padding(.top, 3)
            .overlay(alignment: .top) {
                Rectangle().fill(AppChrome.separator).frame(height: 1)
            }
        }
    }

    private func liveIconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(AppChrome.textMuted)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .help(help)
        .accessibilityLabel(help)
    }
}
