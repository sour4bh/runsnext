import Foundation

public enum WorkflowAction: Equatable {
    case approve(String)
    case retry
    case cancel

    public var name: String {
        switch self {
        case .approve: "approve"
        case .retry: "retry"
        case .cancel: "cancel"
        }
    }

    public var approvalRequestID: String? {
        if case .approve(let id) = self { return id }
        return nil
    }
}

public struct WorkflowActionRequest: Identifiable {
    public let id: String
    public let buildID: String
    public let action: WorkflowAction

    public init(buildID: String, action: WorkflowAction, id: String = UUID().uuidString) {
        self.id = id
        self.buildID = buildID
        self.action = action
    }

    public var title: String { action.name.capitalized }
    public var body: [String: Any] {
        var body: [String: Any] = ["action": action.name]
        if let approvalRequestID = action.approvalRequestID { body["approvalRequestId"] = approvalRequestID }
        return body
    }
}

public struct PipelineRequest: Identifiable {
    public let id: String
    public let projectID: String
    public let branch: String
    public let environment: String

    public init(projectID: String, branch: String, environment: String, id: String = UUID().uuidString) {
        self.id = id
        self.projectID = projectID
        self.branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        self.environment = environment.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var body: [String: Any] {
        var body: [String: Any] = ["branch": branch]
        if !environment.isEmpty { body["environment"] = environment }
        return body
    }
}

extension ActionResponse {
    public func requireSuccess() throws {
        switch status {
        case "uncertain":
            throw APIError(code: "action_uncertain", message: "The provider has not confirmed this request. Refresh build status before retrying. Retry uses the original request ID.", status: 202)
        case "failed":
            let reason = message.flatMap { $0.isEmpty ? nil : $0 }
            throw APIError(code: "action_failed", message: reason ?? "The provider rejected this request. Check the project permissions, branch, and environment before trying a new request.", status: 422)
        default: break
        }
    }
}
