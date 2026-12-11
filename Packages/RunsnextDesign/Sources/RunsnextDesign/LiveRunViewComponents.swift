import RunsnextClient
import RunsnextCore
import SwiftUI

public extension LiveRunPhase {
    var rowStatus: RowStatus {
        switch self {
        case .starting: .queued
        case .running: .running
        case .awaitingApproval: .onHold
        case .succeeded: .success
        case .failed: .failed
        case .canceled: .canceled
        }
    }

    var tint: Color {
        switch self {
        case .starting, .running: Palette.accent
        case .awaitingApproval: Palette.warning
        case .succeeded: Palette.success
        case .failed: Palette.danger
        case .canceled: Palette.textMuted
        }
    }
}

/// Compact pill naming a live run's current phase ("LIVE", "APPROVAL", "DONE", "FAILED").
public struct LivePill: View {
    let phase: LiveRunPhase
    let animated: Bool

    public init(phase: LiveRunPhase, animated: Bool = true) {
        self.phase = phase
        self.animated = animated
    }

    public var body: some View {
        HStack(spacing: 4) {
            if phase.isActive {
                Image(systemName: "circle.fill")
                    .font(.system(size: 5))
                    .foregroundStyle(phase.tint)
                    .symbolEffect(.pulse, options: .repeating, isActive: animated)
            }
            Text(phase.pillTitle)
                .font(.system(size: 9.5, weight: .bold))
                .tracking(0.4)
        }
        .foregroundStyle(phase.tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(phase.tint.opacity(0.14)))
        .fixedSize()
    }
}

/// Thin progress bar for a live run: determinate job progress when jobs are known, subtle pulse while starting.
public struct LiveProgressBar: View {
    let fraction: Double?
    let phase: LiveRunPhase
    let animated: Bool

    public init(fraction: Double?, phase: LiveRunPhase, animated: Bool) {
        self.fraction = fraction
        self.phase = phase
        self.animated = animated
    }

    public var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let fillFraction: Double = {
                switch phase {
                case .succeeded, .failed, .canceled: return 1.0
                case .starting: return 0.22
                case .running, .awaitingApproval:
                    if let fraction { return max(0.08, min(1.0, fraction)) }
                    return 0.3
                }
            }()
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(phase.tint.opacity(0.14))
                Capsule()
                    .fill(phase.tint)
                    .frame(width: width * fillFraction)
                    .opacity(phase.isActive && animated ? 0.92 : 0.78)
                    .animation(.easeInOut(duration: 0.25), value: fillFraction)
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}

/// Compact job status row shared by the macOS popover Live card and the iOS Dashboard Live section.
public struct LiveJobCompactRow<Trailing: View>: View {
    let job: BuildJob
    let animated: Bool
    @ViewBuilder let trailing: () -> Trailing

    public init(job: BuildJob, animated: Bool, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.job = job
        self.animated = animated
        self.trailing = trailing
    }

    private var status: BuildStatus { BuildStatus(from: job.status) }

    public var body: some View {
        HStack(alignment: .center, spacing: 7) {
            StatusGlyph(status: RowStatus(status), animated: animated)
            Text(job.name)
                .font(RunType.rowMeta)
                .foregroundStyle(status.isTerminal && !status.isFailure ? Palette.textSecondary : Palette.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .accessibilityElement(children: .combine)
    }
}

public struct LiveJobStatusLabel: View {
    let status: BuildStatus

    public init(status: BuildStatus) { self.status = status }

    public var body: some View {
        Text(RunCopy.statusTitle(status))
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Palette.textMuted)
            .fixedSize()
    }
}

public extension LiveJobCompactRow where Trailing == LiveJobStatusLabel {
    init(job: BuildJob, animated: Bool) {
        let status = BuildStatus(from: job.status)
        self.init(job: job, animated: animated) {
            LiveJobStatusLabel(status: status)
        }
    }
}
