import Foundation
import RunsnextCore

public enum LiveRunOrigin: String, Equatable, Sendable {
    case deploy
    case approval
    case retry
    case watched
}

public enum LiveRunPhase: String, Equatable, Sendable {
    case starting
    case running
    case awaitingApproval
    case succeeded
    case failed
    case canceled

    public var isActive: Bool {
        switch self {
        case .starting, .running, .awaitingApproval: true
        case .succeeded, .failed, .canceled: false
        }
    }

    public var pillTitle: String {
        switch self {
        case .starting, .running: "LIVE"
        case .awaitingApproval: "APPROVAL"
        case .succeeded: "DONE"
        case .failed: "FAILED"
        case .canceled: "CANCELED"
        }
    }
}

/// An in-flight or recently completed run pinned into the live view after a deploy, approval, or retry.
public struct LiveRun: Identifiable, Equatable {
    public let id: String
    public var actionID: String?
    public var buildID: String?
    public let projectID: String
    public var projectName: String
    public var branch: String
    public var environment: String?
    public var pipelineNumber: Int?
    public let origin: LiveRunOrigin
    public let startedAt: Date
    public var detail: BuildDetail?
    public var lastSyncedAt: Date?
    public var syncError: String?
    public var isExpanded: Bool

    public init(
        id: String,
        actionID: String? = nil,
        buildID: String? = nil,
        projectID: String,
        projectName: String,
        branch: String,
        environment: String? = nil,
        pipelineNumber: Int? = nil,
        origin: LiveRunOrigin,
        startedAt: Date = .now,
        detail: BuildDetail? = nil,
        lastSyncedAt: Date? = nil,
        syncError: String? = nil,
        isExpanded: Bool = true
    ) {
        self.id = id
        self.actionID = actionID
        self.buildID = buildID
        self.projectID = projectID
        self.projectName = projectName
        self.branch = branch
        self.environment = environment
        self.pipelineNumber = pipelineNumber
        self.origin = origin
        self.startedAt = startedAt
        self.detail = detail
        self.lastSyncedAt = lastSyncedAt
        self.syncError = syncError
        self.isExpanded = isExpanded
    }

    public static func starting(
        actionID: String,
        projectID: String,
        projectName: String,
        branch: String,
        environment: String? = nil,
        pipelineNumber: Int? = nil,
        origin: LiveRunOrigin,
        now: Date = .now
    ) -> LiveRun {
        LiveRun(
            id: "action:\(actionID)",
            actionID: actionID,
            buildID: nil,
            projectID: projectID,
            projectName: projectName,
            branch: branch,
            environment: environment?.isEmpty == true ? nil : environment,
            pipelineNumber: pipelineNumber,
            origin: origin,
            startedAt: now,
            isExpanded: true
        )
    }

    public static func tracking(
        summary: BuildSummary,
        detail: BuildDetail? = nil,
        origin: LiveRunOrigin,
        now: Date = .now
    ) -> LiveRun {
        let resolvedDetail = detail ?? BuildDetail(
            summary: summary,
            jobs: summary.jobs ?? [],
            availableActions: summary.isActive ? ["cancel"] : []
        )
        return LiveRun(
            id: "build:\(summary.id)",
            actionID: nil,
            buildID: summary.id,
            projectID: summary.projectId,
            projectName: summary.projectName,
            branch: summary.branch,
            environment: summary.environment,
            pipelineNumber: summary.buildNumber,
            origin: origin,
            startedAt: summary.startedAt ?? now,
            detail: resolvedDetail,
            lastSyncedAt: now,
            isExpanded: true
        )
    }

    public var summary: BuildSummary? { detail?.summary }
    public var jobs: [BuildJob] { detail?.jobs ?? [] }
    public var availableActions: [String] { detail?.availableActions ?? [] }
    public var effectiveBranch: String { detail?.summary.branch ?? branch }
    public var effectiveEnvironment: String? { detail?.summary.environment ?? environment }
    public var elapsedStart: Date { detail?.summary.startedAt ?? startedAt }
    public var safeURL: URL? { detail?.summary.safeURL }

    public func deployEnvironment(productionBranches: [String]) -> DeployEnvironment? {
        if let summary = detail?.summary, let env = summary.deployEnvironment(productionBranches: productionBranches) {
            return env
        }
        if let raw = effectiveEnvironment?.lowercased(), let env = DeployEnvironment(rawValue: raw) {
            return env
        }
        return nil
    }

    public var phase: LiveRunPhase {
        guard let summary = detail?.summary else { return .starting }
        let normalized = summary.normalizedStatus
        if normalized.isPending { return .awaitingApproval }
        if normalized.isRunning { return .running }
        if normalized.isSuccess { return .succeeded }
        if normalized == .canceled { return .canceled }
        if normalized.isFailure { return .failed }
        return .running
    }

    public var isActive: Bool { phase.isActive }
    public var needsActionResolution: Bool { buildID == nil && actionID != nil }

    public var totalJobCount: Int { jobs.count }

    public var completedJobCount: Int {
        jobs.filter { BuildStatus(from: $0.status).isTerminal }.count
    }

    public var progressFraction: Double? {
        guard totalJobCount > 0 else { return nil }
        return Double(completedJobCount) / Double(totalJobCount)
    }

    public var openApprovalJob: BuildJob? {
        jobs.first { $0.isApprovalGate && BuildStatus(from: $0.status).isPending }
    }

