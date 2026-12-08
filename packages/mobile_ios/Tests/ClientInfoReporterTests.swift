import XCTest
import UserNotifications
@testable import VerdeApp

/// `device.client_info.v1`: the record carries only the allowlist and maps settings to the host's enums.
@MainActor
final class ClientInfoReporterTests: XCTestCase {
    private final class MemoryStorage: SecureStorage {
        var values: [String: Data] = [:]
        func get(_ key: String) throws -> Data? { values[key] }
        func put(_ key: String, value: Data) throws { values[key] = value }
        func delete(_ key: String) throws { values[key] = nil }
    }

    func testNotificationPermissionMapsToHostEnums() {
        XCTAssertEqual(ClientInfoReporter.notificationPermission(.authorized), "granted")
        XCTAssertEqual(ClientInfoReporter.notificationPermission(.denied), "denied")
        XCTAssertEqual(ClientInfoReporter.notificationPermission(.notDetermined), "not_determined")
        XCTAssertEqual(ClientInfoReporter.notificationPermission(.provisional), "provisional")
    }

    func testAppLockSettingIsReadFromItsRecord() throws {
        let storage = MemoryStorage()
        XCTAssertEqual(ClientInfoReporter.appLockEnabled(storage), false)
        try storage.put("ios/1/app-lock", value: JSONEncoder().encode(LockSettings(enabled: true)))
        XCTAssertEqual(ClientInfoReporter.appLockEnabled(storage), true)
    }

    func testEventCarriesOnlyTheAllowlist() async throws {
        let event = await ClientInfoReporter.event(storage: MemoryStorage())
        XCTAssertEqual(event.platform, "ios")
        XCTAssertFalse(event.app_version.isEmpty)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Event.client_info(event))) as? [String: Any]
        let allowed: Set<String> = ["type", "api_version", "now_ms", "wall_time_ms", "platform", "app_version", "build",
            "os_version", "device_model", "locale", "notification_permission", "app_lock_enabled",
            "background_restricted", "battery_optimized", "companion_bubble"]
        XCTAssertTrue(Set((json ?? [:]).keys).isSubset(of: allowed))
        XCTAssertNil(json?["device_id"])
    }
}
