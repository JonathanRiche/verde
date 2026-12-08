import SwiftUI
import UIKit
import Intents
import UserNotifications

/*
 * Companion notifications as Communication Notifications: the companion is the sender, with its
 * avatar drawn by the shared art (Shared/CompanionArtCore.swift) like a messaging app shows a
 * contact's picture. Used by the notification service extension; any failure keeps the ordinary
 * notification. Names and bodies are user content and are never logged.
 */

/// The `companion` of an opened push, as the core's `vc_push_open` result carries it (generated
/// `PushCompanion` in the app; the extension has no generated models, so both read this mirror).
/// The core already defaults unknown values; this stays lenient anyway.
struct PushSender: Decodable, Equatable {
    var id: String
    var name: String
    var look: String
    var shape: String
    var color: String
    /// The push came from one of the companion's crew chats (the title already says which).
    var crew: Bool

    init(id: String, name: String, look: String = "cubby", shape: String = "cube", color: String = "auto", crew: Bool = false) {
        self.id = id; self.name = name; self.look = look; self.shape = shape; self.color = color; self.crew = crew
    }

    private enum Keys: String, CodingKey { case id, name, look, shape, color, crew }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        look = (try? c.decodeIfPresent(String.self, forKey: .look)) ?? "cubby"
        shape = (try? c.decodeIfPresent(String.self, forKey: .shape)) ?? "cube"
        color = (try? c.decodeIfPresent(String.self, forKey: .color)) ?? "auto"
        crew = (try? c.decodeIfPresent(Bool.self, forKey: .crew)) ?? false
    }

    /// Unknown looks, shapes and colours draw as the defaults.
    var appearance: CompanionAppearance {
        CompanionAppearance(look: CompanionLook(wire: look), shape: CubbyShape(wire: shape), color: CompanionColorChoice(wire: color))
    }
    /// Without an id the ordinary notification stays.
    var usable: Bool { !id.isEmpty }

    /// The sender name shown: the push `title` unchanged (the daemon already names the companion,
    /// and the crew chat when there is one), else the companion's name.
    func senderName(title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? (name.isEmpty ? "Companion" : name) : title
    }
}

/// A companion drawn once, still, on a soft backdrop (no motion, no state overlays).
struct CompanionArtStill: View {
    let appearance: CompanionAppearance
    let palette: CompanionPalette
    let size: CGFloat

    var body: some View {
        let nodes = companionArt(appearance, pose: .idle, palette: palette)
        let vb = appearance.look.viewBox
        Canvas { context, canvas in
            context.fill(Path(CGRect(origin: .zero, size: canvas)), with: .color(palette.dark.mix(palette.muted, 0.35).color))
            // The art fills ~80% of the square; the system crops sender pictures to a circle.
            // Explicit CGFloat: Xcode 16.2 finds the mixed Double/CGFloat '/' below ambiguous.
            let vx = CGFloat(vb.x), vy = CGFloat(vb.y), vw = CGFloat(vb.w), vh = CGFloat(vb.h)
            let box: CGFloat = min(canvas.width, canvas.height) * 0.8
            let scale: CGFloat = min(box / vw, box / vh)
            var art = context
            let dx: CGFloat = (canvas.width - vw * scale) / 2 - vx * scale
            let dy: CGFloat = (canvas.height - vh * scale) / 2 - vy * scale
            art.translateBy(x: dx, y: dy)
            art.scaleBy(x: scale, y: scale)
            renderCompanionArt(nodes, in: art, state: .idle, time: 0, still: true)
        }
        .frame(width: size, height: size)
    }
}

enum CompanionPushAvatar {
    /// Pixels per side of the sender picture.
    static let pixelSize: CGFloat = 192

    /// The cache key: everything that changes the picture (shape only for Cubby), file-name safe.
    static func cacheKey(_ appearance: CompanionAppearance) -> String {
        let color = appearance.color.wire.replacingOccurrences(of: "#", with: "")
        return "avatar-v1-\(appearance.look.rawValue)-\(appearance.drawnShape.rawValue)-\(color)"
    }

    /// The extension can't read the app's theme (there is no App Group), so `auto` draws Verde's
    /// Original palette; `original` is the same, and a custom colour pins the look's key colour on it.
    static func palette(_ appearance: CompanionAppearance) -> CompanionPalette {
        companionPalette(theme: .original, look: appearance.look, color: appearance.color, matchTheme: true)
    }

    private static func cacheURL(_ key: String) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("companion-avatars", isDirectory: true)
            .appendingPathComponent(key + ".png")
    }

    /// The avatar as PNG, from the cache or freshly drawn; nil when drawing fails.
    @MainActor
    static func png(_ appearance: CompanionAppearance) -> Data? {
        let url = cacheURL(cacheKey(appearance))
        if let url, let cached = try? Data(contentsOf: url), !cached.isEmpty { return cached }
        let renderer = ImageRenderer(content: CompanionArtStill(appearance: appearance, palette: palette(appearance), size: pixelSize))
        renderer.scale = 1
        guard let data = renderer.uiImage?.pngData() else { return nil }
        if let url {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        return data
    }

    /// The notification as a message from the companion: an `INPerson` with the avatar, donated as
    /// an incoming `INSendMessageIntent`. Nil keeps the ordinary notification (no entitlement, an
    /// unusable companion object, or the system refusing it).
    static func communicationContent(_ content: UNNotificationContent, companion: PushSender, avatar: Data?,
                                     conversation: String) -> UNNotificationContent? {
        guard companion.usable else { return nil }
        let image = avatar.map { INImage(imageData: $0) }
        let sender = INPerson(personHandle: INPersonHandle(value: companion.id, type: .unknown), nameComponents: nil,
                              displayName: companion.senderName(title: content.title), image: image, contactIdentifier: nil,
                              customIdentifier: "companion:" + companion.id)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body,
                                         speakableGroupName: nil, conversationIdentifier: conversation, serviceName: nil,
                                         sender: sender, attachments: nil)
        if let image { intent.setImage(image, forParameterNamed: \.sender) }
        let interaction = INInteraction(intent: intent, response: nil)
        interaction.direction = .incoming
        interaction.donate(completion: nil)
        return try? content.updating(from: intent)
    }
}
