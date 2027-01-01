import Foundation
import RunsnextCore

/// Words both apps use for runs, holds and approvals, so the Mac menu and the iPhone say the
/// same thing about the same run.
public enum RunCopy {
    public static let pendingApprovals = "Pending approvals"
    public static let liveRuns = "Live"
    public static let watchLive = "Watch Live"
    public static let startingPipeline = "Starting pipeline…"
    public static let heldFor = "held for"
    public static let superseded = "Superseded"
    public static let noCommitMessage = "No commit message"
    /// Shown for a 429 that arrives without the API's own message, such as one from the hosting edge.
    public static let rateLimited = "Too many requests right now. Wait a moment, then try again."

    public static let branches = "Branches"
    public static let recentRuns = "Recent runs"
    public static let noRunsYet = "No runs yet"
    public static let reorderProjects = "Reorder projects"
    public static let reorderProjectsHelp = "Drag projects into the order you want across Mac and iPhone."
    public static let moveUp = "Move up"
    public static let moveDown = "Move down"
    public static let moveToTop = "Move to top"
    public static let workflowJobs = "Workflow jobs"
    public static let runInformation = "Run information"
    public static let retryRun = "Retry run"
    public static let cancelWorkflow = "Cancel workflow"
    public static let rejectAndCancel = "Reject and cancel workflow"

    /// The link to a run's pull request; the number is written without digit grouping.
    public static func openPullRequest(_ number: Int?) -> String {
        number.map { "Open pull request #" + String($0) } ?? "Open pull request"
    }

    public static func showAllBranches(_ count: Int) -> String {
        "Show all \(count.formatted()) branches"
    }

    /// The word for a run's status, the same on every screen that spells it out.
    public static func statusTitle(_ status: BuildStatus) -> String {
        switch status {
        case .success: return "Succeeded"
        case .fixed: return "Fixed"
        case .failed: return "Failed"
        case .timedout: return "Timed out"
        case .infrastructureFail: return "Infrastructure failed"
        case .canceled: return "Canceled"
        case .running: return "Running"
        case .notRunning: return "Pending"
        case .queued: return "Queued"
        case .scheduled: return "Scheduled"
        case .retried: return "Retried"
        case .noTests: return "No tests"
        case .notRun: return "Not run"
        case .onHold: return "Needs approval"
        case .unknown: return "Unknown status"
        }
    }

    public static func statusTitle(_ status: String) -> String { statusTitle(BuildStatus(from: status)) }

    /// "Today", "Yesterday", or the weekday and date, for a day's heading in Activity.
    public static func dayTitle(_ day: Date, calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }

    public static func supersededHelp(branch: String) -> String {
        "A newer \(branch) build exists. Deploying this hold ships older code."
    }

    /// "release/2.15 #486", or the branch alone without a pull request.
    public static func branchWithNumber(_ build: BuildSummary) -> String {
        build.branch + (build.pullRequestNumber.map { " #" + String($0) } ?? "")
    }

    /// The branch and the gate waiting on it. The workflow name stands in when the jobs are unknown.
    public static func approvalSubtitle(_ build: BuildSummary) -> String {
        [build.branch, build.openApprovalJob?.name ?? build.workflowName].compactMap { $0 }.joined(separator: " • ")
    }

    // Project monitoring: one-click webhooks, the manual fallback and switching every project at once.
    public static let projectMonitoring = "Project monitoring"
    public static let monitoringMode = "Mode"
    public static let useWebhooks = "Use webhooks"
    public static let useManualRefresh = "Use manual refresh"
    public static let waitingForFirstDelivery = "Waiting for the first delivery. Polling continues until then."
    public static let webhookSetup = "Setup"
    public static let setUpAutomatically = "Set up automatically"
    public static let setUpByHand = "Set up by hand"
    public static let sharedWithOthers = "Shared with other runsnext users"
    public static let notSwitched = "Not switched"
    public static let monitoringHelp =
        "Use webhooks adds a webhook to the project with your saved token. A project your teammates already set up switches at once. Manual refresh checks the provider only when you refresh the project."
    public static let deviceChecks =
        "Checked every 15 minutes, but only while runsnext is open. When the app is closed, alerts for this project are not guaranteed. Use webhooks for alerts at all times, or refresh the project by hand."
    public static let manualSetupHelp = "Add the delivery URL and signing key to the project's webhook settings yourself."
    public static let createSigningKey = "Create signing key"
    public static let secretWithheld = "This webhook is already set up, so its signing key is not shown again."
    public static let switchAllProjects = "Switch all projects to webhooks"
    public static let switchAllConfirmTitle = "Switch all projects to webhooks?"
    public static let switchAllConfirmMessage =
        "The server will add a webhook to each project in CircleCI or Vercel using the saved token. Each project keeps polling until its first delivery arrives."
    public static let switchAll = "Switch all"
    public static let switchingAll = "Switching projects to webhooks"
    public static let switchAllResults = "Switch results"
    public static let done = "Done"
    public static let previewNothingSent = "This is a preview. Nothing was sent."

    public static let deploysSection = "Deploys"
    public static let productionBranches = "Production branches"
    public static let productionBranchesPlaceholder = "main, master"
    public static let productionBranchesHelp =
        "build-and-deploy runs on these branches count as production, not devnet. Separate patterns with commas; * matches any text."
    public static let productionBranchesUnsupported = "Update the runsnext server to change production branches."
    public static let saveProductionBranches = "Save"
    public static let savingProductionBranches = "Saving production branches"

