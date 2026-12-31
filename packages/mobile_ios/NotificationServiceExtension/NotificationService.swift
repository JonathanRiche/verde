import Foundation
import UserNotifications

/// Decrypts the relay's sealed payload with the core (`vc_push_open`) using the per-host push
/// keys from the shared Keychain group, and replaces the generic placeholder alert. Any failure
/// leaves the placeholder ("A Verde chat needs attention") exactly as delivered. A push from a
/// companion becomes a Communication Notification with the companion's avatar as the sender
/// picture; if that fails the decrypted notification is delivered as is. With app lock on (or when
/// that can't be read) it only says "Verde needs you". Nothing is logged.
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var original: UNNotificationContent?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        handler = contentHandler
        original = request.content
        let opened = PushContentBuilder.decrypted(for: request.content, hidden: SharedKeychain.hidesContent()) { SharedKeychain.pushRecords() }
        guard let companion = PushContentBuilder.sender(opened.model) else {
            deliver(opened.content)
            return
        }
        let content = opened.content
        // If time runs out while the avatar is drawn, the decrypted notification goes out.
        lock.lock()
        original = content
        lock.unlock()
        let conversation = content.threadIdentifier.isEmpty ? "companion:" + companion.id : content.threadIdentifier
        // ImageRenderer draws on the main actor; the art is small (192 px) and cached per look.
        Task { @MainActor in
            let avatar = CompanionPushAvatar.png(companion.appearance)
            let message = CompanionPushAvatar.communicationContent(content, companion: companion, avatar: avatar, conversation: conversation)
            self.deliver(message ?? content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        lock.lock()
        let fallback = original
        lock.unlock()
        if let fallback { deliver(fallback) }
    }

    /// The avatar is drawn on the main actor while the expiry callback may arrive on another
    /// thread: whichever comes first delivers, exactly once.
    private let lock = NSLock()

    private func deliver(_ content: UNNotificationContent) {
        lock.lock()
        let handler = self.handler
        self.handler = nil
        original = nil
        lock.unlock()
        handler?(content)
    }
}
