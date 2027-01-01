import Foundation

public struct WorkspaceResponse: Codable {
    public let connections: [Connection]
    public let projects: [ProjectSummary]
    public let preferences: NotificationPreferences
    public let watchLimit: Int
    public let repositories: RepositoriesResponse
    public let armedBuildIds: [String]?
    /// Only `true` permits device checks. Servers that predate device mode leave it out.
    public let devicePolling: Bool?

    public var armedBuildIDSet: Set<String> { Set(armedBuildIds ?? []) }

    public var productionBranches: [String] { preferences.effectiveProductionBranches }

    /// Whether the server stores production branches. Older servers leave them out and reject them.
    public var supportsProductionBranches: Bool { preferences.productionBranches != nil }

    public func replacing(preferences: NotificationPreferences) -> WorkspaceResponse {
        WorkspaceResponse(connections: connections, projects: projects, preferences: preferences,
                          watchLimit: watchLimit, repositories: repositories, armedBuildIds: armedBuildIds,
                          devicePolling: devicePolling)
    }

    public func replacing(projects: [ProjectSummary]) -> WorkspaceResponse {
        WorkspaceResponse(connections: connections, projects: projects, preferences: preferences,
                          watchLimit: watchLimit, repositories: repositories, armedBuildIds: armedBuildIds,
                          devicePolling: devicePolling)
    }

    /// The signed-in person's logins, lowercased. A CircleCI connection's label is the login
    /// CircleCI returned for its token, the same value the server matches for "My builds only".
    /// CircleCI and Vercel both report GitHub logins as authors, so one set covers both.
    public var viewerLogins: Set<String> { connections.viewerLogins }

    public init(connections: [Connection], projects: [ProjectSummary], preferences: NotificationPreferences,
                watchLimit: Int, repositories: RepositoriesResponse, armedBuildIds: [String]? = nil,
                devicePolling: Bool? = nil) {
        self.connections = connections
        self.projects = projects
        self.preferences = preferences
        self.watchLimit = watchLimit
        self.repositories = repositories
        self.armedBuildIds = armedBuildIds
        self.devicePolling = devicePolling
    }
}

extension Array where Element == Connection {
    /// The signed-in person's logins, lowercased. See `WorkspaceResponse.viewerLogins`.
    public var viewerLogins: Set<String> {
        Set(filter { $0.provider == .circleci }.map { $0.label.lowercased() })
    }
}

public enum WorkspaceRead {
    case unchanged
    case updated(WorkspaceResponse, etag: String?)
}

public struct CachedWorkspaceSnapshot: Codable {
    public static let key = "workspace-v2"
    public let workspace: WorkspaceResponse
    public let etag: String?

    public init(workspace: WorkspaceResponse, etag: String?) {
        self.workspace = workspace
        self.etag = etag
    }
}

public enum MonitoringMode: String, Codable, CaseIterable, Identifiable {
    case legacy, webhook, manual
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .legacy: "Scheduled checks"
        case .webhook: "Webhooks"
        case .manual: "Manual refresh"
        }
    }
}

public enum HookKind: String, Codable {
    case provider
    case circleciSignal = "circleci-signal"
}

public struct ProjectMonitoring: Decodable, Equatable {
    public let mode: MonitoringMode
    public let hooks: [ProjectHook]
    /// Webhooks were asked for and polling continues until the first verified delivery.
    /// Servers that predate shared webhook sources leave it out.
    public let pending: Bool?

    public init(mode: MonitoringMode, hooks: [ProjectHook], pending: Bool? = nil) {
        self.mode = mode
        self.hooks = hooks
        self.pending = pending
    }

    public var providerHook: ProjectHook? { hooks.first { $0.kind == .provider } }
    public var isPending: Bool { mode != .webhook && (pending ?? providerHook?.pending ?? false) }
    /// Whether the server can add the provider webhook itself. Older servers only offer the manual setup.
    public var supportsAutomaticSetup: Bool { pending != nil }

    /// "Use webhooks" is offered until the project is on webhooks or waiting for its first delivery.
    /// Older servers switch only after a verified delivery.
    public var canRequestWebhooks: Bool {
        mode != .webhook && !isPending && (supportsAutomaticSetup || providerHook?.verified == true)
    }

