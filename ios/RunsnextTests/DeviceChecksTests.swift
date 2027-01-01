import XCTest
@testable import RunsnextClient

final class DeviceChecksPolicyTests: XCTestCase {
    private let quarter = Date(timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 900))

    func testOnlyTrueDevicePollingWithAHealthyWatchedScheduledProjectAllowsChecks() {
        let healthy = Connection(id: "c1", provider: .circleci, label: "octocat", needsReconnect: false)
        let broken = Connection(id: "c2", provider: .vercel, label: "octocat", needsReconnect: true)
        func project(_ id: String, connection: String = "c1", watched: Bool = true, mode: MonitoringMode? = .legacy) -> ProjectSummary {
            ProjectSummary(id: id, connectionId: connection, provider: .circleci, name: id, repository: nil,
                           isWatched: watched, monitoringMode: mode)
        }
        let connections = [healthy, broken]
        XCTAssertTrue(DeviceChecks.allowed(devicePolling: true, projects: [project("p1")], connections: connections))
        XCTAssertFalse(DeviceChecks.allowed(devicePolling: nil, projects: [project("p1")], connections: connections))
        XCTAssertFalse(DeviceChecks.allowed(devicePolling: false, projects: [project("p1")], connections: connections))
        XCTAssertFalse(DeviceChecks.allowed(devicePolling: true, projects: [
            project("unwatched", watched: false),
            project("webhook", mode: .webhook),
            project("manual", mode: .manual),
            project("older-server", mode: nil),
            project("reconnect", connection: "c2"),
            project("missing", connection: "gone"),
        ], connections: connections))
    }

    func testAppearingChecksAtOnceUnlessInsideTheCooldown() {
        let now = quarter.addingTimeInterval(5 * 60)
        XCTAssertEqual(DeviceChecks.nextCheck(now: now, lastCheck: nil, appearing: true), now)
        XCTAssertEqual(DeviceChecks.nextCheck(now: now, lastCheck: now.addingTimeInterval(-60), appearing: true), now)
        XCTAssertEqual(DeviceChecks.nextCheck(now: now, lastCheck: now.addingTimeInterval(-59), appearing: true),
                       quarter.addingTimeInterval(900))
        XCTAssertEqual(DeviceChecks.nextCheck(now: now, lastCheck: now.addingTimeInterval(120), appearing: true), now,
                       "A last check in the future comes from a clock moved back and gives no cooldown")
    }

    func testLaterChecksFallOnQuarterHoursAndSkipOneJustAfterACheck() {
        let justBefore = quarter.addingTimeInterval(900 - 30)
        XCTAssertEqual(DeviceChecks.nextCheck(now: justBefore, lastCheck: justBefore, appearing: false),
                       quarter.addingTimeInterval(1800))
        let onBoundary = quarter.addingTimeInterval(900)
        XCTAssertEqual(DeviceChecks.nextCheck(now: onBoundary, lastCheck: onBoundary, appearing: false),
                       quarter.addingTimeInterval(1800))
        let early = quarter.addingTimeInterval(60)
        XCTAssertEqual(DeviceChecks.nextCheck(now: early, lastCheck: quarter.addingTimeInterval(10), appearing: false),
                       quarter.addingTimeInterval(900))
    }

    func testDeviceNoteAppearsOnlyForScheduledChecksOnADevicePollingServer() {
        let scheduled = ProjectMonitoring(mode: .legacy, hooks: [], pending: false)
        XCTAssertEqual(DeviceChecks.note(for: scheduled, devicePolling: true), RunCopy.deviceChecks)
        XCTAssertNil(DeviceChecks.note(for: scheduled, devicePolling: nil))
        XCTAssertNil(DeviceChecks.note(for: ProjectMonitoring(mode: .webhook, hooks: []), devicePolling: true))
        XCTAssertNil(DeviceChecks.note(for: ProjectMonitoring(mode: .manual, hooks: []), devicePolling: true))
    }
}