    /// The same words the server uses when it rejects the patterns.
    public static func productionBranchProblem(_ problem: ProductionBranches.Problem) -> String {
        switch problem {
        case .empty: "Add at least one production branch, such as main."
        case .tooMany: "Use \(ProductionBranches.maxCount) production branch patterns or fewer."
        case .tooLong: "Keep each production branch pattern to \(ProductionBranches.maxLength) characters or fewer."
        case .blank: "A production branch pattern is empty."
        case .invalidCharacter(let pattern): "\"\(pattern)\" can't contain spaces or any of these characters: ~ ^ : ? [ \\"
        case .multipleWildcards(let pattern): "\"\(pattern)\" has more than one *. Use a single * per pattern."
        case .duplicate(let pattern): "\"\(pattern)\" is listed twice."
        }
    }
}

/// What a confirmation says before anything is sent: it names the run, the gate and the environment.
public struct ActionPromptCopy: Equatable, Sendable {
    public let title: String
    public let message: String
    public let confirmTitle: String
    public let isDestructive: Bool

    public static func approve(_ build: BuildSummary, gate: String?) -> Self {
        .init(title: "Approve \(gate ?? build.workflowName ?? "this workflow")?",
              message: "This approves the workflow for \(build.branch) in \(build.projectName).",
              confirmTitle: "Approve", isDestructive: false)
    }

    public static func reject(_ build: BuildSummary) -> Self {
        .init(title: "Reject \(build.openApprovalJob?.name ?? build.workflowName ?? "this approval")?",
              message: "This cancels the workflow for \(build.branch). Its remaining jobs will not run.",
              confirmTitle: "Reject", isDestructive: true)
    }

    public static func deployHold(_ hold: DeployHoldModel, gate: String?) -> Self {
        let build = hold.build
        let base = gate.map { "This approves \($0) for \(build.branch) in \(build.projectName)." }
            ?? "This approves the held deploy of \(build.branch) in \(build.projectName)."
        let message = hold.isSuperseded ? base + " A newer build exists on this branch, so this ships older code." : base
        return .init(title: "Deploy \(build.branch) to \(hold.environment.label)?",
                     message: message, confirmTitle: "Deploy", isDestructive: false)
    }

    public static func rejectHold(_ hold: DeployHoldModel) -> Self {
        .init(title: "Reject the \(hold.environment.label) deploy?",
              message: "This cancels the deploy workflow for \(hold.build.branch). Nothing ships to \(hold.environment.label).",
              confirmTitle: "Reject", isDestructive: true)
    }

    public static func retry(_ build: BuildSummary) -> Self {
        .init(title: "Retry \(build.workflowName ?? "this workflow")?",
              message: "This starts a new run of the workflow for \(build.branch) in \(build.projectName).",
              confirmTitle: "Retry", isDestructive: false)
    }

    public static func cancel(_ build: BuildSummary) -> Self {
        .init(title: "Cancel this workflow?",
              message: "This cancels the whole workflow for \(build.branch), including its other running jobs.",
              confirmTitle: "Cancel Workflow", isDestructive: true)
    }

    /// Names the project, repository, connection, branch and environment before a pipeline starts.
    public static func runPipeline(project: ProjectSummary, connection: String?, branch: String, environment: String) -> Self {
        var lines = ["Project: \(project.name)"]
        if let repository = project.repository, !repository.isEmpty { lines.append("Repository: \(repository)") }
        if let connection, !connection.isEmpty { lines.append("Connection: \(connection)") }
        lines.append("Branch: \(branch)")
        lines.append("Environment: \(environment.isEmpty ? "provider default" : environment)")
        return .init(title: PipelineCopy.confirmTitle, message: lines.joined(separator: "\n"),
                     confirmTitle: PipelineCopy.title, isDestructive: false)
    }
}

/// Words for starting a pipeline on a branch, the same in the iPhone sheet and the Mac sheet.
public enum PipelineCopy {
    public static let title = "Run pipeline"
    public static let review = "Review pipeline"
    public static let retryRequest = "Retry pipeline request"
    public static let requesting = "Requesting pipeline…"
    public static let confirmTitle = "Run this pipeline?"
    public static let projectField = "Project"
    public static let branchField = "Branch name"
    public static let environmentField = "Environment (optional)"
    public static let pipelineHelp = "Run a pipeline using this branch’s CircleCI configuration and your connected account."
    public static let environmentHelp = "Only set this if the pipeline accepts an env parameter. Leave it blank to use the provider default."
    public static let reviewHelp = "You’ll review the project and branch before confirming."
    public static let retryHelp = "Retrying reuses the original request ID to prevent a duplicate pipeline."
}

/// Words for a newer version of the app, the same on the iPhone and the Mac.
public enum UpdateCopy {
    public static func available(_ version: String) -> String { "runsnext \(version) is available." }
    public static func installFrom(_ update: AppUpdate) -> String {
        update.installsFromTestFlight ? "Install it from TestFlight." : "Install it from the App Store."
    }
    public static let upToDate = "Up to date"
    public static let checkFailed = "Couldn’t check for updates. Check your connection and try again."
    public static let fromXcode = "Built with Xcode, so updates come from Xcode."
}
