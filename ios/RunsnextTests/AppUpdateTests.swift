import StoreKit
import XCTest
@testable import RunsnextClient

@MainActor
final class AppUpdateTests: XCTestCase {
    private let versions = AppVersionsResponse(appStoreID: "6840628596", ios: .init(latestVersion: "1.0.2"), macos: .init(latestVersion: "1.0.1"))
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() async throws {
        suite = "AppUpdateTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    func testVersionsCompareNumberByNumber() throws {
        let v = { (text: String) in try XCTUnwrap(AppVersion(text)) }
        XCTAssertLessThan(try v("1.0.9"), try v("1.0.10"))
        XCTAssertLessThan(try v("1.9.9"), try v("2"))
        XCTAssertEqual(try v("1.0"), try v("1.0.0"))
        XCTAssertFalse(try v("1.0.0") < v("1"))
        for invalid in ["", "1..0", "v1.0", "1.0-beta", " 1.0", "1.0."] {
            XCTAssertNil(AppVersion(invalid), invalid)
        }
    }

    func testAnAppStoreCopyOpensItsPlatformsStorePage() throws {
        let phone = try XCTUnwrap(AppUpdatePolicy.update(installed: "1.0.0", versions: versions, platform: .iOS, distribution: .appStore))
        XCTAssertEqual(phone.version, "1.0.2")
        XCTAssertEqual(phone.destination.absoluteString, "itms-apps://apps.apple.com/app/id6840628596")
        let mac = try XCTUnwrap(AppUpdatePolicy.update(installed: "1.0.0", versions: versions, platform: .macOS, distribution: .appStore))
        XCTAssertEqual(mac.version, "1.0.1")
        XCTAssertEqual(mac.destination.absoluteString, "macappstore://apps.apple.com/app/id6840628596")
        XCTAssertFalse(mac.installsFromTestFlight)
    }

    func testATestFlightCopyOpensTestFlight() throws {
        let update = try XCTUnwrap(AppUpdatePolicy.update(installed: "1.0.0", versions: versions, platform: .macOS, distribution: .testFlight))
        XCTAssertEqual(update.destination.absoluteString, "itms-beta://beta.itunes.apple.com/v1/app/6840628596")
        XCTAssertTrue(update.installsFromTestFlight)
    }

    func testNoUpdateForACurrentCopyAnXcodeCopyOrAnAnswerItCannotRead() {
        XCTAssertNil(AppUpdatePolicy.update(installed: "1.0.2", versions: versions, platform: .iOS, distribution: .appStore))
        XCTAssertNil(AppUpdatePolicy.update(installed: "1.1", versions: versions, platform: .iOS, distribution: .appStore))
        XCTAssertNil(AppUpdatePolicy.update(installed: "1.0.0", versions: versions, platform: .iOS, distribution: .development))
        let unreadable = AppVersionsResponse(appStoreID: "runsnext", ios: .init(latestVersion: "1.0.2"), macos: .init(latestVersion: "latest"))
        XCTAssertNil(AppUpdatePolicy.update(installed: "1.0.0", versions: unreadable, platform: .iOS, distribution: .appStore))
        XCTAssertNil(AppUpdatePolicy.update(installed: "1.0.0", versions: unreadable, platform: .macOS, distribution: .appStore))
    }

    func testStoreKitEnvironmentsMapToWhereUpdatesComeFrom() {
        XCTAssertEqual(AppDistribution.distribution(for: .production), .appStore)
        XCTAssertEqual(AppDistribution.distribution(for: .sandbox), .testFlight)
        XCTAssertEqual(AppDistribution.distribution(for: .xcode), .development)
    }

    func testTheSharedContractExampleDecodes() throws {
        let response = try APIJSON.decoder().decode(AppVersionsResponse.self, from: contractFixture("app-versions"))
        XCTAssertEqual(response.appStoreID, "6840628596")
        XCTAssertNotNil(AppVersion(response.ios.latestVersion))
        XCTAssertNotNil(AppVersion(response.macos.latestVersion))
    }

