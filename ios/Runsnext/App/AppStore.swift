import RunsnextClient
import AuthenticationServices
import Observation
import SwiftUI
import WidgetKit
import UserNotifications

@MainActor
@Observable
final class AppStore {
    let configuration: AppConfiguration
    let api: APIClient
    let liveActivities: LiveActivityManager
    let updates: AppUpdates
    var isSignedIn = false
    var isStarting = true
    var repositories: [RepositorySummary] = []
    var activity: [ActivityEvent] = []
    var connections: [Connection] = []
    #if DEBUG
    var demoDataScenario: DemoDataScenario = .demo
    #endif
    var projects: [ProjectSummary] = []
    var armedBuildIDs: Set<String> = []
    /// Whether the server leaves scheduled checks to the open app. See `DeviceChecks`.
    var devicePolling: Bool?
    var liveRuns: [LiveRun] = []
    var preferences = NotificationPreferences()
    var watchLimit = WatchlistPolicy.defaultLimit
    var updatedAt: Date?
    var isOffline = false
    var errorMessage: String?
    var notice: String?
    var selectedTab = 0
    var dashboardPath: [AppRoute] = []
    var activityPath: [AppRoute] = []
    var settingsPath: [AppRoute] = []
    var isSettingUp = false
    var didLoadSettings = false
    var settingsError: String?
    var notificationPermission: NotificationPermission = .unknown
    var notificationRegistration: NotificationRegistrationState = .idle
    var pendingBuildID: String?
    var nextActivityCursor: String?
    var isRefreshing: Bool { workspaceReload.isLoading }
    var isLoadingSettings: Bool { workspaceReload.isLoading }

    let workspaceReload = AsyncReload<WorkspaceRead>()
    let activityReload = AsyncReload<ActivityResponse>()
    let activityPageReload = AsyncReload<ActivityResponse>()
    var workspaceETag: String?
    var isSceneActive = false
    var registeredDeviceToken: String?
    let deviceRegistration = AsyncReload<EmptyResponse>()
    let deviceChecks = DeviceCheckScheduler()
    var installation = InstallationState()
    var didResolveSetup = false
    var setupAccountID: String?
    let setupProgress = SetupProgressStore()
    var cache: CacheStore?
    let oauth = OAuthSession()
    var didStart = false
    var accountEpoch = UUID()
    var activeSessionID: UUID?
    var activation: Task<Void, Never>?
    var livePollTask: Task<Void, Never>?

    init(configuration: AppConfiguration = .current, api: APIClient? = nil) {
        self.configuration = configuration
        let client = api ?? APIClient(baseURL: configuration.baseURL)
        self.api = client
        updates = AppUpdates(api: client, platform: .iOS)
        liveActivities = LiveActivityManager(api: client, environment: configuration.pushEnvironment)
    }

