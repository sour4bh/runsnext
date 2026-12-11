import Foundation
import RunsnextClient
import RunsnextCore
import XCTest

final class LiveRunTests: XCTestCase {
    func testLiveRunLifecycleTransitionsProgressAndAdaptivePollIntervals() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var run = LiveRun.starting(
            actionID: "act-1",
            projectID: "p-1",
            projectName: "support-chatbot",
            branch: "feat/live-view",
            environment: "devnet",
            pipelineNumber: 42,
            origin: .deploy,
            now: start
        )
        XCTAssertEqual(run.phase, .starting)
        XCTAssertTrue(run.isActive)
        XCTAssertTrue(run.needsActionResolution)
        XCTAssertEqual(run.statusHeadline, "Starting pipeline #42…")
        XCTAssertEqual(run.deployEnvironment(productionBranches: ["main"]), .devnet)
        XCTAssertEqual(run.nextPollInterval(now: start.addingTimeInterval(10)), 2)
        XCTAssertEqual(run.nextPollInterval(now: start.addingTimeInterval(70)), 5)

        let runningDetail = BuildDetail(
            summary: BuildSummary(
                id: "b-1", projectId: "p-1", provider: .circleci, projectName: "support-chatbot",
                branch: "feat/live-view", status: "running", commit: nil, author: nil,
                startedAt: start, finishedAt: nil, updatedAt: start, url: "https://app.circleci.com/pipelines/1",
                environment: "devnet", buildNumber: 42
            ),
            jobs: [
                BuildJob(id: "j1", name: "build-image", status: "success", approvalRequestId: nil),
                BuildJob(id: "j2", name: "deploy-devnet", status: "running", approvalRequestId: nil),
                BuildJob(id: "j3", name: "smoke-test", status: "queued", approvalRequestId: nil),
            ],
            availableActions: ["cancel"]
        )
        let resolved = run.apply(
            live: ActionLiveResponse(
                actionId: "act-1", status: "ready", projectId: "p-1", projectName: "support-chatbot",
                branch: "feat/live-view", environment: "devnet", pipelineNumber: 42, build: runningDetail
            ),
            now: start.addingTimeInterval(3)
        )
        XCTAssertTrue(resolved)
        XCTAssertEqual(run.buildID, "b-1")
        XCTAssertFalse(run.needsActionResolution)
        XCTAssertEqual(run.phase, .running)
        XCTAssertEqual(run.completedJobCount, 1)
        XCTAssertEqual(run.totalJobCount, 3)
        XCTAssertEqual(run.progressFraction ?? 0, 1.0 / 3.0, accuracy: 0.001)
        XCTAssertEqual(run.statusHeadline, "Running deploy-devnet · 1 of 3")
        XCTAssertEqual(run.nextPollInterval(now: start.addingTimeInterval(30)), 5)
        XCTAssertEqual(run.nextPollInterval(now: start.addingTimeInterval(400)), 10)

        let gateDetail = BuildDetail(
            summary: BuildSummary(
                id: "b-1", projectId: "p-1", provider: .circleci, projectName: "support-chatbot",
                branch: "feat/live-view", status: "approval", commit: nil, author: nil,
                startedAt: start, finishedAt: nil, updatedAt: start.addingTimeInterval(60),
                url: "https://app.circleci.com/pipelines/1", environment: "devnet", buildNumber: 42
            ),
            jobs: [
                BuildJob(id: "j1", name: "build-image", status: "success", approvalRequestId: nil),
                BuildJob(id: "j2", name: "approve-prod", status: "approval", approvalRequestId: "req-9"),
            ],
            availableActions: ["approve", "cancel"]
        )
        XCTAssertTrue(run.apply(detail: gateDetail, now: start.addingTimeInterval(60)))
        XCTAssertEqual(run.phase, .awaitingApproval)
        XCTAssertEqual(run.openApprovalJob?.approvalRequestId, "req-9")
        XCTAssertEqual(run.statusHeadline, "Needs approval · approve-prod")

        let finishedDetail = BuildDetail(
            summary: BuildSummary(
                id: "b-1", projectId: "p-1", provider: .circleci, projectName: "support-chatbot",
                branch: "feat/live-view", status: "success", commit: nil, author: nil,
                startedAt: start, finishedAt: start.addingTimeInterval(135), updatedAt: start.addingTimeInterval(135),
                url: "https://app.circleci.com/pipelines/1", environment: "devnet", buildNumber: 42
            ),
            jobs: [
                BuildJob(id: "j1", name: "build-image", status: "success", approvalRequestId: nil),
                BuildJob(id: "j2", name: "approve-prod", status: "success", approvalRequestId: "req-9"),
            ],
            availableActions: ["retry"]
        )
        XCTAssertTrue(run.apply(detail: finishedDetail, now: start.addingTimeInterval(135)))
        XCTAssertEqual(run.phase, .succeeded)
        XCTAssertFalse(run.isActive)
        XCTAssertEqual(run.statusHeadline, "Succeeded in 2m 15s")
        XCTAssertNil(run.nextPollInterval(now: start.addingTimeInterval(140)))
    }

    func testUpsertDeduplicatesByBuildOrActionAndCollapsesOlderRuns() {
        var runs: [LiveRun] = []
        let first = LiveRun.starting(actionID: "a-1", projectID: "p-1", projectName: "api", branch: "main", origin: .deploy)
        let second = LiveRun.starting(actionID: "a-2", projectID: "p-2", projectName: "web", branch: "dev", origin: .deploy)
        LiveRun.upsert(first, into: &runs)
        LiveRun.upsert(second, into: &runs)
        XCTAssertEqual(runs.map(\.id), ["action:a-2", "action:a-1"])
        XCTAssertEqual(runs.map(\.isExpanded), [true, false])

        let duplicate = LiveRun.starting(actionID: "a-1", projectID: "p-1", projectName: "api", branch: "main", pipelineNumber: 9, origin: .deploy)
        LiveRun.upsert(duplicate, into: &runs)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs.first?.id, "action:a-1")
        XCTAssertEqual(runs.first?.pipelineNumber, 9)
        XCTAssertEqual(runs.map(\.isExpanded), [true, false])
    }

    func testActionAndActionLiveDecodeLegacyAndExtendedPayloads() throws {
        let legacy = try APIJSON.decoder().decode(ActionResponse.self, from: Data(#"{"id":"a1","status":"succeeded"}"#.utf8))
        XCTAssertEqual(legacy, ActionResponse(id: "a1", status: "succeeded"))

        let extended = try APIJSON.decoder().decode(
            ActionResponse.self,
            from: Data(#"{"id":"a2","status":"succeeded","buildId":"b1","pipelineId":"p1","pipelineNumber":55}"#.utf8)
        )
        XCTAssertEqual(extended.buildId, "b1")
        XCTAssertEqual(extended.pipelineId, "p1")
        XCTAssertEqual(extended.pipelineNumber, 55)

        let live = try APIJSON.decoder().decode(
            ActionLiveResponse.self,
            from: Data(#"{"actionId":"a2","status":"starting","projectId":"proj-1","projectName":"api","branch":"main","environment":"devnet","pipelineNumber":55,"build":null}"#.utf8)
        )
        XCTAssertEqual(live.status, "starting")
        XCTAssertNil(live.build)
        XCTAssertEqual(live.environment, "devnet")
    }
}
