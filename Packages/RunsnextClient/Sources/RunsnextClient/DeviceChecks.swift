import Foundation

/// Device mode: a server without a verified webhook path for a project leaves its scheduled checks to
/// the open app. The app asks the server to check its due projects when it comes into view and on each
/// quarter hour while it stays in view. The provider tokens stay on the server.
public enum DeviceChecks {
    public static let interval: TimeInterval = 15 * 60
    /// The shortest gap between two checks from this device, also across closing and reopening the app.
    public static let cooldown: TimeInterval = 60

    /// Only a server that sends `devicePolling: true` permits checks, and only for a watched project on
    /// scheduled checks whose connection does not need reconnecting.
    public static func allowed(devicePolling: Bool?, projects: [ProjectSummary], connections: [Connection]) -> Bool {
        guard devicePolling == true else { return false }
        let healthy = Set(connections.filter { !$0.needsReconnect }.map(\.id))
        return projects.contains { $0.isWatched && $0.monitoringMode == .legacy && healthy.contains($0.connectionId) }
    }

    /// When the next check is due. A check on coming into view is due at once unless the last check is
    /// inside the cooldown. Other checks fall on the next quarter hour that is at least the cooldown
    /// after the last check, so a check just before a boundary does not repeat on it.
    public static func nextCheck(now: Date, lastCheck: Date?, appearing: Bool) -> Date {
        // A last check in the future means the clock moved back; it gives no cooldown.
        let last = lastCheck.flatMap { $0 <= now ? $0.timeIntervalSince1970 : nil }
        if appearing, last.map({ now.timeIntervalSince1970 - $0 >= cooldown }) ?? true { return now }
        // Every time zone offset is a whole number of quarter hours, so epoch multiples of 15 minutes
        // are quarter hours on the wall clock too.
        var boundary = (now.timeIntervalSince1970 / interval).rounded(.down) * interval + interval
        if let last, boundary - last < cooldown { boundary += interval }
        return Date(timeIntervalSince1970: boundary)
    }

    /// The line under a project's mode when its scheduled checks run only while the app is open.
    public static func note(for status: ProjectMonitoring, devicePolling: Bool?) -> String? {
        devicePolling == true && status.mode == .legacy ? RunCopy.deviceChecks : nil
    }
}

extension WorkspaceResponse {
    public var allowsDeviceChecks: Bool {
        DeviceChecks.allowed(devicePolling: devicePolling, projects: projects, connections: connections)
    }
}

/// Runs device checks for one account while the app is in view and checks are allowed. Stopping cancels
/// the check in flight and drops its result. The cooldown carries across stops for the same account.
@MainActor
public final class DeviceCheckScheduler {
    public typealias Check = @MainActor () async throws -> Bool
    public typealias Changed = @MainActor () async -> Void

    private let now: @MainActor () -> Date
    private let sleep: @MainActor (TimeInterval) async throws -> Void
    private var task: Task<Void, Never>?
    private var account: UUID?
    private var lastCheck: Date?

    public var isRunning: Bool { task != nil }

    public init(now: @escaping @MainActor () -> Date = { Date() },
                sleep: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.now = now
        self.sleep = sleep
    }

    /// Starts checks when `active` and stops them otherwise. Another account stops the current checks
    /// and starts without a cooldown. `check` returns whether the workspace changed; `changed` then
    /// reloads it.
    public func update(account: UUID?, active: Bool, check: @escaping Check, changed: @escaping Changed) {
        if account != self.account {
            stop()
            self.account = account
            lastCheck = nil
        }
        guard active, account != nil else { return stop() }
        guard task == nil else { return }
        task = Task { [weak self] in await self?.run(check: check, changed: changed) }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    private func run(check: Check, changed: Changed) async {
        var appearing = true
        while !Task.isCancelled {
            let start = now()
            let due = DeviceChecks.nextCheck(now: start, lastCheck: lastCheck, appearing: appearing)
            appearing = false
            if due > start {
                do { try await sleep(due.timeIntervalSince(start)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            lastCheck = now()
            // A failed check waits for the next boundary. A rejected session is handled by the client.
            let didChange = (try? await check()) ?? false
            guard !Task.isCancelled else { return }
            if didChange { await changed() }
        }
    }
}