final class DeviceChecksContractTests: XCTestCase {
    private func workspaceJSON(devicePolling: String?) -> Data {
        let field = devicePolling.map { #""devicePolling": \#($0),"# } ?? ""
        return Data("""
        {
          \(field)
          "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
          "projects": [{ "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "api", "repository": null,
                         "isWatched": true, "monitoringMode": "legacy", "followMode": "all" }],
          "preferences": { "success": true, "failure": true, "approval": true, "started": false },
          "watchLimit": 10,
          "repositories": { "items": [], "updatedAt": "2026-10-16T08:03:00Z" }
        }
        """.utf8)
    }

    func testDevicePollingIsOptionalAndSurvivesTheCacheAndReplacements() throws {
        let older = try APIJSON.decoder().decode(WorkspaceResponse.self, from: workspaceJSON(devicePolling: nil))
        XCTAssertNil(older.devicePolling)
        XCTAssertFalse(older.allowsDeviceChecks)

        let refused = try APIJSON.decoder().decode(WorkspaceResponse.self, from: workspaceJSON(devicePolling: "false"))
        XCTAssertFalse(refused.allowsDeviceChecks)

        let device = try APIJSON.decoder().decode(WorkspaceResponse.self, from: workspaceJSON(devicePolling: "true"))
        XCTAssertTrue(device.allowsDeviceChecks)
        let cached = try APIJSON.decoder().decode(CachedWorkspaceSnapshot.self, from: APIJSON.encoder().encode(
            CachedWorkspaceSnapshot(workspace: device, etag: "\"w-1\"")))
        XCTAssertEqual(cached.workspace.devicePolling, true)
        XCTAssertEqual(device.replacing(projects: device.projects).devicePolling, true)
        XCTAssertEqual(device.replacing(preferences: device.preferences).devicePolling, true)
    }

    func testCheckSendsTheWorkspaceRevisionAndReadsWhetherItChanged() async throws {
        let sent = LockedBodies()
        let client = makeClient { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v1/monitoring/check")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.bodyData()) as? [String: String])
            sent.append(body)
            return (200, Data(body.isEmpty ? #"{"changed":false}"#.utf8 : #"{"changed":true}"#.utf8))
        }
        _ = try await client.restore()

        let changed = try await client.checkMonitoring(workspaceETag: "\"w-1\"")
        let unchanged = try await client.checkMonitoring(workspaceETag: nil)
        XCTAssertTrue(changed)
        XCTAssertFalse(unchanged)
        XCTAssertEqual(sent.values, [["workspaceETag": "\"w-1\""], [:]])
    }

    private func makeClient(handler: @escaping (URLRequest) throws -> (Int, Data)) -> APIClient {
        MockURLProtocol.lock.lock()
        MockURLProtocol.handler = handler
        MockURLProtocol.headers = [:]
        MockURLProtocol.lock.unlock()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return APIClient(baseURL: URL(string: "https://api.example.com"), session: URLSession(configuration: configuration),
                         vault: InMemorySessionVault(.init(accessToken: "access", refreshToken: "refresh")))
    }
}

@MainActor
final class DeviceCheckSchedulerTests: XCTestCase {
    private let quarter = Date(timeIntervalSince1970: 1_800_000_000 - 1_800_000_000.truncatingRemainder(dividingBy: 900))

    func testChecksOnAppearingThenOnQuarterHoursAndReloadsOnlyWhenChanged() async {
        let clock = VirtualClock(quarter.addingTimeInterval(900 - 30), parkAfter: 2)
        let parked = expectation(description: "Waiting for the fourth check")
        clock.onPark = { parked.fulfill() }
        var checkedAt: [Date] = []
        var reloads = 0
        let results = [false, true, false]
        let scheduler = clock.scheduler()
        scheduler.update(account: UUID(), active: true) {
            checkedAt.append(clock.now)
            return results[checkedAt.count - 1]
        } changed: { reloads += 1 }
        await fulfillment(of: [parked], timeout: 2)

        XCTAssertEqual(checkedAt, [quarter.addingTimeInterval(870), quarter.addingTimeInterval(1800), quarter.addingTimeInterval(2700)],
                       "The boundary 30 seconds after the first check is skipped")
        XCTAssertEqual(reloads, 1)
        scheduler.stop()
        XCTAssertFalse(scheduler.isRunning)
    }

    func testReopeningInsideTheCooldownWaitsForTheNextQuarterHour() async {
        let clock = VirtualClock(quarter.addingTimeInterval(5 * 60), parkAfter: 0)
        let scheduler = clock.scheduler()
        let account = UUID()
        var checks = 0
        func open() async {
            let parked = expectation(description: "Waiting for the next check")
            clock.onPark = { parked.fulfill() }
            scheduler.update(account: account, active: true) { checks += 1; return false } changed: {}
            await fulfillment(of: [parked], timeout: 2)
            scheduler.update(account: account, active: false) { false } changed: {}
        }

        await open()
        XCTAssertEqual(checks, 1)
        clock.now.addTimeInterval(30)
        await open()
        XCTAssertEqual(checks, 1, "Reopened 30 seconds later")
        XCTAssertEqual(clock.sleeps.last, 570, "The next check waits for the quarter hour")
        clock.now.addTimeInterval(31)
        await open()
        XCTAssertEqual(checks, 2, "Reopened after the cooldown")
    }

    func testHidingOrChangingAccountDropsTheResultInFlight() async {
        let clock = VirtualClock(quarter, parkAfter: 0)
        let scheduler = clock.scheduler()
        let gate = CheckGate()
        var reloads = 0
        let first = UUID()
        let started = expectation(description: "Check started")
        gate.onStart = { started.fulfill() }
        scheduler.update(account: first, active: true, check: gate.check) { reloads += 1 }
        await fulfillment(of: [started], timeout: 2)
        scheduler.update(account: first, active: false, check: gate.check) { reloads += 1 }
        XCTAssertFalse(scheduler.isRunning)
        gate.finish(changed: true)

        let afterHide = expectation(description: "Check after reopening past the cooldown")
        gate.onStart = { afterHide.fulfill() }
        clock.now.addTimeInterval(61)
        scheduler.update(account: first, active: true, check: gate.check) { reloads += 1 }
        await fulfillment(of: [afterHide], timeout: 2)

        let otherAccount = expectation(description: "Another account checks at once")
        gate.onStart = { otherAccount.fulfill() }
        scheduler.update(account: UUID(), active: true, check: gate.check) { reloads += 1 }
        await fulfillment(of: [otherAccount], timeout: 2)
        gate.finish(changed: true)
        await Task.yield()
        XCTAssertEqual(reloads, 0, "Stale results never reload")

        let reloaded = expectation(description: "The current account's change reloads")
        clock.onPark = { reloaded.fulfill() }
        gate.finish(changed: true)
        await fulfillment(of: [reloaded], timeout: 2)
        XCTAssertEqual(reloads, 1)
        scheduler.update(account: nil, active: true, check: gate.check) {}
        XCTAssertFalse(scheduler.isRunning, "Signing out stops checks")
    }
}

@MainActor
private final class VirtualClock {
    var now: Date
    private(set) var sleeps: [TimeInterval] = []
    var onPark: (() -> Void)?
    private let parkAfter: Int

    init(_ now: Date, parkAfter: Int) {
        self.now = now
        self.parkAfter = parkAfter
    }

    func scheduler() -> DeviceCheckScheduler {
        DeviceCheckScheduler(now: { [unowned self] in self.now }, sleep: { [unowned self] in try await self.sleep($0) })
    }

    /// Advances virtual time at once, except that every sleep after `parkAfter` waits until stopped.
    private func sleep(_ seconds: TimeInterval) async throws {
        sleeps.append(seconds)
        if sleeps.count > parkAfter {
            onPark?()
            onPark = nil
            try await Task.sleep(for: .seconds(3600))
        }
        now.addTimeInterval(seconds)
    }
}

/// A check that waits until the test finishes it, oldest first.
@MainActor
private final class CheckGate {
    var onStart: (() -> Void)?
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    var check: DeviceCheckScheduler.Check {
        { [unowned self] in
            await withCheckedContinuation { continuation in
                self.waiting.append(continuation)
                self.onStart?()
                self.onStart = nil
            }
        }
    }

    func finish(changed: Bool) {
        waiting.removeFirst().resume(returning: changed)
    }
}

private final class LockedBodies: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [[String: String]] = []
    var values: [[String: String]] { lock.lock(); defer { lock.unlock() }; return bodies }
    func append(_ body: [String: String]) { lock.lock(); defer { lock.unlock() }; bodies.append(body) }
}
