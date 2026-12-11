import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI

/// Pinned live runs at the top of the iOS Projects dashboard, mirroring the macOS popover Live card.
struct DashboardLiveSection: View {
    let runs: [LiveRun]
    let armedBuildIDs: Set<String>
    let productionBranches: [String]
    let onToggleExpand: (String) -> Void
    let onDismiss: (String) -> Void
    let onApproveJob: (BuildSummary, BuildJob) -> Void
    let onToggleAutoApprove: (BuildSummary, Bool) -> Void
    let onCancel: (BuildSummary) -> Void
    let onRetry: (BuildSummary) -> Void

    @Environment(\.scenePhase) private var scenePhase
    private var isVisible: Bool { scenePhase == .active }

    var body: some View {
        Section {
            ForEach(runs) { run in
                DashboardLiveRow(
                    run: run,
                    isArmed: run.buildID.map { armedBuildIDs.contains($0) } == true
                        || run.summary?.autoApproveArmed == true,
                    deployEnvironment: run.deployEnvironment(productionBranches: productionBranches),
                    animated: isVisible,
                    onToggleExpand: { onToggleExpand(run.id) },
                    onDismiss: { onDismiss(run.id) },
                    onApproveJob: onApproveJob,
                    onToggleAutoApprove: onToggleAutoApprove,
                    onCancel: onCancel,
                    onRetry: onRetry
                )
                .runRowInsets()
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button("Dismiss", role: .destructive) { onDismiss(run.id) }
                }
            }
        } header: {
            HStack {
                Text(RunCopy.liveRuns)
                Spacer()
                let activeCount = runs.filter(\.isActive).count
                if activeCount > 0 {
                    LivePill(phase: .running, animated: isVisible)
                }
            }
            .runSectionInsets()
        }
    }
}

private struct DashboardLiveRow: View {
    let run: LiveRun
    let isArmed: Bool
    let deployEnvironment: DeployEnvironment?
    let animated: Bool
    let onToggleExpand: () -> Void
    let onDismiss: () -> Void
    let onApproveJob: (BuildSummary, BuildJob) -> Void
    let onToggleAutoApprove: (BuildSummary, Bool) -> Void
    let onCancel: (BuildSummary) -> Void
    let onRetry: (BuildSummary) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                StatusGlyph(status: run.phase.rowStatus, animated: animated && run.isActive)

                Button(action: onToggleExpand) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .center, spacing: 6) {
                            LivePill(phase: run.phase, animated: animated && run.isActive)
                            Text(run.effectiveBranch)
                                .font(RunType.rowTitle)
                                .foregroundStyle(Palette.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let deployEnvironment {
                                EnvironmentBadge(deployEnvironment, isDeploying: run.isActive, animated: animated)
                            }
                        }
                        HStack(spacing: 5) {
                            Text(run.projectName)
                                .font(RunType.rowMeta)
                                .foregroundStyle(Palette.textMuted)
                                .lineLimit(1)
                            if let number = run.pipelineNumber {
                                Text("· #\(number)")
                                    .font(RunType.rowMeta)
                                    .foregroundStyle(Palette.textMuted)
                                    .monospacedDigit()
                            }
                            if isArmed && run.isActive { AutoTag() }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if run.isActive {
                    if animated {
                        Text(run.elapsedStart, style: .timer)
                            .font(RunType.rowMeta)
                            .foregroundStyle(Palette.textMuted)
                            .monospacedDigit()
                            .fixedSize()
                    }
                } else if case .completed(let duration) = run.summary?.duration {
                    Text(duration.formattedDuration)
                        .font(RunType.rowMeta)
                        .foregroundStyle(Palette.textMuted)
                        .monospacedDigit()
                        .fixedSize()
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Palette.textMuted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss live view for \(run.effectiveBranch)")
            }

            LiveProgressBar(fraction: run.progressFraction, phase: run.phase, animated: animated)

            HStack(spacing: 6) {
                Text(run.statusHeadline)
                    .font(RunType.rowMeta)
                    .foregroundStyle(run.phase == .failed ? Palette.danger : Palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if let buildID = run.buildID {
                    NavigationLink(value: AppRoute.build(buildID)) {
                        Text("Details")
                            .font(RunType.tagStrong)
                            .foregroundStyle(Palette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if run.isExpanded && !run.jobs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(run.jobs) { job in
                        let isPendingGate = job.isApprovalGate && BuildStatus(from: job.status).isPending
                        if isPendingGate, let summary = run.summary, job.approvalRequestId != nil {
                            LiveJobCompactRow(job: job, animated: animated) {
                                Button("Approve") { onApproveJob(summary, job) }
                                    .font(RunType.tagStrong)
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                            }
                        } else {
                            LiveJobCompactRow(job: job, animated: animated)
                        }
                    }
                }
                .padding(.top, 2)
            }

            if run.isExpanded, let summary = run.summary {
                HStack(spacing: 12) {
                    if summary.canArmAutoApprove || isArmed {
                        Button(isArmed ? "Auto-Approve On" : "Auto-Approve",
                               systemImage: isArmed ? "checkmark.circle.fill" : "checkmark.circle") {
                            onToggleAutoApprove(summary, !isArmed)
                        }
                        .font(RunType.tagStrong)
                        .buttonStyle(.plain)
                        .foregroundStyle(isArmed ? Palette.accent : Palette.textMuted)
                    }
                    if run.phase == .running || run.phase == .awaitingApproval {
                        Button("Cancel", role: .destructive) { onCancel(summary) }
                            .font(RunType.tagStrong)
                            .buttonStyle(.plain)
                            .foregroundStyle(Palette.danger)
                    } else if run.phase == .failed {
                        Button("Retry") { onRetry(summary) }
                            .font(RunType.tagStrong)
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                    }
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }
}
