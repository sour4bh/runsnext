import Foundation
import RunsnextClient
import XCTest
@testable import RunsnextMac

@MainActor
final class VisibilityTests: XCTestCase {
    func testWorkspaceReadIsSharedByVisibleSurfacesAndCanceledWhenBothClose() async {
        let launchStarted = expectation(description: "Launch syncs once for the menu bar icon")
        let visibleStarted = expectation(description: "First visible workspace read")
        let canceled = expectation(description: "Closing both surfaces cancels the active visible read")
        let pushStarted = expectation(description: "Remote push syncs menu bar state while closed")
        let extraRequest = expectation(description: "No duplicate push read for identical buildId")
        extraRequest.isInverted = true

        let workspaceJSON = Data("""
        {
          "connections": [],
          "projects": [],
          "preferences": { "success": true, "failure": true, "approval": true, "started": false },
          "armedBuildIds": [],
          "watchLimit": 10,
          "repositories": { "items": [], "updatedAt": "2026-10-16T08:03:00Z" }
        }
        """.utf8)

        VisibilityTransport.setHandler { call, request, finish in
            XCTAssertEqual(request.url?.path, "/v1/workspace")
            switch call {
            case 1:
                launchStarted.fulfill()
                finish(200, workspaceJSON)
            case 2:
                visibleStarted.fulfill()
                // Hold open so closing both surfaces cancels the active visible read.
            case 3:
                pushStarted.fulfill()
                finish(200, workspaceJSON)
            default:
                extraRequest.fulfill()
                finish(200, workspaceJSON)
            }
        }
        VisibilityTransport.setCancelCallback {
            canceled.fulfill()
        }
        defer { VisibilityTransport.reset() }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VisibilityTransport.self]
        let session = URLSession(configuration: configuration)
        let client = APIClient(baseURL: URL(string: "https://runsnext.example"), session: session, vault: StubSession())
        let store = MacStore(api: client)

        let restored = expectation(description: "Restored account registers for remote notifications and syncs menu bar")
        store.accountDidLoad = { restored.fulfill() }
        store.restoreSession()
        await fulfillment(of: [restored, launchStarted], timeout: 3)
        XCTAssertTrue(store.isSignedIn)
        store.accountDidLoad = nil

        // Wait briefly for the launch sync task to finish before opening the window.
        try? await Task.sleep(for: .milliseconds(50))

        store.updateVisibility(windowVisible: true, popoverVisible: false)
        await fulfillment(of: [visibleStarted], timeout: 3)
        store.updateVisibility(windowVisible: true, popoverVisible: true)
        store.updateVisibility(windowVisible: false, popoverVisible: true)
        XCTAssertTrue(store.loadingWorkspace, "The remaining popover still needs the read")
        XCTAssertFalse(store.loadingActivity, "Opening Projects must not fetch Activity")

        store.updateVisibility(windowVisible: false, popoverVisible: false)
        await fulfillment(of: [canceled], timeout: 3)
        XCTAssertFalse(store.loadingWorkspace)

        // A push while both surfaces are closed still syncs the menu bar icon, and duplicate
        // didReceiveRemoteNotification + willPresent callbacks for the same build collapse into one.
        store.receivedPush(for: "build-1")
        store.receivedPush(for: "build-1")
        await fulfillment(of: [pushStarted], timeout: 3)
        await fulfillment(of: [extraRequest], timeout: 0.15)
        XCTAssertFalse(store.loadingActivity, "Background push must not fetch hidden Activity")
    }
}

private struct StubSession: SessionStorage {
    func read() throws -> SessionTokens? { .init(accessToken: "test-access", refreshToken: "test-refresh") }
    func save(_ tokens: SessionTokens) throws {}
    func clear() throws {}
}

private final class VisibilityTransport: URLProtocol {
    typealias Finish = (Int, Data) -> Void
    typealias Handler = (Int, URLRequest, @escaping Finish) -> Void

    private static let lock = NSLock()
    private static var callCount = 0
    private static var handler: Handler?
    private static var cancelCallback: (() -> Void)?

    static func setHandler(_ next: @escaping Handler) {
        lock.lock()
        defer { lock.unlock() }
        callCount = 0
        handler = next
    }

    static func setCancelCallback(_ callback: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        cancelCallback = callback
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        callCount = 0
        handler = nil
        cancelCallback = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var completed = false

    override func startLoading() {
        Self.lock.lock()
        Self.callCount += 1
        let call = Self.callCount
        let current = Self.handler
        Self.lock.unlock()
        current?(call, request) { [weak self] status, data in
            guard let self else { return }
            self.completed = true
            let response = HTTPURLResponse(url: self.request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        guard !completed else { return }
        Self.lock.lock()
        let callback = Self.cancelCallback
        Self.lock.unlock()
        callback?()
    }
}
