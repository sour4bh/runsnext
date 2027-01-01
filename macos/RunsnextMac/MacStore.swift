import AuthenticationServices
import RunsnextCore
import Foundation
import Observation
import RunsnextClient

enum WorkspaceSection: String, CaseIterable, Identifiable {
    case projects = "Projects"
    case activity = "Activity"
    case settings = "Settings"

    var id: Self { self }
    var symbol: String {
        switch self {
        case .projects: "square.grid.2x2"
        case .activity: "clock"
        case .settings: "gear"
        }
    }
}

struct MacAction: Identifiable {
    let id: String
    let title: String
    let target: String
    let path: String
    let body: [String: Any]
    let destructive: Bool
    /// The build this action targets, when it acts on a workflow run rather than a project pipeline.
    let buildID: String?
    /// Live tracking origin when the action should pin a live progress card.
    let liveOrigin: LiveRunOrigin?
    let projectID: String?
    let projectName: String?
    let branch: String?
    let environment: String?
    /// The approval job a confirmation names, when the action approves one.
    var jobName: String?

    init(_ request: WorkflowActionRequest, target: String, titleOverride: String? = nil,
         jobName: String? = nil, build: BuildSummary? = nil) {
        self.jobName = jobName
        id = request.id
        title = titleOverride ?? request.title
        self.target = target
        path = "/v1/builds/\(APIClient.component(request.buildID))/actions"
        body = request.body
        destructive = request.action == .cancel
        buildID = request.buildID
        switch request.action {
        case .approve: liveOrigin = .approval
        case .retry: liveOrigin = .retry
        case .cancel: liveOrigin = nil
        }
        projectID = build?.projectId
        projectName = build?.projectName
        branch = build?.branch
        environment = build?.environment
    }

    init(_ request: PipelineRequest, target: String, projectName: String? = nil) {
        id = request.id
        title = "Deploy"
        self.target = target
        path = "/v1/projects/\(APIClient.component(request.projectID))/deploy"
        body = request.body
        destructive = false
        buildID = nil
        liveOrigin = .deploy
        projectID = request.projectID
        self.projectName = projectName ?? target.components(separatedBy: " · ").first ?? target
        branch = request.branch
        environment = request.environment.isEmpty ? nil : request.environment
    }
}

@MainActor
@Observable
final class MacStore {
    let api: APIClient
    let baseURL: URL?
    let environment: String
    let installation = InstallationState()
    let updates: AppUpdates

    var section: WorkspaceSection? = .projects
    var presentedError: String?
    private(set) var isSignedIn = false
    private(set) var isStarting = false
    private(set) var workspace: WorkspaceResponse?
    private(set) var presentation = WorkspacePresentation(repoCards: [], deployHolds: [], attentionRuns: [], recentRuns: [])
    private(set) var cards: [ProjectCardModel] = []
    private(set) var repoCards: [MergedRepoCardModel] = []
    private(set) var deployHolds: [DeployHoldModel] = []
    private(set) var armedBuildIDs: Set<String> = []
    /// The signed-in person's logins, so rows can leave out their own name.
    private(set) var viewerLogins: Set<String> = []
    private(set) var attention: [BuildSummary] = []
    private(set) var recent: [BuildSummary] = []
    private(set) var activity: [ActivityEvent] = []
    private(set) var activityCursor: String?
    private(set) var workspaceError: String?
    private(set) var activityError: String?
    private(set) var detailError: String?
    private(set) var selectedBuildID: String?
    private(set) var selectedDetail: BuildDetail?
    private(set) var pendingAction: MacAction?
    private(set) var actionMessage: String?
    private(set) var performingAction = false
    private(set) var submittingBuildID: String?
    private(set) var liveRuns: [LiveRun] = []
    /// One result per watched project after "Switch all projects to webhooks", until the person closes it.
    private(set) var webhookSwitchResults: [WebhookSwitchResult]?
    private(set) var switchingAllToWebhooks = false