    /// The delivery URL and signing key are for setting the webhook up by hand: after the provider refused,
    /// on an older server, or when the webhook was set up by hand before. An automatic webhook needs neither.
    public func showsManualSetup(_ state: MonitoringState) -> Bool {
        if !supportsAutomaticSetup { return true }
        if case .setupRequired = state { return true }
        guard let hook = providerHook else { return false }
        return !hook.isAutomatic
    }
}

/// A project's subscription to a webhook source. One source serves everyone watching the same
/// remote project, so the id, and the delivery URL made from it, can be a teammate's.
public struct ProjectHook: Decodable, Identifiable, Equatable {
    public let id: String
    public let kind: HookKind
    public let configured: Bool
    public let verified: Bool
    public let lastDeliveryAt: Date?
    /// Optional, so servers that predate shared sources still decode.
    public let automatic: Bool?
    public let pending: Bool?
    public let shared: Bool?
    public let setupError: String?

    public init(id: String, kind: HookKind, configured: Bool, verified: Bool, lastDeliveryAt: Date?,
                automatic: Bool? = nil, pending: Bool? = nil, shared: Bool? = nil, setupError: String? = nil) {
        self.id = id
        self.kind = kind
        self.configured = configured
        self.verified = verified
        self.lastDeliveryAt = lastDeliveryAt
        self.automatic = automatic
        self.pending = pending
        self.shared = shared
        self.setupError = setupError
    }

    public var isAutomatic: Bool { automatic ?? false }
    public var isShared: Bool { shared ?? false }

    /// How the webhook was set up, only when the server says so.
    public var setupMethod: String? {
        guard configured, let automatic else { return nil }
        return automatic ? RunCopy.setUpAutomatically : RunCopy.setUpByHand
    }

    /// The server replaces a hand-made signing key only before the first verified delivery. Older servers
    /// replace it at any time.
    public var canReplaceSecret: Bool {
        guard let automatic else { return true }
        return !automatic && !verified
    }
}

public struct HookConfiguration: Decodable {
    public let id: String
    public let kind: HookKind
    public let secret: String?
    public let lastDeliveryAt: Date?
    /// The source was already set up, so the server keeps its signing key to itself.
    public let shared: Bool?

    public init(id: String, kind: HookKind, secret: String?, lastDeliveryAt: Date?, shared: Bool? = nil) {
        self.id = id
        self.kind = kind
        self.secret = secret
        self.lastDeliveryAt = lastDeliveryAt
        self.shared = shared
    }

    /// No signing key came back because the webhook was set up before, perhaps by a teammate.
    public var secretWithheld: Bool { secret == nil && shared == true }
}

/// What asking for webhooks led to. A refusal from the provider is an answer, not a failure:
/// the person sets the webhook up by hand.
public enum WebhookRequest: Equatable {
    case updated(ProjectMonitoring)
    case setupRequired(String)
}

/// What one project's monitoring screen shows, the same on the Mac and the iPhone.
public enum MonitoringState: Equatable {
    case webhooks
    case pending
    case setupRequired(String)
    case polling(MonitoringMode)

    public static func resolve(_ status: ProjectMonitoring, setupMessage: String? = nil) -> MonitoringState {
        if status.mode == .webhook { return .webhooks }
        if status.isPending { return .pending }
        if let setupMessage { return .setupRequired(setupMessage) }
        if let hook = status.providerHook, !hook.configured, let problem = hook.setupError { return .setupRequired(problem) }
        return .polling(status.mode)
    }

    /// The line under the mode: why polling continues, or why the webhook needs setting up by hand.
    public var detail: String? {
        switch self {
        case .webhooks, .polling: nil
        case .pending: RunCopy.waitingForFirstDelivery
        case .setupRequired(let message): message
        }
    }
}

public enum WebhookSwitchOutcome: String, Decodable, Equatable {
    case switched, pending, setupRequired = "setup_required", error

    /// An outcome this app doesn't know reads as not switched.
    public init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .error
    }
}

/// One project's result from switching every project to webhooks.
public struct WebhookSwitchResult: Decodable, Identifiable, Equatable {
    public let projectId: String
    public let outcome: WebhookSwitchOutcome
    public let message: String?
    public var id: String { projectId }

    public init(projectId: String, outcome: WebhookSwitchOutcome, message: String? = nil) {
        self.projectId = projectId
        self.outcome = outcome
        self.message = message
    }

