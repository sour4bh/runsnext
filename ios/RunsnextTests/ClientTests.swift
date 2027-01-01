import XCTest
@testable import RunsnextClient

func contractFixture(_ name: String) throws -> Data {
    #if canImport(Runsnext)
    let bundle = Bundle(for: ContractTests.self)
    let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "json", subdirectory: "examples"))
    #else
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("contracts/examples/\(name).json")
    #endif
    return try Data(contentsOf: url)
}

final class ContractTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data { try contractFixture(name) }

    func testRepositoryContractDecodesFractionalAndWholeSecondsWithMissingOptionalFields() throws {
        let response = try APIJSON.decoder().decode(RepositoriesResponse.self, from: fixture("repositories"))
        XCTAssertEqual(response.items.count, 1)
        let builds = try XCTUnwrap(response.items.first?.builds)
        XCTAssertEqual(builds.count, 2)
        XCTAssertTrue(builds[0].normalizedStatus.isPending)
        XCTAssertNil(builds[1].author)
        XCTAssertEqual(builds[1].provider, .vercel)
        XCTAssertTrue(builds[1].normalizedStatus.isSuccess)
    }

    func testRepositoryContractNamesTheOpenApprovalGate() throws {
        let response = try APIJSON.decoder().decode(RepositoriesResponse.self, from: fixture("repositories"))
        let builds = try XCTUnwrap(response.items.first?.builds)
        XCTAssertEqual(builds[0].openApprovalJob?.name, "hold-for-deploy")
        XCTAssertEqual(builds[0].openApprovalJob?.approvalRequestId, "approval-42")
        XCTAssertTrue(builds[0].canArmAutoApprove)
        XCTAssertEqual(builds[1].jobs, [])
        XCTAssertNil(builds[1].openApprovalJob)
        XCTAssertFalse(builds[1].canArmAutoApprove)
    }

    func testAutoApproveIsOfferedOnlyWhileAGateIsStillAhead() {
        func run(_ status: String, jobs: [BuildJob]?, provider: Provider = .circleci) -> BuildSummary {
            BuildSummary(id: "run", projectId: "project", provider: provider, projectName: "API", branch: "main", status: status,
                         commit: nil, author: nil, startedAt: nil, finishedAt: nil, updatedAt: Date(timeIntervalSince1970: 0),
                         url: nil, environment: nil, jobs: jobs)
        }
        let build = BuildJob(id: "1", name: "build", status: "running", approvalRequestId: nil)
        func gate(_ status: String) -> BuildJob { BuildJob(id: "2", name: "hold", status: status, approvalRequestId: "request") }

        XCTAssertTrue(run("running", jobs: [build, gate("queued")]).canArmAutoApprove, "a gate the run has not reached yet")
        XCTAssertTrue(run("approval", jobs: [build, gate("approval")]).canArmAutoApprove, "the gate the run is stopped at")
        XCTAssertFalse(run("running", jobs: [build, gate("success")]).canArmAutoApprove, "the gate was already approved")
        XCTAssertFalse(run("running", jobs: [build]).canArmAutoApprove, "the workflow has no gate")
        XCTAssertFalse(run("success", jobs: [gate("approval")]).canArmAutoApprove, "the run has finished")
        XCTAssertFalse(run("running", jobs: [], provider: .vercel).canArmAutoApprove, "Vercel has no gates")
        XCTAssertTrue(run("running", jobs: nil).canArmAutoApprove, "unknown jobs keep the earlier behaviour")
        XCTAssertNil(run("running", jobs: [build, gate("queued")]).openApprovalJob, "not stopped at the gate yet")
    }

    func testBuildSummaryKeepsJobsWhenCached() throws {
        let response = try APIJSON.decoder().decode(RepositoriesResponse.self, from: fixture("repositories"))
        let encoded = try APIJSON.encoder().encode(response)
        let cached = try APIJSON.decoder().decode(RepositoriesResponse.self, from: encoded)
        XCTAssertEqual(cached, response)
        XCTAssertEqual(cached.items.first?.builds.first?.openApprovalJob?.name, "hold-for-deploy")
    }

    func testBothAppsNameTheGateAndWarnWhenAHoldIsSuperseded() throws {
        let build = BuildSummary(
            id: "b1", projectId: "p1", provider: .circleci, projectName: "payments-api", branch: "develop",
            status: "approval", commit: nil, author: nil, startedAt: nil, finishedAt: nil, updatedAt: Date(),
            url: nil, environment: nil, workflowName: "devnet-manual-deploy"
        )
        let hold = DeployHoldModel(build: build, environment: .devnet, isSuperseded: true)
        let copy = ActionPromptCopy.deployHold(hold, gate: "approve-devnet-deploy")
        XCTAssertEqual(copy.title, "Deploy develop to devnet?")
        XCTAssertTrue(copy.message.hasPrefix("This approves approve-devnet-deploy for develop in payments-api."))
        XCTAssertTrue(copy.message.contains("ships older code"))
        XCTAssertEqual(ActionPromptCopy.approve(build, gate: nil).title, "Approve devnet-manual-deploy?")
        XCTAssertEqual(RunCopy.approvalSubtitle(build), "develop • devnet-manual-deploy")
    }

    func testBothAppsSpellStatusesDaysAndPipelinesTheSameWay() throws {
        XCTAssertEqual(RunCopy.statusTitle("success"), "Succeeded")
        XCTAssertEqual(RunCopy.statusTitle("approval"), "Needs approval")
        XCTAssertEqual(RunCopy.statusTitle("infrastructure_fail"), "Infrastructure failed")
        XCTAssertEqual(RunCopy.statusTitle("not_run"), "Not run")
        XCTAssertEqual(RunCopy.statusTitle("something-new"), "Unknown status")
        XCTAssertEqual(RunCopy.openPullRequest(1207), "Open pull request #1207")
        XCTAssertEqual(RunCopy.openPullRequest(nil), "Open pull request")

        let calendar = Calendar(identifier: .gregorian)
        XCTAssertEqual(RunCopy.dayTitle(Date(), calendar: calendar), "Today")
        XCTAssertEqual(RunCopy.dayTitle(Date().addingTimeInterval(-86_400), calendar: calendar), "Yesterday")

        let project = ProjectSummary(id: "circleci:api", connectionId: "c", provider: .circleci, name: "API",
                                     repository: "example/api", isWatched: true)
        let copy = ActionPromptCopy.runPipeline(project: project, connection: "example", branch: "main", environment: "")
        XCTAssertEqual(copy.title, "Run this pipeline?")
        XCTAssertEqual(copy.confirmTitle, "Run pipeline")
        XCTAssertEqual(copy.message, "Project: API\nRepository: example/api\nConnection: example\nBranch: main\nEnvironment: provider default")
    }

    func testActivityGroupsByDayNewestFirst() {
        let calendar = Calendar(identifier: .gregorian)
        let noon = calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 12))!
        func event(_ id: String, _ date: Date) -> ActivityEvent {
            ActivityEvent(id: id, buildId: id, projectName: "API", branch: "main", status: "success", occurredAt: date)
        }
        let days = ActivityDay.group([
            event("a", noon.addingTimeInterval(-86_400)),
            event("b", noon),
            event("c", noon.addingTimeInterval(3_600))
        ], calendar: calendar)
        XCTAssertEqual(days.map { $0.events.map(\.id) }, [["c", "b"], ["a"]])
    }

    func testViewerLoginsComeFromCircleCIConnectionsAndHideTheViewersOwnName() throws {
        let workspace = try APIJSON.decoder().decode(WorkspaceResponse.self, from: fixture("workspace"))
        XCTAssertEqual(workspace.viewerLogins, ["example"])

        let mine = BuildSummary(id: "run", projectId: "project", provider: .circleci, projectName: "API", branch: "main",
                                status: "success", commit: nil, author: "Example", startedAt: nil, finishedAt: nil,
                                updatedAt: Date(timeIntervalSince1970: 0), url: nil, environment: nil)
        let row = MergedBranchRow(branch: "main", circleCIBuild: mine, vercelDeployments: [], deployBadges: [], isAutoApproveArmed: false)
        XCTAssertNil(row.author(excluding: workspace.viewerLogins))
        XCTAssertEqual(row.author(excluding: ["someone-else"]), "Example")
        XCTAssertNil(mine.author(excluding: workspace.viewerLogins))
    }

    func testBuildContractIncludesActionScopedApprovalIdentifier() throws {
        let detail = try APIJSON.decoder().decode(BuildDetail.self, from: fixture("build-detail"))
        XCTAssertEqual(detail.jobs[1].approvalRequestId, "approval-42")
        XCTAssertEqual(detail.summary.environment, "devnet")
        XCTAssertNil(detail.summary.finishedAt)
        XCTAssertEqual(detail.summary.id, "00000000-0000-4000-8000-000000000003")
        XCTAssertEqual(detail.summary.branch, "feature/checkout")
        XCTAssertEqual(detail.availableActions, ["approve", "cancel"])
    }

    func testWorkspaceReadsWatchedProjectWithoutRunHistory() throws {
        let workspace = try APIJSON.decoder().decode(WorkspaceResponse.self, from: fixture("workspace"))
        let project = try XCTUnwrap(workspace.projects.first)
        XCTAssertEqual(project.connectionId, workspace.connections.first?.id)
        XCTAssertTrue(project.isWatched)
        XCTAssertEqual(project.monitoringMode, .webhook)
        XCTAssertTrue(workspace.preferences.approval)
        XCTAssertEqual(workspace.productionBranches, ["main", "release/*"])
        XCTAssertTrue(workspace.supportsProductionBranches)
        XCTAssertEqual(workspace.watchLimit, 10)
        XCTAssertEqual(workspace.repositories.items.first?.builds, [])
    }

    func testBuildDetailKeepsTheFlatWireFormatWhenCached() throws {
        let data = try fixture("build-detail")
        let detail = try APIJSON.decoder().decode(BuildDetail.self, from: data)
        let encoded = try APIJSON.encoder().encode(detail)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNil(object["summary"])
        XCTAssertEqual(object["id"] as? String, "00000000-0000-4000-8000-000000000003")
        XCTAssertEqual(object["status"] as? String, "approval")
        let cached = try APIJSON.decoder().decode(BuildDetail.self, from: encoded)
        XCTAssertEqual(cached.summary, detail.summary)
        XCTAssertEqual(cached.jobs[1].approvalRequestId, "approval-42")
    }

    func testLiveActivityWireStateUsesEpochSeconds() throws {
        struct Push: Decodable {
            struct APS: Decodable {
                let state: LiveActivityContentState
                enum CodingKeys: String, CodingKey { case state = "content-state" }
            }
            let aps: APS
        }
        let push = try JSONDecoder().decode(Push.self, from: fixture("live-activity"))
        XCTAssertEqual(push.aps.state.status, "running")
        XCTAssertEqual(push.aps.state.branch, "feature/checkout")
        XCTAssertEqual(push.aps.state.projectName, "example/mobile-api")
        XCTAssertEqual(push.aps.state.updatedAt, 1_792_137_720)
        let encoded = try JSONEncoder().encode(push.aps.state)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["updatedAt"] as? Double, 1_792_137_720)
    }

    func testWidgetProjectionUsesTheRepositoryContractAndCredentialIdentity() throws {
        let repositories = try APIJSON.decoder().decode(RepositoriesResponse.self, from: fixture("repositories"))
        let snapshot = WidgetSnapshot(repositories: repositories, credentialFingerprint: "credential-a")
        XCTAssertEqual(snapshot.credentialFingerprint, "credential-a")
        XCTAssertEqual(snapshot.updatedAt, Date(timeIntervalSince1970: 1_792_137_721))
        XCTAssertEqual(snapshot.builds.map(\.repositoryID), ["github.com/example/mobile-api", "github.com/example/mobile-api"])
        XCTAssertEqual(snapshot.builds.map(\.projectName), ["example/mobile-api", "mobile-api-preview"])
        XCTAssertEqual(snapshot.builds.map(\.status), ["approval", "success"])
    }

    func testBuildDeepLinkRoundTripsProviderQualifiedIdentifiers() {
        let identifier = "circleci:gh/fntune/api:run?x=1&y=2"
        XCTAssertEqual(SafeLink.buildID(SafeLink.build(identifier)), identifier)
        XCTAssertNil(SafeLink.buildID(URL(string: "https://example.com/build?id=123")!))
        XCTAssertNil(SafeLink.web("javascript:alert(1)"))
        XCTAssertNil(SafeLink.web("file:///tmp/private"))
        XCTAssertNotNil(SafeLink.web("https://app.circleci.com/pipelines"))
    }

    func testUnknownStatusIsNotActionable() throws {
        let response = try APIJSON.decoder().decode(RepositoriesResponse.self, from: fixture("repositories"))
        let data = try APIJSON.encoder().encode(response).utf8String.replacingOccurrences(of: "approval", with: "future_status")
        let decoded = try APIJSON.decoder().decode(RepositoriesResponse.self, from: Data(data.utf8))
        XCTAssertFalse(decoded.items[0].builds[0].isActive)
    }
}

