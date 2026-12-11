import AppKit
import Observation
import RunsnextClient
import UserNotifications

@MainActor
@Observable
final class MacNotifications {
    private enum Permission {
        case unknown, canRequest, denied, allowed
    }

    private var permission: Permission = .unknown
    private(set) var registrationError: String?
    private(set) var registering = false
    private var registered = false
    @ObservationIgnored private var sessionID: UUID?
    @ObservationIgnored private var currentToken: String?
    @ObservationIgnored private var registeredToken: String?
    @ObservationIgnored private var registrationTask: Task<Void, Never>?
    @ObservationIgnored private var endingSession = false

    var status: String {
        if permission == .allowed, let registrationError { return registrationError }
        if permission == .allowed, registering { return "Registering this Mac…" }
        switch permission {
        case .unknown: return "Checking notification permission…"
        case .canRequest: return "Notifications are off on this Mac."
        case .denied: return "Allow notifications in System Settings."
        case .allowed: return registered ? "Ready for build alerts." : "This Mac is ready to register for build alerts."
        }
    }

    var canRequest: Bool { permission == .canRequest }
    var canRetry: Bool { permission == .allowed && !registered && !registering }
    var permissionDenied: Bool { permission == .denied }

    func inspect(store: MacStore) async {
        guard !endingSession else { return }
        let nextSession = await store.api.currentSession()?.id
        if sessionID != nextSession {
            sessionID = nextSession
            registeredToken = nil
            registered = false
            registering = false
            registrationError = nil
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: permission = .allowed
        case .denied: permission = .denied
        case .notDetermined: permission = .canRequest
        @unknown default: permission = .unknown
        }
        // Always register for remote notifications while signed in so silent workspace-sync
        // pushes keep the menu bar icon current even if banner notifications are disabled.
        guard nextSession != nil, !registered, !registering, registrationError == nil else { return }
        await retry(store: store)
    }

    func request(store: MacStore) async {
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            await inspect(store: store)
        } catch {
            registrationError = "macOS could not enable notifications. Try again."
        }
    }

    func retry(store: MacStore) async {
        guard store.isSignedIn, let nextSession = await store.api.currentSession()?.id,
              !registering, !endingSession else { return }
        registrationError = nil
        registering = true
        if sessionID != nextSession {
            registeredToken = nil
            registered = false
        }
        sessionID = nextSession
        if currentToken != nil {
            await sendCurrentToken(store: store)
        } else {
            NSApplication.shared.registerForRemoteNotifications()
        }
    }

    func receivedToken(_ token: Data, store: MacStore) async {
        currentToken = token.map { String(format: "%02x", $0) }.joined()
        await sendCurrentToken(store: store)
    }

    func signOut(store: MacStore) async {
        guard !endingSession else { return }
        endingSession = true
        // Let an in-flight registration finish before the account removes its device.
        await registrationTask?.value
        await store.signOut()
        registering = false
        endingSession = false
        await inspect(store: store)
    }

    func registrationFailed() {
        registering = false
        registered = false
        registrationError = "Could not register for build alerts. Try again."
    }

    private func sendCurrentToken(store: MacStore) async {
        guard !endingSession, registrationTask == nil,
              store.isSignedIn, let session = sessionID else { return }
        let task = Task { @MainActor in
            await self.writeCurrentToken(store: store, session: session)
        }
        registrationTask = task
        await task.value
    }

    private func writeCurrentToken(store: MacStore, session: UUID) async {
        defer {
            registering = false
            registrationTask = nil
        }
        while !endingSession, sessionID == session, let token = currentToken {
            if registeredToken == token {
                registered = true
                return
            }
            do {
                let _: EmptyResponse = try await store.api.mutate("/v1/devices", method: "PUT",
                    body: ["deviceId": store.installation.deviceID, "token": token, "environment": store.environment, "platform": "macos"])
                guard session == sessionID, await store.api.currentSession()?.id == session else { return }
                registeredToken = token
                registered = true
                registrationError = nil
            } catch {
                if session == sessionID { registrationFailed() }
                return
            }
        }
    }
}
