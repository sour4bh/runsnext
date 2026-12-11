import RunsnextClient
import SwiftUI
import WidgetKit

extension AppStore {
    func refresh() async { await loadSettings() }

    func loadActivity() async {
        guard isSignedIn, isSceneActive, !configuration.isDemo else { return }
        let epoch = accountEpoch
        do {
            let response = try await activityReload.load { [api] in
                try await api.get("/v1/activity")
            }
            guard isCurrentAccount(epoch), isSceneActive else { return }
            if activity != response.items {
                activity = response.items
                cache?.save(response.items, key: "activity")
            }
            nextActivityCursor = response.nextCursor
        } catch { if isCurrentAccount(epoch) { report(error) } }
    }

    func loadMoreActivity() async {
        guard isSignedIn, isSceneActive, let cursor = nextActivityCursor else { return }
        let epoch = accountEpoch
        do {
            let response = try await activityPageReload.load { [api] in
                try await api.get("/v1/activity?cursor=\(APIClient.component(cursor))")
            }
            guard isCurrentAccount(epoch), isSceneActive, nextActivityCursor == cursor else { return }
            let known = Set(activity.map(\.id))
            activity += response.items.filter { !known.contains($0.id) }
            nextActivityCursor = response.nextCursor
        } catch { if isCurrentAccount(epoch) { report(error) } }
    }

    /// The signed-in person's logins, so dashboard rows can leave out their own name.
    var viewerLogins: Set<String> { connections.viewerLogins }

    func buildSummary(_ id: String) -> BuildSummary? {
        repositories.lazy.flatMap(\.builds).first { $0.id == id }
    }

    func detail(_ id: String, sync: Bool = false) async throws -> (BuildDetail, Bool) {
        #if DEBUG
        if configuration.isDemo {
            guard let detail = DemoData.detail(id, scenario: demoDataScenario) else {
                throw APIError(code: "demo_build_unavailable", message: "This run isn’t in the selected demo dataset.", status: 404)
            }
            return (detail, false)
        }
        #endif
        let epoch = accountEpoch
        let key = CacheStore.detailKey(id)
        do {
            let detail = try await api.buildDetail(id, sync: sync)
            guard isCurrentAccount(epoch) else { throw CancellationError() }
            cache?.save(detail, key: key)
            return (detail, false)
        } catch {
            guard isCurrentAccount(epoch) else { throw CancellationError() }
            if (error as? APIError)?.requiresSignIn == true { report(error); throw error }
            // Permission loss and removed projects must not resurrect cached protected details.
            if let apiError = error as? APIError, apiError.status == 403 || apiError.status == 404 { throw error }
            if let cached = cache?.read(BuildDetail.self, key: key) { return (cached, true) }
            throw error
        }
    }

    func perform(_ request: WorkflowActionRequest) async throws -> ActionResponse {
        try requireLiveAccount()
        let priorSummary = buildSummary(request.buildID)
        let response: ActionResponse = try await api.mutate("/v1/builds/\(APIClient.component(request.buildID))/actions", body: request.body, idempotencyKey: request.id)
        try response.requireSuccess()
        await reloadDashboard()
        switch request.action {
        case .approve:
            let resolvedID = response.buildId ?? request.buildID
            if let summary = buildSummary(resolvedID) ?? priorSummary {
                LiveRun.upsert(LiveRun.tracking(summary: summary, origin: .approval), into: &liveRuns)
                autoStartLiveActivity(for: summary)
                ensureLivePolling(immediate: true)
            }
        case .retry:
            let run = LiveRun.starting(
                actionID: response.id,
                projectID: priorSummary?.projectId ?? "",
                projectName: priorSummary?.projectName ?? "Workflow",
                branch: priorSummary?.branch ?? "",
                environment: priorSummary?.environment,
                pipelineNumber: response.pipelineNumber,
                origin: .retry
            )
            LiveRun.upsert(run, into: &liveRuns)
            ensureLivePolling(immediate: false)
        case .cancel:
            notice = "Workflow canceled."
        }
        return response
    }

    func deploy(_ request: PipelineRequest) async throws -> ActionResponse {
        try requireLiveAccount()
        let response: ActionResponse = try await api.mutate("/v1/projects/\(APIClient.component(request.projectID))/deploy", body: request.body, idempotencyKey: request.id)
        try response.requireSuccess()
        let project = projects.first { $0.id == request.projectID }
        let run = LiveRun.starting(
            actionID: response.id,
            projectID: request.projectID,
            projectName: project?.name ?? "Project",
            branch: request.branch,
            environment: request.environment.isEmpty ? nil : request.environment,
            pipelineNumber: response.pipelineNumber,
            origin: .deploy
        )
        LiveRun.upsert(run, into: &liveRuns)
        ensureLivePolling(immediate: false)
        await reloadDashboard()
        return response
    }