    public var activeJob: BuildJob? {
        jobs.first { BuildStatus(from: $0.status).isRunning }
    }

    public var statusHeadline: String {
        switch phase {
        case .starting:
            if let number = pipelineNumber {
                return "Starting pipeline #\(number)…"
            }
            return RunCopy.startingPipeline
        case .awaitingApproval:
            if let gate = openApprovalJob?.name {
                return "Needs approval · \(gate)"
            }
            return "Needs approval"
        case .running:
            if let activeJob {
                if totalJobCount > 1 {
                    return "Running \(activeJob.name) · \(completedJobCount) of \(totalJobCount)"
                }
                return "Running \(activeJob.name)"
            }
            if totalJobCount > 0 {
                return "Running · \(completedJobCount) of \(totalJobCount) jobs"
            }
            return "Workflow running…"
        case .succeeded:
            if case .completed(let duration) = detail?.summary.duration {
                return "Succeeded in \(duration.formattedDuration)"
            }
            return "Succeeded"
        case .failed:
            if let failedJob = jobs.first(where: { BuildStatus(from: $0.status).isFailure }) {
                return "Failed at \(failedJob.name)"
            }
            return "Failed"
        case .canceled:
            return "Canceled"
        }
    }

    /// Adaptive polling cadence while visible: fast while waiting for pipeline spawn, steady while running, off when terminal.
    public func nextPollInterval(now: Date = .now) -> TimeInterval? {
        guard isActive else { return nil }
        if needsActionResolution {
            return now.timeIntervalSince(startedAt) < 60 ? 2 : 5
        }
        return now.timeIntervalSince(elapsedStart) < 300 ? 5 : 10
    }

    /// Applies a `GET /v1/actions/:id/live` response. Returns true when build resolution or state changed.
    @discardableResult
    public mutating func apply(live: ActionLiveResponse, now: Date = .now) -> Bool {
        let hadBuild = buildID != nil
        let previousStatus = detail?.summary.status
        let previousJobs = detail?.jobs
        projectName = live.projectName
        if !live.branch.isEmpty { branch = live.branch }
        if let env = live.environment, !env.isEmpty { environment = env }
        if let num = live.pipelineNumber { pipelineNumber = num }
        lastSyncedAt = now
        syncError = nil
        guard let build = live.build else {
            return false
        }
        buildID = build.summary.id
        detail = build
        if let num = build.summary.buildNumber { pipelineNumber = num }
        if let env = build.summary.environment, !env.isEmpty { environment = env }
        return !hadBuild || previousStatus != build.summary.status || previousJobs != build.jobs
    }

    /// Applies a fresh `GET /v1/builds/:id?sync=1` detail read. Returns true when status or jobs changed.
    @discardableResult
    public mutating func apply(detail next: BuildDetail, now: Date = .now) -> Bool {
        let previousStatus = detail?.summary.status
        let previousJobs = detail?.jobs
        buildID = next.summary.id
        projectName = next.summary.projectName
        branch = next.summary.branch
        if let env = next.summary.environment, !env.isEmpty { environment = env }
        if let num = next.summary.buildNumber { pipelineNumber = num }
        detail = next
        lastSyncedAt = now
        syncError = nil
        return previousStatus != next.summary.status || previousJobs != next.jobs
    }

    /// Reconciles against a workspace `BuildSummary` update (e.g., from a push arriving while closed).
    public mutating func reconcile(summary: BuildSummary) {
        guard buildID == summary.id else { return }
        let existingJobs = detail?.jobs ?? []
        let nextJobs = (summary.jobs?.isEmpty == false ? summary.jobs : nil) ?? existingJobs
        let nextActions: [String]
        if summary.normalizedStatus.isTerminal {
            nextActions = ["retry"]
        } else if summary.normalizedStatus.isPending {
            nextActions = ["approve", "cancel"]
        } else {
            nextActions = detail?.availableActions ?? ["cancel"]
        }
        detail = BuildDetail(summary: summary, jobs: nextJobs, availableActions: nextActions)
        projectName = summary.projectName
        branch = summary.branch
        if let env = summary.environment, !env.isEmpty { environment = env }
        if let num = summary.buildNumber { pipelineNumber = num }
    }

    /// Inserts or updates a run at the top of the list, deduplicating by buildID/actionID and keeping only the newest expanded.
    public static func upsert(_ incoming: LiveRun, into runs: inout [LiveRun]) {
        if let index = runs.firstIndex(where: { existing in
            existing.id == incoming.id
                || (incoming.buildID != nil && existing.buildID == incoming.buildID)
                || (incoming.actionID != nil && existing.actionID == incoming.actionID)
        }) {
            var merged = incoming
            if merged.detail == nil { merged.detail = runs[index].detail }
            if merged.actionID == nil { merged.actionID = runs[index].actionID }
            if merged.pipelineNumber == nil { merged.pipelineNumber = runs[index].pipelineNumber }
            merged.isExpanded = true
            runs.remove(at: index)
            for idx in runs.indices { runs[idx].isExpanded = false }
            runs.insert(merged, at: 0)
        } else {
            var added = incoming
            added.isExpanded = true
            for idx in runs.indices { runs[idx].isExpanded = false }
            runs.insert(added, at: 0)
        }
    }

    /// Shortest recommended wait until the next poll across all active live runs.
    public static func nextPollInterval(in runs: [LiveRun], now: Date = .now) -> TimeInterval? {
        runs.compactMap { $0.nextPollInterval(now: now) }.min()
    }
}
