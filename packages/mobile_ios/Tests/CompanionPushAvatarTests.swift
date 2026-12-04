import XCTest
import UIKit
import UserNotifications
@testable import VerdeApp

/// Companion sender avatars on notifications: the push payload's `companion`, the avatar cache key,
/// and the extension's mirror enums.
final class CompanionPushAvatarTests: XCTestCase {
    private func model(_ companion: String?) throws -> PushModel {
        let extra = companion.map { #","companion":"# + $0 } ?? ""
        let json = #"{"opened":true,"update_required":false,"host_id":"h","workspace_id":"verde-companions","thread_id":"t","kind":"reply","channel":"chat","title":"Juniper","body":"Done.","deep_link":"verde://x","actions":["reply"]"# + extra + "}"
        return try JSONDecoder().decode(PushModel.self, from: Data(json.utf8))
    }

    func testParsesTheCompanionObject() throws {
        // The core's `PushNotification.companion`: enums already normalized, `crew` a bool.
        let parsed = try model(##"{"id":"cmp_1","name":"Juniper","look":"leo","shape":"heart","color":"#ff3b3b","crew":true}"##)
        let companion = try XCTUnwrap(PushContentBuilder.sender(parsed))
        XCTAssertEqual(companion.name, "Juniper")
        XCTAssertTrue(companion.crew)
        XCTAssertEqual(companion.appearance, CompanionAppearance(look: .leo, shape: .heart, color: .hex("#ff3b3b")))
        XCTAssertEqual(companion.senderName(title: "Juniper · Fix CI flake"), "Juniper · Fix CI flake", "the title is shown unchanged")
        XCTAssertEqual(companion.senderName(title: " "), "Juniper")

        let minimal = try model(#"{"id":"cmp_1"}"#)
        XCTAssertEqual(minimal.companion?.appearance, CompanionAppearance(), "missing look fields draw as the defaults")
        XCTAssertEqual(minimal.companion?.crew, false)
    }

    func testWithoutAUsableCompanionTodaysNotificationStays() throws {
        XCTAssertNil(PushContentBuilder.sender(try model(nil)))
        XCTAssertNil(PushContentBuilder.sender(try model(#"{"id":"","name":"Juniper"}"#)))
        XCTAssertNil(PushContentBuilder.sender(nil))
        let unknown = try model(#"{"id":"cmp_1","name":"Kai","look":"dragon","shape":"star","color":"teal","crew":"yes"}"#)
        XCTAssertEqual(unknown.companion?.appearance, CompanionAppearance(), "unknown values from a newer host draw as the defaults")
        XCTAssertEqual(unknown.companion?.crew, false, "a non-bool crew reads as false, like the core")
    }

    func testCacheKey() {
        XCTAssertEqual(CompanionPushAvatar.cacheKey(CompanionAppearance()), "avatar-v1-cubby-cube-auto")
        XCTAssertEqual(CompanionPushAvatar.cacheKey(CompanionAppearance(look: .cubby, shape: .heart, color: .hex("#0a84ff"))),
                       "avatar-v1-cubby-heart-0a84ff")
        XCTAssertEqual(CompanionPushAvatar.cacheKey(CompanionAppearance(look: .leo, shape: .heart, color: .original)),
                       "avatar-v1-leo-cube-original", "shape only matters for Cubby")
        XCTAssertNotEqual(CompanionPushAvatar.cacheKey(CompanionAppearance(look: .pup)), CompanionPushAvatar.cacheKey(CompanionAppearance(look: .leo)))
    }

    func testNotificationPaletteIgnoresTheAppTheme() {
        XCTAssertEqual(CompanionPushAvatar.palette(CompanionAppearance()), .original)
        XCTAssertEqual(CompanionPushAvatar.palette(CompanionAppearance(look: .cap, color: .hex("#00c46a"))).danger, ArtColor(hex: 0x00c46a))
    }

    func testCommunicationContentNeedsAUsableCompanion() {
        let content = UNMutableNotificationContent()
        content.title = "Juniper"
        content.body = "Done."
        XCTAssertNil(CompanionPushAvatar.communicationContent(content, companion: PushSender(id: "", name: ""), avatar: nil, conversation: "c"))
    }

    /// The notification extension mirrors these enums (Shared/CompanionArtTypes.swift, `VERDE_NSE`).
    func testExtensionMirrorsMatchTheCore() {
        XCTAssertEqual(CompanionLook.allCases.map(\.rawValue), ["cubby", "sprout", "moss", "wren", "cap", "bloom", "bolt", "leo", "pup"])
        XCTAssertEqual(CompanionShape.allCases.map(\.rawValue),
                       ["cube", "circle", "blob", "square", "sparkle", "clover", "heart", "flower", "drop", "pill", "triangle", "house", "cog", "hexagon"])
        XCTAssertEqual(["accent", "warning", "danger"].compactMap(CompanionKeyRole.init(rawValue:)).count, 3)
    }

    @MainActor
    func testAvatarRendersAPNG() {
        let data = CompanionPushAvatar.png(CompanionAppearance(look: .moss))
        XCTAssertNotNil(data)
        XCTAssertNotNil(data.flatMap(UIImage.init(data:)))
    }
}
