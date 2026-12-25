import RunsnextCore
import XCTest
@testable import RunsnextClient

final class ParityPresentationTests: XCTestCase {
    private func project(
        id: String,
        provider: Provider = .circleci,
        name: String,
        repository: String? = "https://github.com/org/app",
        watched: Bool = true,
        followMode: ProjectFollowMode = .all
    ) -> ProjectSummary {
        ProjectSummary(
            id: id, connectionId: "conn-\(provider.rawValue)", provider: provider,
            name: name, repository: repository, isWatched: watched,
            monitoringMode: .webhook, followMode: followMode
        )
    }

    private func build(
        id: String,
        projectId: String,
        provider: Provider = .circleci,
        projectName: String = "app",
        branch: String = "main",
        status: String = "success",
        started: TimeInterval = 100,
        updated: TimeInterval? = nil,
        workflowName: String? = nil,
        environment: String? = nil,
        commitMessage: String? = nil,
        prNumber: Int? = nil,
        prURL: String? = nil,
        previewURL: String? = nil
    ) -> BuildSummary {
        BuildSummary(
            id: id, projectId: projectId, provider: provider, projectName: projectName,
            branch: branch, status: status, commit: "abc1234", author: "octocat",
            startedAt: Date(timeIntervalSince1970: started), finishedAt: nil,
            updatedAt: Date(timeIntervalSince1970: updated ?? started),
            url: "https://app.circleci.com/pipelines/gh/org/app/1",
            environment: environment, commitMessage: commitMessage, workflowName: workflowName,
            pullRequestNumber: prNumber, pullRequestUrl: prURL, previewUrl: previewURL
        )
    }

    func testMergesCircleCIAndVercelByNormalizedRepositoryAndPreservesBranchUnion() {
        let circle = project(id: "c1", provider: .circleci, name: "app", repository: "https://github.com/org/app.git")
        let vercel = project(id: "v1", provider: .vercel, name: "app-web", repository: "https://github.com/org/app/")
        let presentation = WorkspacePresentation.build(projects: [circle, vercel], builds: [
            build(id: "b1", projectId: "c1", provider: .circleci, branch: "feat/pay", status: "running", started: 200,
                  commitMessage: "Add payments", prNumber: 42, prURL: "https://github.com/org/app/pull/42"),
            build(id: "d1", projectId: "v1", provider: .vercel, projectName: "app-web", branch: "feat/pay", status: "success",
                  started: 210, environment: "preview", previewURL: "https://app-git-feat-pay.vercel.app"),
            build(id: "d2", projectId: "v1", provider: .vercel, projectName: "app-web", branch: "docs-only", status: "success",
                  started: 150, environment: "preview"),
        ], armedBuildIDs: ["b1"], productionBranches: ProductionBranches.defaults)

        XCTAssertEqual(presentation.repoCards.count, 1)
        let card = presentation.repoCards[0]
        XCTAssertEqual(card.title, "app")
        XCTAssertEqual(card.providersLabel, "CircleCI + Vercel")
        XCTAssertEqual(card.branches.map(\.branch), ["feat/pay", "docs-only"])
        XCTAssertEqual(card.branches[0].circleCIBuild?.id, "b1")
        XCTAssertEqual(card.branches[0].vercelDeployments.map(\.id), ["d1"])
        XCTAssertEqual(card.branches[0].pullRequestNumber, 42)
        XCTAssertEqual(card.branches[0].previewURL?.absoluteString, "https://app-git-feat-pay.vercel.app")
        XCTAssertTrue(card.branches[0].isAutoApproveArmed)
        XCTAssertTrue(presentation.hasActiveBuilds)
    }

    func testSeparatesDeployHoldsFromRegularAttentionAndMarksSupersededHolds() {
        let circle = project(id: "c1", provider: .circleci, name: "api")
        let presentation = WorkspacePresentation.build(projects: [circle], builds: [
            build(id: "hold-old", projectId: "c1", branch: "feat/a", status: "approval", started: 100, workflowName: "devnet-manual-deploy"),
            build(id: "newer-on-a", projectId: "c1", branch: "feat/a", status: "running", started: 200, workflowName: "test"),
            build(id: "regular-approval", projectId: "c1", branch: "release", status: "approval", started: 150, workflowName: "release-pipeline"),
            build(id: "live-devnet", projectId: "c1", branch: "feat/live", status: "success", started: 300, workflowName: "devnet-manual-deploy"),
        ], productionBranches: ProductionBranches.defaults)

        XCTAssertEqual(presentation.deployHolds.count, 1)
        XCTAssertEqual(presentation.deployHolds[0].build.id, "hold-old")
        XCTAssertEqual(presentation.deployHolds[0].environment, .devnet)
        XCTAssertTrue(presentation.deployHolds[0].isSuperseded)

        XCTAssertEqual(presentation.attentionRuns.map(\.id), ["regular-approval"])
        XCTAssertTrue(presentation.hasPendingApproval)

        let liveRow = presentation.repoCards[0].branches.first { $0.branch == "feat/live" }
        XCTAssertEqual(liveRow?.deployBadges, [DeployBadgeModel(environment: .devnet, isDeploying: false)])
    }