    func watchLive(_ build: BuildSummary) {
        guard isSignedIn else { return }
        LiveRun.upsert(LiveRun.tracking(summary: build, origin: .watched), into: &liveRuns)
        autoStartLiveActivity(for: build)
        if isSceneActive { ensureLivePolling(immediate: true) }
    }

    func toggleLiveRunExpanded(_ id: String) {
        guard let index = liveRuns.firstIndex(where: { $0.id == id }) else { return }
        liveRuns[index].isExpanded.toggle()
    }

    func dismissLiveRun(_ id: String) {
        liveRuns.removeAll { $0.id == id }
        if !liveRuns.contains(where: \.isActive) { cancelLivePolling() }
    }

    func autoStartLiveActivity(for build: BuildSummary) {
        guard !configuration.isDemo, build.isActive else { return }
        try? liveActivities.start(build)
    }

    func ensureLivePolling(immediate: Bool) {
        guard !configuration.isDemo, isSignedIn, isSceneActive, liveRuns.contains(where: \.isActive) else {
            cancelLivePolling()
            return
        }
        if immediate {
            cancelLivePolling()
        } else if livePollTask != nil {
            return
        }
        let epoch = accountEpoch
        livePollTask = Task { [weak self] in
            guard let self else { return }
            var pollNow = immediate
            while !Task.isCancelled, self.isCurrentAccount(epoch), self.isSceneActive,
                  self.liveRuns.contains(where: \.isActive) {
                if !pollNow {
                    let delay = LiveRun.nextPollInterval(in: self.liveRuns).map { Duration.seconds($0) } ?? .seconds(5)
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, self.isCurrentAccount(epoch), self.isSceneActive else { break }
                }
                pollNow = false
                await self.pollLiveRunsOnce(epoch: epoch)
            }
            if self.accountEpoch == epoch {
                self.livePollTask = nil
            }
        }
    }

    func cancelLivePolling() {
        livePollTask?.cancel()
        livePollTask = nil
    }

    private func pollLiveRunsOnce(epoch: UUID) async {
        let snapshot = liveRuns.filter(\.isActive)
        guard !snapshot.isEmpty else { return }
        var changedBuilds: [BuildSummary] = []
        var workspaceNeedsRefresh = false
        for candidate in snapshot {
            guard !Task.isCancelled, isCurrentAccount(epoch), isSceneActive else { return }
            if candidate.needsActionResolution, let actionID = candidate.actionID {
                do {
                    let live = try await api.actionLive(actionID)
                    guard !Task.isCancelled, isCurrentAccount(epoch),
                          let index = liveRuns.firstIndex(where: { $0.id == candidate.id }) else { continue }
                    let wasUnresolved = liveRuns[index].buildID == nil
                    if liveRuns[index].apply(live: live) {
                        workspaceNeedsRefresh = true
                    }
                    if let resolved = live.build {
                        liveRuns.removeAll { $0.id != candidate.id && $0.buildID == resolved.summary.id }
                        changedBuilds.append(resolved.summary)
                        if wasUnresolved {
                            autoStartLiveActivity(for: resolved.summary)
                        }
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
                    guard !Task.isCancelled, isCurrentAccount(epoch),
                          let index = liveRuns.firstIndex(where: { $0.id == candidate.id }) else { continue }
                    if liveRuns[index].apply(detail: detail) {
                        workspaceNeedsRefresh = true
                        changedBuilds.append(detail.summary)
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
        if !changedBuilds.isEmpty {
            await liveActivities.update(builds: changedBuilds)
        }
        if workspaceNeedsRefresh, isCurrentAccount(epoch), isSceneActive {
            await reloadDashboard()
        }
    }

    func reconcileLiveRuns(with builds: [BuildSummary]) {
        guard !liveRuns.isEmpty else { return }
        let byID = Dictionary(uniqueKeysWithValues: builds.map { ($0.id, $0) })
        for index in liveRuns.indices {
            if let buildID = liveRuns[index].buildID, let summary = byID[buildID] {
                liveRuns[index].reconcile(summary: summary)
            }
        }
        if !liveRuns.contains(where: \.isActive) { cancelLivePolling() }
    }

    func setAutoApprove(buildID: String, armed: Bool) async throws {
        try requireLiveAccount()
        if armed {
            _ = try await api.armAutoApprove(buildID)
            armedBuildIDs.insert(buildID)
            notice = "Auto-approve armed for this workflow."
        } else {
            try await api.disarmAutoApprove(buildID)
            armedBuildIDs.remove(buildID)
            notice = "Auto-approve canceled."
        }
        await reloadDashboard()
    }

    func publishSnapshot() {
        guard !configuration.isDemo, let updatedAt else { return }
        let snapshot = WidgetSnapshot(repositories: .init(items: repositories, updatedAt: updatedAt),
                                      credentialFingerprint: nil)
        if SharedSnapshots.save(snapshot) { WidgetCenter.shared.reloadAllTimelines() }
    }

    func reloadDashboard() async {
        workspaceReload.invalidate()
        await refresh()
        if selectedTab == 1 { await loadActivity() }
    }
}
