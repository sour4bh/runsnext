import Foundation
import RunsnextClient
import XCTest
@testable import RunsnextMac

@MainActor
final class MenuBarIconTests: XCTestCase {
    func testStatusCountsApprovalsFailuresAndRunningBuildsFromTheDemoWorkspace() {
        // The demo fixture has one approval (Web release/1.4), one failure (Web fix/navigation)
        // and one running build (API feat/faster-pipelines).
        let dataset = DemoData.dataset(.demo)
        let presentation = WorkspacePresentation.build(projects: dataset.projects,
                                                       builds: dataset.repositories.flatMap(\.builds),
                                                       productionBranches: ProductionBranches.defaults)

        XCTAssertEqual(MenuBarStatus(presentation), MenuBarStatus(approvals: 1, failures: 1, running: 1))
    }

    func testOnlyTheCountsStyleShowsTextAndItNamesEveryStateWithWhatNeedsYouFirst() {
        let everything = MenuBarStatus(approvals: 1, failures: 2, running: 3)

        XCTAssertEqual(MenuBarIconRenderer.title(.minimal, everything), "")
        XCTAssertEqual(MenuBarIconRenderer.title(.status, everything), "")
        XCTAssertEqual(MenuBarIconRenderer.title(.counts, everything), "1 approval · 2 failed · 3 running")
        XCTAssertEqual(MenuBarIconRenderer.title(.counts, MenuBarStatus(failures: 1, running: 2)), "1 failed · 2 running")
        XCTAssertEqual(MenuBarIconRenderer.title(.counts, MenuBarStatus(approvals: 2)), "2 approvals")
        XCTAssertEqual(MenuBarIconRenderer.title(.counts, MenuBarStatus(running: 3)), "3 running")
        XCTAssertEqual(MenuBarIconRenderer.title(.counts, MenuBarStatus()), "")
    }

    func testSpokenSummaryNamesEveryStateEvenWhenTheIconShowsOne() {
        XCTAssertEqual(MenuBarStatus().spokenSummary, "runsnext")
        XCTAssertEqual(MenuBarStatus(approvals: 1, failures: 2, running: 3).spokenSummary,
                       "runsnext — 1 approval waiting, 2 failed, 3 running")
    }

    func testChosenStyleIsSavedAndRestored() throws {
        let suite = "runsnext.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacStore(defaults: defaults)
        XCTAssertEqual(store.menuBarIconStyle, .status)
        var changes = 0
        store.menuBarIconStyleDidChange = { changes += 1 }

        store.menuBarIconStyle = .counts
        store.menuBarIconStyle = .counts

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(MacStore(defaults: defaults).menuBarIconStyle, .counts)
    }
}