    /// The line under the project's name, in the words the monitoring screen uses.
    public var detail: String {
        switch outcome {
        case .switched: MonitoringMode.webhook.title
        case .pending: RunCopy.waitingForFirstDelivery
        case .setupRequired: message ?? RunCopy.setUpByHand
        case .error: message ?? RunCopy.notSwitched
        }
    }
}

struct MonitoringCheckResponse: Decodable {
    let changed: Bool
}

extension APIError {
    /// The provider refused to add the webhook. The message says why; the manual setup still works.
    public var isWebhookSetupRequired: Bool { status == 409 && code == "webhook_setup_required" }
}

extension APIClient {
    public func projectMonitoring(_ projectID: String) async throws -> ProjectMonitoring {
        try await get("/v1/projects/\(Self.component(projectID))/monitoring")
    }

    public func configureHook(_ projectID: String, kind: HookKind, secret: String? = nil) async throws -> HookConfiguration {
        var body = ["kind": kind.rawValue]
        if let secret { body["secret"] = secret }
        return try await mutate("/v1/projects/\(Self.component(projectID))/hooks", body: body)
    }

    public func setMonitoringMode(_ projectID: String, mode: MonitoringMode) async throws -> ProjectMonitoring {
        try await mutate("/v1/projects/\(Self.component(projectID))/monitoring", method: "PUT", body: ["mode": mode.rawValue])
    }

    /// Asks for webhooks. The server adds the provider webhook with the saved token, or switches at once
    /// when the project's webhook is already verified.
    public func requestWebhooks(_ projectID: String) async throws -> WebhookRequest {
        do {
            return .updated(try await setMonitoringMode(projectID, mode: .webhook))
        } catch let error as APIError where error.isWebhookSetupRequired {
            return .setupRequired(error.message)
        }
    }

    /// Runs the webhook flow for every watched project. One result per project; a failure does not stop the rest.
    public func switchAllToWebhooks() async throws -> [WebhookSwitchResult] {
        let response: ItemList<WebhookSwitchResult> = try await mutate("/v1/monitoring/webhooks")
        return response.items
    }

    /// Device mode: the server checks every due watched project with its saved token. The result says
    /// whether the workspace differs from the revision sent, which includes a check by another device.
    public func checkMonitoring(workspaceETag: String?) async throws -> Bool {
        let body: [String: Any] = workspaceETag.map { ["workspaceETag": $0] } ?? [:]
        let response: MonitoringCheckResponse = try await mutate("/v1/monitoring/check", body: body)
        return response.changed
    }

    public func refreshProject(_ projectID: String) async throws {
        let _: EmptyResponse = try await mutate("/v1/projects/\(Self.component(projectID))/refresh")
    }

    public func refreshCatalog(_ connectionID: String) async throws -> ProjectListResponse {
        try await mutate("/v1/connections/\(Self.component(connectionID))/projects/refresh")
    }

    public func setFollowMode(_ projectID: String, followMode: ProjectFollowMode) async throws -> ProjectSummary {
        try await mutate("/v1/projects/\(Self.component(projectID))/watch", method: "PUT", body: ["followMode": followMode.rawValue])
    }

    public func reorderProjects(_ projectIDs: [String]) async throws {
        let _: EmptyResponse = try await mutate("/v1/projects/order", method: "PUT", body: ["projectIds": projectIDs])
    }

    /// Replaces the production branch patterns and leaves the alert switches as they are.
    public func setProductionBranches(_ patterns: [String]) async throws -> NotificationPreferences {
        try await mutate("/v1/preferences", method: "PUT", body: ["productionBranches": patterns])
    }

    public func armAutoApprove(_ buildID: String) async throws -> AutoApproveResponse {
        try await mutate("/v1/builds/\(Self.component(buildID))/auto-approve", method: "POST")
    }

    public func disarmAutoApprove(_ buildID: String) async throws {
        let _: EmptyResponse = try await mutate("/v1/builds/\(Self.component(buildID))/auto-approve", method: "DELETE")
    }

    public func actionLive(_ actionID: String) async throws -> ActionLiveResponse {
        try await get("/v1/actions/\(Self.component(actionID))/live")
    }

    public func buildDetail(_ buildID: String, sync: Bool = false) async throws -> BuildDetail {
        let suffix = sync ? "?sync=1" : ""
        return try await get("/v1/builds/\(Self.component(buildID))\(suffix)")
    }
}
