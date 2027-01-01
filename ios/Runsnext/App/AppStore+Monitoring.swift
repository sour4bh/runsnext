import RunsnextClient

/// Project monitoring reads and changes. The demo answers from its fixtures and sends nothing.
extension AppStore {
    func monitoring(_ project: ProjectSummary) async throws -> ProjectMonitoring {
        #if DEBUG
        if configuration.isDemo { return DemoData.monitoring(project.id, scenario: demoDataScenario) }
        #endif
        return try await api.projectMonitoring(project.id)
    }

    /// "Use webhooks": the server adds the webhook with the saved token, or says why it can't.
    func requestWebhooks(_ project: ProjectSummary) async throws -> WebhookRequest {
        #if DEBUG
        if configuration.isDemo { return DemoData.requestWebhooks(project.id, scenario: demoDataScenario) }
        #endif
        let result = try await api.requestWebhooks(project.id)
        await reloadSettings()
        return result
    }

    func setMonitoringMode(_ project: ProjectSummary, mode: MonitoringMode) async throws -> ProjectMonitoring {
        #if DEBUG
        if configuration.isDemo {
            let current = DemoData.monitoring(project.id, scenario: demoDataScenario)
            return ProjectMonitoring(mode: mode, hooks: current.hooks, pending: false)
        }
        #endif
        let status = try await api.setMonitoringMode(project.id, mode: mode)
        await reloadSettings()
        return status
    }

    /// The manual setup: a delivery URL and, when the server issues one, a signing key.
    func configureHook(_ project: ProjectSummary, kind: HookKind, secret: String?) async throws -> HookConfiguration {
        #if DEBUG
        if configuration.isDemo { throw APIError(code: "demo_preview", message: RunCopy.previewNothingSent, status: 0) }
        #endif
        return try await api.configureHook(project.id, kind: kind, secret: secret)
    }

    func switchAllToWebhooks() async throws -> [WebhookSwitchResult] {
        #if DEBUG
        if configuration.isDemo { return DemoData.switchResults(demoDataScenario) }
        #endif
        let results = try await api.switchAllToWebhooks()
        await reloadSettings()
        return results
    }

    /// Device checks run while the app is in view, for a signed-in account whose server leaves
    /// scheduled checks to the app. A changed result reloads the workspace.
    func syncDeviceChecks() {
        let active = isSignedIn && isSceneActive && !configuration.isDemo
            && DeviceChecks.allowed(devicePolling: devicePolling, projects: projects, connections: connections)
        deviceChecks.update(account: accountEpoch, active: active) { [weak self] in
            guard let self else { return false }
            return try await self.api.checkMonitoring(workspaceETag: self.workspaceETag)
        } changed: { [weak self] in
            await self?.reloadDashboard()
        }
    }
}