private extension Data { var utf8String: String { String(decoding: self, as: UTF8.self) } }

final class InMemorySessionVault: SessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value: SessionTokens?
    init(_ value: SessionTokens?) { self.value = value }
    func read() throws -> SessionTokens? { lock.lock(); defer { lock.unlock() }; return value }
    func save(_ tokens: SessionTokens) throws { lock.lock(); defer { lock.unlock() }; value = tokens }
    func clear() throws { lock.lock(); defer { lock.unlock() }; value = nil }
}

final class MockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var headers: [String: String] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            Self.lock.lock()
            let handler = Self.handler
            let headers = Self.headers
            Self.lock.unlock()
            let (status, data) = try XCTUnwrap(handler)(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: headers.merging(["Content-Type": "application/json"]) { current, _ in current })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

extension URLRequest {
    /// URLProtocol receives the body as a stream, not as `httpBody`.
    func bodyData() throws -> Data {
        if let body = httpBody { return body }
        let stream = try XCTUnwrap(httpBodyStream)
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { throw try XCTUnwrap(stream.streamError) }
            if count == 0 { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        return body
    }
}

final class APIClientTests: XCTestCase {
    private func makeClient(handler: @escaping (URLRequest) throws -> (Int, Data)) -> (APIClient, InMemorySessionVault) {
        MockURLProtocol.lock.lock()
        MockURLProtocol.handler = handler
        MockURLProtocol.headers = [:]
        MockURLProtocol.lock.unlock()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let vault = InMemorySessionVault(.init(accessToken: "old-access", refreshToken: "old-refresh"))
        return (APIClient(baseURL: URL(string: "https://api.example.com"), session: URLSession(configuration: config), vault: vault), vault)
    }