    @ObservationIgnored private var accountSession: AccountSession?
    @ObservationIgnored private var cache: CacheStore?
    @ObservationIgnored private var etag: String?
    @ObservationIgnored private var didRestore = false
    @ObservationIgnored private var windowVisible = false
    /// Whether the workspace window can be seen, so its rows animate only then.
    private(set) var isWorkspaceVisible = false
    @ObservationIgnored private var popoverVisible = false
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceTask: Task<Void, Never>?
    @ObservationIgnored private var workspaceRequestID = UUID()
    @ObservationIgnored private var workspaceDirty = false
    @ObservationIgnored private var backgroundSyncActive = false
    @ObservationIgnored private var lastPushSignature: (id: String, at: Date)?
    @ObservationIgnored private var pendingDetailRefreshID: String?
    @ObservationIgnored private var pendingActionID: String?
    @ObservationIgnored private var actionMessageClearTask: Task<Void, Never>?
    @ObservationIgnored var actionMessageAutoDismissDelay: Duration = .seconds(3)
    @ObservationIgnored private var livePollTask: Task<Void, Never>?
    @ObservationIgnored var livePollOverrideInterval: Duration?
    @ObservationIgnored var accountDidLoad: (() -> Void)?
    @ObservationIgnored var presentationDidChange: ((WorkspacePresentation) -> Void)?
    @ObservationIgnored var menuBarIconStyleDidChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    #if DEBUG
    @ObservationIgnored private var demoDataScenario: DemoDataScenario?
    #endif

    var menuBarIconStyle: MenuBarIconStyle {
        didSet {
            guard menuBarIconStyle != oldValue else { return }
            defaults.set(menuBarIconStyle.rawValue, forKey: MenuBarIconStyle.preferenceKey)
            menuBarIconStyleDidChange?()
        }
    }

    private let workspaceRead = AsyncReload<WorkspaceRead>()
    private let activityRead = AsyncReload<ActivityResponse>()
    private let detailRead = AsyncReload<BuildDetail>()
    private let monitoringRead = AsyncReload<ProjectMonitoring>()
    private let deviceChecks = DeviceCheckScheduler()

    var loadingWorkspace: Bool { workspaceRead.isLoading }
    var loadingActivity: Bool { activityRead.isLoading }
    var loadingDetail: Bool { detailRead.isLoading }
    var loadingMonitoring: Bool { monitoringRead.isLoading }
    var canRead: Bool { isSignedIn && (windowVisible || popoverVisible) }
    private var canReadWorkspace: Bool { canRead || (isSignedIn && backgroundSyncActive) }

    init(bundle: Bundle = .main, api: APIClient? = nil, defaults: UserDefaults = .standard) {
        let baseURL = SafeLink.web(bundle.object(forInfoDictionaryKey: "RunsnextAPIBaseURL") as? String)
        self.baseURL = baseURL
        environment = bundle.object(forInfoDictionaryKey: "RunsnextPushEnvironment") as? String == "production" ? "production" : "sandbox"
        let client = api ?? APIClient(baseURL: baseURL)
        self.api = client
        updates = AppUpdates(api: client, platform: .macOS, bundle: bundle, defaults: defaults)
        self.defaults = defaults
        menuBarIconStyle = MenuBarIconStyle.saved(in: defaults)
    }

    func updateVisibility(windowVisible: Bool, popoverVisible: Bool) {
        let openedWindow = !self.windowVisible && windowVisible
        let openedPopover = !self.popoverVisible && popoverVisible
        self.windowVisible = windowVisible
        if isWorkspaceVisible != windowVisible { isWorkspaceVisible = windowVisible }
        self.popoverVisible = popoverVisible
        syncDeviceChecks()
        guard windowVisible || popoverVisible else {
            if !backgroundSyncActive { cancelWorkspaceRead() }
            cancelLivePolling()
            if pendingAction == nil && !performingAction { clearActionMessage() }
            activityRead.invalidate()
            detailRead.invalidate()
            monitoringRead.invalidate()
            return
        }
        if !windowVisible {
            activityRead.invalidate()
            detailRead.invalidate()
            monitoringRead.invalidate()
        }
        guard openedWindow || openedPopover else { return }
        Task { await updates.check() }
        if didRestore {
            if isSignedIn { accountDidLoad?() }
            refreshVisible(includeWindowContent: openedWindow)
            if isSignedIn, liveRuns.contains(where: \.isActive) {
                ensureLivePolling(immediate: true)
            }
        } else {
            restoreSession()
        }
    }