    func testAFailedDeployNeedsAttentionOnlyWhileItIsTheLatestDeployToItsTarget() {
        let docs = project(id: "c1", name: "docs"), api = project(id: "c2", name: "api", repository: "https://github.com/org/api")
        func present(_ builds: [BuildSummary]) -> WorkspacePresentation {
            WorkspacePresentation.build(projects: [docs, api], builds: builds, productionBranches: ProductionBranches.defaults)
        }
        let failed = build(id: "old", projectId: "c1", branch: "feat/banner", status: "failed", started: 100, workflowName: "deploy-devnet")
        XCTAssertEqual(present([failed]).attentionRuns.map(\.id), ["old"])

        // A newer deploy from another branch replaced it, whether it passed or is still running.
        for status in ["success", "running"] {
            let replaced = present([failed, build(id: "new", projectId: "c1", branch: "develop", status: status, started: 200, workflowName: "deploy-devnet")])
            XCTAssertEqual(replaced.attentionRuns.map(\.id), [], status)
            XCTAssertEqual(replaced.recentRuns.map(\.id), ["new", "old"], status)
            XCTAssertEqual(replaced.repoCards.first { $0.title == "docs" }?.aggregateStatus, BuildStatus(from: status))
        }
        // When the newer deploy failed too, only that one counts.
        XCTAssertEqual(present([failed, build(id: "new", projectId: "c1", branch: "develop", status: "failed", started: 200, workflowName: "deploy-devnet")])
            .attentionRuns.map(\.id), ["new"])
        // A canceled run deployed nothing, and another workflow or project is another target.
        for other in [
            build(id: "x", projectId: "c1", branch: "develop", status: "canceled", started: 200, workflowName: "deploy-devnet"),
            build(id: "x", projectId: "c1", branch: "main", status: "success", started: 200, workflowName: "deploy-prod"),
            build(id: "x", projectId: "c2", branch: "develop", status: "success", started: 200, workflowName: "deploy-devnet"),
        ] {
            XCTAssertEqual(present([failed, other]).attentionRuns.map(\.id), ["old"])
        }
    }

    func testANewerRunElsewhereDoesNotReplaceAFailedTestOrAFailedProductionDeploy() {
        let circle = project(id: "c1", name: "api")
        let presentation = WorkspacePresentation.build(projects: [circle], builds: [
            build(id: "test-failed", projectId: "c1", branch: "feat/a", status: "failed", started: 110, workflowName: "test"),
            build(id: "test-passed", projectId: "c1", branch: "feat/b", status: "success", started: 200, workflowName: "test"),
            build(id: "prod-failed", projectId: "c1", branch: "main", status: "failed", started: 100, workflowName: "build-and-deploy"),
            build(id: "devnet-live", projectId: "c1", branch: "develop", status: "success", started: 300, workflowName: "build-and-deploy"),
        ], productionBranches: ProductionBranches.defaults)

        XCTAssertEqual(presentation.attentionRuns.map(\.id), ["test-failed", "prod-failed"])
    }

    func testBuildAndDeployOnACustomProductionBranchIsNeitherADevnetBadgeNorAHold() {
        let circle = project(id: "c1", provider: .circleci, name: "api")
        let builds = [
            build(id: "release-hold", projectId: "c1", branch: "release/2.4", status: "approval", started: 400, workflowName: "build-and-deploy"),
            build(id: "trunk-live", projectId: "c1", branch: "Trunk", status: "success", started: 300, workflowName: "build-and-deploy"),
            build(id: "feature-live", projectId: "c1", branch: "feat/x", status: "success", started: 200, workflowName: "build-and-deploy"),
            build(id: "main-hold", projectId: "c1", branch: "main", status: "approval", started: 100, workflowName: "build-and-deploy"),
        ]

        // With the defaults, release/2.4 and trunk are devnet deploys; main is production.
        let defaults = WorkspacePresentation.build(projects: [circle], builds: builds, productionBranches: ProductionBranches.defaults)
        XCTAssertEqual(defaults.deployHolds.map(\.build.id), ["release-hold"])
        XCTAssertEqual(defaults.attentionRuns.map(\.id), ["main-hold"])
        XCTAssertEqual(defaults.repoCards[0].branches.first { $0.branch == "Trunk" }?.deployBadges,
                       [DeployBadgeModel(environment: .devnet, isDeploying: false)])

        // With trunk and release/* as production, those runs ship to production and main is a devnet deploy.
        let custom = WorkspacePresentation.build(projects: [circle], builds: builds, productionBranches: ["trunk", "release/*"])
        XCTAssertEqual(custom.deployHolds.map(\.build.id), ["main-hold"])
        XCTAssertEqual(custom.deployHolds.first?.environment, .devnet)
        XCTAssertEqual(custom.attentionRuns.map(\.id), ["release-hold"])
        let badges = Dictionary(uniqueKeysWithValues: custom.repoCards[0].branches.map { ($0.branch, $0.deployBadges) })
        XCTAssertEqual(badges["Trunk"], [])
        XCTAssertEqual(badges["release/2.4"], [])
        XCTAssertEqual(badges["feat/x"], [DeployBadgeModel(environment: .devnet, isDeploying: false)])
    }

