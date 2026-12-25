import Foundation
import RunsnextCore

public enum Provider: String, Codable, CaseIterable, Identifiable {
    case circleci, vercel
    public var id: String { rawValue }
    public var title: String { self == .circleci ? "CircleCI" : "Vercel" }
    public var symbol: String { self == .circleci ? "circle.circle" : "triangle.fill" }
}

public enum ProjectFollowMode: String, Codable, CaseIterable, Identifiable {
    case all, mine
    public var id: String { rawValue }
    public var title: String { self == .all ? "All builds" : "My builds only" }
}

public struct BuildSummary: Codable, Identifiable, Hashable {
    public let id: String
    public let projectId: String
    public let provider: Provider
    public let projectName: String
    public let branch: String
    public let status: String
    public let commit: String?
    public let commitMessage: String?
    public let author: String?
    public let workflowName: String?
    public let buildNumber: Int?
    public let pullRequestNumber: Int?
    public let pullRequestTitle: String?
    public let pullRequestUrl: String?
    public let previewUrl: String?
    public let startedAt: Date?
    public let finishedAt: Date?
    public let updatedAt: Date
    public let url: String?
    public let environment: String?
    public let autoApproveArmed: Bool?
    /// The workflow's jobs as the server last read them. CircleCI runs carry them, Vercel
    /// deployments send an empty list, and caches written by older builds have none.
    public let jobs: [BuildJob]?

    public var normalizedStatus: BuildStatus { BuildStatus(from: status) }
    public var isActive: Bool { normalizedStatus.isRunning || normalizedStatus.isPending }
    public var safeURL: URL? { SafeLink.web(url) }
    public var safePullRequestURL: URL? { SafeLink.web(pullRequestUrl) }
    public var safePreviewURL: URL? { SafeLink.web(previewUrl) }

    /// The environment this run deploys to. `build-and-deploy` on a production branch ships to
    /// production, so it is not a devnet deploy whatever else the run says.
    public func deployEnvironment(productionBranches: [String]) -> DeployEnvironment? {
        guard provider == .circleci else { return nil }
        if let workflowName = workflowName?.lowercased() {
            if workflowName == "build-and-deploy",
               ProductionBranchMatcher.isProduction(branch: branch, patterns: productionBranches) {
                return nil
            }
            if let env = DeployEnvironment.allCases.first(where: { $0.deployWorkflows.contains(workflowName) }) {
                return env
            }
        }
        if let env = environment?.lowercased(), let matched = DeployEnvironment(rawValue: env) {
            return matched
        }
        return nil
    }

    /// What this run's deploy replaces: its environment or, when that is not known, whatever its
    /// deploy workflow ships to. Nil for other runs, such as tests, which replace nothing.
    public func deployTarget(productionBranches: [String]) -> String? {
        guard provider == .circleci else { return nil }
        if let environment = deployEnvironment(productionBranches: productionBranches) { return environment.rawValue }
        guard let workflow = workflowName?.lowercased(),
              workflow.split(whereSeparator: { !$0.isLetter }).contains("deploy") else { return nil }
        return workflow
    }

    public func isDeployHold(productionBranches: [String]) -> Bool {
        provider == .circleci && normalizedStatus.isPending && deployEnvironment(productionBranches: productionBranches) != nil
    }

    public init(
        id: String,
        projectId: String,
        provider: Provider,
        projectName: String,
        branch: String,
        status: String,
        commit: String?,
        author: String?,
        startedAt: Date?,
        finishedAt: Date?,
        updatedAt: Date,
        url: String?,
        environment: String?,
        commitMessage: String? = nil,
        workflowName: String? = nil,
        buildNumber: Int? = nil,
        pullRequestNumber: Int? = nil,
        pullRequestTitle: String? = nil,
        pullRequestUrl: String? = nil,
        previewUrl: String? = nil,
        autoApproveArmed: Bool? = nil,
        jobs: [BuildJob]? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.provider = provider
        self.projectName = projectName
        self.branch = branch
        self.status = status
        self.commit = commit
        self.commitMessage = commitMessage
        self.author = author
        self.workflowName = workflowName
        self.buildNumber = buildNumber
        self.pullRequestNumber = pullRequestNumber
        self.pullRequestTitle = pullRequestTitle
        self.pullRequestUrl = pullRequestUrl
        self.previewUrl = previewUrl
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.updatedAt = updatedAt
        self.url = url
        self.environment = environment
        self.autoApproveArmed = autoApproveArmed
        self.jobs = jobs
    }
}

