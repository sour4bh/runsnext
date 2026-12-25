import Foundation
import RunsnextCore

public struct DeployBadgeModel: Identifiable, Equatable, Hashable {
    public let environment: DeployEnvironment
    public let isDeploying: Bool

    public var id: DeployEnvironment { environment }

    public init(environment: DeployEnvironment, isDeploying: Bool) {
        self.environment = environment
        self.isDeploying = isDeploying
    }
}

public struct DeployHoldModel: Identifiable, Equatable {
    public let build: BuildSummary
    public let environment: DeployEnvironment
    public let isSuperseded: Bool

    public var id: String { build.id }

    public init(build: BuildSummary, environment: DeployEnvironment, isSuperseded: Bool) {
        self.build = build
        self.environment = environment
        self.isSuperseded = isSuperseded
    }
}

public struct MergedBranchRow: Identifiable, Equatable {
    public let branch: String
    public let circleCIBuild: BuildSummary?
    public let vercelDeployments: [BuildSummary]
    public let deployBadges: [DeployBadgeModel]
    public let isAutoApproveArmed: Bool

    public var id: String { branch }
    public var primaryBuild: BuildSummary? { circleCIBuild ?? vercelDeployments.first }
    public var allBuilds: [BuildSummary] { (circleCIBuild.map { [$0] } ?? []) + vercelDeployments }

    public var lastRunAt: Date {
        allBuilds.map { $0.startedAt ?? $0.updatedAt }.max() ?? .distantPast
    }

    public var pullRequestNumber: Int? {
        circleCIBuild?.pullRequestNumber ?? vercelDeployments.compactMap(\.pullRequestNumber).first
    }

    public var pullRequestTitle: String? {
        circleCIBuild?.pullRequestTitle ?? vercelDeployments.compactMap(\.pullRequestTitle).first
    }

    public var pullRequestURL: URL? {
        circleCIBuild?.safePullRequestURL ?? vercelDeployments.compactMap(\.safePullRequestURL).first
    }

    public var commitSubject: String? {
        pullRequestTitle ?? circleCIBuild?.commitMessage ?? vercelDeployments.compactMap(\.commitMessage).first
    }

    public var author: String? {
        circleCIBuild?.author ?? vercelDeployments.compactMap(\.author).first
    }

    /// The author, unless it is one of the viewer's own logins.
    public func author(excluding logins: Set<String>) -> String? {
        guard let author, !logins.contains(author.lowercased()) else { return nil }
        return author
    }

    public var previewURL: URL? {
        vercelDeployments.compactMap(\.safePreviewURL).first
    }

    public var aggregateStatus: BuildStatus {
        let statuses = allBuilds.map(\.normalizedStatus)
        if statuses.contains(where: \.isPending) { return .onHold }
        if statuses.contains(where: \.isRunning) { return .running }
        if statuses.contains(where: \.isFailure) { return .failed }
        if statuses.contains(where: \.isSuccess) { return .success }
        if statuses.contains(.canceled) { return .canceled }
        return .unknown
    }

    fileprivate var attentionPriority: Int {
        if aggregateStatus.isPending { return 0 }
        if aggregateStatus.isRunning { return 1 }
        return 2
    }
}