    func restoreSession() {
        guard !didRestore, restoreTask == nil else { return }
        #if DEBUG
        if let scenario = Self.demoScenario {
            installDemoFixtures(scenario)
            if ProcessInfo.processInfo.arguments.contains("--demo-update") { updates.showDemoUpdate("1.0.2", from: .testFlight) }
            return
        }
        #endif
        Task { await updates.check() }
        isStarting = true
        restoreTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.didRestore = true
                self.isStarting = false
                self.restoreTask = nil
                if self.canRead {
                    self.refreshVisible(includeWindowContent: self.windowVisible)
                } else if self.isSignedIn {
                    self.syncForMenuBar()
                }
            }
            await self.api.setSessionInvalidationHandler { [weak self] id in
                guard self?.accountSession?.id == id else { return }
                self?.clearAccount()
                self?.presentedError = "Your session expired. Sign in again to continue."
            }
            do {
                if try await self.api.restore() { await self.loadAccount() }
            } catch { self.report(error) }
        }
    }

    func signIn(_ result: Result<ASAuthorization, Error>, nonce: AppleSignInNonce?) async {
        guard !isStarting, !isSignedIn else { return }
        isStarting = true
        defer { isStarting = false }
        do {
            let authorization = try result.get()
            guard let nonce,
                  let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let token = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }),
                  let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) }) else {
                throw APIError(code: "apple_sign_in", message: "Apple did not return sign-in credentials. Try again.", status: 0)
            }
            try await api.signIn(identityToken: token, nonce: nonce.raw, authorizationCode: code)
            await loadAccount()
            refreshVisible(includeWindowContent: windowVisible)
        } catch let error as ASAuthorizationError where error.code == .canceled {
            return
        } catch { report(error) }
    }

    func signOut() async {
        guard isSignedIn, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        do {
            let _: EmptyResponse = try await api.mutate("/v1/devices/\(installation.deviceID)", method: "DELETE")
            try await api.logout()
            clearAccount()
        } catch { report(error) }
    }

    func deleteAccount() async {
        guard isSignedIn, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        do {
            let _: EmptyResponse = try await api.mutate("/v1/account", method: "DELETE")
            try? await api.clearSession()
            clearAccount()
        } catch { report(error) }
    }

    func show(section: WorkspaceSection?) {
        if section != .activity { activityRead.invalidate() }
        if section != .projects {
            detailRead.invalidate()
            selectedBuildID = nil
            selectedDetail = nil
        }
        if section != .settings { monitoringRead.invalidate() }
        if section == .activity, windowVisible {
            Task { await loadActivity() }
        }
    }

    func openBuild(_ id: String) {
        section = .projects
        if id != selectedBuildID {
            detailRead.invalidate()
            selectedBuildID = id
            selectedDetail = nil
            detailError = nil
        }
        if windowVisible, isSignedIn { Task { await loadDetail() } }
    }

    func closeBuild() {
        selectedBuildID = nil
        selectedDetail = nil
        detailError = nil
        detailRead.invalidate()
    }

    /// One conditional workspace check for the always-visible menu bar icon (on launch or wake).
    func syncForMenuBar() {
        requestWorkspaceUpdate(background: true)
    }

    func receivedPush(for buildID: String? = nil) {
        // Deduplicate back-to-back didReceiveRemoteNotification + willPresent callbacks for the same alert.
        if let buildID, let last = lastPushSignature, last.id == buildID, Date().timeIntervalSince(last.at) < 1 {
            return
        }
        if let buildID { lastPushSignature = (buildID, Date()) }
        if windowVisible, let buildID, buildID == selectedBuildID {
            pendingDetailRefreshID = buildID
        }
        requestWorkspaceUpdate(afterChange: true, background: true)
        if windowVisible, section == .activity {
            activityRead.invalidate()
            Task { await loadActivity() }
        }
    }

    func refreshVisible(includeWindowContent: Bool = true) {
        requestWorkspaceUpdate()
        guard includeWindowContent, windowVisible, isSignedIn else { return }
        if section == .activity { Task { await loadActivity() } }
        if selectedBuildID != nil { Task { await loadDetail() } }
    }

    func requestWorkspaceUpdate(afterChange: Bool = false, background: Bool = false) {
        guard background ? isSignedIn : canRead else { return }
        if background { backgroundSyncActive = true }
        if workspaceTask != nil {
            workspaceDirty = workspaceDirty || afterChange
            return
        }
        let generation = UUID()
        workspaceRequestID = generation
        workspaceTask = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.workspaceDirty = false
                await self.loadWorkspace()
                guard self.workspaceRequestID == generation, !Task.isCancelled else { return }
            } while self.workspaceDirty && self.canReadWorkspace
            self.backgroundSyncActive = false
            self.workspaceTask = nil
        }
    }

    func loadActivity(more: Bool = false) async {
        guard windowVisible, isSignedIn, section == .activity,
              let session = accountSession?.id, !activityRead.isLoading else { return }
        let cursor = more ? activityCursor : nil
        if more && cursor == nil { return }
        activityError = nil
        do {
            let page = try await activityRead.load { [api] in
                let suffix = cursor.map { "?cursor=\(APIClient.component($0))" } ?? ""
                return try await api.get("/v1/activity" + suffix)
            }
            guard accountSession?.id == session, windowVisible else { return }
            if more {
                let ids = Set(activity.map(\.id))
                activity.append(contentsOf: page.items.filter { !ids.contains($0.id) })
            } else {
                activity = page.items
            }
            activityCursor = page.nextCursor
        } catch is CancellationError {
            return
        } catch {
            if accountSession?.id == session { activityError = error.localizedDescription }
        }
    }

    func loadDetail() async {
        guard windowVisible, let id = selectedBuildID, !detailRead.isLoading else { return }
        #if DEBUG
        if let demoDataScenario {
            selectedDetail = DemoData.detail(id, scenario: demoDataScenario)
            detailError = selectedDetail == nil ? "This demo run has no details." : nil
            return
        }
        #endif
        guard let session = accountSession?.id else { return }
        detailError = nil
        do {
            let detail = try await detailRead.load { [api] in
                try await api.get("/v1/builds/\(APIClient.component(id))")
            }
            guard accountSession?.id == session, selectedBuildID == id, windowVisible else { return }
            selectedDetail = detail
        } catch is CancellationError {
            return
        } catch {
            guard accountSession?.id == session, selectedBuildID == id else { return }
            if let error = error as? APIError, [403, 404].contains(error.status) { selectedDetail = nil }
            detailError = error.localizedDescription
        }
    }

    func monitor(_ project: ProjectSummary) async throws -> ProjectMonitoring {
        #if DEBUG
        if let demoDataScenario { return DemoData.monitoring(project.id, scenario: demoDataScenario) }
        #endif
        guard windowVisible, isSignedIn else { throw CancellationError() }
        return try await monitoringRead.load { [api] in try await api.projectMonitoring(project.id) }
    }

    func dismissMonitoring() {
        monitoringRead.invalidate()
    }

    /// "Use webhooks": the server adds the webhook with the saved token, or says why it can't.
    func requestWebhooks(_ project: ProjectSummary) async throws -> WebhookRequest {
        #if DEBUG
        if let demoDataScenario { return DemoData.requestWebhooks(project.id, scenario: demoDataScenario) }
        #endif
        let result = try await api.requestWebhooks(project.id)
        requestWorkspaceUpdate(afterChange: true)
        return result
    }

    func setMonitoringMode(_ project: ProjectSummary, mode: MonitoringMode) async throws -> ProjectMonitoring {
        #if DEBUG
        if let demoDataScenario {
            let current = DemoData.monitoring(project.id, scenario: demoDataScenario)
            return ProjectMonitoring(mode: mode, hooks: current.hooks, pending: false)
        }
        #endif
        let status = try await api.setMonitoringMode(project.id, mode: mode)
        requestWorkspaceUpdate(afterChange: true)
        return status
    }

    /// The manual setup: a delivery URL and, when the server issues one, a signing key.
    func configureHook(_ project: ProjectSummary, kind: HookKind, secret: String? = nil) async throws -> HookConfiguration {
        #if DEBUG
        if demoDataScenario != nil { throw APIError(code: "demo_preview", message: RunCopy.previewNothingSent, status: 0) }
        #endif
        let hook = try await api.configureHook(project.id, kind: kind, secret: secret)
        requestWorkspaceUpdate(afterChange: true)
        return hook
    }

    func switchAllToWebhooks() async {
        guard !switchingAllToWebhooks else { return }
        switchingAllToWebhooks = true
        defer { switchingAllToWebhooks = false }
        #if DEBUG
        if let demoDataScenario {
            webhookSwitchResults = DemoData.switchResults(demoDataScenario)
            return
        }
        #endif
        do {
            webhookSwitchResults = try await api.switchAllToWebhooks()
            monitoringRead.invalidate()
            await refreshAfterChange()
        } catch { report(error) }
    }

    func dismissWebhookSwitchResults() {
        webhookSwitchResults = nil
    }

    func connect(_ provider: Provider, token: String, replacing: Connection?) async throws {
        let payload = ["token": token.trimmingCharacters(in: .whitespacesAndNewlines)]
        let connection: Connection
        if let replacing {
            connection = try await api.mutate("/v1/connections/\(APIClient.component(replacing.id))", method: "PUT", body: payload)
        } else {
            connection = try await api.mutate("/v1/connections", body: payload.merging(["provider": provider.rawValue]) { current, _ in current })
        }
        do { _ = try await api.refreshCatalog(connection.id) }
        catch { report(error) }
        requestWorkspaceUpdate(afterChange: true)
    }

    func disconnect(_ connection: Connection) async {
        do {
            let _: EmptyResponse = try await api.mutate("/v1/connections/\(APIClient.component(connection.id))", method: "DELETE")
            requestWorkspaceUpdate(afterChange: true)
        } catch { report(error) }
    }

    func refreshCatalog(_ connection: Connection) async {
        do {
            _ = try await api.refreshCatalog(connection.id)
            requestWorkspaceUpdate(afterChange: true)
        } catch { report(error) }
    }

    func watch(_ project: ProjectSummary, enabled: Bool) async throws {
        let _: ProjectSummary = try await api.mutate("/v1/projects/\(APIClient.component(project.id))/watch",
                                                      method: "PUT", body: ["isWatched": enabled])
        await refreshAfterChange()
    }

    func setFollowMode(_ project: ProjectSummary, followMode: ProjectFollowMode) async throws {
        _ = try await api.setFollowMode(project.id, followMode: followMode)
        await refreshAfterChange()
    }

    func reorderProjects(_ cards: [MergedRepoCardModel]) async {
        guard let previous = workspace else { return }
        let projectIDs = WorkspacePresentation.reorderedProjectIDs(from: cards)
        guard !projectIDs.isEmpty else { return }
        let updated = previous.replacing(projects: WorkspacePresentation.applyingOrder(projectIDs, to: previous.projects))
        applyWorkspace(updated)
        #if DEBUG
        if demoDataScenario != nil { return }
        #endif
        do {
            try await api.reorderProjects(projectIDs)
            await refreshAfterChange()
        } catch {
            applyWorkspace(previous)
            report(error)
        }
    }

    func moveProject(_ cardID: String, by offset: Int) async {
        let reordered = WorkspacePresentation.movingCard(cardID, by: offset, in: repoCards)
        guard reordered.map(\.id) != repoCards.map(\.id) else { return }
        await reorderProjects(reordered)
    }

    func moveProjectToTop(_ cardID: String) async {
        let reordered = WorkspacePresentation.movingCardToTop(cardID, in: repoCards)
        guard reordered.map(\.id) != repoCards.map(\.id) else { return }
        await reorderProjects(reordered)
    }

    func setAutoApprove(buildID: String, armed: Bool) async {
        guard isSignedIn else { return }
        do {
            if armed {
                _ = try await api.armAutoApprove(buildID)
                armedBuildIDs.insert(buildID)
            } else {
                try await api.disarmAutoApprove(buildID)
                armedBuildIDs.remove(buildID)
            }
            if let workspace { applyWorkspace(workspace, overrideArmed: armedBuildIDs) }
            requestWorkspaceUpdate(afterChange: true)
            if selectedBuildID == buildID {
                detailRead.invalidate()
                await loadDetail()
            }
        } catch { report(error) }
    }

    func prepareApprovalAction(for build: BuildSummary, title: String = "Approve") async -> MacAction? {
        guard isSignedIn else { return nil }
        do {
            let detail: BuildDetail
            #if DEBUG
            if let demoDataScenario {
                guard let demo = DemoData.detail(build.id, scenario: demoDataScenario) else { return nil }
                detail = demo
            } else {
                detail = try await api.get("/v1/builds/\(APIClient.component(build.id))")
            }
            #else
            detail = try await api.get("/v1/builds/\(APIClient.component(build.id))")
            #endif
            guard let gate = detail.jobs.first(where: { $0.status == "approval" && $0.approvalRequestId != nil }),
                  let approvalID = gate.approvalRequestId else {
                presentedError = "No pending approval gate was found for \(build.projectName) · \(build.branch)."
                return nil
            }
            let request = WorkflowActionRequest(buildID: build.id, action: .approve(approvalID))
            let target = [build.projectName, build.branch, gate.name].joined(separator: " · ")
            return MacAction(request, target: target, titleOverride: title, jobName: gate.name, build: build)
        } catch {
            report(error)
            return nil
        }
    }

    func refreshProject(_ project: ProjectSummary) async {
        do {
            try await api.refreshProject(project.id)
            requestWorkspaceUpdate(afterChange: true)
        } catch { report(error) }
    }

    func savePreferences(_ preferences: NotificationPreferences) async {
        do {
            let _: NotificationPreferences = try await api.mutate("/v1/preferences", method: "PUT",
                body: ["success": preferences.success, "failure": preferences.failure,
                       "approval": preferences.approval, "started": preferences.started])
            await refreshAfterChange()
        } catch { report(error) }
    }

    /// Saves the production branch patterns. It throws so the settings field can show why inline.
    func saveProductionBranches(_ patterns: [String]) async throws {
        guard let workspace else { return }
        var preferences = workspace.preferences
        #if DEBUG
        if demoDataScenario != nil {
            preferences.productionBranches = patterns
            applyWorkspace(workspace.replacing(preferences: preferences))
            return
        }
        #endif
        preferences = try await api.setProductionBranches(patterns)
        if let current = self.workspace { applyWorkspace(current.replacing(preferences: preferences)) }
        await refreshAfterChange()
    }

    private func refreshAfterChange() async {
        requestWorkspaceUpdate(afterChange: true)
        await workspaceTask?.value
    }

    func forgetAction() {
        guard !performingAction else { return }
        pendingAction = nil
        pendingActionID = nil
        clearActionMessage()
    }

    private func clearActionMessage() {
        actionMessageClearTask?.cancel()
        actionMessageClearTask = nil
        actionMessage = nil
    }

    private func showTransientActionMessage(_ message: String) {
        actionMessageClearTask?.cancel()
        actionMessage = message
        let delay = actionMessageAutoDismissDelay
        actionMessageClearTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.pendingAction == nil, self.actionMessage == message else { return }
            self.actionMessage = nil
            self.actionMessageClearTask = nil
        }
    }

    func watchLive(_ build: BuildSummary) {
        guard isSignedIn else { return }
        let run = LiveRun.tracking(summary: build, origin: .watched)
        LiveRun.upsert(run, into: &liveRuns)
        if canRead { ensureLivePolling(immediate: true) }
    }

    func toggleLiveRunExpanded(_ id: String) {
        guard let index = liveRuns.firstIndex(where: { $0.id == id }) else { return }
        liveRuns[index].isExpanded.toggle()
    }

    func dismissLiveRun(_ id: String) {
        liveRuns.removeAll { $0.id == id }
        if !liveRuns.contains(where: \.isActive) { cancelLivePolling() }
    }

    func submitAction(_ confirmedAction: MacAction? = nil) async {
        if let confirmedAction {
            guard pendingAction == nil, !performingAction else { return }
            pendingAction = confirmedAction
        }
        #if DEBUG
        if demoDataScenario != nil {
            pendingAction = nil
            showTransientActionMessage("This is a preview. Nothing was sent.")
            return
        }
        #endif
        guard let action = pendingAction, let session = accountSession?.id, !performingAction else { return }
        performingAction = true
        submittingBuildID = action.buildID
        clearActionMessage()
        defer {
            performingAction = false
            submittingBuildID = nil
        }
        do {
            let result: ActionResponse
            if let id = pendingActionID {
                result = try await api.get("/v1/actions/\(APIClient.component(id))")
            } else {
                result = try await api.mutate(action.path, body: action.body, idempotencyKey: action.id)
            }
            guard accountSession?.id == session else { return }
            pendingActionID = result.id
            if result.status == "failed" {
                pendingAction = nil
                pendingActionID = nil
            }
            try result.requireSuccess()
            guard result.status == "succeeded" else {
                actionMessage = "The request is still pending. Check again using the same request."
                return
            }
            pendingAction = nil
            pendingActionID = nil
            await refreshAfterChange()
            detailRead.invalidate()
            await loadDetail()
            guard accountSession?.id == session else { return }
            if let origin = action.liveOrigin {
                pinLiveRun(for: action, response: result, origin: origin)
            } else {
                showTransientActionMessage("\(action.title) accepted.")
            }
        } catch {
            guard accountSession?.id == session else { return }
            actionMessage = error.localizedDescription
        }
    }

    private func pinLiveRun(for action: MacAction, response: ActionResponse, origin: LiveRunOrigin) {
        let resolvedBuildID = response.buildId ?? (origin == .approval ? action.buildID : nil)
        if let resolvedBuildID, let summary = currentBuild(resolvedBuildID) {
            let matchingDetail = selectedDetail?.summary.id == resolvedBuildID ? selectedDetail : nil
            LiveRun.upsert(LiveRun.tracking(summary: summary, detail: matchingDetail, origin: origin), into: &liveRuns)
            if canRead { ensureLivePolling(immediate: true) }
            return
        }
        let projectID = action.projectID
            ?? action.buildID.flatMap { currentBuild($0)?.projectId }
            ?? ""
        let projectName = action.projectName
            ?? action.buildID.flatMap { currentBuild($0)?.projectName }
            ?? action.target
        let branch = action.branch
            ?? action.buildID.flatMap { currentBuild($0)?.branch }
            ?? ""
        let environment = action.environment
            ?? action.buildID.flatMap { currentBuild($0)?.environment }
        let run = LiveRun.starting(
            actionID: response.id,
            projectID: projectID,
            projectName: projectName,
            branch: branch,
            environment: environment,
            pipelineNumber: response.pipelineNumber,
            origin: origin
        )
        LiveRun.upsert(run, into: &liveRuns)
        if canRead { ensureLivePolling(immediate: false) }
    }

    private func ensureLivePolling(immediate: Bool) {
        guard canRead, liveRuns.contains(where: \.isActive) else {
            cancelLivePolling()
            return
        }
        if immediate {
            cancelLivePolling()
        } else if livePollTask != nil {
            return
        }
        let session = accountSession?.id
        livePollTask = Task { [weak self] in
            guard let self else { return }
            var pollNow = immediate
            while !Task.isCancelled, self.canRead, self.accountSession?.id == session,
                  self.liveRuns.contains(where: \.isActive) {
                if !pollNow {
                    let delay = self.livePollOverrideInterval
                        ?? LiveRun.nextPollInterval(in: self.liveRuns).map { .seconds($0) }
                        ?? .seconds(5)
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, self.canRead, self.accountSession?.id == session else { break }
                }
                pollNow = false
                await self.pollLiveRunsOnce(session: session)
            }
            if self.accountSession?.id == session {
                self.livePollTask = nil
            }
        }
    }

    private func cancelLivePolling() {
        livePollTask?.cancel()
        livePollTask = nil
    }

    private func pollLiveRunsOnce(session: UUID?) async {
        let snapshot = liveRuns.filter(\.isActive)
        guard !snapshot.isEmpty else { return }
        var workspaceNeedsRefresh = false
        for candidate in snapshot {
            guard !Task.isCancelled, canRead, accountSession?.id == session else { return }
            if candidate.needsActionResolution, let actionID = candidate.actionID {
                do {
                    let live = try await api.actionLive(actionID)
                    guard !Task.isCancelled, accountSession?.id == session,
                          let index = liveRuns.firstIndex(where: { $0.id == candidate.id }) else { continue }
                    if liveRuns[index].apply(live: live) {
                        workspaceNeedsRefresh = true
                    }
                    if let resolvedID = live.build?.summary.id {
                        deduplicateLiveRuns(keepingID: candidate.id, buildID: resolvedID)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if let index = liveRuns.firstIndex(where: { $0.id == candidate.id }) {
                        liveRuns[index].syncError = error.localizedDescription
                    }
                }
            } else if let buildID = candidate.buildID {
                do {
                    let detail = try await api.buildDetail(buildID, sync: true)
                    guard !Task.isCancelled, accountSession?.id == session,
                          let index = liveRuns.firstIndex(where: { $0.id == candidate.id }) else { continue }
                    if liveRuns[index].apply(detail: detail) {
                        workspaceNeedsRefresh = true
                    }
                    if selectedBuildID == buildID, windowVisible {
                        selectedDetail = detail
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if let index = liveRuns.firstIndex(where: { $0.id == candidate.id }) {
                        liveRuns[index].syncError = error.localizedDescription
                    }
                }
            }
        }
        if workspaceNeedsRefresh, canRead, accountSession?.id == session {
            requestWorkspaceUpdate(afterChange: true)
        }
    }

    private func deduplicateLiveRuns(keepingID keepID: String, buildID: String) {
        liveRuns.removeAll { $0.id != keepID && $0.buildID == buildID }
    }

    private func reconcileLiveRuns(with builds: [BuildSummary]) {
        guard !liveRuns.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: builds.map { ($0.id, $0) })
        for index in liveRuns.indices {
            if let buildID = liveRuns[index].buildID, let summary = byID[buildID] {
                liveRuns[index].reconcile(summary: summary)
            }
        }
        if !liveRuns.contains(where: \.isActive) { cancelLivePolling() }
    }

    func report(_ error: Error) {
        if !(error is CancellationError) { presentedError = error.localizedDescription }
    }

    private func loadAccount() async {
        accountSession = await api.currentSession()
        isSignedIn = accountSession != nil
        if let id = accountSession?.accountID {
            cache = CacheStore(accountID: id)
            if let saved = cache?.read(CachedWorkspaceSnapshot.self, key: CachedWorkspaceSnapshot.key) {
                etag = saved.etag
                applyWorkspace(saved.workspace)
            }
        }
        if isSignedIn { accountDidLoad?() }
    }

    private func clearAccount() {
        accountSession = nil
        isSignedIn = false
        workspace = nil
        presentation = WorkspacePresentation(repoCards: [], deployHolds: [], attentionRuns: [], recentRuns: [])
        cards = []
        repoCards = []
        deployHolds = []
        armedBuildIDs = []
        viewerLogins = []
        attention = []
        recent = []
        presentationDidChange?(presentation)
        etag = nil
        activity = []
        activityCursor = nil
        activityError = nil
        workspaceError = nil
        cache?.clear()
        cache = nil
        cancelWorkspaceRead()
        activityRead.invalidate()
        monitoringRead.invalidate()
        webhookSwitchResults = nil
        closeBuild()
        liveRuns = []
        cancelLivePolling()
        pendingAction = nil
        pendingActionID = nil
        submittingBuildID = nil
        clearActionMessage()
        syncDeviceChecks()
    }

    /// Device checks run while the window or the popover is open, for a signed-in account whose server
    /// leaves scheduled checks to the app. A changed result reloads the workspace.
    private func syncDeviceChecks() {
        var active = canRead && workspace?.allowsDeviceChecks == true
        #if DEBUG
        if demoDataScenario != nil { active = false }
        #endif
        deviceChecks.update(account: accountSession?.id, active: active) { [weak self] in
            guard let self else { return false }
            return try await self.api.checkMonitoring(workspaceETag: self.etag)
        } changed: { [weak self] in
            await self?.refreshAfterChange()
        }
    }

    private func cancelWorkspaceRead() {
        workspaceRequestID = UUID()
        workspaceTask?.cancel()
        workspaceTask = nil
        workspaceDirty = false
        backgroundSyncActive = false
        pendingDetailRefreshID = nil
        workspaceRead.invalidate()
    }

    private func loadWorkspace() async {
        guard canReadWorkspace, let session = accountSession?.id else { return }
        let revision = etag
        do {
            let result = try await workspaceRead.load { [api] in
                try await api.workspace(ifNoneMatch: revision)
            }
            guard canReadWorkspace, accountSession?.id == session else { return }
            workspaceError = nil
            let previous = selectedBuildID.flatMap { id in currentBuild(id)?.updatedAt }
            switch result {
            case .unchanged: break
            case .updated(let update, let etag):
                self.etag = etag
                applyWorkspace(update)
                cache?.save(CachedWorkspaceSnapshot(workspace: update, etag: etag), key: CachedWorkspaceSnapshot.key)
            }
            if let selectedBuildID, windowVisible,
               pendingDetailRefreshID == selectedBuildID || currentBuild(selectedBuildID)?.updatedAt != previous {
                detailRead.invalidate()
                Task { await loadDetail() }
            }
            pendingDetailRefreshID = nil
        } catch is CancellationError {
            return
        } catch {
            if accountSession?.id == session, canRead { workspaceError = error.localizedDescription }
        }
    }

    private func currentBuild(_ id: String) -> BuildSummary? {
        workspace?.repositories.items.lazy.flatMap(\.builds).first { $0.id == id }
    }

    private func applyWorkspace(_ workspace: WorkspaceResponse, overrideArmed: Set<String>? = nil) {
        self.workspace = workspace
        let builds = workspace.repositories.items.flatMap(\.builds)
        let armed = overrideArmed ?? workspace.armedBuildIDSet
        armedBuildIDs = armed
        viewerLogins = workspace.viewerLogins
        cards = ProjectCardModel.watchedProjects(workspace.projects, builds: builds)
        let next = WorkspacePresentation.build(projects: workspace.projects, builds: builds, armedBuildIDs: armed,
                                               productionBranches: workspace.productionBranches)
        presentation = next
        repoCards = next.repoCards
        deployHolds = next.deployHolds
        attention = Array(next.attentionRuns.prefix(6))
        recent = Array(next.recentRuns.prefix(6))
        reconcileLiveRuns(with: builds)
        syncDeviceChecks()
        presentationDidChange?(next)
    }
}

