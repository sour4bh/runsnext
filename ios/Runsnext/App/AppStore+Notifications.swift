import RunsnextClient
import SwiftUI
import UserNotifications

extension AppStore {
    func refreshNotificationStatus() async {
        guard !configuration.isDemo else { return }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: notificationPermission = .notDetermined
        case .denied: notificationPermission = .denied
        case .authorized: notificationPermission = .authorized
        case .provisional: notificationPermission = .provisional
        case .ephemeral: notificationPermission = .ephemeral
        @unknown default: notificationPermission = .unknown
        }
    }

    func requestNotifications() async {
        guard !configuration.isDemo else { return }
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
            await refreshNotificationStatus()
            if granted { await retryNotificationRegistration() }
        } catch { notificationRegistration = .failed(error.localizedDescription) }
    }

    func retryNotificationRegistration() async {
        guard isSignedIn, !configuration.isDemo else { return }
        notificationRegistration = .registering
        UIApplication.shared.registerForRemoteNotifications()
        deviceRegistration.invalidate()
        registeredDeviceToken = nil
        await registerDeviceIfAvailable()
    }

    func registerDeviceIfAvailable() async {
        guard isSignedIn, !configuration.isDemo, let token = installation.pushToken,
              registeredDeviceToken != token else { return }
        let epoch = accountEpoch
        if notificationRegistration != .registered { notificationRegistration = .registering }
        do {
            _ = try await deviceRegistration.load { [api, installation, configuration] in
                let response: EmptyResponse = try await api.mutate("/v1/devices", method: "PUT", body: ["deviceId": installation.deviceID, "token": token, "environment": configuration.pushEnvironment, "platform": "ios"])
                return response
            }
            guard isCurrentAccount(epoch) else { return }
            registeredDeviceToken = token
            notificationRegistration = .registered
        } catch {
            guard isCurrentAccount(epoch), !(error is CancellationError) else { return }
            notificationRegistration = .failed(error.localizedDescription)
            if (error as? APIError)?.requiresSignIn == true { report(error) }
        }
    }
}