public struct MergedRepoCardModel: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let repository: String?
    public let circleCIProject: ProjectSummary?
    public let vercelProjects: [ProjectSummary]
    public let builds: [BuildSummary]
    public let branches: [MergedBranchRow]
    /// Failed deploys that a newer deploy to the same target has replaced.
    public let supersededFailureIDs: Set<String>

    public var projects: [ProjectSummary] {
        (circleCIProject.map { [$0] } ?? []) + vercelProjects
    }

    public var primaryProject: ProjectSummary {
        circleCIProject ?? vercelProjects[0]
    }

    public var sortOrder: Int? {
        projects.compactMap(\.sortOrder).min()
    }

    public var providersLabel: String {
        var names: [String] = []
        if circleCIProject != nil { names.append(Provider.circleci.title) }
        if !vercelProjects.isEmpty { names.append(Provider.vercel.title) }
        return names.joined(separator: " + ")
    }

    public var aggregateStatus: BuildStatus {
        let statuses = branches.flatMap(\.allBuilds).filter { !supersededFailureIDs.contains($0.id) }.map(\.normalizedStatus)
        if statuses.contains(where: \.isPending) { return .onHold }
        if statuses.contains(where: \.isRunning) { return .running }
        if statuses.contains(where: \.isFailure) { return .failed }
        if statuses.contains(where: \.isSuccess) { return .success }
        if statuses.contains(.canceled) { return .canceled }
        return .unknown
    }

    public func matches(search: String, filter: BuildFilter = .all) -> Bool {
        if branches.isEmpty { return filter == .all && matchesRepo(search: search) }
        return !matchingBranches(search: search, filter: filter).isEmpty
    }

    public func matchingBranches(search: String, filter: BuildFilter = .all) -> [MergedBranchRow] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoMatches = matchesRepo(search: query)
        return branches.filter { row in
            let matchesFilter = filter == .all || row.allBuilds.contains { filter.includes($0) }
            guard matchesFilter else { return false }
            if repoMatches { return true }
            return row.branch.localizedCaseInsensitiveContains(query)
                || (row.commitSubject?.localizedCaseInsensitiveContains(query) ?? false)
                || (row.author?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func matchesRepo(search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let fields = [title, repository ?? "", providersLabel] + projects.map(\.name)
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

public struct WorkspacePresentation: Equatable {
    public static let empty = WorkspacePresentation(repoCards: [], deployHolds: [], attentionRuns: [], recentRuns: [])

    public let repoCards: [MergedRepoCardModel]
    public let deployHolds: [DeployHoldModel]
    public let attentionRuns: [BuildSummary]
    public let recentRuns: [BuildSummary]

    public init(
        repoCards: [MergedRepoCardModel],
        deployHolds: [DeployHoldModel],
        attentionRuns: [BuildSummary],
        recentRuns: [BuildSummary]
    ) {
        self.repoCards = repoCards
        self.deployHolds = deployHolds
        self.attentionRuns = attentionRuns
        self.recentRuns = recentRuns
    }

    public var hasPendingApproval: Bool {
        attentionRuns.contains { $0.normalizedStatus.isPending }
    }

    public var hasActiveBuilds: Bool {
        repoCards.contains { card in
            card.branches.contains { row in
                row.allBuilds.contains { $0.normalizedStatus.isRunning }
            }
        }
    }

    public static func build(
        projects: [ProjectSummary],
        builds: [BuildSummary],
        armedBuildIDs: Set<String> = [],
        productionBranches: [String]
    ) -> WorkspacePresentation {
        let watched = projects.filter(\.isWatched)
        let buildsByProject = Dictionary(grouping: builds, by: \.projectId)

        var groups: [String: [ProjectSummary]] = [:]
        var order: [String] = []
        for project in watched {
            let key = normalizedRepoKey(project.repository) ?? "project:\(project.id)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(project)
        }

        var cards: [MergedRepoCardModel] = []
        var rawHolds: [DeployHoldModel] = []
        var latestBranchBuilds: [BuildSummary] = []
        var supersededFailureIDs: Set<String> = []

        for key in order {
            let members = groups[key] ?? []
            let circleProjects = members.filter { $0.provider == .circleci }
            let vercelProjects = members.filter { $0.provider == .vercel }
            // If multiple CircleCI projects share a repo URL (e.g. separate connections), keep each separate;
            // otherwise merge CircleCI + Vercel into one unified repository card.
            let cardClusters: [(id: String, circle: ProjectSummary?, vercel: [ProjectSummary])]
            if circleProjects.count > 1 {
                cardClusters = circleProjects.enumerated().map { idx, circle in
                    ("\(key):\(circle.id)", circle, idx == 0 ? vercelProjects : [])
                }
            } else {
                cardClusters = [(key, circleProjects.first, vercelProjects)]
            }

            for cluster in cardClusters {
                let clusterProjects = (cluster.circle.map { [$0] } ?? []) + cluster.vercel
                let clusterBuilds = clusterProjects.flatMap { project in
                    (buildsByProject[project.id] ?? []).filter { $0.provider == project.provider }
                }.sorted(by: latestFirst)

                let circleBuilds = clusterBuilds.filter { $0.provider == .circleci }
                let vercelBuilds = clusterBuilds.filter { $0.provider == .vercel }

                // Compute live/deploying branch badges per DeployEnvironment for this repo.
                var badgesByBranch: [String: [DeployBadgeModel]] = [:]
                for env in DeployEnvironment.allCases {
                    let envBuilds = circleBuilds.filter { $0.deployEnvironment(productionBranches: productionBranches) == env }
                    if let active = envBuilds.first(where: { $0.normalizedStatus.isRunning }) {
                        badgesByBranch[active.branch, default: []].append(DeployBadgeModel(environment: env, isDeploying: true))
                    } else if let live = envBuilds.first(where: { $0.normalizedStatus.isSuccess }) {
                        badgesByBranch[live.branch, default: []].append(DeployBadgeModel(environment: env, isDeploying: false))
                    }
                }

                // Detect quiet deploy holds and check whether a newer build exists on the same branch.
                let latestCircleByBranch = Dictionary(grouping: circleBuilds, by: \.branch).mapValues { $0[0] }
                for build in circleBuilds where build.isDeployHold(productionBranches: productionBranches) {
                    guard let env = build.deployEnvironment(productionBranches: productionBranches) else { continue }
                    let newest = latestCircleByBranch[build.branch]
                    let isSuperseded = newest != nil && newest?.id != build.id &&
                        ((newest!.startedAt ?? newest!.updatedAt) > (build.startedAt ?? build.updatedAt))
                    rawHolds.append(DeployHoldModel(build: build, environment: env, isSuperseded: isSuperseded))
                }

                let superseded = supersededDeployFailures(circleBuilds, productionBranches: productionBranches)
                supersededFailureIDs.formUnion(superseded)

                // Group branches across both CircleCI and Vercel.
                let allBranchNames = Set(circleBuilds.map(\.branch)).union(vercelBuilds.map(\.branch))
                let vercelByBranch = Dictionary(grouping: vercelBuilds, by: \.branch)
                let rows: [MergedBranchRow] = allBranchNames.map { branch in
                    let circleBuild = latestCircleByBranch[branch]
                    // Keep newest Vercel deployment per (projectId, environment) on this branch.
                    let branchVercel = deduplicateVercel(vercelByBranch[branch] ?? [])
                    let armed = circleBuild.map { armedBuildIDs.contains($0.id) || $0.autoApproveArmed == true } ?? false
                    return MergedBranchRow(
                        branch: branch,
                        circleCIBuild: circleBuild,
                        vercelDeployments: branchVercel,
                        deployBadges: badgesByBranch[branch] ?? [],
                        isAutoApproveArmed: armed
                    )
                }.sorted { lhs, rhs in
                    if lhs.attentionPriority != rhs.attentionPriority { return lhs.attentionPriority < rhs.attentionPriority }
                    if lhs.lastRunAt != rhs.lastRunAt { return lhs.lastRunAt > rhs.lastRunAt }
                    return lhs.branch < rhs.branch
                }

                for row in rows {
                    latestBranchBuilds.append(contentsOf: row.allBuilds)
                }

                let title = cluster.circle?.name ?? cluster.vercel.first?.name ?? ""
                let repository = cluster.circle?.repository ?? cluster.vercel.first?.repository
                cards.append(MergedRepoCardModel(
                    id: cluster.id,
                    title: title,
                    repository: repository,
                    circleCIProject: cluster.circle,
                    vercelProjects: cluster.vercel,
                    builds: clusterBuilds,
                    branches: rows,
                    supersededFailureIDs: superseded
                ))
            }
        }

        cards.sort { lhs, rhs in
            switch (lhs.sortOrder, rhs.sortOrder) {
            case let (l?, r?) where l != r: return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            default:
                let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
            }
        }

        // Deduplicate deploy holds to the newest per (projectId, branch, environment).
        let deployHolds = deduplicateDeployHolds(rawHolds)
        let deployHoldIDs = Set(deployHolds.map(\.id))

        let attention = latestBranchBuilds.filter { build in
            guard !deployHoldIDs.contains(build.id), !supersededFailureIDs.contains(build.id) else { return false }
            return build.normalizedStatus.isPending || build.normalizedStatus.isFailure
        }.sorted { left, right in
            let leftPending = left.normalizedStatus.isPending
            let rightPending = right.normalizedStatus.isPending
            if leftPending != rightPending { return leftPending }
            return left.updatedAt == right.updatedAt ? left.id < right.id : left.updatedAt > right.updatedAt
        }

        let attentionIDs = Set(attention.map(\.id)).union(deployHoldIDs)
        let recent = latestBranchBuilds
            .filter { !attentionIDs.contains($0.id) }
            .sorted { lhs, rhs in
                lhs.updatedAt == rhs.updatedAt ? lhs.id < rhs.id : lhs.updatedAt > rhs.updatedAt
            }

        return WorkspacePresentation(
            repoCards: cards,
            deployHolds: deployHolds,
            attentionRuns: attention,
            recentRuns: recent
        )
    }

    public static func reorderedProjectIDs(from cards: [MergedRepoCardModel]) -> [String] {
        cards.flatMap { $0.projects.map(\.id) }
    }

    public static func applyingOrder(_ projectIDs: [String], to projects: [ProjectSummary]) -> [ProjectSummary] {
        let rank = Dictionary(uniqueKeysWithValues: projectIDs.enumerated().map { ($1, $0) })
        return projects.map { project in
            var copy = project
            if let index = rank[project.id] {
                copy.sortOrder = index
            }
            return copy
        }
    }

    public static func movingCard(_ cardID: String, to destinationID: String, in cards: [MergedRepoCardModel]) -> [MergedRepoCardModel] {
        guard cardID != destinationID,
              let from = cards.firstIndex(where: { $0.id == cardID }),
              let to = cards.firstIndex(where: { $0.id == destinationID }) else { return cards }
        var updated = cards
        let moved = updated.remove(at: from)
        updated.insert(moved, at: to)
        return updated
    }

    public static func movingCard(_ cardID: String, by offset: Int, in cards: [MergedRepoCardModel]) -> [MergedRepoCardModel] {
        guard offset != 0, let from = cards.firstIndex(where: { $0.id == cardID }) else { return cards }
        let target = from + offset
        guard cards.indices.contains(target) else { return cards }
        var updated = cards
        let moved = updated.remove(at: from)
        updated.insert(moved, at: target)
        return updated
    }

    public static func movingCardToTop(_ cardID: String, in cards: [MergedRepoCardModel]) -> [MergedRepoCardModel] {
        guard let from = cards.firstIndex(where: { $0.id == cardID }), from > 0 else { return cards }
        var updated = cards
        let moved = updated.remove(at: from)
        updated.insert(moved, at: 0)
        return updated
    }

    public static func normalizedRepoKey(_ repository: String?) -> String? {
        guard let raw = repository?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        var normalized = raw.lowercased()
        if normalized.hasSuffix(".git") { normalized = String(normalized.dropLast(4)) }
        while normalized.hasSuffix("/") { normalized = String(normalized.dropLast()) }
        if let range = normalized.range(of: "://") {
            normalized = String(normalized[range.upperBound...])
        }
        return normalized.isEmpty ? nil : normalized
    }

    private static func deduplicateVercel(_ deployments: [BuildSummary]) -> [BuildSummary] {
        var seen = Set<String>()
        var kept: [BuildSummary] = []
        for deployment in deployments.sorted(by: latestFirst) {
            let key = "\(deployment.projectId)#\(deployment.environment ?? "preview")"
            if seen.insert(key).inserted { kept.append(deployment) }
        }
        return kept
    }

    /// Branches share a deploy target, so a failed deploy is history once a newer deploy to that
    /// target has run or started, whichever branch it came from. Expects one project's builds, newest first.
    private static func supersededDeployFailures(_ builds: [BuildSummary], productionBranches: [String]) -> Set<String> {
        var replaced: Set<String> = []
        var superseded: Set<String> = []
        for build in builds {
            guard let target = build.deployTarget(productionBranches: productionBranches) else { continue }
            let status = build.normalizedStatus
            if status.isFailure, replaced.contains(target) { superseded.insert(build.id) }
            if status.isSuccess || status.isFailure || status.isRunning { replaced.insert(target) }
        }
        return superseded
    }

    private static func deduplicateDeployHolds(_ holds: [DeployHoldModel]) -> [DeployHoldModel] {
        var newestByKey: [String: DeployHoldModel] = [:]
        for hold in holds {
            let key = "\(hold.build.projectId)#\(hold.build.branch)#\(hold.environment.rawValue)"
            if let existing = newestByKey[key] {
                let lhsDate = hold.build.startedAt ?? hold.build.updatedAt
                let rhsDate = existing.build.startedAt ?? existing.build.updatedAt
                if lhsDate > rhsDate || (lhsDate == rhsDate && hold.build.id > existing.build.id) {
                    newestByKey[key] = hold
                }
            } else {
                newestByKey[key] = hold
            }
        }
        return newestByKey.values.sorted { lhs, rhs in
            let lDate = lhs.build.startedAt ?? lhs.build.updatedAt
            let rDate = rhs.build.startedAt ?? rhs.build.updatedAt
            return lDate == rDate ? lhs.id < rhs.id : lDate > rDate
        }
    }

    private static func latestFirst(_ lhs: BuildSummary, _ rhs: BuildSummary) -> Bool {
        let leftDate = lhs.startedAt ?? lhs.updatedAt
        let rightDate = rhs.startedAt ?? rhs.updatedAt
        return leftDate == rightDate ? lhs.id < rhs.id : leftDate > rightDate
    }
}