    func attach(to events: AppPlatformEvents) {
        installation = events.installation
        events.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .pushTokenChanged:
                self.deviceRegistration.invalidate()
                self.registeredDeviceToken = nil
                Task { await self.registerDeviceIfAvailable() }
            case .pushRegistrationFailed(let error):
                self.notificationRegistration = .failed(error.localizedDescription)
            case .buildOpened(let id):
                self.installation.pendingBuildID = nil
                self.route(buildID: id)
            case .buildsChanged:
                Task {
                    await self.refresh()
                    if self.selectedTab == 1 { await self.loadActivity() }
                }
            }
        }
    }

    func start() async {
        guard !didStart else { return }
        didStart = true
        await api.setSessionInvalidationHandler { [weak self] rejectedSessionID in
            guard let self, self.activeSessionID == rejectedSessionID else { return }
            self.clearLocalAccount()
        }
        pendingBuildID = installation.consumePendingBuild() ?? pendingBuildID
        defer { isStarting = false }
        #if DEBUG
        if configuration.isDemo {
            installDemoFixtures()
            if ProcessInfo.processInfo.arguments.contains("--demo-update") { updates.showDemoUpdate("1.0.2", from: .appStore) }
            return
        }
        #endif
        do {
            isSignedIn = try await api.restore()
            if isSignedIn {
                await prepareAccountCache()
                restoreCachedWorkspace()
                if didResolveSetup {
                    isStarting = false
                    openPendingBuild()
                }
                await activateAccount()
            } else {
                SharedSnapshots.clear()
            }
        } catch { report(error) }
    }

    func setSceneActive(_ active: Bool) async {
        isSceneActive = active
        if !active {
            workspaceReload.invalidate()
            activityReload.invalidate()
            activityPageReload.invalidate()
            activation?.cancel()
            activation = nil
            cancelLivePolling()
            syncDeviceChecks()
            return
        }
        if !configuration.isDemo { Task { await updates.check() } }
        guard didStart, !isStarting, isSignedIn, !configuration.isDemo else { return }
        await activateAccount()
        if isSignedIn, liveRuns.contains(where: \.isActive) {
            ensureLivePolling(immediate: true)
        }
    }

    func signIn(_ result: Result<ASAuthorization, Error>, nonce: AppleSignInNonce?) async {
        do {
            let authorization = try result.get()
            guard let nonce,
                  let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let identityData = credential.identityToken,
                  let identity = String(data: identityData, encoding: .utf8),
                  let codeData = credential.authorizationCode,
                  let code = String(data: codeData, encoding: .utf8) else {
                throw APIError(code: "apple_sign_in", message: "Apple did not return a valid sign-in response. Please try again.", status: 0)
            }
            try await api.signIn(identityToken: identity, nonce: nonce.raw, authorizationCode: code)
            clearLocalAccount()
            isStarting = true
            defer { isStarting = false }
            isSignedIn = true
            await prepareAccountCache()
            await activateAccount()
        } catch let error as ASAuthorizationError where error.code == .canceled {
            return
        } catch { report(error) }
    }

    func activateAccount() async {
        guard isSceneActive else { return }
        if let activation { await activation.value; return }
        let epoch = accountEpoch
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refresh()
            guard self.isCurrentAccount(epoch) else { return }
            guard !Task.isCancelled, self.isSceneActive else { return }
            if self.selectedTab == 1 { await self.loadActivity() }
            guard self.isCurrentAccount(epoch), !Task.isCancelled, self.isSceneActive else { return }
            await self.refreshNotificationStatus()
            await self.registerDeviceIfAvailable()
            guard self.isCurrentAccount(epoch), !Task.isCancelled, self.isSceneActive else { return }
            self.liveActivities.resume()
            self.openPendingBuild()
        }
        activation = task
        await task.value
        if epoch == accountEpoch, !task.isCancelled { activation = nil }
    }

    func completeSetup() {
        isSettingUp = false
        if !configuration.isDemo { setupProgress.complete(accountID: setupAccountID) }
    }

    func signOut() async {
        do {
            if !configuration.isDemo {
                let _: EmptyResponse = try await api.mutate("/v1/devices/\(installation.deviceID)", method: "DELETE")
                await liveActivities.stopAll()
                try await api.logout()
            }
            clearLocalAccount()
        } catch { report(error) }
    }

    func deleteAccount() async {
        do {
            try requireLiveAccount()
            let _: EmptyResponse = try await api.mutate("/v1/account", method: "DELETE")
            await liveActivities.stopAll()
            try await api.clearSession()
            clearLocalAccount()
        } catch { report(error) }
    }

    func route(buildID: String) {
        pendingBuildID = buildID
        openPendingBuild()
    }

    func report(_ error: Error) {
        if error is CancellationError { return }
        errorMessage = error.localizedDescription
        if (error as? APIError)?.requiresSignIn == true { clearLocalAccount() }
    }

    func clearLocalAccount() {
        accountEpoch = UUID()
        activeSessionID = nil
        activation?.cancel()
        activation = nil
        cancelLivePolling()
        liveRuns = []
        workspaceReload.invalidate()
        activityReload.invalidate()
        activityPageReload.invalidate()
        deviceRegistration.invalidate()
        registeredDeviceToken = nil
        workspaceETag = nil
        liveActivities.terminateAccountResources()
        isSignedIn = false
        repositories = []
        activity = []
        projects = []
        armedBuildIDs = []
        devicePolling = nil
        connections = []
        preferences = .init()
        watchLimit = WatchlistPolicy.defaultLimit
        dashboardPath = []
        activityPath = []
        settingsPath = []
        isSettingUp = false
        didResolveSetup = false
        setupAccountID = nil
        didLoadSettings = false
        settingsError = nil
        notificationRegistration = .idle
        updatedAt = nil
        nextActivityCursor = nil
        isOffline = false
        syncDeviceChecks()
        cache?.clear()
        cache = nil
        WidgetCredentialStore.clear()
        SharedSnapshots.clear()
        WidgetCenter.shared.reloadAllTimelines()
    }

    func requireLiveAccount() throws {
        if configuration.isDemo {
            throw APIError(code: "demo", message: "This is a preview. Sign in to a configured server to connect accounts or change builds.", status: 0)
        }
        guard isSignedIn else {
            throw APIError(code: "unauthenticated", message: "Sign in again to continue.", status: 401)
        }
    }

    func openPendingBuild() {
        guard isSignedIn, let id = pendingBuildID else { return }
        selectedTab = 0
        dashboardPath = [.build(id)]
        pendingBuildID = nil
    }

    func prepareAccountCache() async {
        let epoch = accountEpoch
        let session = await api.currentSession()
        guard isCurrentAccount(epoch) else { return }
        activeSessionID = session?.id
        setupAccountID = session?.accountID
        CacheStore.migrateLegacyCache()
        cache = session?.accountID.map { CacheStore(accountID: $0) }
    }

    func restoreCachedWorkspace() {
        if let saved = cache?.read(CachedWorkspaceSnapshot.self, key: CachedWorkspaceSnapshot.key) {
            applyWorkspace(saved.workspace)
            workspaceETag = saved.etag
            isOffline = true
            activity = cache?.read([ActivityEvent].self, key: "activity") ?? []
            publishSnapshot()
            resolveSetup()
            return
        }
        if let saved = cache?.read(CachedDashboard.self, key: "dashboard") {
            repositories = saved.repositories.items
            updatedAt = saved.repositories.updatedAt
            activity = saved.activity
            isOffline = true
        }
        if let workspace = cache?.read(CachedWorkspace.self, key: "workspace") {
            projects = workspace.projects
            connections = workspace.connections
            watchLimit = workspace.watchLimit
            resolveSetup()
        }
    }

    func resolveSetup() {
        guard !didResolveSetup else { return }
        isSettingUp = setupProgress.resolve(accountID: setupAccountID, hasConnections: !connections.isEmpty,
                                             hasWatchedProjects: projects.contains(where: \.isWatched)) == .inProgress
        didResolveSetup = true
    }

    func isCurrentAccount(_ epoch: UUID) -> Bool { isSignedIn && epoch == accountEpoch }

}