extension BuildSummary {
    /// The approval gate the run is stopped at. Its name is what a person approves or rejects.
    public var openApprovalJob: BuildJob? {
        jobs?.first { $0.isApprovalGate && BuildStatus(from: $0.status).isPending }
    }

    /// Whether arming auto-approve can do anything: a CircleCI run still in progress with an
    /// approval gate that is open or still ahead. When the jobs are unknown (an older cache),
    /// any active CircleCI run qualifies, as before.
    public var canArmAutoApprove: Bool {
        guard provider == .circleci, isActive else { return false }
        guard let jobs else { return true }
        return jobs.contains { $0.isApprovalGate && !BuildStatus(from: $0.status).isTerminal }
    }

    /// The author, unless it is one of the viewer's own logins.
    public func author(excluding logins: Set<String>) -> String? {
        guard let author, !logins.contains(author.lowercased()) else { return nil }
        return author
    }
}

public struct BuildDetail: Codable, Equatable {
    public let summary: BuildSummary
    public let jobs: [BuildJob]
    public let availableActions: [String]

    public init(summary: BuildSummary, jobs: [BuildJob], availableActions: [String]) {
        self.summary = summary
        self.jobs = jobs
        self.availableActions = availableActions
    }

    private enum CodingKeys: String, CodingKey { case jobs, availableActions }

    public init(from decoder: Decoder) throws {
        summary = try BuildSummary(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jobs = try container.decode([BuildJob].self, forKey: .jobs)
        availableActions = try container.decode([String].self, forKey: .availableActions)
    }

    public func encode(to encoder: Encoder) throws {
        try summary.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jobs, forKey: .jobs)
        try container.encode(availableActions, forKey: .availableActions)
    }
}

public struct BuildJob: Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let status: String
    public let approvalRequestId: String?

    public init(id: String, name: String, status: String, approvalRequestId: String?) {
        self.id = id
        self.name = name
        self.status = status
        self.approvalRequestId = approvalRequestId
    }

    /// CircleCI approval jobs carry a request id whatever their state; other jobs never do.
    public var isApprovalGate: Bool { approvalRequestId != nil }
}

public struct RepositorySummary: Codable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let repository: String?
    public let builds: [BuildSummary]

    public init(id: String, name: String, repository: String?, builds: [BuildSummary]) {
        self.id = id
        self.name = name
        self.repository = repository
        self.builds = builds
    }
}

public struct RepositoriesResponse: Codable, Equatable {
    public let items: [RepositorySummary]
    public let updatedAt: Date

    public init(items: [RepositorySummary], updatedAt: Date) {
        self.items = items
        self.updatedAt = updatedAt
    }
}

public struct Connection: Codable, Identifiable, Equatable {
    public let id: String
    public let provider: Provider
    public let label: String
    public let needsReconnect: Bool

    public init(id: String, provider: Provider, label: String, needsReconnect: Bool) {
        self.id = id
        self.provider = provider
        self.label = label
        self.needsReconnect = needsReconnect
    }
}

public struct ProjectSummary: Codable, Identifiable, Equatable {
    public let id: String
    public let connectionId: String
    public let provider: Provider
    public let name: String
    public let repository: String?
    public var isWatched: Bool
    public let monitoringMode: MonitoringMode?
    public var followMode: ProjectFollowMode?
    public var sortOrder: Int?

    public var effectiveFollowMode: ProjectFollowMode { followMode ?? .all }

    public init(id: String, connectionId: String, provider: Provider, name: String, repository: String?,
                isWatched: Bool, monitoringMode: MonitoringMode? = nil, followMode: ProjectFollowMode? = nil,
                sortOrder: Int? = nil) {
        self.id = id
        self.connectionId = connectionId
        self.provider = provider
        self.name = name
        self.repository = repository
        self.isWatched = isWatched
        self.monitoringMode = monitoringMode
        self.followMode = followMode
        self.sortOrder = sortOrder
    }
}