    func testBackgroundChecksWaitSixHoursButAPersonCanCheckAnyTime() async {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var fetches = 0
        let updates = AppUpdates(installedVersion: "1.0.0", platform: .iOS, defaults: defaults, now: { clock },
                                 fetch: { fetches += 1; return self.versions }, distribution: { .appStore })
        await updates.check()
        await updates.check()
        XCTAssertEqual(fetches, 1)
        XCTAssertEqual(updates.update?.version, "1.0.2")
        clock += AppUpdates.interval - 1
        await updates.check()
        XCTAssertEqual(fetches, 1)
        await updates.check(force: true)
        XCTAssertEqual(fetches, 2)
        clock += AppUpdates.interval
        await updates.check()
        XCTAssertEqual(fetches, 3)
    }

    func testAFailedCheckKeepsTheLastAnswerAndOnlyAnAskedCheckSaysSo() async {
        var clock = Date(timeIntervalSince1970: 1_000_000)
        var failing = false
        let updates = AppUpdates(installedVersion: "1.0.0", platform: .iOS, defaults: defaults, now: { clock },
                                 fetch: { if failing { throw URLError(.notConnectedToInternet) }; return self.versions },
                                 distribution: { .appStore })
        await updates.check()
        failing = true
        clock += AppUpdates.interval
        await updates.check()
        XCTAssertEqual(updates.update?.version, "1.0.2")
        XCTAssertNil(updates.errorMessage)
        await updates.check(force: true)
        XCTAssertEqual(updates.update?.version, "1.0.2")
        XCTAssertEqual(updates.errorMessage, UpdateCopy.checkFailed)
        failing = false
        await updates.check(force: true)
        XCTAssertNil(updates.errorMessage)
    }

    func testLaterHidesTheBannerForThatVersionOnly() async {
        let first = AppUpdates(installedVersion: "1.0.0", platform: .iOS, defaults: defaults,
                               fetch: { self.versions }, distribution: { .appStore })
        await first.check()
        XCTAssertEqual(first.bannerUpdate?.version, "1.0.2")
        first.dismissBanner()
        XCTAssertNil(first.bannerUpdate)
        XCTAssertEqual(first.update?.version, "1.0.2", "Settings still offers the hidden version")

        let relaunched = AppUpdates(installedVersion: "1.0.0", platform: .iOS, defaults: defaults,
                                    fetch: { self.versions }, distribution: { .appStore })
        await relaunched.check()
        XCTAssertNil(relaunched.bannerUpdate)

        let newer = AppVersionsResponse(appStoreID: "6840628596", ios: .init(latestVersion: "1.0.3"), macos: .init(latestVersion: "1.0.1"))
        let later = AppUpdates(installedVersion: "1.0.0", platform: .iOS, defaults: defaults,
                               fetch: { newer }, distribution: { .appStore })
        await later.check()
        XCTAssertEqual(later.bannerUpdate?.version, "1.0.3")
    }

    func testAnXcodeCopyNeverAsksTheServer() async {
        var fetches = 0
        let updates = AppUpdates(installedVersion: "1.0.0", platform: .macOS, defaults: defaults,
                                 fetch: { fetches += 1; return self.versions }, distribution: { .development })
        await updates.check(force: true)
        XCTAssertEqual(fetches, 0)
        XCTAssertNil(updates.update)
        XCTAssertEqual(updates.distribution, .development)
    }

    func testAnInstallStoreKitCannotNameIsAskedAgainOnTheNextCheck() async {
        var answers: [AppDistribution?] = [nil, .appStore]
        let updates = AppUpdates(installedVersion: "1.0.0", platform: .iOS, defaults: defaults,
                                 fetch: { self.versions }, distribution: { answers.removeFirst() })
        await updates.check(force: true)
        XCTAssertNil(updates.update)
        XCTAssertEqual(updates.errorMessage, UpdateCopy.checkFailed)
        await updates.check(force: true)
        XCTAssertEqual(updates.update?.version, "1.0.2")
    }
}
