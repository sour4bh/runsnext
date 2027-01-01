import Foundation
import RunsnextClient
import XCTest
@testable import RunsnextMac

@MainActor
final class MacStoreTests: XCTestCase {
    func testMacStoreMergesRepoCardsTracksDeployHoldsAndUpdatesAutoApproveAndFollowMode() async throws {
        var requests: [(method: String, path: String)] = []
        let workspaceJSON = """
        {
          "connections": [
            { "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false },
            { "id": "c2", "provider": "vercel", "label": "octocat", "needsReconnect": false }
          ],
          "projects": [
            { "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "api", "repository": "https://github.com/org/api", "isWatched": true, "monitoringMode": "webhook", "followMode": "all" },
            { "id": "p2", "connectionId": "c2", "provider": "vercel", "name": "api-web", "repository": "https://github.com/org/api", "isWatched": true, "monitoringMode": "webhook", "followMode": "all" }
          ],
          "preferences": { "success": true, "failure": true, "approval": true, "started": false },
          "armedBuildIds": [],
          "watchLimit": 10,
          "repositories": {
            "items": [
              {
                "id": "repo-1",
                "name": "api",
                "repository": "https://github.com/org/api",
                "builds": [
                  {
                    "id": "b-hold", "projectId": "p1", "provider": "circleci", "projectName": "api",
                    "branch": "feat/pay", "status": "approval", "workflowName": "devnet-manual-deploy",
                    "updatedAt": "2026-10-16T08:02:00Z", "environment": "devnet"
                  },
                  {
                    "id": "b-run", "projectId": "p1", "provider": "circleci", "projectName": "api",
                    "branch": "main", "status": "running", "workflowName": "test",
                    "updatedAt": "2026-10-16T08:03:00Z"
                  },
                  {
                    "id": "v-1", "projectId": "p2", "provider": "vercel", "projectName": "api-web",
                    "branch": "feat/pay", "status": "success", "environment": "preview",
                    "previewUrl": "https://api-git-feat-pay.vercel.app",
                    "updatedAt": "2026-10-16T08:02:30Z"
                  }
                ]
              }
            ],
            "updatedAt": "2026-10-16T08:03:00Z"
          }
        }
        """

        MacMockURLProtocol.handler = { request in
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            requests.append((method, path))
            if path == "/v1/workspace" {
                return (200, Data(workspaceJSON.utf8))
            }
            if path == "/v1/builds/b-run/auto-approve", method == "POST" {
                return (200, Data(#"{"buildId":"b-run","armed":true}"#.utf8))
            }
            if path == "/v1/builds/b-run/auto-approve", method == "DELETE" {
                return (204, Data())
            }
            if path == "/v1/projects/p1/watch", method == "PUT" {
                return (200, Data(#"{"id":"p1","connectionId":"c1","provider":"circleci","name":"api","repository":"https://github.com/org/api","isWatched":true,"followMode":"mine"}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)

        let loaded = expectation(description: "Workspace presentation loaded")
        store.presentationDidChange = { presentation in
            if !presentation.repoCards.isEmpty { loaded.fulfill() }
        }
        store.updateVisibility(windowVisible: true, popoverVisible: false)
        await fulfillment(of: [loaded], timeout: 3)
        store.presentationDidChange = nil

        XCTAssertEqual(store.repoCards.count, 1)
        XCTAssertEqual(store.repoCards[0].providersLabel, "CircleCI + Vercel")
        XCTAssertEqual(store.deployHolds.map(\.id), ["b-hold"])
        XCTAssertTrue(store.presentation.hasActiveBuilds)

        await store.setAutoApprove(buildID: "b-run", armed: true)
        XCTAssertTrue(store.armedBuildIDs.contains("b-run"))
        XCTAssertTrue(requests.contains { $0.method == "POST" && $0.path == "/v1/builds/b-run/auto-approve" })

        await store.setAutoApprove(buildID: "b-run", armed: false)
        XCTAssertFalse(store.armedBuildIDs.contains("b-run"))
        XCTAssertTrue(requests.contains { $0.method == "DELETE" && $0.path == "/v1/builds/b-run/auto-approve" })

        let circleProject = try XCTUnwrap(store.repoCards[0].circleCIProject)
        try await store.setFollowMode(circleProject, followMode: .mine)
        XCTAssertTrue(requests.contains { $0.method == "PUT" && $0.path == "/v1/projects/p1/watch" })
    }

    func testSavingProductionBranchesSendsOnlyThePatternsAndTurnsAReleaseHoldIntoProduction() async throws {
        var branches = #"["main","master"]"#
        var sentBodies: [[String: Any]] = []
        func workspaceJSON() -> String {
            """
            {
              "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
              "projects": [{ "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "api", "repository": "https://github.com/org/api", "isWatched": true, "monitoringMode": "webhook", "followMode": "all" }],
              "preferences": { "success": true, "failure": true, "approval": true, "started": false, "productionBranches": \(branches) },
              "armedBuildIds": [],
              "watchLimit": 10,
              "repositories": { "items": [{ "id": "repo-1", "name": "api", "repository": "https://github.com/org/api", "builds": [
                { "id": "b-release", "projectId": "p1", "provider": "circleci", "projectName": "api", "branch": "release/3",
                  "status": "approval", "workflowName": "build-and-deploy", "updatedAt": "2026-10-16T08:02:00Z" }
              ] }], "updatedAt": "2026-10-16T08:03:00Z" }
            }
            """
        }
        MacMockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v1/workspace" { return (200, Data(workspaceJSON().utf8)) }
            if path == "/v1/preferences", request.httpMethod == "PUT" {
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: Any])
                sentBodies.append(body)
                let patterns = try XCTUnwrap(body["productionBranches"] as? [String])
                if patterns.contains("bad branch") {
                    return (400, Data(#"{"error":{"code":"invalid_production_branches","message":"\"bad branch\" can't contain spaces or any of these characters: ~ ^ : ? [ \\"}}"#.utf8))
                }
                branches = String(decoding: try JSONSerialization.data(withJSONObject: patterns), as: UTF8.self)
                return (200, Data(#"{"success":true,"failure":true,"approval":true,"started":false,"productionBranches":\#(branches)}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)
        let loaded = expectation(description: "Workspace presentation loaded")
        store.presentationDidChange = { presentation in
            if !presentation.repoCards.isEmpty { loaded.fulfill() }
        }
        store.updateVisibility(windowVisible: true, popoverVisible: false)
        await fulfillment(of: [loaded], timeout: 3)
        store.presentationDidChange = nil

        XCTAssertEqual(store.deployHolds.map(\.id), ["b-release"])
        XCTAssertEqual(store.workspace?.supportsProductionBranches, true)

        do {
            try await store.saveProductionBranches(["main", "bad branch"])
            XCTFail("The server rejected the patterns")
        } catch {
            XCTAssertEqual(error.localizedDescription, #""bad branch" can't contain spaces or any of these characters: ~ ^ : ? [ \"#)
        }
        XCTAssertEqual(store.workspace?.productionBranches, ["main", "master"])

        try await store.saveProductionBranches(["main", "release/*"])
        XCTAssertEqual(sentBodies.last?.keys.sorted(), ["productionBranches"])
        XCTAssertEqual(store.workspace?.productionBranches, ["main", "release/*"])
        XCTAssertEqual(store.deployHolds.map(\.id), [])
        XCTAssertEqual(store.attention.map(\.id), ["b-release"])
    }

    #if DEBUG
    func testDemoSavesProductionBranchesLocallyAndRedrawsTheDevnetBadge() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "production-branches-\(UUID().uuidString)"))
        let store = MacStore(defaults: defaults)
        store.installDemoFixtures(.team)
        func ledgerBadges() -> [DeployBadgeModel]? {
            store.repoCards.flatMap(\.branches).first { $0.branch == "feat/ledger-export" }?.deployBadges
        }
        XCTAssertEqual(store.workspace?.productionBranches, ProductionBranches.defaults)
        XCTAssertEqual(ledgerBadges(), [DeployBadgeModel(environment: .devnet, isDeploying: true)])

        try await store.saveProductionBranches(["main", "feat/*"])
        XCTAssertEqual(store.workspace?.productionBranches, ["main", "feat/*"])
        XCTAssertEqual(ledgerBadges(), [])
    }
    #endif

    private func monitoringStore(_ handler: @escaping (URLRequest) throws -> (Int, Data)) async throws -> MacStore {
        MacMockURLProtocol.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        _ = try await client.restore()
        return MacStore(api: client)
    }

    func testSwitchAllKeepsOneResultPerProjectUntilClosed() async throws {
        var requests: [String] = []
        let store = try await monitoringStore { request in
            requests.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")")
            if request.url?.path == "/v1/monitoring/webhooks" {
                return (200, Data(#"{"items":[{"projectId":"p1","outcome":"switched"},{"projectId":"p2","outcome":"pending"},{"projectId":"p3","outcome":"setup_required","message":"Vercel did not allow runsnext to add a webhook to this project. Your token may need access to the project's team. Set it up by hand instead."}]}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        await store.switchAllToWebhooks()
        XCTAssertEqual(requests.filter { $0.hasPrefix("POST") }, ["POST /v1/monitoring/webhooks"])
        XCTAssertFalse(store.switchingAllToWebhooks)
        let results = try XCTUnwrap(store.webhookSwitchResults)
        XCTAssertEqual(results.map(\.outcome), [.switched, .pending, .setupRequired])
        XCTAssertEqual(results.map(\.detail), [
            "Webhooks",
            "Waiting for the first delivery. Polling continues until then.",
            "Vercel did not allow runsnext to add a webhook to this project. Your token may need access to the project's team. Set it up by hand instead."
        ])
        XCTAssertNil(store.presentedError)

        store.dismissWebhookSwitchResults()
        XCTAssertNil(store.webhookSwitchResults)
    }

    func testSwitchAllFailureIsReportedWithoutResults() async throws {
        let store = try await monitoringStore { _ in
            (429, Data(#"{"error":{"code":"rate_limited","message":"Too many changes in a short time. Try again in 30 seconds."}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }
        await store.switchAllToWebhooks()
        XCTAssertNil(store.webhookSwitchResults)
        XCTAssertEqual(store.presentedError, "Too many changes in a short time. Try again in 30 seconds.")
    }

    func testUseWebhooksShowsPendingOrTheManualSetupInTheServersWords() async throws {
        let refusal = "CircleCI did not allow runsnext to add a webhook to this project. Your token may need admin access. Set it up by hand instead."
        let store = try await monitoringStore { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            switch request.url?.path {
            case "/v1/projects/p1/monitoring":
                return (200, Data(#"{"mode":"legacy","pending":true,"hooks":[{"id":"s1","kind":"provider","configured":true,"verified":false,"lastDeliveryAt":null,"automatic":true,"pending":true,"shared":true,"setupError":null}]}"#.utf8))
            case "/v1/projects/p2/monitoring":
                return (409, Data(#"{"error":{"code":"webhook_setup_required","message":"\#(refusal)"}}"#.utf8))
            default:
                return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
            }
        }
        defer { MacMockURLProtocol.handler = nil }
        func project(_ id: String) -> ProjectSummary {
            ProjectSummary(id: id, connectionId: "c1", provider: .circleci, name: id, repository: nil, isWatched: true, monitoringMode: .legacy)
        }

        guard case .updated(let pending) = try await store.requestWebhooks(project("p1")) else { return XCTFail("Expected a pending status") }
        let state = MonitoringState.resolve(pending)
        XCTAssertEqual(state, .pending)
        XCTAssertFalse(pending.showsManualSetup(state))
        XCTAssertEqual(pending.providerHook?.setupMethod, RunCopy.setUpAutomatically)
        XCTAssertEqual(pending.providerHook?.isShared, true)

        let refused = try await store.requestWebhooks(project("p2"))
        XCTAssertEqual(refused, .setupRequired(refusal))
    }

    func testDemoReachesEveryMonitoringStateWithoutSendingAnything() async throws {
        let store = try await monitoringStore { request in
            XCTFail("The demo sent \(request.url?.path ?? "a request")")
            return (500, Data())
        }
        defer { MacMockURLProtocol.handler = nil }
        store.installDemoFixtures(.demo)
        let projects = try XCTUnwrap(store.workspace?.projects)
        func named(_ id: String) throws -> ProjectSummary { try XCTUnwrap(projects.first { $0.id == id }) }

        let api = try await store.monitor(try named("circleci:api"))
        XCTAssertEqual(MonitoringState.resolve(api), .webhooks)
        XCTAssertEqual(api.providerHook?.isShared, true)
        let web = try await store.monitor(try named("circleci:web"))
        XCTAssertEqual(MonitoringState.resolve(web), .pending)
        let docs = try await store.monitor(try named("vercel:docs"))
        guard case .setupRequired = MonitoringState.resolve(docs) else { return XCTFail("Expected the Vercel project to need setup by hand") }
        XCTAssertTrue(docs.showsManualSetup(.resolve(docs)))

        let request = try await store.requestWebhooks(try named("vercel:docs"))
        guard case .setupRequired(let message) = request else { return XCTFail("Expected the refusal") }
        XCTAssertTrue(message.hasSuffix("Set it up by hand instead."))

        let manual = try await store.setMonitoringMode(try named("circleci:web"), mode: .manual)
        XCTAssertEqual(manual.mode, .manual)

        do {
            _ = try await store.configureHook(try named("vercel:docs"), kind: .provider)
            XCTFail("Expected the demo to refuse to issue a key")
        } catch {
            XCTAssertEqual(error.localizedDescription, RunCopy.previewNothingSent)
        }

        await store.switchAllToWebhooks()
        let results = try XCTUnwrap(store.webhookSwitchResults)
        XCTAssertEqual(results.map(\.projectId), ["circleci:api", "vercel:docs", "circleci:web"])
        XCTAssertEqual(results.map(\.outcome), [.switched, .setupRequired, .pending])
    }

    func testReorderingProjectsPostsOrderAndRollsBackOnError() async throws {
        var sentBodies: [[String: Any]] = []
        var failOrder = false
        var orderMap: [String: Int] = [:]
        func workspaceJSON() -> String {
            func project(_ id: String, _ name: String) -> String {
                let order = orderMap[id].map(String.init) ?? "null"
                return """
                { "id": "\(id)", "connectionId": "c1", "provider": "circleci", "name": "\(name)", "repository": "https://github.com/org/\(name)", "isWatched": true, "monitoringMode": "webhook", "followMode": "all", "sortOrder": \(order) }
                """
            }
            return """
            {
              "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
              "projects": [\(project("p1", "api-console")), \(project("p2", "cache-purge")), \(project("p3", "shepherd"))],
              "preferences": { "success": true, "failure": true, "approval": true, "started": false },
              "armedBuildIds": [],
              "watchLimit": 10,
              "repositories": { "items": [], "updatedAt": "2026-10-16T08:03:00Z" }
            }
            """
        }

        MacMockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v1/workspace" { return (200, Data(workspaceJSON().utf8)) }
            if path == "/v1/projects/order", request.httpMethod == "PUT" {
                let body = try JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: Any] ?? [:]
                sentBodies.append(body)
                if failOrder {
                    return (500, Data(#"{"error":{"code":"internal_error","message":"Order failed"}}"#.utf8))
                }
                if let ids = body["projectIds"] as? [String] {
                    orderMap = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
                }
                return (200, Data(#"{"projectIds":[]}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)

        let loaded = expectation(description: "Workspace loaded")
        store.presentationDidChange = { presentation in
            if presentation.repoCards.count == 3 { loaded.fulfill() }
        }
        store.updateVisibility(windowVisible: true, popoverVisible: false)
        await fulfillment(of: [loaded], timeout: 3)
        store.presentationDidChange = nil

        XCTAssertEqual(store.repoCards.map(\.title), ["api-console", "cache-purge", "shepherd"])

        await store.moveProjectToTop(store.repoCards[2].id)
        XCTAssertEqual(store.repoCards.map(\.title), ["shepherd", "api-console", "cache-purge"])
        XCTAssertEqual(sentBodies.first?["projectIds"] as? [String], ["p3", "p1", "p2"])

        failOrder = true
        await store.moveProject(store.repoCards[0].id, by: 1)
        XCTAssertEqual(store.repoCards.map(\.title), ["shepherd", "api-console", "cache-purge"])
        XCTAssertEqual(store.presentedError, "Order failed")
    }

    func testSubmittingApprovalRefreshesWorkspaceRemovesHoldAndAutoDismissesActionMessage() async throws {
        var buildStatus = "approval"
        func workspaceJSON() -> String {
            """
            {
              "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
              "projects": [{ "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "api", "repository": "https://github.com/org/api", "isWatched": true, "monitoringMode": "webhook", "followMode": "all" }],
              "preferences": { "success": true, "failure": true, "approval": true, "started": false },
              "armedBuildIds": [],
              "watchLimit": 10,
              "repositories": { "items": [{ "id": "repo-1", "name": "api", "repository": "https://github.com/org/api", "builds": [
                { "id": "b-hold", "projectId": "p1", "provider": "circleci", "projectName": "api", "branch": "feat/pay",
                  "status": "\(buildStatus)", "workflowName": "devnet-manual-deploy", "updatedAt": "2026-10-16T08:02:00Z", "environment": "devnet" }
              ] }], "updatedAt": "2026-10-16T08:03:00Z" }
            }
            """
        }

        MacMockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v1/workspace" { return (200, Data(workspaceJSON().utf8)) }
            if path == "/v1/builds/b-hold/actions", request.httpMethod == "POST" {
                buildStatus = "running"
                return (202, Data(#"{"id":"act-1","status":"succeeded"}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)
        store.actionMessageAutoDismissDelay = .milliseconds(50)

        let loaded = expectation(description: "Hold loaded")
        store.presentationDidChange = { presentation in
            if !presentation.deployHolds.isEmpty { loaded.fulfill() }
        }
        store.updateVisibility(windowVisible: false, popoverVisible: true)
        await fulfillment(of: [loaded], timeout: 3)
        store.presentationDidChange = nil

        XCTAssertEqual(store.deployHolds.map(\.id), ["b-hold"])

        let action = MacAction(WorkflowActionRequest(buildID: "b-hold", action: .approve("gate-1")),
                               target: "api · feat/pay · approve-devnet", titleOverride: "Deploy", jobName: "approve-devnet")
        await store.submitAction(action)

        XCTAssertTrue(store.deployHolds.isEmpty, "workspace refresh finishes before submitAction returns")
        XCTAssertEqual(store.repoCards.first?.branches.first?.circleCIBuild?.status, "running")
        XCTAssertEqual(store.liveRuns.first?.buildID, "b-hold", "approving pins a live run card instead of a static banner")
        XCTAssertEqual(store.liveRuns.first?.phase, .running)
        XCTAssertNil(store.actionMessage)
        XCTAssertNil(store.submittingBuildID)

        // Closing the popover stops live polling cleanly.
        store.updateVisibility(windowVisible: false, popoverVisible: false)
    }

    func testSubmittingCancelShowsAndAutoDismissesTransientActionMessage() async throws {
        var buildStatus = "running"
        func workspaceJSON() -> String {
            """
            {
              "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
              "projects": [{ "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "api", "repository": "https://github.com/org/api", "isWatched": true, "monitoringMode": "webhook", "followMode": "all" }],
              "preferences": { "success": true, "failure": true, "approval": true, "started": false },
              "armedBuildIds": [],
              "watchLimit": 10,
              "repositories": { "items": [{ "id": "repo-1", "name": "api", "repository": "https://github.com/org/api", "builds": [
                { "id": "b-run", "projectId": "p1", "provider": "circleci", "projectName": "api", "branch": "main",
                  "status": "\(buildStatus)", "workflowName": "test", "updatedAt": "2026-10-16T08:02:00Z" }
              ] }], "updatedAt": "2026-10-16T08:03:00Z" }
            }
            """
        }

        MacMockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/v1/workspace" { return (200, Data(workspaceJSON().utf8)) }
            if path == "/v1/builds/b-run/actions", request.httpMethod == "POST" {
                buildStatus = "canceled"
                return (202, Data(#"{"id":"act-cancel","status":"succeeded","buildId":"b-run"}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)
        store.actionMessageAutoDismissDelay = .milliseconds(50)

        let loaded = expectation(description: "Workspace loaded")
        store.presentationDidChange = { presentation in
            if !presentation.repoCards.isEmpty { loaded.fulfill() }
        }
        store.updateVisibility(windowVisible: false, popoverVisible: true)
        await fulfillment(of: [loaded], timeout: 3)
        store.presentationDidChange = nil

        let cancel = MacAction(WorkflowActionRequest(buildID: "b-run", action: .cancel), target: "api · main")
        await store.submitAction(cancel)
        XCTAssertEqual(store.actionMessage, "Cancel accepted.")

        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(store.actionMessage, "transient acceptance banner auto-dismisses")
    }

    func testDeployingPinsLiveRunResolvesPipelineTracksJobsAndStopsPollingWhenClosed() async throws {
        var actionLiveCalls = 0
        var buildSyncCalls = 0
        var resolvedInWorkspace = false
        var buildStatus = "running"

        func workspaceJSON() -> String {
            let buildsJSON = resolvedInWorkspace ? """
                [{ "id": "b-dep", "projectId": "p1", "provider": "circleci", "projectName": "support-chatbot", "branch": "feat/live",
                   "status": "\(buildStatus)", "workflowName": "devnet-manual-deploy", "environment": "devnet", "buildNumber": 88,
                   "updatedAt": "2026-10-16T08:05:00Z" }]
                """ : "[]"
            return """
            {
              "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
              "projects": [{ "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "support-chatbot", "repository": "https://github.com/org/support-chatbot", "isWatched": true, "monitoringMode": "webhook", "followMode": "all" }],
              "preferences": { "success": true, "failure": true, "approval": true, "started": false },
              "armedBuildIds": [],
              "watchLimit": 10,
              "repositories": { "items": [{ "id": "repo-1", "name": "support-chatbot", "repository": "https://github.com/org/support-chatbot", "builds": \(buildsJSON) }], "updatedAt": "2026-10-16T08:05:00Z" }
            }
            """
        }

        MacMockURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let query = request.url?.query ?? ""
            if path == "/v1/workspace" {
                return (200, Data(workspaceJSON().utf8))
            }
            if path == "/v1/projects/p1/deploy", request.httpMethod == "POST" {
                return (202, Data(#"{"id":"act-dep","status":"succeeded","pipelineId":"pipe-1","pipelineNumber":88}"#.utf8))
            }
            if path == "/v1/actions/act-dep/live" {
                actionLiveCalls += 1
                if actionLiveCalls == 1 {
                    return (200, Data(#"{"actionId":"act-dep","status":"starting","projectId":"p1","projectName":"support-chatbot","branch":"feat/live","environment":"devnet","pipelineNumber":88,"build":null}"#.utf8))
                }
                resolvedInWorkspace = true
                return (200, Data(#"{"actionId":"act-dep","status":"ready","projectId":"p1","projectName":"support-chatbot","branch":"feat/live","environment":"devnet","pipelineNumber":88,"build":{"id":"b-dep","projectId":"p1","provider":"circleci","projectName":"support-chatbot","branch":"feat/live","status":"running","environment":"devnet","buildNumber":88,"updatedAt":"2026-10-16T08:05:00Z","jobs":[{"id":"j1","name":"build-image","status":"running"}],"availableActions":["cancel"]}}"#.utf8))
            }
            if path == "/v1/builds/b-dep", query == "sync=1" {
                buildSyncCalls += 1
                if buildSyncCalls >= 2 { buildStatus = "success" }
                return (200, Data(#"{"id":"b-dep","projectId":"p1","provider":"circleci","projectName":"support-chatbot","branch":"feat/live","status":"\#(buildStatus)","environment":"devnet","buildNumber":88,"updatedAt":"2026-10-16T08:06:00Z","jobs":[{"id":"j1","name":"build-image","status":"\#(buildStatus)"}],"availableActions":["\#(buildStatus == "success" ? "retry" : "cancel")"]}"#.utf8))
            }
            return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
        }
        defer { MacMockURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)
        store.livePollOverrideInterval = .milliseconds(30)

        let loaded = expectation(description: "Initial workspace loaded")
        store.presentationDidChange = { presentation in
            if !presentation.repoCards.isEmpty { loaded.fulfill() }
        }
        store.updateVisibility(windowVisible: false, popoverVisible: true)
        await fulfillment(of: [loaded], timeout: 3)
        store.presentationDidChange = nil

        let deployAction = MacAction(
            PipelineRequest(projectID: "p1", branch: "feat/live", environment: "devnet"),
            target: "support-chatbot · feat/live · devnet",
            projectName: "support-chatbot"
        )
        await store.submitAction(deployAction)
        XCTAssertEqual(store.liveRuns.count, 1)
        XCTAssertEqual(store.liveRuns[0].phase, .starting)
        XCTAssertEqual(store.liveRuns[0].pipelineNumber, 88)

        // Wait for pipeline resolution (2 actionLive polls) + first buildDetail?sync=1 poll.
        for _ in 0..<40 where store.liveRuns.first?.buildID == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(store.liveRuns.first?.buildID, "b-dep")
        XCTAssertEqual(store.liveRuns.first?.phase, .running)

        // Close popover: polling must stop immediately (zero idle requests while closed).
        store.updateVisibility(windowVisible: false, popoverVisible: false)
        try await Task.sleep(for: .milliseconds(40))
        let countWhileClosed = buildSyncCalls
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(buildSyncCalls, countWhileClosed, "closed popover must run zero live polls")

        // Reopen popover: polling resumes immediately and stops automatically upon terminal state.
        store.updateVisibility(windowVisible: false, popoverVisible: true)
        for _ in 0..<40 where store.liveRuns.first?.phase != .succeeded {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(store.liveRuns.first?.phase, .succeeded)
        let countAfterDone = buildSyncCalls
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(buildSyncCalls, countAfterDone, "terminal live run must stop polling")
    }

    private static func deviceWorkspaceJSON(devicePolling: Bool?) -> Data {
        let field = devicePolling.map { "\"devicePolling\": \($0)," } ?? ""
        return Data("""
        {
          \(field)
          "connections": [{ "id": "c1", "provider": "circleci", "label": "octocat", "needsReconnect": false }],
          "projects": [{ "id": "p1", "connectionId": "c1", "provider": "circleci", "name": "api", "repository": null,
                         "isWatched": true, "monitoringMode": "legacy", "followMode": "all" }],
          "preferences": { "success": true, "failure": true, "approval": true, "started": false },
          "armedBuildIds": [],
          "watchLimit": 10,
          "repositories": { "items": [], "updatedAt": "2026-10-16T08:03:00Z" }
        }
        """.utf8)
    }

    func testDeviceCheckRunsOnOpeningReloadsOnChangeAndWaitsOutTheCooldownOnReopening() async throws {
        var workspaceReads = 0
        var checkBodies: [[String: String]] = []
        let checked = expectation(description: "Opening the window checks due projects")
        let reloaded = expectation(description: "A changed check reloads the workspace")
        let reopened = expectation(description: "Opening the popover reads the workspace")
        let secondCheck = expectation(description: "Reopening inside the cooldown does not check again")
        secondCheck.isInverted = true
        MacMockURLProtocol.headers = ["ETag": "\"w-1\""]
        MacMockURLProtocol.handler = { request in
            switch request.url?.path {
            case "/v1/workspace":
                workspaceReads += 1
                if workspaceReads == 2 { reloaded.fulfill() }
                if workspaceReads == 3 { reopened.fulfill() }
                return (200, Self.deviceWorkspaceJSON(devicePolling: true))
            case "/v1/monitoring/check":
                XCTAssertEqual(request.httpMethod, "POST")
                checkBodies.append(try XCTUnwrap(JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: String]))
                if checkBodies.count == 1 { checked.fulfill() } else { secondCheck.fulfill() }
                return (200, Data(#"{"changed":true}"#.utf8))
            default:
                return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
            }
        }
        defer {
            MacMockURLProtocol.handler = nil
            MacMockURLProtocol.headers = [:]
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)

        store.updateVisibility(windowVisible: true, popoverVisible: false)
        await fulfillment(of: [checked, reloaded], timeout: 3, enforceOrder: true)
        XCTAssertEqual(checkBodies, [["workspaceETag": "\"w-1\""]])

        store.updateVisibility(windowVisible: false, popoverVisible: false)
        store.updateVisibility(windowVisible: false, popoverVisible: true)
        await fulfillment(of: [reopened], timeout: 3)
        await fulfillment(of: [secondCheck], timeout: 0.3)
        XCTAssertEqual(workspaceReads, 3, "An unchanged state reads nothing more")
        store.updateVisibility(windowVisible: false, popoverVisible: false)
    }

    func testDeviceChecksNeedTheServerToAllowThem() async throws {
        let loaded = expectation(description: "Workspace read")
        let checked = expectation(description: "No device check without devicePolling")
        checked.isInverted = true
        MacMockURLProtocol.handler = { request in
            switch request.url?.path {
            case "/v1/workspace":
                loaded.fulfill()
                return (200, Self.deviceWorkspaceJSON(devicePolling: nil))
            case "/v1/monitoring/check":
                checked.fulfill()
                return (200, Data(#"{"changed":false}"#.utf8))
            default:
                return (404, Data(#"{"error":{"code":"not_found","message":"Not found"}}"#.utf8))
            }
        }
        defer { MacMockURLProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacMockURLProtocol.self]
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: URLSession(configuration: config), vault: MacStubSession())
        let store = MacStore(api: client)

        store.updateVisibility(windowVisible: true, popoverVisible: false)
        await fulfillment(of: [loaded], timeout: 3)
        await fulfillment(of: [checked], timeout: 0.3)
        store.updateVisibility(windowVisible: false, popoverVisible: false)
    }

    private static func body(of request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private struct MacStubSession: SessionStorage {
    func read() throws -> SessionTokens? { .init(accessToken: "test-access", refreshToken: "test-refresh") }
    func save(_ tokens: SessionTokens) throws {}
    func clear() throws {}
}

private final class MacMockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    static var headers: [String: String] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler?(request) ?? (500, Data())
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: Self.headers.merging(["Content-Type": "application/json"]) { current, _ in current })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
