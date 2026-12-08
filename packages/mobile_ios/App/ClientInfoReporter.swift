import Foundation
import UIKit
import UserNotifications

/// `device.client_info.v1`: the troubleshooting record a companion can read ("is my phone on the
/// latest build?", "why no notification?"). Only this allowlist leaves the phone: platform, app
/// version and build, OS version, model class, locale and a few settings. Never tokens,
/// credentials, host addresses, clipboard or content. The core sanitizes it again and reports it
/// only to hosts that advertise the capability; the gateway binds it to this device.
@MainActor
enum ClientInfoReporter {
    /// The current record. `UIDevice.model` is the class ("iPhone", "iPad"), never the user's device name.
    static func event(storage: SecureStorage = KeychainStorage()) async -> EventClientInfo {
        let info = Bundle.main.infoDictionary
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return EventClientInfo(now_ms: 0, wall_time_ms: 0, platform: "ios",
            app_version: info?["CFBundleShortVersionString"] as? String ?? "0",
            build: info?["CFBundleVersion"] as? String ?? "0",
            os_version: "iOS \(UIDevice.current.systemVersion)",
            device_model: UIDevice.current.model,
            locale: Locale.current.identifier(.bcp47),
            notification_permission: notificationPermission(status),
            app_lock_enabled: appLockEnabled(storage),
            background_restricted: UIApplication.shared.backgroundRefreshStatus != .available,
            battery_optimized: ProcessInfo.processInfo.isLowPowerModeEnabled,
            companion_bubble: !UserDefaults.standard.bool(forKey: CompanionBubbleStore.hiddenKey))
    }

    nonisolated static func notificationPermission(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized, .ephemeral: return "granted"
        case .provisional: return "provisional"
        case .denied: return "denied"
        case .notDetermined: return "not_determined"
        @unknown default: return "not_determined"
        }
    }

    /// Reads the app lock's saved setting (`AppLock`'s Keychain record); unknown when unreadable.
    nonisolated static func appLockEnabled(_ storage: SecureStorage) -> Bool? {
        guard let data = try? storage.get("ios/1/app-lock") else { return false }
        return (try? JSONDecoder().decode(LockSettings.self, from: data))?.enabled
    }
}