    func testConcurrentUnauthorizedRequestsRotateSessionOnceAndRetry() async throws {
        let counter = LockedCounter()
        let (client, vault) = makeClient { request in
            if request.url?.path == "/v1/auth/refresh" {
                counter.increment()
                return (200, Data(#"{"accessToken":"new-access","refreshToken":"new-refresh"}"#.utf8))
            }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer old-access" {
                return (401, Data(#"{"error":{"code":"expired","message":"expired"}}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
            return (200, Data(#"{"items":[]}"#.utf8))
        }
        _ = try await client.restore()
        async let first: ItemList<Connection> = client.get("/v1/connections")
        async let second: ItemList<Connection> = client.get("/v1/connections")
        _ = try await (first, second)
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(try vault.read()?.refreshToken, "new-refresh")
    }

    func testWorkspacePreservesRevisionWhenRefreshingSession() async throws {
        let revision = "\"workspace-42\""
        let requests = LockedCounter()
        let (client, _) = makeClient { request in
            if request.url?.path == "/v1/auth/refresh" {
                return (200, Data(#"{"accessToken":"new-access","refreshToken":"new-refresh"}"#.utf8))
            }
            XCTAssertEqual(request.url?.path, "/v1/workspace")
            XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), revision)
            requests.increment()
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer old-access" {
                return (401, Data(#"{"error":{"code":"expired","message":"expired"}}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer new-access")
            return (304, Data())
        }
        _ = try await client.restore()
        guard case .unchanged = try await client.workspace(ifNoneMatch: revision) else {
            return XCTFail("Expected the account's saved workspace to remain in use")
        }
        XCTAssertEqual(requests.value, 2)
    }

    private func respond(with headers: [String: String]) {
        MockURLProtocol.lock.lock()
        MockURLProtocol.headers = headers
        MockURLProtocol.lock.unlock()
    }

    func testRateLimitedResponseCarriesServerMessageAndIsNotRetried() async throws {
        let requests = LockedCounter()
        let body = try contractFixture("rate-limited")
        let (client, vault) = makeClient { request in
            requests.increment()
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "request-429")
            return (429, body)
        }
        respond(with: ["Retry-After": "30"])
        _ = try await client.restore()
        do {
            let _: ActionResponse = try await client.mutate("/v1/builds/build-1/actions", body: ["action": "retry"], idempotencyKey: "request-429")
            XCTFail("Expected the rate limit to reach the caller")
        } catch let error as APIError {
            XCTAssertEqual(error, APIError(code: "rate_limited", message: "Too many changes in a short time. Try again in 30 seconds.", status: 429, retryAfter: 30))
            XCTAssertEqual(error.localizedDescription, "Too many changes in a short time. Try again in 30 seconds.")
            XCTAssertTrue(error.isRateLimited)
            XCTAssertFalse(error.requiresSignIn)
        }
        XCTAssertEqual(requests.value, 1)
        XCTAssertEqual(try vault.read()?.refreshToken, "old-refresh")
    }

    func testRateLimitedRefreshKeepsSessionAndUsesSharedWordsWithoutServerMessage() async throws {
        let requests = LockedCounter()
        let (client, vault) = makeClient { request in
            requests.increment()
            if request.url?.path == "/v1/auth/refresh" { return (429, Data("Too Many Requests".utf8)) }
            return (401, Data(#"{"error":{"code":"session_expired","message":"Please sign in again."}}"#.utf8))
        }
        _ = try await client.restore()
        do {
            let _: ItemList<Connection> = try await client.get("/v1/connections")
            XCTFail("Expected the rate limit to reach the caller")
        } catch let error as APIError {
            XCTAssertEqual(error.status, 429)
            XCTAssertEqual(error.code, "http_429")
            XCTAssertEqual(error.message, RunCopy.rateLimited)
            XCTAssertNil(error.retryAfter)
        }
        XCTAssertEqual(requests.value, 2)
        XCTAssertEqual(try vault.read()?.refreshToken, "old-refresh")
    }

    func testRejectedRefreshClearsSessionAndDoesNotLoop() async throws {
        let counter = LockedCounter()
        let (client, vault) = makeClient { request in
            if request.url?.path == "/v1/auth/refresh" { counter.increment() }
            return (401, Data(#"{"error":{"code":"expired","message":"Sign in again"}}"#.utf8))
        }
        _ = try await client.restore()
        do {
            let _: ItemList<Connection> = try await client.get("/v1/connections")
            XCTFail("Expected unauthorized")
        } catch { XCTAssertTrue((error as? APIError)?.requiresSignIn == true) }
        XCTAssertEqual(counter.value, 1)
        XCTAssertNil(try vault.read())
    }

    func testMutationPreservesIdempotencyKeyWhenRefreshing() async throws {
        let counter = LockedCounter()
        let (client, _) = makeClient { request in
            if request.url?.path == "/v1/auth/refresh" {
                return (200, Data(#"{"accessToken":"new-access","refreshToken":"new-refresh"}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Idempotency-Key"), "request-123")
            counter.increment()
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer old-access" {
                return (401, Data(#"{"error":{"code":"expired","message":"expired"}}"#.utf8))
            }
            return (202, Data(#"{"id":"action-1","status":"uncertain"}"#.utf8))
        }
        _ = try await client.restore()
        let result: ActionResponse = try await client.mutate("/v1/builds/1/actions", body: ["action": "retry"], idempotencyKey: "request-123")
        XCTAssertEqual(result.status, "uncertain")
        XCTAssertEqual(counter.value, 2)
    }

    func testNetworkFailureDoesNotAutomaticallyRetryAction() async throws {
        let counter = LockedCounter()
        let (client, _) = makeClient { _ in counter.increment(); throw URLError(.networkConnectionLost) }
        _ = try await client.restore()
        do {
            let _: ActionResponse = try await client.mutate("/v1/projects/1/deploy", body: ["branch": "main"], idempotencyKey: "deploy-1")
            XCTFail("Expected connection loss")
        } catch { XCTAssertTrue(error is URLError) }
        XCTAssertEqual(counter.value, 1)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func increment() { lock.lock(); defer { lock.unlock() }; count += 1 }
}

final class ProjectPresentationTests: XCTestCase {
    private func project(id: String = "project-1", provider: Provider = .circleci,
                         name: String = "API", watched: Bool = true) -> ProjectSummary {
        .init(id: id, connectionId: "connection-1", provider: provider, name: name,
              repository: "fntune/api", isWatched: watched)
    }

    private func build(_ id: String, projectId: String = "project-1", provider: Provider = .circleci,
                       branch: String = "main", status: String = "success", started: Double? = 100,
                       updated: Double = 200) -> BuildSummary {
        .init(id: id, projectId: projectId, provider: provider, projectName: "API", branch: branch,
              status: status, commit: nil, author: nil, startedAt: started.map(Date.init(timeIntervalSince1970:)),
              finishedAt: nil, updatedAt: Date(timeIntervalSince1970: updated), url: nil, environment: nil)
    }

    func testLatestRunUsesStartTimeInsteadOfOlderRunsRecentStatusUpdate() {
        let model = ProjectCardModel(project: project(), builds: [
            build("older-running", status: "running", started: 100, updated: 500),
            build("latest-success", started: 200, updated: 210)
        ])
        XCTAssertEqual(model.branches.count, 1)
        XCTAssertEqual(model.branches[0].latestBuild.id, "latest-success")
        XCTAssertEqual(model.builds.map(\.id), ["latest-success", "older-running"])
        XCTAssertEqual(model.aggregateStatus.rawValue, "success")
    }

    func testMissingStartUsesUpdateTimeAndEqualTimestampsHaveStableOrder() {
        let builds = [build("z", started: 100), build("b", started: nil, updated: 200),
                      build("a", started: 200)]
        let first = ProjectCardModel(project: project(), builds: builds)
        let reversed = ProjectCardModel(project: project(), builds: builds.reversed())
        XCTAssertEqual(first.builds.map(\.id), ["a", "b", "z"])
        XCTAssertEqual(first.branches[0].latestBuild.id, reversed.branches[0].latestBuild.id)
    }

    func testProjectAndProviderIdentityBothScopeBranches() {
        let builds = [build("matching"), build("other-project", projectId: "project-2", branch: "develop"),
                      build("other-provider", provider: .vercel, branch: "preview")]
        let circle = ProjectCardModel(project: project(), builds: builds)
        let vercel = ProjectCardModel(project: project(provider: .vercel), builds: builds)
        XCTAssertEqual(circle.builds.map(\.id), ["matching"])
        XCTAssertEqual(vercel.builds.map(\.id), ["other-provider"])
        XCTAssertNotEqual(circle.id, vercel.id)
    }

    func testVisibleBranchesPrioritizeApprovalsThenActiveThenRecentRuns() {
        let model = ProjectCardModel(project: project(), builds: [
            build("recent", branch: "main", started: 500),
            build("failed", branch: "fix", status: "failed", started: 400),
            build("running", branch: "develop", status: "running", started: 300),
            build("queued", branch: "release", status: "queued", started: 200),
            build("approval", branch: "production", status: "approval", started: 100)
        ])
        XCTAssertEqual(model.branches.map(\.name), ["production", "develop", "release", "main", "fix"])
        XCTAssertEqual(model.visibleBranches().map(\.name), ["production", "develop", "release"])
        XCTAssertEqual(model.aggregateStatus.rawValue, "on_hold")
    }

    func testAggregateStatusUsesAttentionPrecedenceAcrossLatestBranchRuns() {
        let candidates = [build("success", branch: "main"),
                          build("failed", branch: "fix", status: "infrastructure_fail"),
                          build("active", branch: "develop", status: "queued"),
                          build("approval", branch: "release", status: "approval")]
        let expected = ["success", "failed", "running", "on_hold"]
        for count in 1...candidates.count {
            let model = ProjectCardModel(project: project(), builds: Array(candidates.prefix(count)))
            XCTAssertEqual(model.aggregateStatus.rawValue, expected[count - 1])
        }
    }

    func testWorkspaceAttentionShowsApprovalsBeforeUnresolvedFailures() {
        let cards = ProjectCardModel.watchedProjects([project(), project(id: "unwatched", watched: false)], builds: [
            build("old-failure", status: "failed", started: 100, updated: 700),
            build("recovered", started: 200),
            build("old-approval", branch: "release", status: "approval", updated: 300),
            build("current-failure", branch: "develop", status: "failed", updated: 500),
            build("queued", branch: "preview", status: "queued", updated: 800),
            build("other-project", projectId: "unwatched", status: "approval", updated: 900)
        ])
        XCTAssertEqual(ProjectCardModel.attentionRuns(in: cards).map(\.id), ["old-approval", "current-failure"])
    }

    func testWatchedProjectsRetainEmptyProjectsAndExcludeUnwatchedProjects() {
        let projects = [project(name: "Zulu"), project(id: "empty", name: "Alpha"),
                        project(id: "hidden", name: "Hidden", watched: false)]
        let models = ProjectCardModel.watchedProjects(projects, builds: [build("run")])
        XCTAssertEqual(models.map { $0.project.name }, ["Alpha", "Zulu"])
        XCTAssertTrue(models[0].branches.isEmpty)
        XCTAssertTrue(models[0].visibleBranches().isEmpty)
        XCTAssertEqual(models[0].aggregateStatus.rawValue, "unknown")
    }

    func testCanceledLatestRunsKeepTheirKnownAggregateStatus() {
        let model = ProjectCardModel(project: project(), builds: [
            build("canceled-main", branch: "main", status: "canceled"),
            build("canceled-develop", branch: "develop", status: "canceled")
        ])
        XCTAssertEqual(model.aggregateStatus.rawValue, "canceled")
    }

    func testSearchFindsProjectRepositoryProviderAndBranchesIncludingBeyondFirstThree() {
        let model = ProjectCardModel(project: project(), builds: [
            build("a", branch: "main", started: 400), build("b", branch: "develop", started: 300),
            build("c", branch: "staging", started: 200), build("d", branch: "feature/checkout", started: 100)
        ])
        for query in ["api", "FNTUNE", "CircleCI", "CHECKOUT", "  develop\n", " \n"] {
            XCTAssertTrue(model.matches(search: query), "Expected a match for \(query)")
        }
        XCTAssertFalse(model.matches(search: "missing-project"))
        XCTAssertEqual(model.visibleBranches(search: "CHECKOUT").map(\.name), ["feature/checkout"])
        XCTAssertEqual(model.visibleBranches(search: "api").count, 3)
    }

    func testBranchSearchAndStatusFilterMustMatchTheSameLatestRun() {
        let model = ProjectCardModel(project: project(), builds: [
            build("active", branch: "develop", status: "running"),
            build("finished", branch: "main", status: "success")
        ])
        XCTAssertTrue(model.matches(search: "develop", filter: .running))
        XCTAssertFalse(model.matches(search: "main", filter: .running))
        XCTAssertEqual(model.visibleBranches(search: "api", filter: .running).map(\.name), ["develop"])
        XCTAssertTrue(model.visibleBranches(search: "missing", filter: .all).isEmpty)
    }
}