#if DEBUG
extension MacStore {
    /// `--demo` shows fixtures instead of an account, like the iPhone app. `--demo-data worst` picks a scenario.
    static var demoScenario: DemoDataScenario? {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--demo") else { return nil }
        if let index = arguments.firstIndex(of: "--demo-data"), arguments.indices.contains(index + 1),
           let scenario = DemoDataScenario(argument: arguments[index + 1]) {
            return scenario
        }
        return .demo
    }

    /// The value after a launch argument such as `--workspace-build team:ledger`, for demo
    /// screenshots of a given workspace screen.
    static func launchValue(after argument: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    func installDemoFixtures(_ scenario: DemoDataScenario) {
        let dataset = DemoData.dataset(scenario)
        let workspace = WorkspaceResponse(
            connections: dataset.connections,
            projects: dataset.projects,
            preferences: NotificationPreferences(productionBranches: self.workspace?.preferences.productionBranches
                ?? ProductionBranches.defaults),
            watchLimit: 25,
            repositories: RepositoriesResponse(items: dataset.repositories, updatedAt: .now)
        )
        demoDataScenario = scenario
        didRestore = true
        isSignedIn = true
        isStarting = false
        actionMessage = nil
        applyWorkspace(workspace)
        activity = dataset.activity
    }
}
#endif