public struct AutoApproveResponse: Decodable, Equatable {
    public let buildId: String
    public let armed: Bool
}

public struct ProjectListResponse: Decodable {
    public let items: [ProjectSummary]
    public let watchLimit: Int?
}

public struct ActivityEvent: Codable, Identifiable, Equatable {
    public let id: String
    public let buildId: String
    public let projectName: String
    public let branch: String
    public let status: String
    public let occurredAt: Date

    public init(id: String, buildId: String, projectName: String, branch: String, status: String, occurredAt: Date) {
        self.id = id
        self.buildId = buildId
        self.projectName = projectName
        self.branch = branch
        self.status = status
        self.occurredAt = occurredAt
    }
}

public struct ActivityResponse: Decodable {
    public let items: [ActivityEvent]
    public let nextCursor: String?
}

public struct NotificationPreferences: Codable, Equatable {
    public var success = true
    public var failure = true
    public var approval = true
    public var started = false
    /// Absent from servers that predate the setting.
    public var productionBranches: [String]?

    public var effectiveProductionBranches: [String] { productionBranches ?? ProductionBranches.defaults }

    public init(success: Bool = true, failure: Bool = true, approval: Bool = true, started: Bool = false,
                productionBranches: [String]? = nil) {
        self.success = success
        self.failure = failure
        self.approval = approval
        self.started = started
        self.productionBranches = productionBranches
    }
}

public struct ItemList<T: Decodable>: Decodable { public let items: [T] }
public struct SessionTokens: Codable {
    public let accessToken: String
    public let refreshToken: String

    public init(accessToken: String, refreshToken: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }
}
public struct ActionResponse: Decodable, Equatable {
    public let id: String
    public let status: String
    /// The provider's reason for rejecting the request, phrased by the server for the person who asked.
    public let message: String?
    public let buildId: String?
    public let pipelineId: String?
    public let pipelineNumber: Int?

    public init(id: String, status: String, message: String? = nil,
                buildId: String? = nil, pipelineId: String? = nil, pipelineNumber: Int? = nil) {
        self.id = id
        self.status = status
        self.message = message
        self.buildId = buildId
        self.pipelineId = pipelineId
        self.pipelineNumber = pipelineNumber
    }
}

public struct ActionLiveResponse: Decodable, Equatable {
    public let actionId: String
    public let status: String
    public let projectId: String
    public let projectName: String
    public let branch: String
    public let environment: String?
    public let pipelineNumber: Int?
    public let build: BuildDetail?

    public init(actionId: String, status: String, projectId: String, projectName: String,
                branch: String, environment: String? = nil, pipelineNumber: Int? = nil, build: BuildDetail? = nil) {
        self.actionId = actionId
        self.status = status
        self.projectId = projectId
        self.projectName = projectName
        self.branch = branch
        self.environment = environment
        self.pipelineNumber = pipelineNumber
        self.build = build
    }
}
public struct OAuthResponse: Decodable { public let url: URL }

/// `GET /v1/app-versions`: the newest available App Store and TestFlight versions for each platform.
public struct AppVersionsResponse: Decodable, Equatable, Sendable {
    public struct Platform: Decodable, Equatable, Sendable {
        public let latestVersion: String
        public let testFlightVersion: String?

        public init(latestVersion: String, testFlightVersion: String? = nil) {
            self.latestVersion = latestVersion
            self.testFlightVersion = testFlightVersion
        }
    }

    public let appStoreID: String
    public let ios: Platform
    public let macos: Platform
}
public struct EmptyResponse: Decodable {}

public struct APIError: LocalizedError, Equatable {
    public let code: String
    public let message: String
    public let status: Int
    /// Seconds the server asked the app to wait (`Retry-After`), when it said.
    public let retryAfter: Int?
    public var errorDescription: String? { message }
    public var requiresSignIn: Bool { status == 401 }
    /// The server refused the request for now. Show the message; the person decides when to try again.
    public var isRateLimited: Bool { status == 429 }

    public init(code: String, message: String, status: Int, retryAfter: Int? = nil) {
        self.code = code
        self.message = message
        self.status = status
        self.retryAfter = retryAfter
    }
}

struct ErrorEnvelope: Decodable {
    struct Detail: Decodable { let code: String; let message: String }
    let error: Detail
}
