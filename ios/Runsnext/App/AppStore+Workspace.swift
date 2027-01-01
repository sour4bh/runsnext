import RunsnextClient
import SwiftUI

extension AppStore {
    func loadSettings() async {
        guard !configuration.isDemo, isSignedIn, isSceneActive else { return }
        let epoch = accountEpoch
        let revision = workspaceETag
        do {
            let update = try await workspaceReload.load { [api] in
                try await api.workspace(ifNoneMatch: revision)
            }
            guard isCurrentAccount(epoch), isSceneActive else { return }
            if case let .updated(workspace, etag) = update, etag == nil || etag != workspaceETag {
                let previousBuilds = repositories
                applyWorkspace(workspace)
                workspaceETag = etag
                cache?.save(CachedWorkspaceSnapshot(workspace: workspace, etag: etag), key: CachedWorkspaceSnapshot.key)
                publishSnapshot()
                if previousBuilds != repositories {
                    await liveActivities.update(builds: repositories.flatMap(\.builds))
                }
            }
            guard isCurrentAccount(epoch), isSceneActive else { return }
            isOffline = false
            settingsError = nil
            didLoadSettings = true
            resolveSetup()
            syncDeviceChecks()
        } catch {
            if isCurrentAccount(epoch), isSceneActive, !(error is CancellationError) {
                isOffline = true
                settingsError = error.localizedDescription
                if (error as? APIError)?.requiresSignIn == true { report(error) }
            }
        }
    }

    func applyWorkspace(_ workspace: WorkspaceResponse) {
        if connections != workspace.connections { connections = workspace.connections }
        if projects != workspace.projects { projects = workspace.projects }
        if armedBuildIDs != workspace.armedBuildIDSet { armedBuildIDs = workspace.armedBuildIDSet }
        if devicePolling != workspace.devicePolling { devicePolling = workspace.devicePolling }
        if preferences != workspace.preferences { preferences = workspace.preferences }
        if watchLimit != workspace.watchLimit { watchLimit = workspace.watchLimit }
        if repositories != workspace.repositories.items { repositories = workspace.repositories.items }
        if updatedAt != workspace.repositories.updatedAt { updatedAt = workspace.repositories.updatedAt }
        reconcileLiveRuns(with: workspace.repositories.items.flatMap(\.builds))
    }

    func refreshCatalog(_ connection: Connection) async {
        do {
            try requireLiveAccount()
            _ = try await api.refreshCatalog(connection.id)
        } catch { report(error) }
        await reloadSettings()
    }

    func refreshCatalogs() async {
        let epoch = accountEpoch
        do {
            try requireLiveAccount()
            for connection in connections where !connection.needsReconnect {
                guard isCurrentAccount(epoch) else { return }
                _ = try await api.refreshCatalog(connection.id)
            }
        } catch { if isCurrentAccount(epoch) { report(error) } }
        if isCurrentAccount(epoch) { await reloadSettings() }
    }

    func refreshProject(_ projectID: String) async {
        do {
            try requireLiveAccount()
            try await api.refreshProject(projectID)
            await reloadDashboard()
        } catch { report(error) }
    }

    func connect(provider: Provider, token: String) async throws {
        try requireLiveAccount()
        let connection: Connection = try await api.mutate("/v1/connections", body: ["provider": provider.rawValue, "token": token.trimmingCharacters(in: .whitespacesAndNewlines)])
        await refreshCatalog(connection)
    }

    func replaceCredential(for connection: Connection, token: String) async throws {
        try requireLiveAccount()
        let _: Connection = try await api.mutate("/v1/connections/\(APIClient.component(connection.id))", method: "PUT",
                                                 body: ["token": token.trimmingCharacters(in: .whitespacesAndNewlines)])
        await refreshCatalog(connection)
    }

    func connectVercel() async throws {
        try requireLiveAccount()
        let response: OAuthResponse = try await api.mutate("/v1/connections/vercel/oauth")
        try await oauth.connect(url: response.url)
        let existing = Set(connections.map(\.id))
        await reloadSettings()
        for connection in connections where connection.provider == .vercel && !existing.contains(connection.id) {
            await refreshCatalog(connection)
        }
    }