    func testProductionBranchesOnlyChangeBuildAndDeployRuns() {
        let manual = build(id: "m", projectId: "c1", branch: "main", status: "approval", workflowName: "devnet-manual-deploy")
        let sigma = build(id: "s", projectId: "c1", branch: "release/1", status: "approval", workflowName: "sigma-manual-deploy")
        let explicit = build(id: "e", projectId: "c1", branch: "release/1", status: "approval", workflowName: "build-and-deploy",
                             environment: "devnet")
        let wildcard = ["*"]
        XCTAssertEqual(manual.deployEnvironment(productionBranches: wildcard), .devnet)
        XCTAssertEqual(sigma.deployEnvironment(productionBranches: wildcard), .sigma)
        XCTAssertNil(explicit.deployEnvironment(productionBranches: ["release/*"]))
        XCTAssertFalse(explicit.isDeployHold(productionBranches: ["release/*"]))
        XCTAssertEqual(explicit.deployEnvironment(productionBranches: ["main"]), .devnet)
        XCTAssertTrue(explicit.isDeployHold(productionBranches: ["main"]))
        XCTAssertNil(build(id: "v", projectId: "v1", provider: .vercel, branch: "feat", workflowName: "build-and-deploy")
            .deployEnvironment(productionBranches: []))
    }

    func testSafeLinkAcceptsOnlyRunsnextScheme() {
        XCTAssertEqual(SafeLink.buildID(URL(string: "runsnext://build?id=abc-123")!), "abc-123")
        XCTAssertNil(SafeLink.buildID(URL(string: "buildnotifier://build?id=abc-123")!))
        XCTAssertEqual(SafeLink.build("abc-123").scheme, "runsnext")
    }

    func testWorkspacePresentationHonorsSortOrderAndReorderHelpers() {
        let projects = [
            ProjectSummary(id: "p-alpha", connectionId: "c1", provider: .circleci, name: "alpha", repository: "https://github.com/org/alpha", isWatched: true, sortOrder: 2),
            ProjectSummary(id: "p-beta", connectionId: "c1", provider: .circleci, name: "beta", repository: "https://github.com/org/beta", isWatched: true, sortOrder: 0),
            ProjectSummary(id: "p-beta-v", connectionId: "c2", provider: .vercel, name: "beta-web", repository: "https://github.com/org/beta", isWatched: true, sortOrder: 1),
            ProjectSummary(id: "p-gamma", connectionId: "c1", provider: .circleci, name: "gamma", repository: "https://github.com/org/gamma", isWatched: true),
        ]
        let presentation = WorkspacePresentation.build(projects: projects, builds: [], productionBranches: ProductionBranches.defaults)
        XCTAssertEqual(presentation.repoCards.map(\.title), ["beta", "alpha", "gamma"])

        let movedTop = WorkspacePresentation.movingCardToTop(presentation.repoCards[2].id, in: presentation.repoCards)
        XCTAssertEqual(movedTop.map(\.title), ["gamma", "beta", "alpha"])

        let movedUp = WorkspacePresentation.movingCard(movedTop[2].id, by: -1, in: movedTop)
        XCTAssertEqual(movedUp.map(\.title), ["gamma", "alpha", "beta"])

        let ids = WorkspacePresentation.reorderedProjectIDs(from: movedUp)
        XCTAssertEqual(ids, ["p-gamma", "p-alpha", "p-beta", "p-beta-v"])

        let applied = WorkspacePresentation.applyingOrder(ids, to: projects)
        let rebuilt = WorkspacePresentation.build(projects: applied, builds: [], productionBranches: ProductionBranches.defaults)
        XCTAssertEqual(rebuilt.repoCards.map(\.title), ["gamma", "alpha", "beta"])
    }
}
