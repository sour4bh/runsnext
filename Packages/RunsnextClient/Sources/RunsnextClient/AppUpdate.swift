import Foundation
import Observation
import StoreKit

/// A dotted version such as 1.0.2, compared number by number: 1.0.10 is newer than 1.0.9, and 1.0 is the same as 1.0.0.
public struct AppVersion: Comparable, Sendable {
    /// The numbers without trailing zeros, so equal versions compare equal however they are written.
    let parts: [Int]

    public init?(_ text: String) {
        var parts: [Int] = []
        for piece in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard !piece.isEmpty, piece.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(piece) else { return nil }
            parts.append(number)
        }
        while parts.count > 1, parts.last == 0 { parts.removeLast() }
        self.parts = parts
    }

    public static func < (lhs: AppVersion, rhs: AppVersion) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

public enum AppPlatform: Sendable { case iOS, macOS }

/// How this copy of the app was installed, which decides where its update comes from.
public enum AppDistribution: Sendable, Equatable {
    case appStore, testFlight, development

    /// Debug builds, and builds Apple did not install, came from Xcode and never offer an update. For the rest,
    /// StoreKit says whether Apple signed the copy for TestFlight (sandbox) or the App Store. StoreKit is asked only
    /// for a copy Apple installed, because without a receipt it may show Apple's sign-in prompt.
    /// nil when StoreKit could not answer, so the caller asks again on its next check.
    public static func current(bundle: Bundle = .main) async -> AppDistribution? {
        #if DEBUG
        return .development
        #else
        guard installedByApple(bundle) else { return .development }
        do {
            switch try await AppTransaction.shared {
            case .verified(let transaction), .unverified(let transaction, _):
                return distribution(for: transaction.environment)
            }
        } catch {
            return nil
        }
        #endif
    }

    static func distribution(for environment: AppStore.Environment) -> AppDistribution {
        switch environment {
        case .production: return .appStore
        case .sandbox: return .testFlight
        default: return .development
        }
    }

    static func installedByApple(_ bundle: Bundle) -> Bool {
        #if os(macOS)
        // The App Store and TestFlight both leave a receipt inside the app; a copy from Xcode has none.
        return FileManager.default.fileExists(atPath: bundle.bundleURL.appendingPathComponent("Contents/_MASReceipt/receipt").path)
        #else
        // Only copies from Xcode or ad hoc distribution carry a provisioning profile.
        return bundle.url(forResource: "embedded", withExtension: "mobileprovision") == nil
        #endif
    }
}

/// A newer version than the one running, and where to install it.
public struct AppUpdate: Equatable, Sendable {
    public let version: String
    /// The runsnext page in the App Store, or the app in TestFlight for a TestFlight copy.
    public let destination: URL
    public let distribution: AppDistribution

    public var installsFromTestFlight: Bool { distribution == .testFlight }
}

public enum AppUpdatePolicy {
    /// The update to offer, or nil when the running version is current, the server's answer cannot be read, or
    /// the copy came from Xcode.
    public static func update(installed: String, versions: AppVersionsResponse, platform: AppPlatform,
                              distribution: AppDistribution) -> AppUpdate? {
        let latest = platform == .iOS ? versions.ios.latestVersion : versions.macos.latestVersion
        guard let current = AppVersion(installed), let newest = AppVersion(latest), current < newest,
              let destination = destination(appStoreID: versions.appStoreID, platform: platform, distribution: distribution)
        else { return nil }
        return AppUpdate(version: latest, destination: destination, distribution: distribution)
    }

    static func destination(appStoreID: String, platform: AppPlatform, distribution: AppDistribution) -> URL? {
        guard !appStoreID.isEmpty, appStoreID.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        switch distribution {
        case .testFlight: return URL(string: "itms-beta://beta.itunes.apple.com/v1/app/\(appStoreID)")
        case .appStore: return URL(string: (platform == .macOS ? "macappstore" : "itms-apps") + "://apps.apple.com/app/id\(appStoreID)")
        case .development: return nil
        }
    }
}

/// Whether a newer runsnext is out, from the server's `/v1/app-versions`. Both apps hold one and show its
/// `bannerUpdate` at the top of the main screen and its state beside the version in Settings.
@MainActor
@Observable
public final class AppUpdates {
    /// Checks the app starts on its own run at most this often; a check the person asks for always runs.
    public static let interval: TimeInterval = 6 * 60 * 60
    static let dismissedKey = "dismissedAppUpdateVersion"

    public let installedVersion: String
    public private(set) var distribution: AppDistribution?
    public private(set) var update: AppUpdate?
    public private(set) var isChecking = false
    public private(set) var lastChecked: Date?
    /// Set only by a check the person asked for, so a quiet failure in the background never shows.
    public private(set) var errorMessage: String?
    private var dismissedVersion: String?

    @ObservationIgnored private let platform: AppPlatform
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let fetch: () async throws -> AppVersionsResponse
    @ObservationIgnored private let resolveDistribution: () async -> AppDistribution?

    public convenience init(api: APIClient, platform: AppPlatform, bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        self.init(installedVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
                  platform: platform, defaults: defaults,
                  fetch: { try await api.appVersions() },
                  distribution: { await AppDistribution.current(bundle: bundle) })
    }

    init(installedVersion: String, platform: AppPlatform, defaults: UserDefaults, now: @escaping () -> Date = Date.init,
         fetch: @escaping () async throws -> AppVersionsResponse, distribution: @escaping () async -> AppDistribution?) {
        self.installedVersion = installedVersion
        self.platform = platform
        self.defaults = defaults
        self.now = now
        self.fetch = fetch
        resolveDistribution = distribution
        dismissedVersion = defaults.string(forKey: Self.dismissedKey)
    }

    /// The update the banners offer: the same as `update`, until the person hides that version.
    public var bannerUpdate: AppUpdate? {
        guard let update, update.version != dismissedVersion else { return nil }
        return update
    }

    /// Hides the banner until a newer version than this one is out. Settings still offers the update.
    public func dismissBanner() {
        guard let update else { return }
        dismissedVersion = update.version
        defaults.set(update.version, forKey: Self.dismissedKey)
    }

    #if DEBUG
    /// Demo screenshots only: shows an update without asking the server.
    public func showDemoUpdate(_ version: String, from distribution: AppDistribution, appStoreID: String = "6840628596") {
        self.distribution = distribution
        update = AppUpdatePolicy.destination(appStoreID: appStoreID, platform: platform, distribution: distribution)
            .map { AppUpdate(version: version, destination: $0, distribution: distribution) }
        lastChecked = now()
    }
    #endif

    /// Asks the server for the newest version. Without `force` it does nothing within `interval` of the last
    /// answer. A failed check keeps what the last one found.
    public func check(force: Bool = false) async {
        guard !isChecking else { return }
        if !force, let lastChecked, now().timeIntervalSince(lastChecked) < Self.interval { return }
        isChecking = true
        defer { isChecking = false }
        if force { errorMessage = nil }
        if distribution == nil { distribution = await resolveDistribution() }
        guard let distribution else {
            if force { errorMessage = UpdateCopy.checkFailed }
            return
        }
        guard distribution != .development else {
            update = nil
            lastChecked = now()
            return
        }
        do {
            let versions = try await fetch()
            update = AppUpdatePolicy.update(installed: installedVersion, versions: versions, platform: platform, distribution: distribution)
            lastChecked = now()
            errorMessage = nil
        } catch {
            if force { errorMessage = UpdateCopy.checkFailed }
        }
    }
}