    func disconnect(_ connection: Connection) async {
        do {
            try requireLiveAccount()
            let _: EmptyResponse = try await api.mutate("/v1/connections/\(APIClient.component(connection.id))", method: "DELETE")
            cache?.clear()
            workspaceETag = nil
            let removedProjects = Set(projects.filter { $0.connectionId == connection.id }.map(\.id))
            projects.removeAll { removedProjects.contains($0.id) }
            connections.removeAll { $0.id == connection.id }
            repositories = repositories.compactMap { repository in
                let builds = repository.builds.filter { !removedProjects.contains($0.projectId) }
                guard !builds.isEmpty else { return nil }
                return RepositorySummary(id: repository.id, name: repository.name, repository: repository.repository, builds: builds)
            }
            activity.removeAll()
            activityReload.invalidate()
            activityPageReload.invalidate()
            nextActivityCursor = nil
            publishSnapshot()
            await reloadDashboard()
        } catch { report(error) }
    }

    func setWatched(_ project: ProjectSummary, watched: Bool) async {
        let epoch = accountEpoch
        do {
            try requireLiveAccount()
            let _: EmptyResponse = try await api.mutate("/v1/projects/\(APIClient.component(project.id))/watch", method: "PUT", body: ["isWatched": watched])
            guard isCurrentAccount(epoch) else { return }
            workspaceReload.invalidate()
            if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index].isWatched = watched }
            await reloadDashboard()
        } catch { if isCurrentAccount(epoch) { report(error) } }
    }

    func setFollowMode(_ project: ProjectSummary, followMode: ProjectFollowMode) async {
        let epoch = accountEpoch
        do {
            try requireLiveAccount()
            _ = try await api.setFollowMode(project.id, followMode: followMode)
            guard isCurrentAccount(epoch) else { return }
            workspaceReload.invalidate()
            if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index].followMode = followMode }
            await reloadDashboard()
        } catch { if isCurrentAccount(epoch) { report(error) } }
    }

    func reorderProjects(_ cards: [MergedRepoCardModel]) async {
        let projectIDs = WorkspacePresentation.reorderedProjectIDs(from: cards)
        guard !projectIDs.isEmpty else { return }
        let previous = projects
        projects = WorkspacePresentation.applyingOrder(projectIDs, to: projects)
        if configuration.isDemo { return }
        let epoch = accountEpoch
        do {
            try requireLiveAccount()
            try await api.reorderProjects(projectIDs)
            guard isCurrentAccount(epoch) else { return }
            await reloadDashboard()
        } catch {
            if isCurrentAccount(epoch) {
                projects = previous
                report(error)
            }
        }
    }

    func moveProject(_ cardID: String, by offset: Int, in cards: [MergedRepoCardModel]) async {
        let reordered = WorkspacePresentation.movingCard(cardID, by: offset, in: cards)
        guard reordered.map(\.id) != cards.map(\.id) else { return }
        await reorderProjects(reordered)
    }

    func moveProjectToTop(_ cardID: String, in cards: [MergedRepoCardModel]) async {
        let reordered = WorkspacePresentation.movingCardToTop(cardID, in: cards)
        guard reordered.map(\.id) != cards.map(\.id) else { return }
        await reorderProjects(reordered)
    }

    func savePreferences(_ value: NotificationPreferences) async {
        let epoch = accountEpoch
        do {
            try requireLiveAccount()
            let _: EmptyResponse = try await api.mutate("/v1/preferences", method: "PUT", body: ["success": value.success, "failure": value.failure, "approval": value.approval, "started": value.started])
            guard isCurrentAccount(epoch) else { return }
            preferences = value
            await reloadSettings()
        } catch { if isCurrentAccount(epoch) { report(error) } }
    }

    var supportsProductionBranches: Bool { preferences.productionBranches != nil }

    /// Saves the production branch patterns. It throws so the settings field can show why inline.
    func saveProductionBranches(_ patterns: [String]) async throws {
        if configuration.isDemo {
            preferences.productionBranches = patterns
            return
        }
        let epoch = accountEpoch
        try requireLiveAccount()
        let saved = try await api.setProductionBranches(patterns)
        guard isCurrentAccount(epoch) else { return }
        preferences = saved
        await reloadSettings()
    }

    func reloadSettings() async {
        workspaceReload.invalidate()
        await loadSettings()
    }
}


struct CachedWorkspace: Codable {
    let projects: [ProjectSummary]
    let connections: [Connection]
    let watchLimit: Int
}
